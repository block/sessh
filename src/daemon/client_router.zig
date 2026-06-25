// Routes accepted local-daemon clients after their handshake. Each client type
// either transfers ownership to a role-specific module or gets a one-shot
// response before the generic daemon context is destroyed.
const std = @import("std");
const c = std.c;

const core_config = @import("../core/config.zig");
const core_blocking = @import("../core/blocking.zig");
const core_fds = @import("../core/fds.zig");
const dispatcher = @import("../core/dispatcher.zig");
const protocol = @import("../protocol/mod.zig");
const daemon_cleanup = @import("cleanup.zig");
const daemon_handshake = @import("handshake.zig");
const daemon_identity = @import("identity.zig");
const daemon_log = @import("log.zig");
const daemon_tunnel = @import("tunnel.zig");
const proxy_diagnostics_router = @import("../transport/proxy_diagnostics_router.zig");
const dispatch_io = @import("../core/dispatch_io.zig");
const transport_ssh = @import("../transport/ssh.zig");

const hpb = protocol.hpb;
const pb = protocol.pb;

pub const RegisterAcceptedClientOptions = struct {
    allocator: std.mem.Allocator,
    blocking: core_blocking.Blocking,
    daemon_dispatcher: *dispatcher.Dispatcher,
    client_fd: c.fd_t,
    terminal_remote_exe: []const u8,
    proxy_remote_exe: []const u8,
    identity: daemon_identity.DaemonIdentity,
    active_local_clients: *usize,
};

/// Put a newly accepted daemon client into the handshake state machine. The
/// generic router owns the fd only until it can identify a role-specific owner
/// such as pooled SSH transport, terminal session, proxy fd-pass, or log tail.
pub fn registerAcceptedClient(options: RegisterAcceptedClientOptions) !void {
    const allocator = options.allocator;
    const context = try allocator.create(ClientContext);
    errdefer allocator.destroy(context);
    context.* = .{
        .allocator = allocator,
        .blocking = options.blocking,
        .terminal_remote_exe = options.terminal_remote_exe,
        .proxy_remote_exe = options.proxy_remote_exe,
        .identity = options.identity,
        .active_local_clients = options.active_local_clients,
        .fd = options.client_fd,
    };
    try context.initIo(options.daemon_dispatcher);
    errdefer context.deinitDispatcherState();

    options.active_local_clients.* += 1;
    errdefer options.active_local_clients.* -= 1;

    try context.read_peer_hello_task.schedule(options.daemon_dispatcher);
}

const ClientCloseReason = enum {
    silent,
    peer_disconnected,
};

// Temporary owner for one accepted daemon client. Long-lived roles leave this
// context by transferring `fd` and the first decoded frame to their own
// dispatcher task. One-shot roles write a response here and close after write.
const ClientContext = struct {
    allocator: std.mem.Allocator,
    blocking: core_blocking.Blocking,
    terminal_remote_exe: []const u8,
    proxy_remote_exe: []const u8,
    identity: daemon_identity.DaemonIdentity,
    active_local_clients: *usize,
    fd: c.fd_t,
    source: dispatcher.Source = dispatcher.Source.uninitialized(),
    sink: dispatcher.Sink = dispatcher.Sink.uninitialized(),
    read_peer_hello_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    read_peer_reply_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    read_initial_request_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    close_after_final_write_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    owns_active_count: bool = true,

    fn initIo(self: *ClientContext, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.source = try daemon_dispatcher.frameSource(self.fd);
        errdefer self.source.deinit();
        self.sink = try daemon_dispatcher.frameSink(.{ .allocator = self.allocator, .fd = self.fd });
        errdefer self.sink.deinit();
        try self.initDispatchTasks();
    }

    fn initDispatchTasks(self: *ClientContext) !void {
        self.read_peer_hello_task = dispatcher.initTask(ClientContext, self.allocator, self, clientTaskCallback(readPeerHello));
        errdefer self.read_peer_hello_task.deinit();
        try self.read_peer_hello_task.requireSource(self.source);
        try self.read_peer_hello_task.requireSinkCapacity(self.sink);

        self.read_peer_reply_task = dispatcher.initTask(ClientContext, self.allocator, self, clientTaskCallback(readPeerReply));
        errdefer self.read_peer_reply_task.deinit();
        try self.read_peer_reply_task.requireSource(self.source);
        try self.read_peer_reply_task.requireSinkCapacity(self.sink);

        self.read_initial_request_task = dispatcher.initTask(ClientContext, self.allocator, self, clientTaskCallback(readInitialRequest));
        errdefer self.read_initial_request_task.deinit();
        try self.read_initial_request_task.requireSource(self.source);
        try self.read_initial_request_task.requireSinkCapacity(self.sink);

        self.close_after_final_write_task = dispatcher.initTask(
            ClientContext,
            self.allocator,
            self,
            closeDaemonClientAfterFinalWrite,
        );
        errdefer self.close_after_final_write_task.deinit();
        try self.close_after_final_write_task.requireSinkDrain(self.sink);
    }

    fn deinit(self: *ClientContext) void {
        self.deinitDispatcherState();
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
        }
        if (self.owns_active_count) {
            self.active_local_clients.* -= 1;
            self.owns_active_count = false;
        }
        self.allocator.destroy(self);
    }

    fn deinitDispatcherState(self: *ClientContext) void {
        self.read_peer_hello_task.deinit();
        self.read_peer_reply_task.deinit();
        self.read_initial_request_task.deinit();
        self.close_after_final_write_task.deinit();
        self.source.deinit();
        self.sink.deinit();
    }

    fn prepareFdTransfer(self: *ClientContext) c.fd_t {
        // Role-specific owners install their own dispatcher source/sink for
        // this fd. Detach the generic router first, but keep `self.fd` set
        // until registration succeeds so normal error cleanup still closes it.
        self.deinitDispatcherState();
        return self.fd;
    }

    fn finishFdTransfer(self: *ClientContext) void {
        self.fd = -1;
        self.deinit();
    }

    fn writer(self: *ClientContext) *dispatch_io.FrameSink {
        return self.sink.frame();
    }
};

