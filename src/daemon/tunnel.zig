// Remote daemon-tunnel endpoint. This module owns mux connection registration
// and dispatches opened logical streams to terminal-session or proxy-stream
// handlers while preserving cleanup identity ordering.
const std = @import("std");
const c = std.c;

const core_fds = @import("../core/fds.zig");
const daemon_cleanup = @import("cleanup.zig");
const daemon_identity = @import("identity.zig");
const daemon_log = @import("log.zig");
const dispatcher = @import("../core/dispatcher.zig");
const protocol = @import("../protocol/mod.zig");
const frame_sink_writer = @import("../protocol/frame_sink_writer.zig");
const session_daemon_handler = @import("../session/daemon_handler.zig");
const proxy_worker = @import("../stream/proxy_worker.zig");
const dispatch_io = @import("../core/dispatch_io.zig");
const mux_tunnel = @import("../transport/mux_tunnel.zig");
const worker_endpoint = @import("worker_endpoint.zig");

const pb = protocol.pb;

// One daemon-to-daemon SSH tunnel. The fd carries sessh frames for multiple
// logical streams; `remote_streams` owns the worker processes that implement
// terminal/proxy streams on this machine.
const MuxConnection = struct {
    allocator: std.mem.Allocator,
    terminal_remote_exe: []const u8,
    proxy_remote_exe: []const u8,
    identity: daemon_identity.DaemonIdentity,
    counted_active: bool = false,
    mux_fd: c.fd_t = -1,
    mux_source: dispatcher.FrameSource = dispatcher.FrameSource.uninitialized(),
    mux_sink: dispatcher.FrameSink = dispatcher.FrameSink.uninitialized(),
    task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    remote_streams: MuxRemoteStreams = .{},

    fn deinit(self: *MuxConnection, daemon_dispatcher: ?*dispatcher.Dispatcher) void {
        // A mux connection owns every stream registered on that daemon-to-daemon
        // tunnel. Closing it tears down terminal and proxy stream endpoints
        // before dropping the shared fd/watch.
        self.task.deinit();
        self.mux_source.deinit();
        self.mux_sink.deinit();
        self.remote_streams.closeAll(self.allocator, daemon_dispatcher);
        if (self.mux_fd >= 0) {
            _ = c.close(self.mux_fd);
            self.mux_fd = -1;
        }
        if (self.counted_active) {
            active_mux_connections -= 1;
            self.counted_active = false;
        }
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }
};

const RemoteStreamRef = union(enum) {
    terminal: usize,
    proxy: usize,
};

const ReadyRemoteSource = struct {
    stream: RemoteStreamRef,
    source: dispatcher.FrameSource,
    eof: bool = false,
};

const RemoteStreamView = struct {
    ref: RemoteStreamRef,
    stream_id: u64,
    endpoint: *worker_endpoint.Endpoint,
    cleanup_recorded: *bool,

    fn requireIo(self: RemoteStreamView, task: *dispatcher.DispatchTask) !void {
        if (self.endpoint.source.isInitialized()) {
            try task.requireSource(self.endpoint.source);
        }
        if (self.endpoint.sink.isInitialized()) {
            try task.requireSinkCapacity(self.endpoint.sink);
            if (self.endpoint.sink.hasPendingWrite()) try task.requireSinkDrain(self.endpoint.sink);
        }
    }

    fn readySource(self: RemoteStreamView) ?ReadyRemoteSource {
        if (!self.endpoint.source.isInitialized()) return null;
        if (self.endpoint.source.eof()) {
            return .{ .stream = self.ref, .source = self.endpoint.source, .eof = true };
        }
        if (self.endpoint.source.available()) {
            return .{ .stream = self.ref, .source = self.endpoint.source };
        }
        return null;
    }

    fn takeSinkWriteError(self: RemoteStreamView) ?anyerror {
        if (!self.endpoint.sink.isInitialized()) return null;
        return self.endpoint.sink.takeWriteError();
    }

    fn noteCleanupRecorded(self: RemoteStreamView) void {
        self.cleanup_recorded.* = true;
    }
};

