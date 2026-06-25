// Daemon-side proxy-stream mux handling. It connects logical proxy streams from
// the daemon tunnel to a remote proxy worker and records cleanup identity before
// acknowledging the stream as usable.
const std = @import("std");
const c = std.c;

const core_fds = @import("../core/fds.zig");
const daemon_cleanup = @import("../daemon/cleanup.zig");
const daemon_identity = @import("../daemon/identity.zig");
const worker_endpoint = @import("../daemon/worker_endpoint.zig");
const dispatcher = @import("../core/dispatcher.zig");
const guid_ref = @import("../core/guid.zig");
const protocol = @import("../protocol/mod.zig");
const frame_sink_writer = @import("../protocol/frame_sink_writer.zig");
const dispatch_io = @import("../core/dispatch_io.zig");
const one_shot_frame_writer = @import("../transport/one_shot_frame_writer.zig");
const proxy_remote = @import("proxy_remote.zig");

const pb = protocol.pb;
const proxy_mux_stream_id: u64 = 1;

pub const ProxyMuxWorkerOutput = enum {
    open,
    eof_sent,
    reset_sent,
};

pub const ProxyMuxStream = struct {
    stream_id: u64,
    endpoint: worker_endpoint.Endpoint = .{},
    inbound_next_index: u64 = 0,
    outbound_next_index: u64 = 0,
    // Worker socket EOF is a transport event. Logical proxy EOF/reset must be
    // expressed before that socket disappears, so close handling can distinguish
    // normal teardown from an unexpected worker loss.
    worker_output: ProxyMuxWorkerOutput = .open,
    proxy_guid: guid_ref.FixedProxyGuid = .{},
    cleanup_recorded: bool = false,
};

// Proxy mux streams bridge one daemon-tunnel stream to one proxy worker process.
// The worker speaks its own local stream id, so this state is where tunnel ids,
// worker endpoint state, and cleanup identity meet.
pub const ProxyMuxContext = struct {
    allocator: std.mem.Allocator,
    exe: []const u8,
    identity: daemon_identity.DaemonIdentity,
    streams: *std.ArrayList(ProxyMuxStream),
    mux_writer: dispatcher.FrameSink,
    daemon_dispatcher: ?*dispatcher.Dispatcher,
};

pub fn closeProxyMuxStreams(
    allocator: std.mem.Allocator,
    streams: *std.ArrayList(ProxyMuxStream),
    daemon_dispatcher: ?*dispatcher.Dispatcher,
) void {
    // Closing a mux connection owns all proxy streams on it. If a stream never
    // recorded cleanup identity, notify its worker that startup failed before
    // dropping the endpoint.
    for (streams.items) |stream| {
        if (daemon_dispatcher) |d| {
            closeProxyMuxStream(.{
                .allocator = allocator,
                .stream = stream,
                .send_startup_failed = true,
                .daemon_dispatcher = d,
            });
        } else {
            var moved_stream = stream;
            moved_stream.endpoint.close();
        }
    }
    streams.deinit(allocator);
}

pub const CloseProxyMuxStreamOptions = struct {
    allocator: std.mem.Allocator,
    stream: ProxyMuxStream,
    daemon_dispatcher: *dispatcher.Dispatcher,
    send_startup_failed: bool,
};

pub fn closeProxyMuxStream(options: CloseProxyMuxStreamOptions) void {
    var moved_stream = options.stream;
    if (moved_stream.endpoint.fd >= 0 and options.send_startup_failed and !moved_stream.cleanup_recorded) {
        sendProxyStartupFailedAndClose(options.allocator, &moved_stream, options.daemon_dispatcher) catch {
            moved_stream.endpoint.close();
        };
        return;
    }
    moved_stream.endpoint.close();
}

pub fn handleProxyMuxEnvelope(
    ctx: ProxyMuxContext,
    mux_frame: pb.DaemonTunnelItem.MuxEnvelope,
    frame: *const protocol.OwnedFrame,
) !void {
    var owned_mux_frame = mux_frame;
    defer owned_mux_frame.deinit(ctx.allocator);
    const message = owned_mux_frame.message orelse return error.StreamUnexpectedFrame;
    const stream_id = owned_mux_frame.client_stream_id;
    switch (message) {
        .open => |open| {
            const request = open.request orelse return error.StreamUnexpectedFrame;
            const proxy_open = switch (request.payload orelse return error.StreamUnexpectedFrame) {
                .proxy => |value| value,
                else => return error.StreamUnexpectedFrame,
            };
            try handleProxyMuxOpen(ctx, stream_id, proxy_open);
        },
        .content => {
            var stream = try protocol.decodeMuxEnvelopeContentItem(ctx.allocator, frame);
            defer stream.deinit(ctx.allocator);
            switch (stream.message orelse return error.StreamUnexpectedFrame) {
                .payload => |payload| try handleProxyMuxPayload(ctx, stream_id, payload),
                .@"resume", .resume_ok, .ack => {},
            }
        },
        .open_ok, .window_update => {},
        .eof => try forwardProxyMuxEofToProxyRemote(ctx, stream_id),
        .reset => |reset| try forwardProxyMuxResetToProxyRemote(ctx, stream_id, reset),
    }
}

