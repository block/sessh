// `sessh-bridge` bridges OpenSSH stdio to the local daemon. It deliberately
// owns no session or stream state; once connected, it is just the process that
// carries framed daemon-to-daemon traffic across ssh.
const std = @import("std");
const c = std.c;

const core_blocking = @import("../core/blocking.zig");
const dispatch_io = @import("../core/dispatch_io.zig");
const dispatcher = @import("../core/dispatcher.zig");
const user_error = @import("../core/user_error.zig");
const protocol = @import("../protocol/mod.zig");
const daemon_client = @import("client.zig");
const daemon_executable = @import("executable.zig");
const socket_namespace = @import("socket_namespace.zig");

pub fn forwardBridgeToDaemon(blocking: core_blocking.Blocking, allocator: std.mem.Allocator, exe: []const u8, args: []const []const u8) !void {
    if (args.len > 1) {
        try user_error.roleLine(blocking, "sessh-bridge", "accepts at most one daemon socket namespace");
        return error.InvalidBridgeArgs;
    }
    const dir_name = if (args.len == 1) args[0] else try socket_namespace.selectedDirName(allocator);
    defer if (args.len == 0) allocator.free(dir_name);

    try daemon_client.ensureStartedForDirName(blocking, allocator, exe, dir_name);
    const fd = try daemon_client.connectForDirName(allocator, dir_name);
    defer _ = c.close(fd);
    try forwardBridgeFramesToDaemon(blocking, allocator, .{
        .stdin = std.posix.STDIN_FILENO,
        .stdout = std.posix.STDOUT_FILENO,
        .daemon = fd,
    });
}

pub fn reexecBridgeOrForward(blocking: core_blocking.Blocking, allocator: std.mem.Allocator, exe: []const u8, args: []const []const u8) !void {
    if (args.len > 1) {
        try user_error.roleLine(blocking, "sessh-bridge", "accepts at most one daemon socket namespace");
        return error.InvalidBridgeArgs;
    }
    const dir_name = if (args.len == 1) args[0] else try socket_namespace.selectedDirName(allocator);
    defer if (args.len == 0) allocator.free(dir_name);

    var namespace_executables = try daemon_executable.installNamespaceExecutablesOrUseNamespaceOwner(allocator, exe, dir_name);
    defer namespace_executables.deinit();
    return daemon_executable.reexec(allocator, namespace_executables.bridge, args);
}

const BridgeFds = struct {
    stdin: c.fd_t,
    stdout: c.fd_t,
    daemon: c.fd_t,
};

fn forwardBridgeFramesToDaemon(
    blocking: core_blocking.Blocking,
    allocator: std.mem.Allocator,
    fds: BridgeFds,
) !void {
    // sessh-bridge is the OpenSSH-facing process in ProxyCommand mode. It
    // speaks framed sessh protocol on OpenSSH stdio and forwards those frames to
    // local sesshd; it does not interpret terminal or proxy stream payloads.
    defer {
        _ = c.shutdown(fds.stdin, c.SHUT.WR);
        if (fds.stdout != fds.stdin) _ = c.shutdown(fds.stdout, c.SHUT.WR);
        _ = c.shutdown(fds.daemon, c.SHUT.WR);
    }

    const stdio_dispatcher = dispatcher.get();
    var client_to_daemon: BridgeFramePipe = undefined;
    try client_to_daemon.init(
        allocator,
        stdio_dispatcher,
        fds.stdin,
        fds.daemon,
    );
    defer client_to_daemon.deinit();
    var daemon_to_client: BridgeFramePipe = undefined;
    try daemon_to_client.init(
        allocator,
        stdio_dispatcher,
        fds.daemon,
        fds.stdout,
    );
    defer daemon_to_client.deinit();

    // sessh-bridge is only a framed relay between OpenSSH
    // and the local daemon. It registers that bridge on the process Dispatcher.
    var bridge = StdioBridge{
        .client_to_daemon = &client_to_daemon,
        .daemon_to_client = &daemon_to_client,
    };
    defer bridge.deinit();
    try bridge.registerSources(stdio_dispatcher);
    try blocking.runLoop();
}

const StdioBridge = struct {
    client_to_daemon: *BridgeFramePipe,
    daemon_to_client: *BridgeFramePipe,

    fn registerSources(self: *StdioBridge, stdio_dispatcher: *dispatcher.Dispatcher) !void {
        try self.client_to_daemon.schedule(stdio_dispatcher);
        try self.daemon_to_client.schedule(stdio_dispatcher);
    }

    fn deinit(self: *StdioBridge) void {
        _ = self;
    }
};

const BridgeFramePipe = struct {
    allocator: std.mem.Allocator,
    source: dispatcher.FrameSource,
    sink: dispatcher.FrameSink,
    task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),

    fn init(
        self: *BridgeFramePipe,
        allocator: std.mem.Allocator,
        stdio_dispatcher: *dispatcher.Dispatcher,
        source_fd: c.fd_t,
        sink_fd: c.fd_t,
    ) !void {
        var source = try stdio_dispatcher.frameSource(source_fd);
        errdefer source.deinit();
        var sink = try stdio_dispatcher.frameSink(.{ .allocator = allocator, .fd = sink_fd });
        errdefer sink.deinit();
        var task = dispatcher.initTask(BridgeFramePipe, allocator, self, runBridgeFramePipeTask);
        errdefer task.deinit();
        task.setSourceReadiness(.any);
        try task.requireSource(source);
        try task.requireSinkCapacity(sink);
        self.* = .{
            .allocator = allocator,
            .source = source,
            .sink = sink,
            .task = task,
        };
    }

    fn deinit(self: *BridgeFramePipe) void {
        self.task.deinit();
        self.source.deinit();
        self.sink.deinit();
    }

    fn schedule(self: *BridgeFramePipe, stdio_dispatcher: *dispatcher.Dispatcher) !void {
        try self.task.schedule(stdio_dispatcher);
    }

    fn run(self: *BridgeFramePipe, stdio_dispatcher: *dispatcher.Dispatcher) !dispatch_io.DispatchTaskStatus {
        if (self.sink.sinkError() != null or self.source.eof()) {
            stdio_dispatcher.stop();
            return .done;
        }
        var owned_frame = try self.source.readFrame();
        defer owned_frame.deinit(self.allocator);
        try self.writeFrame(&owned_frame);
        return .reschedule;
    }

    fn writeFrame(self: *BridgeFramePipe, owned_frame: *protocol.OwnedFrame) !void {
        return self.sink.writeOwnedFrame(owned_frame);
    }
};

fn runBridgeFramePipeTask(
    pipe: *BridgeFramePipe,
    stdio_dispatcher: *dispatcher.Dispatcher,
    _: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    return pipe.run(stdio_dispatcher);
}
