// Local ProxyUseFdPass adapter. The setup request is ClientDaemonItem IPC; the
// passed fd carries raw OpenSSH bytes. This adapter turns that raw stream into
// the normal local ClientRemoteItemFrame proxy payload protocol before pooled
// SSH muxes it across the daemon tunnel.
const std = @import("std");
const c = std.c;

const core_blocking = @import("../core/blocking.zig");
const core_fds = @import("../core/fds.zig");
const dispatcher = @import("../core/dispatcher.zig");
const dispatch_io = @import("../core/dispatch_io.zig");
const guid_ref = @import("../core/guid.zig");
const protocol = @import("../protocol/mod.zig");
const frame_sink_writer = @import("../protocol/frame_sink_writer.zig");
const pooled_ssh = @import("pooled_ssh.zig");
const one_shot_frame_writer = @import("one_shot_frame_writer.zig");

const pb = protocol.pb;

const raw_buffer_len: usize = 16 * 1024;

pub const Registration = struct {
    blocking: core_blocking.Blocking,
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    setup_fd: c.fd_t,
    raw_fd: c.fd_t,
    request: pb.ClientDaemonItem.ProxyFdPassOpen,
};

pub fn registerFromDaemon(options: Registration) !void {
    const allocator = options.allocator;
    const daemon_dispatcher = options.daemon_dispatcher;
    var raw_fd = core_fds.OwnedFd.init(options.raw_fd);
    defer raw_fd.deinit();
    const setup_fd = options.setup_fd;
    const request = options.request;

    const transport_request = request.transport orelse {
        try sendErrorAndClose(.{
            .allocator = allocator,
            .daemon_dispatcher = daemon_dispatcher,
            .fd = setup_fd,
            .code = "PROTOCOL_ERROR",
            .message = "proxy fd-pass open missing transport",
        });
        return;
    };
    const proxy_resume = request.proxy orelse {
        try sendErrorAndClose(.{
            .allocator = allocator,
            .daemon_dispatcher = daemon_dispatcher,
            .fd = setup_fd,
            .code = "PROTOCOL_ERROR",
            .message = "proxy fd-pass open missing proxy details",
        });
        return;
    };
    if (!guid_ref.isValidProxyGuid(proxy_resume.proxy_guid)) {
        try sendErrorAndClose(.{
            .allocator = allocator,
            .daemon_dispatcher = daemon_dispatcher,
            .fd = setup_fd,
            .code = "PROTOCOL_ERROR",
            .message = "proxy fd-pass open has invalid proxy guid",
        });
        return;
    }
    if (proxy_resume.proxy_port == 0 or proxy_resume.proxy_port > std.math.maxInt(u16)) {
        try sendErrorAndClose(.{
            .allocator = allocator,
            .daemon_dispatcher = daemon_dispatcher,
            .fd = setup_fd,
            .code = "PROTOCOL_ERROR",
            .message = "proxy fd-pass open has invalid proxy port",
        });
        return;
    }

    var framed_pair: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &framed_pair) != 0) return error.SocketPairFailed;
    var pooled_fd = core_fds.OwnedFd.init(framed_pair[0]);
    defer pooled_fd.deinit();
    var adapter_fd = core_fds.OwnedFd.init(framed_pair[1]);
    defer adapter_fd.deinit();

    try core_fds.setNonBlocking(raw_fd.get());
    try core_fds.setNonBlocking(pooled_fd.get());
    try core_fds.setNonBlocking(adapter_fd.get());

    try pooled_ssh.registerPooledSshTransportFromDaemon(.{
        .blocking = options.blocking,
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .client_fd = pooled_fd.take(),
        .request = transport_request,
        .initial_open = protocol.clientRemoteOpenProxy(proxy_resume),
    });
    try Adapter.register(.{
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .raw_fd = raw_fd.take(),
        .framed_fd = adapter_fd.take(),
        .proxy_resume = proxy_resume,
    });
    try sendAcceptedAndClose(.{
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .fd = setup_fd,
    });
}

const AcceptedCloseOptions = struct {
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    fd: c.fd_t,
};

fn sendAcceptedAndClose(options: AcceptedCloseOptions) !void {
    const payload = try protocol.encodeClientDaemonPayload(options.allocator, .{ .proxy_fd_pass_accepted = .{} });
    defer options.allocator.free(payload);
    try one_shot_frame_writer.registerFrameAndClose(.{
        .allocator = options.allocator,
        .daemon_dispatcher = options.daemon_dispatcher,
        .fd = options.fd,
        .message_type = .client_daemon,
        .payload = payload,
    });
}