// Streams opened by one mux connection. `MuxEnvelope` owns the client-originated
// stream id and mux lifecycle; nested `ClientRemoteItem` messages carry
// ordered typed payloads after the open envelope chooses the terminal or proxy
// owner.
const MuxRemoteStreams = struct {
    terminal: std.ArrayList(session_daemon_handler.TerminalMuxStream) = .empty,
    proxy: std.ArrayList(proxy_worker.ProxyMuxStream) = .empty,
    next_ready_cursor: usize = 0,

    fn closeAll(self: *MuxRemoteStreams, allocator: std.mem.Allocator, daemon_dispatcher: ?*dispatcher.Dispatcher) void {
        session_daemon_handler.closeTerminalMuxStreams(allocator, &self.terminal, daemon_dispatcher);
        proxy_worker.closeProxyMuxStreams(allocator, &self.proxy, daemon_dispatcher);
    }

    fn deinitForTest(self: *MuxRemoteStreams, allocator: std.mem.Allocator) void {
        self.terminal.deinit(allocator);
        self.proxy.deinit(allocator);
    }

    // Add every live worker fd to the mux task. The same task also watches the
    // shared mux fd, so bytes from either side of the bridge are processed by
    // one state machine instead of competing event loops.
    fn requireSources(self: *MuxRemoteStreams, task: *dispatcher.DispatchTask) !void {
        var ordinal: usize = 0;
        while (ordinal < self.streamCount()) : (ordinal += 1) {
            const view = self.viewAtOrdinal(ordinal);
            try view.requireIo(task);
        }
    }

    // Return the worker readiness event selected by Dispatcher for this
    // callback, while preserving a stable scan order across callbacks.
    fn nextReadySource(self: *MuxRemoteStreams) ?ReadyRemoteSource {
        const total = self.streamCount();
        if (total == 0) {
            self.next_ready_cursor = 0;
            return null;
        }
        if (self.next_ready_cursor >= total) self.next_ready_cursor = 0;
        var scanned: usize = 0;
        while (scanned < total) : (scanned += 1) {
            const ordinal = (self.next_ready_cursor + scanned) % total;
            const view = self.viewAtOrdinal(ordinal);
            const ready = view.readySource() orelse continue;
            self.next_ready_cursor = (ordinal + 1) % total;
            return ready;
        }
        return null;
    }
    fn takeSinkWriteError(self: *MuxRemoteStreams) ?anyerror {
        var ordinal: usize = 0;
        while (ordinal < self.streamCount()) : (ordinal += 1) {
            const view = self.viewAtOrdinal(ordinal);
            if (view.takeSinkWriteError()) |err| return err;
        }
        return null;
    }

    fn streamCount(self: *const MuxRemoteStreams) usize {
        return self.terminal.items.len + self.proxy.items.len;
    }

    fn refAtOrdinal(self: *const MuxRemoteStreams, ordinal: usize) RemoteStreamRef {
        if (ordinal < self.terminal.items.len) return .{ .terminal = ordinal };
        return .{ .proxy = ordinal - self.terminal.items.len };
    }

    fn viewAtOrdinal(self: *MuxRemoteStreams, ordinal: usize) RemoteStreamView {
        return self.viewByRef(self.refAtOrdinal(ordinal)) orelse @panic("invalid mux stream ordinal");
    }

    fn viewByRef(self: *MuxRemoteStreams, stream_ref: RemoteStreamRef) ?RemoteStreamView {
        return switch (stream_ref) {
            .terminal => |index| blk: {
                if (index >= self.terminal.items.len) break :blk null;
                break :blk .{
                    .ref = stream_ref,
                    .stream_id = self.terminal.items[index].stream_id,
                    .endpoint = &self.terminal.items[index].endpoint,
                    .cleanup_recorded = &self.terminal.items[index].cleanup_recorded,
                };
            },
            .proxy => |index| blk: {
                if (index >= self.proxy.items.len) break :blk null;
                break :blk .{
                    .ref = stream_ref,
                    .stream_id = self.proxy.items[index].stream_id,
                    .endpoint = &self.proxy.items[index].endpoint,
                    .cleanup_recorded = &self.proxy.items[index].cleanup_recorded,
                };
            },
        };
    }

    fn findByStreamId(self: *const MuxRemoteStreams, stream_id: u64) ?RemoteStreamRef {
        if (session_daemon_handler.findTerminalMuxStreamIndex(&self.terminal, stream_id)) |index| {
            return .{ .terminal = index };
        }
        if (proxy_worker.findProxyMuxStreamIndex(&self.proxy, stream_id)) |index| {
            return .{ .proxy = index };
        }
        return null;
    }

    // A cleanup record is keyed by mux stream id, not by worker type. Resolve
    // the stream once and let the owner variant decide which record bit to set.
    fn markCleanupRecorded(self: *MuxRemoteStreams, stream_id: u64) void {
        const stream_ref = self.findByStreamId(stream_id) orelse return;
        const view = self.viewByRef(stream_ref) orelse return;
        view.noteCleanupRecorded();
    }
};

