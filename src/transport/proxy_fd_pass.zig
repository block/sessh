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
    const proxy_open = request.proxy orelse {
        try sendErrorAndClose(.{
            .allocator = allocator,
            .daemon_dispatcher = daemon_dispatcher,
            .fd = setup_fd,
            .code = "PROTOCOL_ERROR",
            .message = "proxy fd-pass open missing proxy details",
        });
        return;
    };
    if (!guid_ref.isValidProxyGuid(proxy_open.proxy_guid)) {
        try sendErrorAndClose(.{
            .allocator = allocator,
            .daemon_dispatcher = daemon_dispatcher,
            .fd = setup_fd,
            .code = "PROTOCOL_ERROR",
            .message = "proxy fd-pass open has invalid proxy guid",
        });
        return;
    }
    if (proxy_open.proxy_port == 0 or proxy_open.proxy_port > std.math.maxInt(u16)) {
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
        .initial_open = protocol.clientRemoteOpenProxy(proxy_open),
    });
    try Adapter.register(.{
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .raw_fd = raw_fd.take(),
        .framed_fd = adapter_fd.take(),
        .proxy_open = proxy_open,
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
    proxy_open: pb.ProxyStreamItem.Open,
};

const Adapter = struct {
    allocator: std.mem.Allocator,
    raw_fd: c.fd_t,
    framed_fd: c.fd_t,
    raw_source: dispatcher.Source = dispatcher.Source.uninitialized(),
    raw_sink: dispatcher.ByteSink = dispatcher.ByteSink.uninitialized(),
    frame_source: dispatcher.Source = dispatcher.Source.uninitialized(),
    frame_sink: dispatcher.FrameSink = dispatcher.FrameSink.uninitialized(),
    task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    raw_read_closed: bool = false,
    raw_write_closed: bool = false,
    frame_read_closed: bool = false,
    frame_write_closed: bool = false,
    frame_write_shutdown_requested: bool = false,
    raw_shutdown_requested: bool = false,
    outbound_next_byte: u64 = 0,
    inbound_next_byte: u64 = 0,
    pending_raw_delivery_len: usize = 0,

    fn register(options: AdapterRegistration) !void {
        const adapter = try options.allocator.create(Adapter);
        errdefer options.allocator.destroy(adapter);
        adapter.* = .{
            .allocator = options.allocator,
            .raw_fd = options.raw_fd,
            .framed_fd = options.framed_fd,
        };
        var owns_adapter = true;
        errdefer if (owns_adapter) adapter.close();

        adapter.raw_source = try options.daemon_dispatcher.byteSource(options.raw_fd, raw_buffer_len);
        adapter.raw_sink = try options.daemon_dispatcher.byteSink(.{
            .allocator = options.allocator,
            .fd = options.raw_fd,
            .max_pending_bytes = raw_buffer_len,
        });
        adapter.frame_source = try options.daemon_dispatcher.frameSource(options.framed_fd);
        adapter.frame_sink = try options.daemon_dispatcher.frameSink(.{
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
        self.raw_source.deinit();
        self.raw_sink.deinit();
        self.frame_source.deinit();
        self.frame_sink.deinit();
        if (self.raw_fd >= 0) {
            _ = c.close(self.raw_fd);
            self.raw_fd = -1;
        }
        if (self.framed_fd >= 0) {
            _ = c.close(self.framed_fd);
            self.framed_fd = -1;
        }
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }

    fn done(self: *const Adapter) bool {
        return self.raw_read_closed and self.raw_write_closed and
            self.frame_read_closed and self.frame_write_closed and
            !self.raw_sink.hasPendingWrite() and !self.frame_sink.hasPendingWrite();
    }

    fn configure(self: *Adapter, d: *dispatcher.Dispatcher) !void {
        self.task.clearSources();
        self.task.clearSinks();
        if (!self.raw_read_closed and !self.frame_sink.hasPendingWrite()) try self.task.requireSource(self.raw_source);
        if (!self.frame_read_closed and !self.raw_sink.hasPendingWrite()) try self.task.requireSource(self.frame_source);
        if (self.raw_sink.hasPendingWrite()) try self.task.requireSinkDrain(self.raw_sink);
        if (self.frame_sink.hasPendingWrite()) try self.task.requireSinkDrain(self.frame_sink);
        try self.task.schedule(d);
    }

    fn run(
        self: *Adapter,
        d: *dispatcher.Dispatcher,
        _: *dispatcher.DispatchTask,
    ) !dispatch_io.DispatchTaskStatus {
        if (self.raw_sink.takeWriteError() != null or self.frame_sink.takeWriteError() != null) {
            self.close();
            return .done;
        }
        try self.drainSinks();
        try self.readRaw();
        try self.readFrame();
        try self.drainSinks();
        if (self.done()) {
            self.close();
            return .done;
        }
        try self.configure(d);
        return .pending;
    }

    fn drainSinks(self: *Adapter) !void {
        if (self.raw_sink.hasPendingWrite()) _ = try self.raw_sink.writeReady();
        if (self.frame_sink.hasPendingWrite()) _ = try self.frame_sink.writeReady();
        if (self.pending_raw_delivery_len != 0 and !self.raw_sink.hasPendingWrite()) {
            self.inbound_next_byte +|= @as(u64, @intCast(self.pending_raw_delivery_len));
            self.pending_raw_delivery_len = 0;
            try self.queueProxyItem(protocol.proxyStreamAckItem(self.inbound_next_byte));
        }
        self.closeRawWriteIfReady();
        self.closeFrameWriteIfReady();
    }

    fn readRaw(self: *Adapter) !void {
        if (self.raw_read_closed or self.frame_sink.hasPendingWrite()) return;
        const read = self.raw_source.byteSource().read() orelse return;
        switch (read) {
            .bytes => |bytes| {
                try self.queueProxyItem(protocol.proxyStreamDataItem(self.outbound_next_byte, bytes));
                self.outbound_next_byte +|= @as(u64, @intCast(bytes.len));
            },
            .eof => {
                self.raw_read_closed = true;
                self.frame_write_shutdown_requested = true;
            },
        }
    }

    fn readFrame(self: *Adapter) !void {
        if (self.frame_read_closed or self.raw_sink.hasPendingWrite()) return;
        const frame = switch (self.frame_source.frameSource().readFrame() catch |err| switch (err) {
            error.TruncatedFrame => {
                self.frame_read_closed = true;
                return;
            },
            else => return err,
        }) {
            .blocked => return,
            .eof => {
                self.frame_read_closed = true;
                return;
            },
            .frame => |frame| frame,
        };
        var owned_frame = frame;
        defer owned_frame.deinit(self.allocator);
        switch (owned_frame.message_type) {
            .client_daemon => return,
            .error_message => {
                self.closeBothDirections();
                return;
            },
            .client_remote => {},
            else => {
                self.closeBothDirections();
                return;
            },
        }
        var item = try protocol.decodeClientRemoteProxyStreamItemFrame(self.allocator, &owned_frame);
        defer item.deinit(self.allocator);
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
                var chunk = data.chunk;
                if (data.offset < self.inbound_next_byte) {
                    const already_delivered: usize = @intCast(self.inbound_next_byte - data.offset);
                    if (already_delivered >= chunk.len) {
                        try self.queueProxyItem(protocol.proxyStreamAckItem(self.inbound_next_byte));
                        return;
                    }
                    chunk = chunk[already_delivered..];
                }
                try self.raw_sink.writeBytes(chunk);
                self.pending_raw_delivery_len = chunk.len;
            },
            .ack => {},
        }
    }

    fn queueProxyItem(self: *Adapter, item: pb.ProxyStreamItem) !void {
        if (item.payload == null) return error.StreamUnexpectedFrame;
        try self.frame_sink.writeClientRemotePayload(.{ .proxy = item });
    }

    fn closeRawWriteIfReady(self: *Adapter) void {
        if ((!self.frame_read_closed and !self.raw_shutdown_requested) or self.raw_sink.hasPendingWrite() or self.raw_write_closed) return;
        _ = c.shutdown(self.raw_fd, c.SHUT.WR);
        self.raw_write_closed = true;
    }

    fn closeFrameWriteIfReady(self: *Adapter) void {
        if (!self.frame_write_shutdown_requested or self.frame_sink.hasPendingWrite() or self.frame_write_closed) return;
        _ = c.shutdown(self.framed_fd, c.SHUT.WR);
        self.frame_write_closed = true;
    }

    fn closeBothDirections(self: *Adapter) void {
        self.raw_read_closed = true;
        self.frame_read_closed = true;
        self.raw_shutdown_requested = true;
        self.frame_write_shutdown_requested = true;
    }
};