pub fn handleProxyMuxOpen(
    ctx: ProxyMuxContext,
    stream_id: u64,
    request: pb.ProxyStreamItem.Open,
) !void {
    const streams = ctx.streams;
    if (findProxyMuxStreamIndex(streams, stream_id) != null) return;
    try streams.append(ctx.allocator, .{
        .stream_id = stream_id,
    });
    try handleProxyMuxPayloadOpen(ctx, stream_id, request);
}

// Forward proxy content inside a daemon mux frame. The envelope open already
// starts/connects the remote worker; data and ack frames are remapped onto the
// worker's fixed internal stream id.
fn handleProxyMuxPayload(
    ctx: ProxyMuxContext,
    stream_id: u64,
    payload: pb.ClientRemoteItem.Payload,
) !void {
    const proxy_item = switch (payload.item orelse return error.StreamUnexpectedFrame) {
        .proxy => |proxy| proxy,
        else => return error.StreamUnexpectedFrame,
    };
    const proxy_payload = proxy_item.payload orelse return error.StreamUnexpectedFrame;
    switch (proxy_payload) {
        .data => try forwardProxyMuxPayloadToProxyRemote(ctx, stream_id, payload.index, proxy_item),
        .ack => try forwardProxyMuxPayloadToProxyRemote(ctx, stream_id, payload.index, proxy_item),
    }
}

fn handleProxyMuxPayloadOpen(
    ctx: ProxyMuxContext,
    stream_id: u64,
    request: pb.ProxyStreamItem.Open,
) !void {
    // A proxy open binds a mux stream to a remote proxy worker. After this
    // point daemon-tunnel stream ids and worker-local stream ids differ. The
    // daemon records the worker identity for cleanup and remaps later frames
    // through the recorded endpoint.
    const index = findProxyMuxStreamIndex(ctx.streams, stream_id) orelse return error.StreamUnexpectedFrame;
    if (ctx.streams.items[index].endpoint.active()) return;
    if (!guid_ref.isValidProxyGuid(request.proxy_guid)) return error.InvalidStreamGuid;
    if (request.proxy_port == 0 or request.proxy_port > std.math.maxInt(u16)) return error.InvalidStreamArgs;

    const remote_process = try proxy_remote.connectOrStart(.{
        .allocator = ctx.allocator,
        .exe = ctx.exe,
        .guid = request.proxy_guid,
        .proxy_host = request.proxy_host,
        .proxy_port = @intCast(request.proxy_port),
    });
    var process_fd = core_fds.OwnedFd.init(try proxy_remote.connectStarted(remote_process));
    defer process_fd.deinit();
    if (ctx.daemon_dispatcher != null) {
        try core_fds.setNonBlocking(process_fd.get());
    }

    ctx.streams.items[index].endpoint.fd = process_fd.take();
    if (ctx.daemon_dispatcher) |d| {
        try ctx.streams.items[index].endpoint.initIo(d, ctx.allocator);
    }
    const canonical = try guid_ref.canonicalProxyGuid(ctx.allocator, request.proxy_guid);
    defer ctx.allocator.free(canonical);
    try ctx.streams.items[index].proxy_guid.set(canonical);
    try frame_sink_writer.writeDaemonTunnelPayload(ctx.mux_writer, .{ .remote_process_started = .{
        .stream_id = stream_id,
        .process = daemon_cleanup.makeRemoteProcessIdentity(ctx.identity, canonical),
    } });
    try queueProxyMuxFrame(ctx.mux_writer, protocol.muxEnvelopeOpenOk(stream_id));
    if (ctx.daemon_dispatcher != null) {
        _ = try drainProxyProcessWrites(&ctx.streams.items[index]);
    }
}