const StreamOwner = enum {
    terminal,
    proxy,
};

// PROCESS_GLOBAL_REGISTRY: one daemon-to-daemon mux connection is useful work
// even if its terminal/proxy worker registry is temporarily empty. Idle
// shutdown should not close a remote daemon while the local daemon still holds
// an active tunnel to it.
var active_mux_connections: usize = 0;

pub fn activeMuxConnectionCount() usize {
    return active_mux_connections;
}

pub const RegisterMuxConnectionOptions = struct {
    terminal_remote_exe: []const u8,
    proxy_remote_exe: []const u8,
    identity: daemon_identity.DaemonIdentity,
    initial_frames: []const protocol.OwnedFrame,
    fd: c.fd_t,
};

/// Take ownership of a daemon-to-daemon tunnel fd and start routing multiplexed
/// mux envelopes. Any frames already read by the generic client router are
/// processed before the frame source is installed, preserving wire order.
pub fn registerMuxConnectionFromDaemon(
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    options: RegisterMuxConnectionOptions,
) !void {
    const connection = try allocator.create(MuxConnection);
    errdefer allocator.destroy(connection);
    connection.* = .{
        .allocator = allocator,
        .terminal_remote_exe = options.terminal_remote_exe,
        .proxy_remote_exe = options.proxy_remote_exe,
        .identity = options.identity,
        .counted_active = true,
        .mux_fd = options.fd,
    };
    active_mux_connections += 1;
    errdefer connection.deinit(daemon_dispatcher);

    try core_fds.setNonBlocking(options.fd);
    connection.mux_source = try daemon_dispatcher.frameSource(options.fd);
    connection.mux_sink = try daemon_dispatcher.frameSink(.{ .allocator = allocator, .fd = options.fd });
    connection.task = dispatcher.initTask(MuxConnection, allocator, connection, runMuxConnectionTask);
    connection.task.setSourceReadiness(.any);
    for (options.initial_frames) |frame| {
        try handleMuxConnectionFrame(connection, daemon_dispatcher, frame);
    }
    try refreshMuxConnectionTask(connection, daemon_dispatcher);
}

const ConnectionEventResult = enum {
    alive,
    closed,
};

fn runMuxConnectionTask(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    // Process complete frames from the shared daemon tunnel first, then process
    // frames/events from worker processes. Both directions can enqueue writes
    // to `mux_sink`; requiring that Sink on the task lets Dispatcher apply
    // backpressure before scheduling more reads.
    if (connection.mux_sink.takeWriteError() != null or connection.remote_streams.takeSinkWriteError() != null) {
        connection.deinit(daemon_dispatcher);
        return .done;
    }
    switch (readMuxConnectionInner(connection, daemon_dispatcher) catch |err| {
        daemon_log.infof(connection.allocator, "daemon mux connection failed error={t}", .{err});
        connection.deinit(daemon_dispatcher);
        return .done;
    }) {
        .alive => {},
        .closed => return .done,
    }

    if (connection.remote_streams.nextReadySource()) |ready| {
        switch (readRemoteProcessInner(connection, daemon_dispatcher, ready) catch |err| {
            daemon_log.infof(connection.allocator, "mux remote process failed error={t}", .{err});
            connection.deinit(daemon_dispatcher);
            return .done;
        }) {
            .alive => {},
            .closed => return .done,
        }
    }

    try refreshMuxConnectionTask(connection, daemon_dispatcher);
    return .pending;
}