const ErrorCloseOptions = struct {
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    fd: c.fd_t,
    code: []const u8,
    message: []const u8,
};

fn sendErrorAndClose(options: ErrorCloseOptions) !void {
    const payload = try protocol.encodeErrorPayload(options.allocator, .{
        .code = options.code,
        .message = options.message,
    });
    defer options.allocator.free(payload);
    try one_shot_frame_writer.registerFrameAndClose(.{
        .allocator = options.allocator,
        .daemon_dispatcher = options.daemon_dispatcher,
        .fd = options.fd,
        .message_type = .error_message,
        .payload = payload,
    });
}

const AdapterRegistration = struct {
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    raw_fd: c.fd_t,
    framed_fd: c.fd_t,
    proxy_resume: pb.ProxyStreamItem.Resume,
};

const Adapter = struct {
    const RawSide = struct {
        fd: c.fd_t,
        source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
        sink: dispatcher.ByteSink = dispatcher.ByteSink.uninitialized(),
        read_closed: bool = false,
        write_closed: bool = false,
        shutdown_requested: bool = false,
        pending_delivery_len: usize = 0,
    };

    const FramedSide = struct {
        fd: c.fd_t,
        source: dispatcher.FrameSource = dispatcher.FrameSource.uninitialized(),
        sink: dispatcher.FrameSink = dispatcher.FrameSink.uninitialized(),
        read_closed: bool = false,
        write_closed: bool = false,
        write_shutdown_requested: bool = false,
    };

    allocator: std.mem.Allocator,
    raw: RawSide,
    framed: FramedSide,
    task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    outbound_next_byte: u64 = 0,
    inbound_next_byte: u64 = 0,

    fn register(options: AdapterRegistration) !void {
        const adapter = try options.allocator.create(Adapter);
        errdefer options.allocator.destroy(adapter);
        adapter.* = .{
            .allocator = options.allocator,
            .raw = .{ .fd = options.raw_fd },
            .framed = .{ .fd = options.framed_fd },
        };
        var owns_adapter = true;
        errdefer if (owns_adapter) adapter.close();

        adapter.raw.source = try options.daemon_dispatcher.byteSource(options.raw_fd, raw_buffer_len);
        adapter.raw.sink = try options.daemon_dispatcher.byteSink(.{
            .allocator = options.allocator,
            .fd = options.raw_fd,
            .max_pending_bytes = raw_buffer_len,
        });
        adapter.framed.source = try options.daemon_dispatcher.frameSource(options.framed_fd);
        adapter.framed.sink = try options.daemon_dispatcher.frameSink(.{
            .allocator = options.allocator,
            .fd = options.framed_fd,
        });
        adapter.task = dispatcher.initTask(Adapter, options.allocator, adapter, run);
        adapter.task.setSourceReadiness(.any);
        try adapter.configure(options.daemon_dispatcher);
        owns_adapter = false;
    }

    fn close(self: *Adapter) void {
        self.task.deinit();
        self.raw.source.deinit();
        self.raw.sink.deinit();
        self.framed.source.deinit();
        self.framed.sink.deinit();
        if (self.raw.fd >= 0) {
            _ = c.close(self.raw.fd);
            self.raw.fd = -1;
        }
        if (self.framed.fd >= 0) {
            _ = c.close(self.framed.fd);
            self.framed.fd = -1;
        }
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }

    fn done(self: *const Adapter) bool {
        return self.raw.read_closed and self.raw.write_closed and
            self.framed.read_closed and self.framed.write_closed and
            !self.raw.sink.hasPendingWrite() and !self.framed.sink.hasPendingWrite();
    }

    fn configure(self: *Adapter, d: *dispatcher.Dispatcher) !void {
        self.task.clearSources();
        self.task.clearSinks();
        if (!self.raw.read_closed and !self.framed.sink.hasPendingWrite()) {
            try self.task.requireSource(self.raw.source);
        }
        if (!self.framed.read_closed and !self.raw.sink.hasPendingWrite()) {
            try self.task.requireSource(self.framed.source);
        }
        if (self.raw.sink.hasPendingWrite()) try self.task.requireSinkDrain(self.raw.sink);
        if (self.framed.sink.hasPendingWrite()) try self.task.requireSinkDrain(self.framed.sink);
        try self.task.schedule(d);
    }

    fn run(
        self: *Adapter,
        d: *dispatcher.Dispatcher,
        task: *dispatcher.DispatchTask,
    ) !dispatch_io.DispatchTaskStatus {
        if (self.raw.sink.sinkError() != null or self.framed.sink.sinkError() != null) {
            self.close();
            return .done;
        }
        try self.drainSinks();
        _ = task;
        try self.readRaw();
        try self.readFrame();
        try self.drainSinks();
        if (self.done()) {
            self.close();
            return .done;
        }
        try self.configure(d);
        return .reschedule;
    }

    fn drainSinks(self: *Adapter) !void {
        if (self.raw.sink.hasPendingWrite()) _ = try self.raw.sink.writeReady();
        if (self.framed.sink.hasPendingWrite()) _ = try self.framed.sink.writeReady();
        if (self.raw.pending_delivery_len != 0 and !self.raw.sink.hasPendingWrite()) {
            self.inbound_next_byte +|= @as(u64, @intCast(self.raw.pending_delivery_len));
            self.raw.pending_delivery_len = 0;
            try self.queueProxyItem(protocol.proxyStreamAckItem(self.inbound_next_byte));
        }
        self.closeRawWriteIfReady();
        self.closeFrameWriteIfReady();
    }

    fn readRaw(self: *Adapter) !void {
        if (self.raw.read_closed or self.framed.sink.hasPendingWrite()) return;
        if (self.raw.source.eof()) {
            self.raw.read_closed = true;
            self.framed.write_shutdown_requested = true;
            return;
        }
        if (!self.raw.source.available()) return;
        const bytes = self.raw.source.readBytes();
        try self.queueProxyData(self.outbound_next_byte, bytes);
        self.outbound_next_byte +|= @as(u64, @intCast(bytes.len));
    }

    fn readFrame(self: *Adapter) !void {
        if (self.framed.read_closed or self.raw.sink.hasPendingWrite()) return;
        if (self.framed.source.eof()) {
            self.framed.read_closed = true;
            return;
        }
        if (!self.framed.source.available()) return;
        var owned_frame = try self.framed.source.readFrame();
        defer owned_frame.deinit(self.allocator);
        switch (owned_frame.message_type) {
            .client_daemon => return,
            .error_message => {
                self.closeBothDirections();
                return;
            },
            .client_remote, .client_remote_item => {},
            else => {
                self.closeBothDirections();
                return;
            },
        }
        var content = try protocol.decodeClientRemoteContent(self.allocator, &owned_frame);
        defer content.deinit(self.allocator);
        const item = switch (content.item.item orelse {
            self.closeBothDirections();
            return;
        }) {
            .proxy => |proxy| proxy,
            else => {
                self.closeBothDirections();
                return;
            },
        };
        const payload = item.payload orelse {
            self.closeBothDirections();
            return;
        };
        switch (payload) {
            .data => |data| {
                if (data.offset > self.inbound_next_byte) {
                    self.closeBothDirections();
                    return;
                }
                var chunk = content.attached_bytes;
                if (data.offset < self.inbound_next_byte) {
                    const already_delivered: usize = @intCast(self.inbound_next_byte - data.offset);
                    if (already_delivered >= chunk.len) {
                        try self.queueProxyItem(protocol.proxyStreamAckItem(self.inbound_next_byte));
                        return;
                    }
                    chunk = chunk[already_delivered..];
                }
                try self.raw.sink.writeBytes(chunk);
                self.raw.pending_delivery_len = chunk.len;
            },
            .ack => {},
        }
    }

    fn queueProxyItem(self: *Adapter, item: pb.ProxyStreamItem) !void {
        if (item.payload == null) return error.StreamUnexpectedFrame;
        try frame_sink_writer.writeClientRemotePayload(self.framed.sink, .{ .proxy = item });
    }

    fn queueProxyData(self: *Adapter, offset: u64, bytes: []const u8) !void {
        try frame_sink_writer.writeClientRemoteProxyData(self.framed.sink, offset, bytes);
    }

    fn closeRawWriteIfReady(self: *Adapter) void {
        if ((!self.framed.read_closed and !self.raw.shutdown_requested) or self.raw.sink.hasPendingWrite() or self.raw.write_closed) return;
        _ = c.shutdown(self.raw.fd, c.SHUT.WR);
        self.raw.write_closed = true;
    }

    fn closeFrameWriteIfReady(self: *Adapter) void {
        if (!self.framed.write_shutdown_requested or self.framed.sink.hasPendingWrite() or self.framed.write_closed) return;
        _ = c.shutdown(self.framed.fd, c.SHUT.WR);
        self.framed.write_closed = true;
    }

    fn closeBothDirections(self: *Adapter) void {
        self.raw.read_closed = true;
        self.framed.read_closed = true;
        self.raw.shutdown_requested = true;
        self.framed.write_shutdown_requested = true;
    }
};