fn forwardProxyMuxEofToProxyRemote(
    ctx: ProxyMuxContext,
    stream_id: u64,
) !void {
    const index = findProxyMuxStreamIndex(ctx.streams, stream_id) orelse return error.StreamUnexpectedFrame;
    if (!ctx.streams.items[index].endpoint.active()) return error.StreamUnexpectedFrame;
    try queueProxyProcessEnvelope(&ctx.streams.items[index], protocol.clientRemoteEnvelopeEof());
    if (ctx.daemon_dispatcher != null) {
        _ = try drainProxyProcessWrites(&ctx.streams.items[index]);
    }
}

fn forwardProxyMuxResetToProxyRemote(
    ctx: ProxyMuxContext,
    stream_id: u64,
    reset: pb.DaemonTunnelItem.MuxEnvelope.Reset,
) !void {
    const index = findProxyMuxStreamIndex(ctx.streams, stream_id) orelse return error.StreamUnexpectedFrame;
    if (!ctx.streams.items[index].endpoint.active()) return error.StreamUnexpectedFrame;
    try queueProxyProcessEnvelope(&ctx.streams.items[index], protocol.clientRemoteEnvelopeReset(reset.code, reset.message));
    ctx.streams.items[index].worker_output = .reset_sent;
    if (ctx.daemon_dispatcher != null) {
        _ = try drainProxyProcessWrites(&ctx.streams.items[index]);
    }
}

fn forwardProxyMuxPayloadToProxyRemote(
    ctx: ProxyMuxContext,
    stream_id: u64,
    payload_index: u64,
    item: pb.ProxyStreamItem,
) !void {
    const index = findProxyMuxStreamIndex(ctx.streams, stream_id) orelse return error.StreamUnexpectedFrame;
    if (!ctx.streams.items[index].endpoint.active()) return error.StreamUnexpectedFrame;
    if (payload_index < ctx.streams.items[index].inbound_next_index) {
        try queueProxyMuxItem(ctx.mux_writer, stream_id, protocol.clientRemoteItemAck(ctx.streams.items[index].inbound_next_index));
        return;
    }
    if (payload_index > ctx.streams.items[index].inbound_next_index) return error.StreamOffsetGap;
    try queueProxyProcessItem(ctx.allocator, &ctx.streams.items[index], item);
    if (ctx.daemon_dispatcher != null) {
        _ = try drainProxyProcessWrites(&ctx.streams.items[index]);
    }
    ctx.streams.items[index].inbound_next_index +|= 1;
    try queueProxyMuxItem(ctx.mux_writer, stream_id, protocol.clientRemoteItemAck(ctx.streams.items[index].inbound_next_index));
}

pub const ForwardProxyRemoteFrameToMuxOptions = struct {
    allocator: std.mem.Allocator,
    mux_writer: dispatcher.FrameSink,
    stream: *ProxyMuxStream,
    frame: *protocol.OwnedFrame,
};

pub fn forwardProxyRemoteFrameToMux(options: ForwardProxyRemoteFrameToMuxOptions) !bool {
    const allocator = options.allocator;
    const mux_writer = options.mux_writer;
    const stream = options.stream;
    const frame = options.frame;
    if (frame.message_type != .client_remote) return error.StreamUnexpectedFrame;
    var envelope = try protocol.decodeClientRemoteEnvelope(allocator, frame.payload);
    defer envelope.deinit(allocator);
    switch (envelope.message orelse return error.StreamUnexpectedFrame) {
        .content => {
            var stream_frame = try protocol.decodeClientRemoteItem(allocator, frame.attached_bytes);
            defer stream_frame.deinit(allocator);
            switch (stream_frame.message orelse return error.StreamUnexpectedFrame) {
                .payload => |payload| {
                    const proxy_item = switch (payload.item orelse return error.StreamUnexpectedFrame) {
                        .proxy => |proxy| proxy,
                        else => return error.StreamUnexpectedFrame,
                    };
                    try queueProxyMuxItem(mux_writer, stream.stream_id, protocol.clientRemoteItemPayload(
                        stream.outbound_next_index,
                        .{ .proxy = proxy_item },
                    ));
                    stream.outbound_next_index +|= 1;
                },
                .@"resume", .resume_ok, .ack => return error.StreamUnexpectedFrame,
            }
        },
        .eof => {
            try queueProxyMuxFrame(mux_writer, protocol.muxEnvelopeEof(stream.stream_id));
            stream.worker_output = .eof_sent;
        },
        .reset => |reset| {
            try queueProxyMuxFrame(mux_writer, protocol.muxEnvelopeReset(stream.stream_id, reset.code, reset.message));
            stream.worker_output = .reset_sent;
        },
        .open, .open_ok => return error.StreamUnexpectedFrame,
    }
    return true;
}