// Event-loop body for the daemon tunnel fd. The dispatcher-owned FrameSink
// handles writes and backpressure; this task only consumes complete mux frames
// that the dispatcher-owned FrameSource has assembled.
fn readMuxConnectionInner(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !ConnectionEventResult {
    if (connection.mux_source.eof()) {
        daemon_log.infof(connection.allocator, "daemon mux connection closing reason=eof", .{});
        connection.deinit(daemon_dispatcher);
        return .closed;
    }
    if (!connection.mux_source.available()) return .alive;
    var frame = try connection.mux_source.readFrame();
    defer frame.deinit(connection.allocator);
    try handleMuxConnectionFrame(connection, daemon_dispatcher, frame);
    return .alive;
}

fn refreshMuxConnectionTask(connection: *MuxConnection, daemon_dispatcher: *dispatcher.Dispatcher) !void {
    connection.task.clearSources();
    connection.task.clearSinks();
    try connection.task.requireSource(connection.mux_source);
    try connection.task.requireSinkCapacity(connection.mux_sink);
    if (connection.mux_sink.hasPendingWrite()) try connection.task.requireSinkDrain(connection.mux_sink);
    try connection.remote_streams.requireSources(&connection.task);
    try connection.task.schedule(daemon_dispatcher);
}

// Handle tunnel-level control messages before stream dispatch. Mux envelopes
// are either delivered to an existing terminal/proxy owner or used to create
// the owner named by the open request.
fn handleMuxConnectionFrame(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    frame: protocol.OwnedFrame,
) !void {
    try handleMuxConnectionFrameInner(connection, daemon_dispatcher, frame);
    try refreshMuxConnectionTask(connection, daemon_dispatcher);
}

fn handleMuxConnectionFrameInner(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    frame: protocol.OwnedFrame,
) !void {
    if (try handleMuxTransportControlFrame(connection, frame.message_type, frame.payload)) return;
    if (frame.message_type != .daemon_tunnel) return error.UnexpectedDaemonMuxFrame;

    var item = try protocol.decodePayload(pb.DaemonTunnelItem, connection.allocator, frame.payload);
    defer item.deinit(connection.allocator);
    const payload = item.payload orelse return error.UnexpectedDaemonMuxFrame;
    switch (payload) {
        .remote_process_recorded => |recorded| {
            markCleanupRecorded(connection, recorded.stream_id);
            return;
        },
        .remote_process_cleanup_request => |request| {
            try daemon_cleanup.handleRemoteProcessCleanupRequestQueued(.{
                .allocator = connection.allocator,
                .daemon_dispatcher = daemon_dispatcher,
                .mux_writer = muxWriter(connection),
                .identity = connection.identity,
                .request = request,
            });
            return;
        },
        .mux_envelope => |mux| {
            item.payload = null;
            try handleMuxEnvelopeFrame(connection, daemon_dispatcher, mux, &frame);
        },
        else => return error.UnexpectedDaemonMuxFrame,
    }
}

fn handleMuxTransportControlFrame(
    connection: *MuxConnection,
    message_type: protocol.MessageType,
    payload: []const u8,
) !bool {
    switch (try protocol.decodeTransportControlFrame(connection.allocator, message_type, payload) orelse return false) {
        .ping => {
            try frame_sink_writer.writeDaemonTunnelPayload(muxWriter(connection), .{ .pong = .{} });
            return true;
        },
        .pong => return true,
    }
}

// Route one logical mux envelope through the owner chosen by MuxEnvelope.Open.
fn handleMuxEnvelopeFrame(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    mux_frame: pb.DaemonTunnelItem.MuxEnvelope,
    frame: *const protocol.OwnedFrame,
) !void {
    const stream_id = mux_frame.client_stream_id;

    if (connection.remote_streams.findByStreamId(stream_id)) |stream_ref| {
        switch (stream_ref) {
            .terminal => {
                if (openOwner(mux_frame) == .proxy) return changedMuxStreamOwner(connection, stream_id, mux_frame);
                try dispatchTerminalMuxEnvelope(connection, daemon_dispatcher, mux_frame, frame);
            },
            .proxy => {
                if (openOwner(mux_frame) == .terminal) return changedMuxStreamOwner(connection, stream_id, mux_frame);
                try dispatchProxyMuxEnvelope(connection, daemon_dispatcher, mux_frame, frame);
            },
        }
        return;
    }

    const message = mux_frame.message orelse {
        var owned = mux_frame;
        owned.deinit(connection.allocator);
        return error.UnexpectedDaemonMuxFrame;
    };
    switch (message) {
        .open => {
            switch (openOwner(mux_frame) orelse {
                var owned = mux_frame;
                owned.deinit(connection.allocator);
                return error.UnexpectedDaemonMuxFrame;
            }) {
                .terminal => try dispatchTerminalMuxEnvelope(connection, daemon_dispatcher, mux_frame, frame),
                .proxy => try dispatchProxyMuxEnvelope(connection, daemon_dispatcher, mux_frame, frame),
            }
        },
        .content, .open_ok, .window_update, .eof, .reset => {
            var owned = mux_frame;
            owned.deinit(connection.allocator);
            return error.UnexpectedDaemonMuxFrame;
        },
    }
}

fn changedMuxStreamOwner(connection: *MuxConnection, stream_id: u64, mux_frame: pb.DaemonTunnelItem.MuxEnvelope) !void {
    var owned = mux_frame;
    defer owned.deinit(connection.allocator);
    try frame_sink_writer.writeMuxEnvelope(muxWriter(connection), protocol.muxEnvelopeReset(
        stream_id,
        "PROTOCOL_ERROR",
        "mux stream changed payload type",
    ));
    return error.UnexpectedDaemonMuxFrame;
}

fn openOwner(mux_frame: pb.DaemonTunnelItem.MuxEnvelope) ?StreamOwner {
    return switch (mux_frame.message orelse return null) {
        .open => |open| blk: {
            const request = open.request orelse break :blk null;
            break :blk switch (request.payload orelse return null) {
                .terminal_emulator => .terminal,
                .proxy => .proxy,
            };
        },
        else => null,
    };
}

fn terminalMuxContext(connection: *MuxConnection, daemon_dispatcher: ?*dispatcher.Dispatcher) session_daemon_handler.TerminalMuxContext {
    return .{
        .allocator = connection.allocator,
        .exe = connection.terminal_remote_exe,
        .identity = connection.identity,
        .sessions = &connection.remote_streams.terminal,
        .mux_writer = muxWriter(connection),
        .daemon_dispatcher = daemon_dispatcher,
    };
}

fn proxyMuxContext(connection: *MuxConnection, daemon_dispatcher: ?*dispatcher.Dispatcher) proxy_worker.ProxyMuxContext {
    return .{
        .allocator = connection.allocator,
        .exe = connection.proxy_remote_exe,
        .identity = connection.identity,
        .streams = &connection.remote_streams.proxy,
        .mux_writer = muxWriter(connection),
        .daemon_dispatcher = daemon_dispatcher,
    };
}

fn muxWriter(connection: *MuxConnection) dispatcher.FrameSink {
    return connection.mux_sink;
}

fn dispatchTerminalMuxEnvelope(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    mux_frame: pb.DaemonTunnelItem.MuxEnvelope,
    frame: *const protocol.OwnedFrame,
) !void {
    try session_daemon_handler.handleTerminalMuxEnvelope(
        terminalMuxContext(connection, daemon_dispatcher),
        mux_frame,
        frame,
    );
}

fn dispatchProxyMuxEnvelope(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    mux_frame: pb.DaemonTunnelItem.MuxEnvelope,
    frame: *const protocol.OwnedFrame,
) !void {
    try proxy_worker.handleProxyMuxEnvelope(
        proxyMuxContext(connection, daemon_dispatcher),
        mux_frame,
        frame,
    );
}

fn markCleanupRecorded(connection: *MuxConnection, stream_id: u64) void {
    connection.remote_streams.markCleanupRecorded(stream_id);
}

test "active mux connection count follows connection lifetime" {
    const allocator = std.testing.allocator;
    const before = activeMuxConnectionCount();
    const connection = try allocator.create(MuxConnection);
    connection.* = .{
        .allocator = allocator,
        .terminal_remote_exe = "",
        .proxy_remote_exe = "",
        .identity = .{ .pid = 0, .start_time = "", .socket_path = "" },
        .counted_active = true,
    };
    active_mux_connections += 1;
    try std.testing.expectEqual(before + 1, activeMuxConnectionCount());

    connection.deinit(null);
    try std.testing.expectEqual(before, activeMuxConnectionCount());
}

test "remote process recorded marks resolved stream owner cleanup recorded" {
    const allocator = std.testing.allocator;
    var connection = MuxConnection{
        .allocator = allocator,
        .terminal_remote_exe = "",
        .proxy_remote_exe = "",
        .identity = .{ .pid = 0, .start_time = "", .socket_path = "" },
    };
    defer {
        connection.remote_streams.deinitForTest(allocator);
    }

    try connection.remote_streams.terminal.append(allocator, .{ .stream_id = 1 });
    try connection.remote_streams.terminal.append(allocator, .{ .stream_id = 2 });
    try connection.remote_streams.proxy.append(allocator, .{ .stream_id = 3 });

    markCleanupRecorded(&connection, 1);
    markCleanupRecorded(&connection, 3);

    try std.testing.expect(connection.remote_streams.terminal.items[0].cleanup_recorded);
    try std.testing.expect(!connection.remote_streams.terminal.items[1].cleanup_recorded);
    try std.testing.expect(connection.remote_streams.proxy.items[0].cleanup_recorded);
}

test "remote process recorded before stream open is ignored until stream exists" {
    const allocator = std.testing.allocator;
    var connection = MuxConnection{
        .allocator = allocator,
        .terminal_remote_exe = "",
        .proxy_remote_exe = "",
        .identity = .{ .pid = 0, .start_time = "", .socket_path = "" },
    };
    defer {
        connection.remote_streams.deinitForTest(allocator);
    }

    markCleanupRecorded(&connection, 7);
    try connection.remote_streams.terminal.append(allocator, .{ .stream_id = 7 });
    try connection.remote_streams.proxy.append(allocator, .{ .stream_id = 7 });

    try std.testing.expect(!connection.remote_streams.terminal.items[0].cleanup_recorded);
    try std.testing.expect(!connection.remote_streams.proxy.items[0].cleanup_recorded);
}

test "mux remote stream readiness is round robin across terminal and proxy streams" {
    const protocol_test_helpers = @import("../protocol/test_helpers.zig");
    const allocator = std.testing.allocator;
    var d = try dispatcher.Dispatcher.init(allocator);
    defer d.deinit();

    var pipes: [3][2]c.fd_t = undefined;
    for (&pipes) |*pipe| {
        pipe.* = try std.posix.pipe();
    }
    defer for (pipes) |pipe| {
        _ = c.close(pipe[0]);
        _ = c.close(pipe[1]);
    };

    var streams = MuxRemoteStreams{};
    defer streams.closeAll(allocator, null);

    const first_source = try d.frameSource(pipes[0][0]);
    const second_source = try d.frameSource(pipes[1][0]);
    const third_source = try d.frameSource(pipes[2][0]);

    try streams.terminal.append(allocator, .{
        .stream_id = 1,
        .endpoint = .{ .source = first_source },
    });
    try streams.terminal.append(allocator, .{
        .stream_id = 2,
        .endpoint = .{ .source = second_source },
    });
    try streams.proxy.append(allocator, .{
        .stream_id = 3,
        .endpoint = .{ .source = third_source },
    });

    const payload = try protocol.encodeErrorPayload(allocator, .{
        .code = "TEST",
        .message = "ready",
    });
    defer allocator.free(payload);
    for (pipes) |pipe| {
        try protocol_test_helpers.sendFrameBlocking(pipe[1], .error_message, payload);
    }
    const ReadyProbe = struct {
        fn run(
            _: *@This(),
            _: *dispatcher.Dispatcher,
            _: *dispatcher.DispatchTask,
        ) !dispatch_io.DispatchTaskStatus {
            return .pending;
        }
    };
    var ready_probe = ReadyProbe{};
    var ready_task = dispatcher.initTask(ReadyProbe, allocator, &ready_probe, ReadyProbe.run);
    defer ready_task.deinit();
    try ready_task.requireSource(first_source);
    try ready_task.requireSource(second_source);
    try ready_task.requireSource(third_source);
    try ready_task.schedule(&d);
    _ = try d.runOnce();
    try std.testing.expect(first_source.available());
    try std.testing.expect(second_source.available());
    try std.testing.expect(third_source.available());

    const first = streams.nextReadySource() orelse return error.ExpectedReadySource;
    switch (first.stream) {
        .terminal => |index| try std.testing.expectEqual(@as(usize, 0), index),
        .proxy => return error.UnexpectedReadySource,
    }
    const second = streams.nextReadySource() orelse return error.ExpectedReadySource;
    switch (second.stream) {
        .terminal => |index| try std.testing.expectEqual(@as(usize, 1), index),
        .proxy => return error.UnexpectedReadySource,
    }
    const third = streams.nextReadySource() orelse return error.ExpectedReadySource;
    switch (third.stream) {
        .terminal => return error.UnexpectedReadySource,
        .proxy => |index| try std.testing.expectEqual(@as(usize, 0), index),
    }
    const fourth = streams.nextReadySource() orelse return error.ExpectedReadySource;
    switch (fourth.stream) {
        .terminal => |index| try std.testing.expectEqual(@as(usize, 0), index),
        .proxy => return error.UnexpectedReadySource,
    }
}

test "mux remote stream readiness reports worker eof" {
    const allocator = std.testing.allocator;
    var d = try dispatcher.Dispatcher.init(allocator);
    defer d.deinit();

    const pipe = try std.posix.pipe();
    defer _ = c.close(pipe[0]);
    _ = c.close(pipe[1]);

    var streams = MuxRemoteStreams{};
    defer streams.closeAll(allocator, null);

    const source = try d.frameSource(pipe[0]);
    try streams.proxy.append(allocator, .{
        .stream_id = 1,
        .endpoint = .{ .source = source },
    });

    const ReadyProbe = struct {
        fn run(
            _: *@This(),
            _: *dispatcher.Dispatcher,
            _: *dispatcher.DispatchTask,
        ) !dispatch_io.DispatchTaskStatus {
            return .pending;
        }
    };
    var ready_probe = ReadyProbe{};
    var ready_task = dispatcher.initTask(ReadyProbe, allocator, &ready_probe, ReadyProbe.run);
    defer ready_task.deinit();
    try ready_task.requireSource(source);
    try ready_task.schedule(&d);
    _ = try d.runOnce();

    const ready = streams.nextReadySource() orelse return error.ExpectedReadySource;
    try std.testing.expect(ready.eof);
    switch (ready.stream) {
        .terminal => return error.UnexpectedReadySource,
        .proxy => |index| try std.testing.expectEqual(@as(usize, 0), index),
    }
}

fn readRemoteProcessInner(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    ready: ReadyRemoteSource,
) !ConnectionEventResult {
    return switch (ready.stream) {
        .terminal => |index| readTerminalRemoteInner(connection, daemon_dispatcher, index, ready),
        .proxy => |index| readProxyRemoteInner(connection, daemon_dispatcher, index, ready),
    };
}

// Bridge frames from a terminal remote worker back into the daemon tunnel. If
// the worker closes before sending its terminal-ended frame, the entire mux
// connection is considered suspect because the remote PTY may still need cleanup.
fn readTerminalRemoteInner(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    initial_index: usize,
    ready: ReadyRemoteSource,
) !ConnectionEventResult {
    const source = ready.source;
    var stream_index = initial_index;
    if (stream_index >= connection.remote_streams.terminal.items.len or
        !connection.remote_streams.terminal.items[stream_index].endpoint.source.eql(source))
    {
        stream_index = session_daemon_handler.findTerminalMuxStreamIndexBySource(&connection.remote_streams.terminal, source) orelse return .alive;
    }
    if (ready.eof) {
        return closeTerminalRemoteAfterProcessClose(connection, daemon_dispatcher, stream_index);
    }
    var stream = &connection.remote_streams.terminal.items[stream_index];
    var frame = try stream.endpoint.readFrame();
    defer frame.deinit(connection.allocator);
    if (try session_daemon_handler.forwardTerminalRemoteFrameToMux(.{
        .allocator = connection.allocator,
        .mux_writer = muxWriter(connection),
        .stream = stream,
        .frame = &frame,
    })) return .alive;
    return closeTerminalRemoteAfterProcessClose(connection, daemon_dispatcher, stream_index);
}

fn closeTerminalRemoteAfterProcessClose(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    stream_index: usize,
) ConnectionEventResult {
    // Terminal workers normally send an ended frame before their process socket
    // closes. If the socket closes first, treat the whole mux connection as
    // suspect; otherwise remove just the completed stream endpoint.
    const stream_id = connection.remote_streams.terminal.items[stream_index].stream_id;
    if (!connection.remote_streams.terminal.items[stream_index].ended) {
        daemon_log.infof(
            connection.allocator,
            "terminal mux connection closing after remote process transport closed stream_id={} session={s}",
            .{ stream_id, connection.remote_streams.terminal.items[stream_index].session_guid },
        );
        connection.deinit(daemon_dispatcher);
        return .closed;
    }
    const stream = connection.remote_streams.terminal.swapRemove(stream_index);
    session_daemon_handler.closeTerminalMuxStream(.{
        .allocator = connection.allocator,
        .stream = stream,
        .mode = .detach,
        .daemon_dispatcher = daemon_dispatcher,
    });
    return .alive;
}

// Bridge frames from a proxy remote worker back into the daemon tunnel. Proxy
// workers can also send local control frames that only affect their process-side
// write queue, so those are handled before forwarding stream data.
fn readProxyRemoteInner(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    initial_index: usize,
    ready: ReadyRemoteSource,
) !ConnectionEventResult {
    const source = ready.source;
    var stream_index = initial_index;
    if (stream_index >= connection.remote_streams.proxy.items.len or
        !connection.remote_streams.proxy.items[stream_index].endpoint.source.eql(source))
    {
        stream_index = proxy_worker.findProxyMuxStreamIndexBySource(&connection.remote_streams.proxy, source) orelse return .alive;
    }
    if (ready.eof) {
        closeProxyRemoteAfterProcessClose(connection, daemon_dispatcher, stream_index);
        return .alive;
    }
    var stream = &connection.remote_streams.proxy.items[stream_index];
    var frame = try stream.endpoint.readFrame();
    defer frame.deinit(connection.allocator);
    if (try proxy_worker.handleProxyRemoteControlFrame(connection.allocator, stream, &frame)) {
        _ = try proxy_worker.drainProxyProcessWrites(stream);
        return .alive;
    }
    if (try proxy_worker.forwardProxyRemoteFrameToMux(.{
        .allocator = connection.allocator,
        .mux_writer = muxWriter(connection),
        .stream = stream,
        .frame = &frame,
    })) return .alive;
    closeProxyRemoteAfterProcessClose(connection, daemon_dispatcher, stream_index);
    return .alive;
}

fn closeProxyRemoteAfterProcessClose(
    connection: *MuxConnection,
    daemon_dispatcher: *dispatcher.Dispatcher,
    stream_index: usize,
) void {
    const stream = connection.remote_streams.proxy.swapRemove(stream_index);
    switch (stream.worker_output) {
        .open => {
            if (!proxyWorkerProcessRegistered(stream)) {
                frame_sink_writer.writeMuxEnvelope(muxWriter(connection), protocol.muxEnvelopeReset(stream.stream_id, "REMOTE_PROCESS_CLOSED", "remote proxy process closed")) catch {};
            }
        },
        .eof_sent, .reset_sent => {},
    }
    proxy_worker.closeProxyMuxStream(.{
        .allocator = connection.allocator,
        .stream = stream,
        .send_startup_failed = false,
        .daemon_dispatcher = daemon_dispatcher,
    });
}

fn proxyWorkerProcessRegistered(stream: proxy_worker.ProxyMuxStream) bool {
    return stream.proxy_guid.isSet() and proxy_worker.proxyRemoteProcessRegistered(stream.proxy_guid.slice());
}