fn clientTaskCallback(
    comptime run: fn (*ClientContext, *dispatcher.Dispatcher) anyerror!dispatch_io.DispatchTaskStatus,
) fn (*ClientContext, *dispatcher.Dispatcher, *dispatcher.DispatchTask) anyerror!dispatch_io.DispatchTaskStatus {
    return struct {
        fn callback(
            context: *ClientContext,
            daemon_dispatcher: *dispatcher.Dispatcher,
            _: *dispatcher.DispatchTask,
        ) !dispatch_io.DispatchTaskStatus {
            return run(context, daemon_dispatcher) catch |err| finishFailedDaemonClientTask(context, err);
        }
    }.callback;
}

fn readPeerHello(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !dispatch_io.DispatchTaskStatus {
    const allocator = context.allocator;
    var frame = (try readReadyClientFrame(context)) orelse return .done;
    defer frame.deinit(allocator);
    if (frame.message_type != .hello_request) {
        try writeHelloError(context, .{
            .code = "PROTOCOL_ERROR",
            .message = "expected HELLO_REQUEST",
        });
        return finishDaemonClientAfterFinalWrite(context, daemon_dispatcher);
    }
    var peer_hello = try protocol.decodePayload(hpb.HelloRequest, allocator, frame.payload);
    defer peer_hello.deinit(allocator);
    if (!daemon_handshake.helloRequestIsCompatible(peer_hello)) {
        try writeHelloError(context, .{
            .code = "VERSION_MISMATCH",
            .message = "sesshd is incompatible with this client",
        });
        return finishDaemonClientAfterFinalWrite(context, daemon_dispatcher);
    }
    try writeHelloOk(context);
    try writeHelloRequest(context);
    try context.read_peer_reply_task.schedule(daemon_dispatcher);
    return .done;
}

fn readPeerReply(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !dispatch_io.DispatchTaskStatus {
    const allocator = context.allocator;
    var frame = (try readReadyClientFrame(context)) orelse return .done;
    defer frame.deinit(allocator);
    switch (frame.message_type) {
        .hello_ok => {
            var ok = try protocol.decodePayload(hpb.HelloOk, allocator, frame.payload);
            defer ok.deinit(allocator);
            daemon_log.infof(allocator, "client hello completed", .{});
            try context.read_initial_request_task.schedule(daemon_dispatcher);
            return .done;
        },
        .hello_error => return finishDaemonClientAfterFinalWrite(context, daemon_dispatcher),
        else => return error.UnexpectedFrame,
    }
}

fn readInitialRequest(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !dispatch_io.DispatchTaskStatus {
    const allocator = context.allocator;
    var frame = (try readReadyClientFrame(context)) orelse return .done;
    defer frame.deinit(allocator);

    return switch (frame.message_type) {
        .client_remote => handleInitialClientRemoteRequest(context, daemon_dispatcher, &frame),
        .daemon_tunnel => handleInitialDaemonTunnelRequest(context, daemon_dispatcher, &frame),
        .client_daemon => handleInitialClientDaemonRequest(context, daemon_dispatcher, &frame),
        else => finishInitialProtocolError(context, daemon_dispatcher, "sesshd does not support this request yet"),
    };
}

// Each read task consumes at most one already-buffered frame. The scheduled
// task identifies the current protocol phase; phase transitions schedule the
// next task and let the current one finish.
fn readReadyClientFrame(context: *ClientContext) !?protocol.OwnedFrame {
    if (context.sink.takeWriteError()) |err| return err;
    return switch (context.source.frame().takeReadyRead() orelse return error.ExpectedReadyClientFrame) {
        .eof => {
            closeDaemonClient(context, .peer_disconnected);
            return null;
        },
        .frame => |frame_value| frame_value,
    };
}

fn finishFailedDaemonClientTask(context: *ClientContext, err: anyerror) dispatch_io.DispatchTaskStatus {
    daemon_log.infof(context.allocator, "client handler failed error={t}", .{err});
    closeDaemonClient(context, .silent);
    return .done;
}

fn finishDaemonClientAfterFinalWrite(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !dispatch_io.DispatchTaskStatus {
    switch (context.sink.finalWriteStatus()) {
        .pending => {
            try context.close_after_final_write_task.schedule(daemon_dispatcher);
            return .done;
        },
        .drained => {
            closeDaemonClient(context, .silent);
            return .done;
        },
        .failed => |err| return err,
    }
}

fn closeDaemonClientAfterFinalWrite(
    context: *ClientContext,
    _: *dispatcher.Dispatcher,
    _: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    switch (context.sink.finalWriteStatus()) {
        .pending => return .pending,
        .drained, .failed => {
            closeDaemonClient(context, .silent);
            return .done;
        },
    }
}

// Daemon tunnel frames may be short-lived control messages or the first frame
// of a mux connection. Non-control frames move the fd to the mux owner.
fn handleInitialDaemonTunnelRequest(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
    frame: *protocol.OwnedFrame,
) !dispatch_io.DispatchTaskStatus {
    const allocator = context.allocator;
    var item = try protocol.decodePayload(pb.DaemonTunnelItem, allocator, frame.payload);
    defer item.deinit(allocator);
    if (item.payload) |payload| {
        switch (payload) {
            .ping => {
                try context.writer().writeDaemonTunnelPayload(.{ .pong = .{} });
                return .pending;
            },
            .pong => return .pending,
            .remote_process_cleanup_request => |request| {
                try daemon_cleanup.handleRemoteProcessCleanupRequestQueued(.{
                    .allocator = allocator,
                    .daemon_dispatcher = daemon_dispatcher,
                    .mux_writer = context.writer(),
                    .identity = context.identity,
                    .request = request,
                });
                return .pending;
            },
            else => {},
        }
    }

    var initial_frames = [_]protocol.OwnedFrame{frame.*};
    const fd = context.prepareFdTransfer();
    try daemon_tunnel.registerMuxConnectionFromDaemon(allocator, daemon_dispatcher, .{
        .terminal_remote_exe = context.terminal_remote_exe,
        .proxy_remote_exe = context.proxy_remote_exe,
        .identity = context.identity,
        .initial_frames = initial_frames[0..],
        .fd = fd,
    });
    context.finishFdTransfer();
    return .done;
}

fn handleInitialClientRemoteRequest(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
    frame: *protocol.OwnedFrame,
) !dispatch_io.DispatchTaskStatus {
    const allocator = context.allocator;
    if (frame.attached_bytes.len != 0) {
        return finishInitialProtocolError(context, daemon_dispatcher, "initial client remote frame cannot carry content");
    }
    var envelope = try protocol.decodeClientRemoteEnvelope(allocator, frame.payload);
    defer envelope.deinit(allocator);
    const open = switch (envelope.message orelse {
        return finishInitialProtocolError(context, daemon_dispatcher, "initial client remote frame must open a stream");
    }) {
        .open => |value| value,
        else => return finishInitialProtocolError(context, daemon_dispatcher, "initial client remote frame must open a stream"),
    };
    const transport = open.transport orelse {
        return finishInitialProtocolError(context, daemon_dispatcher, "initial client remote open missing transport");
    };
    const request = open.request orelse {
        return finishInitialProtocolError(context, daemon_dispatcher, "initial client remote open missing request");
    };

    daemon_log.infof(allocator, "ssh transport requested", .{});
    const client_fd = context.prepareFdTransfer();
    try transport_ssh.registerPooledSshTransportFromDaemon(.{
        .blocking = context.blocking,
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .client_fd = client_fd,
        .request = transport,
        .initial_open = request,
    });
    context.finishFdTransfer();
    return .done;
}

// Client-daemon requests are one-shot control or ownership-transfer messages.
// Anything else is rejected at the daemon-router boundary.
fn handleInitialClientDaemonRequest(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
    frame: *protocol.OwnedFrame,
) !dispatch_io.DispatchTaskStatus {
    const allocator = context.allocator;
    var item = try protocol.decodePayload(pb.ClientDaemonItem, allocator, frame.payload);
    defer item.deinit(allocator);
    const item_payload = item.payload orelse return finishInitialProtocolError(context, daemon_dispatcher, "empty client daemon item");
    switch (item_payload) {
        .ssh_transport_acquire => return finishInitialProtocolError(context, daemon_dispatcher, "ssh transport acquire must be part of client remote open"),
        .proxy_diagnostics_open => |request| {
            daemon_log.infof(allocator, "proxy diagnostics requested guid={s}", .{request.proxy_guid});
            const fd = context.prepareFdTransfer();
            try proxy_diagnostics_router.registerOpenFromDaemon(.{
                .allocator = allocator,
                .daemon_dispatcher = daemon_dispatcher,
                .fd = fd,
                .open = request,
            });
            context.finishFdTransfer();
            return .done;
        },
        .proxy_fd_pass_open => |request| {
            var passed_fd = core_fds.OwnedFd.init(frame.takeFd() orelse {
                return finishInitialProtocolError(context, daemon_dispatcher, "proxy fd-pass open missing SCM_RIGHTS fd");
            });
            defer passed_fd.deinit();
            if (request.proxy) |proxy| {
                daemon_log.infof(
                    allocator,
                    "proxy fd-pass requested guid={s} host={s}:{d}",
                    .{ proxy.proxy_guid, proxy.proxy_host, proxy.proxy_port },
                );
            } else {
                daemon_log.infof(allocator, "proxy fd-pass requested without proxy details", .{});
            }
            const setup_fd = context.prepareFdTransfer();
            try transport_ssh.registerProxyFdPassOpenFromDaemon(.{
                .blocking = context.blocking,
                .allocator = allocator,
                .daemon_dispatcher = daemon_dispatcher,
                .setup_fd = setup_fd,
                .raw_fd = passed_fd.take(),
                .request = request,
            });
            context.finishFdTransfer();
            return .done;
        },
        .log_request => {
            const log_fd = context.prepareFdTransfer();
            try daemon_log.subscribe(allocator, daemon_dispatcher, log_fd);
            daemon_log.infof(allocator, "daemon log subscribed", .{});
            context.finishFdTransfer();
            return .done;
        },
        else => return finishInitialProtocolError(context, daemon_dispatcher, "unexpected client daemon item"),
    }
}

fn closeDaemonClient(context: *ClientContext, reason: ClientCloseReason) void {
    if (reason == .peer_disconnected) {
        daemon_log.infof(context.allocator, "client disconnected from daemon", .{});
    }
    context.deinit();
}

fn finishInitialProtocolError(
    context: *ClientContext,
    daemon_dispatcher: *dispatcher.Dispatcher,
    message: []const u8,
) !dispatch_io.DispatchTaskStatus {
    try writeProtocolError(context, message);
    return finishDaemonClientAfterFinalWrite(context, daemon_dispatcher);
}

fn writeHelloRequest(context: *ClientContext) !void {
    const payload = try protocol.encodePayload(context.allocator, hpb.HelloRequest{
        .protocol_major = core_config.protocol_major,
        .protocol_minor = core_config.protocol_minor,
        .version = core_config.version,
    });
    defer context.allocator.free(payload);
    try context.sink.writeFrame(.hello_request, payload);
}

fn writeHelloOk(context: *ClientContext) !void {
    const payload = try protocol.encodePayload(context.allocator, hpb.HelloOk{});
    defer context.allocator.free(payload);
    try context.sink.writeFrame(.hello_ok, payload);
}

fn writeHelloError(context: *ClientContext, info: protocol.ErrorInfo) !void {
    const payload = try protocol.encodePayload(context.allocator, hpb.HelloError{
        .code = info.code,
        .message = info.message,
        .hint = info.hint,
    });
    defer context.allocator.free(payload);
    try context.sink.writeFrame(.hello_error, payload);
}

fn writeError(context: *ClientContext, info: protocol.ErrorInfo) !void {
    const payload = try protocol.encodeErrorPayload(context.allocator, info);
    defer context.allocator.free(payload);
    try context.sink.writeFrame(.error_message, payload);
}

fn writeProtocolError(context: *ClientContext, message: []const u8) !void {
    try writeError(context, .{
        .code = "PROTOCOL_ERROR",
        .message = message,
    });
}

test "peer hello task schedules peer reply task" {
    const protocol_test_helpers = @import("../protocol/test_helpers.zig");
    const allocator = std.testing.allocator;

    var d = try dispatcher.Dispatcher.init(allocator);
    defer d.deinit();

    const socket_pair = try protocol_test_helpers.socketPairForTest();
    defer {
        _ = c.close(socket_pair[0]);
        _ = c.close(socket_pair[1]);
    }

    var active_local_clients: usize = 1;
    var context = ClientContext{
        .allocator = allocator,
        .blocking = core_blocking.fromTest(),
        .terminal_remote_exe = "",
        .proxy_remote_exe = "",
        .identity = .{ .pid = 0, .start_time = "", .socket_path = "" },
        .active_local_clients = &active_local_clients,
        .fd = socket_pair[0],
    };
    try context.initIo(&d);
    defer context.deinitDispatcherState();
    try context.read_peer_hello_task.schedule(&d);

    const hello = try protocol.encodePayload(allocator, hpb.HelloRequest{
        .protocol_major = core_config.protocol_major,
        .protocol_minor = core_config.protocol_minor,
        .version = core_config.version,
    });
    defer allocator.free(hello);
    try protocol_test_helpers.sendFrameBlocking(socket_pair[1], .hello_request, hello);

    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expect(!context.read_peer_hello_task.isScheduled());
    try std.testing.expect(context.read_peer_reply_task.isScheduled());
    try std.testing.expect(!context.read_initial_request_task.isScheduled());
    try std.testing.expect(context.sink.hasPendingWrite());
}

test "daemon client final write task flushes final error and closes" {
    const protocol_test_helpers = @import("../protocol/test_helpers.zig");
    const allocator = std.testing.allocator;

    var d = try dispatcher.Dispatcher.init(allocator);
    defer d.deinit();

    const output = try std.posix.pipe();
    defer _ = c.close(output[0]);

    var active_local_clients: usize = 1;
    const context = try allocator.create(ClientContext);
    var context_initialized = false;
    errdefer if (!context_initialized) allocator.destroy(context);
    context.* = .{
        .allocator = allocator,
        .blocking = core_blocking.fromTest(),
        .terminal_remote_exe = "",
        .proxy_remote_exe = "",
        .identity = .{ .pid = 0, .start_time = "", .socket_path = "" },
        .active_local_clients = &active_local_clients,
        .fd = output[1],
    };
    try context.initIo(&d);
    context_initialized = true;
    var context_open = true;
    errdefer if (context_open) context.deinit();

    try writeProtocolError(context, "bad request");
    try std.testing.expectEqual(dispatch_io.DispatchTaskStatus.done, try finishDaemonClientAfterFinalWrite(context, &d));
    try std.testing.expect(context.close_after_final_write_task.isScheduled());

    try std.testing.expectEqual(dispatcher.LoopExit.implicit, try d.loopForBlocking());
    context_open = false;

    var error_frame = try protocol_test_helpers.readFrameForTest(allocator, output[0]);
    defer error_frame.deinit(allocator);
    try std.testing.expectEqual(protocol.MessageType.error_message, error_frame.message_type);
    var message = try protocol.decodePayload(hpb.Error, allocator, error_frame.payload);
    defer message.deinit(allocator);
    try std.testing.expectEqualStrings("PROTOCOL_ERROR", message.code);
    try std.testing.expectEqualStrings("bad request", message.message);
    try std.testing.expectEqual(@as(usize, 0), active_local_clients);
}

test "initial client-remote proxy frame returns protocol error" {
    const protocol_test_helpers = @import("../protocol/test_helpers.zig");
    const allocator = std.testing.allocator;

    var d = try dispatcher.Dispatcher.init(allocator);
    defer d.deinit();

    var socket_pair = try protocol_test_helpers.socketPairForTest();
    defer {
        if (socket_pair[0] >= 0) _ = c.close(socket_pair[0]);
        if (socket_pair[1] >= 0) _ = c.close(socket_pair[1]);
    }

    var active_local_clients: usize = 1;
    const context = try allocator.create(ClientContext);
    var context_initialized = false;
    errdefer if (!context_initialized) allocator.destroy(context);
    context.* = .{
        .allocator = allocator,
        .blocking = core_blocking.fromTest(),
        .terminal_remote_exe = "",
        .proxy_remote_exe = "",
        .identity = .{ .pid = 0, .start_time = "", .socket_path = "" },
        .active_local_clients = &active_local_clients,
        .fd = socket_pair[0],
    };
    try context.initIo(&d);
    socket_pair[0] = -1;
    context_initialized = true;
    var context_open = true;
    errdefer if (context_open) context.deinit();

    const payload = try protocol.encodeClientRemoteEnvelopePayload(allocator, protocol.clientRemoteEnvelopeOpen(
        protocol.clientRemoteOpenProxy(.{
            .proxy_guid = "p-550e8400-e29b-41d4-a716-446655440000",
            .proxy_host = "localhost",
            .proxy_port = 22,
        }),
    ));
    defer allocator.free(payload);
    try protocol_test_helpers.sendFrameBlocking(socket_pair[1], .client_remote, payload);

    try context.read_initial_request_task.schedule(&d);
    try std.testing.expectEqual(dispatcher.LoopExit.implicit, try d.loopForBlocking());
    context_open = false;

    var error_frame = try protocol_test_helpers.readFrameForTest(allocator, socket_pair[1]);
    defer error_frame.deinit(allocator);
    try std.testing.expectEqual(protocol.MessageType.error_message, error_frame.message_type);
    var message = try protocol.decodePayload(hpb.Error, allocator, error_frame.payload);
    defer message.deinit(allocator);
    try std.testing.expectEqualStrings("PROTOCOL_ERROR", message.code);
    try std.testing.expectEqualStrings("initial client remote open missing transport", message.message);
    try std.testing.expectEqual(@as(usize, 0), active_local_clients);
}

test "initial client-remote terminal frame returns protocol error" {
    const protocol_test_helpers = @import("../protocol/test_helpers.zig");
    const allocator = std.testing.allocator;

    var d = try dispatcher.Dispatcher.init(allocator);
    defer d.deinit();

    var socket_pair = try protocol_test_helpers.socketPairForTest();
    defer {
        if (socket_pair[0] >= 0) _ = c.close(socket_pair[0]);
        if (socket_pair[1] >= 0) _ = c.close(socket_pair[1]);
    }

    var active_local_clients: usize = 1;
    const context = try allocator.create(ClientContext);
    var context_initialized = false;
    errdefer if (!context_initialized) allocator.destroy(context);
    context.* = .{
        .allocator = allocator,
        .blocking = core_blocking.fromTest(),
        .terminal_remote_exe = "",
        .proxy_remote_exe = "",
        .identity = .{ .pid = 0, .start_time = "", .socket_path = "" },
        .active_local_clients = &active_local_clients,
        .fd = socket_pair[0],
    };
    try context.initIo(&d);
    socket_pair[0] = -1;
    context_initialized = true;
    var context_open = true;
    errdefer if (context_open) context.deinit();

    const payload = try protocol.encodeClientRemotePayload(allocator, .{ .terminal_emulator = .{ .payload = .{ .resize = .{
        .terminal_rows = 24,
        .terminal_cols = 80,
    } } } });
    defer allocator.free(payload);
    try protocol_test_helpers.sendFrameBlocking(socket_pair[1], .client_remote, payload);

    try context.read_initial_request_task.schedule(&d);
    try std.testing.expectEqual(dispatcher.LoopExit.implicit, try d.loopForBlocking());
    context_open = false;

    var error_frame = try protocol_test_helpers.readFrameForTest(allocator, socket_pair[1]);
    defer error_frame.deinit(allocator);
    try std.testing.expectEqual(protocol.MessageType.error_message, error_frame.message_type);
    var message = try protocol.decodePayload(hpb.Error, allocator, error_frame.payload);
    defer message.deinit(allocator);
    try std.testing.expectEqualStrings("PROTOCOL_ERROR", message.code);
    try std.testing.expectEqualStrings("initial client remote frame must open a stream", message.message);
    try std.testing.expectEqual(@as(usize, 0), active_local_clients);
}