pub fn handleProxyRemoteControlFrame(
    allocator: std.mem.Allocator,
    stream: *ProxyMuxStream,
    frame: *protocol.OwnedFrame,
) !bool {
    if (frame.message_type != .daemon_tunnel) return false;
    var item = try protocol.decodePayload(pb.DaemonTunnelItem, allocator, frame.payload);
    defer item.deinit(allocator);
    switch (item.payload orelse return false) {
        .ping => {
            try stream.endpoint.writeDaemonTunnelPayload(.{ .pong = .{} });
            return true;
        },
        .pong => return true,
        else => return false,
    }
}

pub fn findProxyMuxStreamIndex(streams: *const std.ArrayList(ProxyMuxStream), stream_id: u64) ?usize {
    for (streams.items, 0..) |stream, index| {
        if (stream.stream_id == stream_id) return index;
    }
    return null;
}

pub fn findProxyMuxStreamIndexBySource(streams: *const std.ArrayList(ProxyMuxStream), source: dispatcher.FrameSource) ?usize {
    for (streams.items, 0..) |stream, index| {
        if (!stream.endpoint.source.isInitialized()) continue;
        if (stream.endpoint.source.eql(source)) return index;
    }
    return null;
}

fn removeProxyMuxStream(
    ctx: ProxyMuxContext,
    stream_id: u64,
) !void {
    const index = findProxyMuxStreamIndex(ctx.streams, stream_id) orelse return;
    const stream = ctx.streams.swapRemove(index);
    if (stream.proxy_guid.isSet()) proxy_remote.terminate(stream.proxy_guid.slice());
    if (ctx.daemon_dispatcher) |d| {
        closeProxyMuxStream(.{
            .allocator = ctx.allocator,
            .stream = stream,
            .send_startup_failed = false,
            .daemon_dispatcher = d,
        });
    } else {
        var moved_stream = stream;
        moved_stream.endpoint.close();
    }
}

fn sendProxyStartupFailedAndClose(
    allocator: std.mem.Allocator,
    stream: *ProxyMuxStream,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !void {
    // If cleanup identity was never acknowledged, fail the worker explicitly so
    // it does not assume the remote proxy process was durably recorded.
    const payload = try protocol.encodeMuxEnvelopePayload(allocator, protocol.muxEnvelopeReset(
        proxy_mux_stream_id,
        "STARTUP_FAILED",
        "proxy cleanup record was not acknowledged",
    ));
    defer allocator.free(payload);
    const fd = stream.endpoint.takeFd();
    if (fd < 0) return;
    try one_shot_frame_writer.registerFrameAndClose(.{
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .fd = fd,
        .message_type = .daemon_tunnel,
        .payload = payload,
    });
}

pub fn drainProxyProcessWrites(
    stream: *ProxyMuxStream,
) !dispatch_io.SinkWriteStatus {
    return stream.endpoint.drainWrites();
}

fn queueProxyProcessItem(
    allocator: std.mem.Allocator,
    stream: *ProxyMuxStream,
    item: pb.ProxyStreamItem,
) !void {
    _ = allocator;
    stream.endpoint.writeClientRemoteItem(protocol.clientRemoteItemPayload(
        stream.inbound_next_index,
        .{ .proxy = item },
    )) catch |err| switch (err) {
        error.WorkerEndpointWriterMissing => return error.ProxyProcessWriterMissing,
        else => return err,
    };
}

fn queueProxyProcessEnvelope(
    stream: *ProxyMuxStream,
    envelope: pb.ClientRemoteEnvelope,
) !void {
    stream.endpoint.writeClientRemoteEnvelope(envelope) catch |err| switch (err) {
        error.WorkerEndpointWriterMissing => return error.ProxyProcessWriterMissing,
        else => return err,
    };
}

fn queueProxyMuxFrame(
    mux_writer: dispatcher.FrameSink,
    message: pb.DaemonTunnelItem.MuxEnvelope,
) !void {
    try frame_sink_writer.writeMuxEnvelope(mux_writer, message);
}

fn queueProxyMuxItem(
    mux_writer: dispatcher.FrameSink,
    stream_id: u64,
    stream: pb.ClientRemoteItem,
) !void {
    try frame_sink_writer.writeMuxEnvelopeItem(mux_writer, stream_id, stream);
}
