// Terminal worker lifecycle and event loop. A worker owns one remote PTY and
// headless VT model, accepts at most one visible client, and emits serialized
// screen/repaint state back through daemon-owned mux streams.
const std = @import("std");
const app_allocator = @import("../core/app_allocator.zig");
const core_blocking = @import("../core/blocking.zig");
const c = std.c;
const posix = std.posix;

const core_fds = @import("../core/fds.zig");
const dispatcher = @import("../core/dispatcher.zig");
const input_translation = @import("input_translation.zig");
const NonSuspendingTimer = @import("../core/non_suspending_timer.zig").NonSuspendingTimer;
const protocol = @import("../protocol/mod.zig");
const daemon_log = @import("../daemon/log.zig");
const guid_ref = @import("../core/guid.zig");
const dispatch_io = @import("../core/dispatch_io.zig");
const one_shot_frame_writer = @import("../transport/one_shot_frame_writer.zig");
const socket_transport = @import("../transport/socket.zig");
const terminal = @import("../tty/terminal.zig");
const tty_settings = @import("../tty/settings.zig");
const vt = @import("vt.zig");
const remote_process = @import("remote_process.zig");
const visible_client_router = @import("visible_client_router.zig");
const terminal_worker_state = @import("terminal_worker_state.zig");
const terminal_worker_render = @import("terminal_worker_render.zig");
const terminal_worker_protocol = @import("terminal_worker_protocol.zig");
const terminal_worker_lifecycle = @import("terminal_worker_lifecycle.zig");

const pty_output_source_bytes = 4096;
const synchronized_output_max_hold_ms: i64 = 1000;
const pty_eof_exit_status_grace_ms: i64 = 250;
const terminal_worker_poll_timing = terminal_worker_lifecycle.PollTiming{
    .synchronized_output_max_hold_ms = synchronized_output_max_hold_ms,
    .pty_eof_exit_status_grace_ms = pty_eof_exit_status_grace_ms,
};

const pb = protocol.pb;

const Session = terminal_worker_state.Session;
const VisibleClient = visible_client_router.VisibleClient;
const PendingWorkerClient = visible_client_router.PendingWorkerClient;
const WorkerAcceptSource = visible_client_router.WorkerAcceptSource;
const WindowSize = terminal.WindowSize;

// In-memory terminal session worker. It owns the remote PTY process, the
// headless VT model, and at most one visible client connection at a time. The
// same struct is used whether the worker runs in this daemon process or in an
// isolated worker process.
const TerminalWorker = struct {
    session: Session = .{},
    visible_client: VisibleClient = .{},
    visible_client_generation: u64 = 0,
    pending_client: PendingWorkerClient = .{},
    running: bool = true,
    monotonic_clock: ?NonSuspendingTimer = null,
    fixed_session_id: ?[]const u8 = null,
    started_session: bool = false,
};

/// Handle details for a terminal worker running as a separate process.
pub const TerminalWorkerProcessHandle = struct {
    socket_path: []u8,
    pid: c.pid_t = 0,

    fn deinit(self: *TerminalWorkerProcessHandle, allocator: std.mem.Allocator) void {
        allocator.free(self.socket_path);
        self.* = undefined;
    }
};

/// Where the terminal worker lives for this isolation mode.
pub const TerminalWorkerHandleKind = union(enum) {
    process: TerminalWorkerProcessHandle,
    in_daemon: *DispatcherTerminalWorker,
};

/// Registry entry for one live terminal worker.
///
/// Daemon cleanup and mux routing hold these handles, not raw worker pointers,
/// so the same registry can close either an in-daemon worker or a separate
/// process-backed worker.
pub const TerminalWorkerHandle = struct {
    allocator: std.mem.Allocator,
    guid: []u8,
    kind: TerminalWorkerHandleKind,

    pub fn initOwnedProcess(allocator: std.mem.Allocator, guid: []u8, socket_path: []u8) TerminalWorkerHandle {
        return .{
            .allocator = allocator,
            .guid = guid,
            .kind = .{ .process = .{ .socket_path = socket_path } },
        };
    }

    pub fn initInDaemon(allocator: std.mem.Allocator, guid: []u8, worker: *DispatcherTerminalWorker) TerminalWorkerHandle {
        return .{
            .allocator = allocator,
            .guid = guid,
            .kind = .{ .in_daemon = worker },
        };
    }

    pub fn deinit(self: *TerminalWorkerHandle, daemon_dispatcher: ?*dispatcher.Dispatcher) void {
        self.allocator.free(self.guid);
        switch (self.kind) {
            .process => |*process| process.deinit(self.allocator),
            .in_daemon => |worker| {
                worker.deinit(daemon_dispatcher);
                self.allocator.destroy(worker);
            },
        }
        self.* = undefined;
    }

    pub fn setProcessPid(self: *TerminalWorkerHandle, pid: c.pid_t) void {
        switch (self.kind) {
            .process => |*process| process.pid = pid,
            .in_daemon => {},
        }
    }

    pub fn processSocketPath(self: *const TerminalWorkerHandle) ?[]const u8 {
        return switch (self.kind) {
            .process => |process| process.socket_path,
            .in_daemon => null,
        };
    }
};

// Dispatcher-owned terminal worker for process-mode/shared-daemon placement.
// Each task watches one edge of the worker: PTY output, PTY input drain, accept,
// visible-client input/output, pending-client input/output, and timed
// maintenance. Keeping those dependencies separate avoids broad callbacks that
// have to rediscover which fd happened to be ready.
const DispatcherTerminalWorker = struct {
    allocator: std.mem.Allocator,
    control: ?*TerminalWorkerHandle = null,
    terminal_worker: TerminalWorker,
    listen_source: WorkerAcceptSource = .{},
    session_watch: PtyOutputWatch = .{},
    pty_output_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    pty_drain_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    accept_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    visible_input_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    visible_output_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    pending_input_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    pending_output_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    timer_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),

    fn initTasks(self: *DispatcherTerminalWorker) void {
        self.pty_output_task = dispatcher.initTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerPtyOutput,
        );
        self.pty_output_task.setSourceReadiness(.any);
        self.pty_drain_task = dispatcher.initTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerPtyDrain,
        );
        self.accept_task = dispatcher.initTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerAccept,
        );
        self.visible_input_task = dispatcher.initTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerVisibleInput,
        );
        self.visible_input_task.setSourceReadiness(.any);
        self.visible_output_task = dispatcher.initTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerVisibleOutput,
        );
        self.pending_input_task = dispatcher.initTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerPendingInput,
        );
        self.pending_input_task.setSourceReadiness(.any);
        self.pending_output_task = dispatcher.initTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerPendingOutput,
        );
        self.timer_task = dispatcher.initTimerTask(
            DispatcherTerminalWorker,
            self.allocator,
            self,
            handleDispatcherTerminalWorkerTimer,
        );
    }

    fn deinit(self: *DispatcherTerminalWorker, daemon_dispatcher: ?*dispatcher.Dispatcher) void {
        if (daemon_dispatcher) |d| {
            self.pty_output_task.deinit();
            self.pty_drain_task.deinit();
            self.accept_task.deinit();
            self.visible_input_task.deinit();
            self.visible_output_task.deinit();
            self.pending_input_task.deinit();
            self.pending_output_task.deinit();
            self.timer_task.deinit();
            self.listen_source.cancel(d);
            self.session_watch.cancel(d);
        }
        closeTerminalWorker(&self.terminal_worker);
        self.* = undefined;
    }

    fn finish(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) void {
        if (self.control) |control| {
            destroyRegisteredTerminalWorker(control, daemon_dispatcher);
        } else {
            daemon_dispatcher.stop();
        }
    }

    fn connect(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !c.fd_t {
        // Attach a daemon-side endpoint to a running worker using a socketpair.
        // The worker half becomes a pending visible client until the open frame
        // proves which client/session it belongs to.
        if (!self.terminal_worker.running) return error.SessionNotFound;
        if (self.terminal_worker.pending_client.active) return error.PendingWorkerClientBusy;

        var fds: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
        var daemon_fd = core_fds.OwnedFd.init(fds[0]);
        defer daemon_fd.deinit();
        var worker_fd = core_fds.OwnedFd.init(fds[1]);
        defer worker_fd.deinit();

        try socket_transport.setCloseOnExec(daemon_fd.get());
        try socket_transport.setCloseOnExec(worker_fd.get());
        try core_fds.setNonBlocking(daemon_fd.get());
        try core_fds.setNonBlocking(worker_fd.get());

        try self.terminal_worker.pending_client.start(daemon_dispatcher, worker_fd.take());
        try self.updateWatches(daemon_dispatcher);
        return daemon_fd.take();
    }

    /// Recompute all fd and timer interests for the worker after any state
    /// change. The worker owns three independent edges: PTY, visible client, and
    /// pending handoff client; backpressure on each edge is expressed by toggling
    /// writable/readable interest here rather than blocking in handlers.
    fn updateWatches(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        if (!self.terminal_worker.running) {
            self.finish(daemon_dispatcher);
            return;
        }

        const clock = terminalWorkerPollClock(&self.terminal_worker);
        const session = &self.terminal_worker.session;
        if (session.alive and session.process.hasOpenPty()) {
            try self.ensurePtyOutputWatch(.{
                .daemon_dispatcher = daemon_dispatcher,
                .watch = &self.session_watch,
                .fd = session.process.pty_fd,
            });
        } else {
            self.session_watch.cancel(daemon_dispatcher);
        }

        try self.refreshPtyOutputTask(daemon_dispatcher);
        try self.refreshPtyDrainTask(daemon_dispatcher);
        try self.refreshAcceptTask(daemon_dispatcher);
        try self.refreshVisibleClientTasks(daemon_dispatcher);
        try self.refreshPendingClientTasks(daemon_dispatcher);
        try self.updateTimer(daemon_dispatcher, clock);
    }

    const EnsureAcceptSourceOptions = struct {
        daemon_dispatcher: *dispatcher.Dispatcher,
        source: *WorkerAcceptSource,
        fd: c.fd_t,
        token: u64 = 0,
    };

    fn ensureAcceptSource(self: *DispatcherTerminalWorker, options: EnsureAcceptSourceOptions) !void {
        _ = self;
        // Worker fds can change when clients reconnect. Reuse an existing source
        // only while it still points at the same fd; otherwise cancel and
        // register a fresh dispatcher slot.
        const daemon_dispatcher = options.daemon_dispatcher;
        const source = options.source;
        const fd = options.fd;
        if (source.active() and (source.fd != fd or source.token != options.token)) {
            source.cancel(daemon_dispatcher);
        }
        if (!source.active()) {
            source.accept_source = try daemon_dispatcher.acceptSource(fd);
            source.fd = fd;
            source.token = options.token;
        }
    }

    const EnsurePtyOutputWatchOptions = struct {
        daemon_dispatcher: *dispatcher.Dispatcher,
        watch: *PtyOutputWatch,
        fd: c.fd_t,
    };

    fn ensurePtyOutputWatch(self: *DispatcherTerminalWorker, options: EnsurePtyOutputWatchOptions) !void {
        _ = self;
        const daemon_dispatcher = options.daemon_dispatcher;
        const watch = options.watch;
        const fd = options.fd;
        if (watch.active() and watch.fd != fd) {
            watch.cancel(daemon_dispatcher);
        }
        if (!watch.active()) {
            watch.source = try daemon_dispatcher.byteSourceWithOptions(.{
                .fd = fd,
                .capacity = pty_output_source_bytes,
                .read_options = .{ .eio_is_eof = true },
            });
            watch.fd = fd;
        }
    }

    fn refreshPtyOutputTask(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.pty_output_task.clearSources();
        self.pty_output_task.clearSinks();
        if (self.session_watch.active()) {
            const session = &self.terminal_worker.session;
            if (session.pty_sink.isInitialized()) try self.pty_output_task.requireSinkCapacity(session.pty_sink);
            try self.pty_output_task.requireSource(self.session_watch.source);
            try self.pty_output_task.schedule(daemon_dispatcher);
        } else {
            self.pty_output_task.cancel();
        }
    }

    fn refreshPtyDrainTask(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.pty_drain_task.clearSources();
        self.pty_drain_task.clearSinks();
        const session = &self.terminal_worker.session;
        if (session.alive and session.hasPendingPtyInput()) {
            try self.pty_drain_task.requireSinkDrain(session.pty_sink);
            try self.pty_drain_task.schedule(daemon_dispatcher);
        } else {
            self.pty_drain_task.cancel();
        }
    }

    fn refreshAcceptTask(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.accept_task.clearSources();
        self.accept_task.clearSinks();
        if (self.listen_source.active()) {
            try self.accept_task.requireSource(self.listen_source.accept_source);
            try self.accept_task.schedule(daemon_dispatcher);
        } else {
            self.accept_task.cancel();
        }
    }

    fn refreshVisibleClientTasks(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        try self.refreshVisibleInputTask(daemon_dispatcher);
        try self.refreshVisibleOutputTask(daemon_dispatcher);
    }

    fn refreshVisibleInputTask(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.visible_input_task.clearSources();
        self.visible_input_task.clearSinks();
        const visible_client = &self.terminal_worker.visible_client;
        if (visible_client.active and !visible_client.close_after_flush) {
            try self.visible_input_task.requireSinkCapacity(visible_client.sink);
            try self.visible_input_task.requireSource(visible_client.source);
            try self.visible_input_task.schedule(daemon_dispatcher);
        } else {
            self.visible_input_task.cancel();
        }
    }

    fn refreshVisibleOutputTask(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.visible_output_task.clearSources();
        self.visible_output_task.clearSinks();
        const visible_client = &self.terminal_worker.visible_client;
        if (visible_client.active and (visible_client.close_after_flush or visible_client.hasPendingWrite())) {
            try self.visible_output_task.requireSinkDrain(visible_client.sink);
            try self.visible_output_task.schedule(daemon_dispatcher);
        } else {
            self.visible_output_task.cancel();
        }
    }

    fn refreshPendingClientTasks(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        try self.refreshPendingInputTask(daemon_dispatcher);
        try self.refreshPendingOutputTask(daemon_dispatcher);
    }

    fn refreshPendingInputTask(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.pending_input_task.clearSources();
        self.pending_input_task.clearSinks();
        const pending_client = &self.terminal_worker.pending_client;
        if (pending_client.active and !pending_client.close_after_flush) {
            try self.pending_input_task.requireSinkCapacity(pending_client.sink);
            try self.pending_input_task.requireSource(pending_client.source);
            try self.pending_input_task.schedule(daemon_dispatcher);
        } else {
            self.pending_input_task.cancel();
        }
    }

    fn refreshPendingOutputTask(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher) !void {
        self.pending_output_task.clearSources();
        self.pending_output_task.clearSinks();
        const pending_client = &self.terminal_worker.pending_client;
        if (pending_client.active and (pending_client.close_after_flush or pending_client.hasPendingWrite())) {
            try self.pending_output_task.requireSinkDrain(pending_client.sink);
            try self.pending_output_task.schedule(daemon_dispatcher);
        } else {
            self.pending_output_task.cancel();
        }
    }

    fn updateTimer(
        self: *DispatcherTerminalWorker,
        daemon_dispatcher: *dispatcher.Dispatcher,
        clock: terminal_worker_lifecycle.PollClock,
    ) !void {
        const timeout_ms = terminalWorkerPollTimeoutMs(&self.terminal_worker, clock);
        if (timeout_ms < 0) {
            self.timer_task.cancel();
            return;
        }
        self.timer_task.setTimerAfter(daemon_dispatcher, @intCast(timeout_ms));
        try self.timer_task.schedule(daemon_dispatcher);
    }

    fn runMaintenance(self: *DispatcherTerminalWorker) void {
        runTerminalWorkerMaintenance(&self.terminal_worker);
        const waiting_for_initial_process_client = self.listen_source.active() and !self.terminal_worker.started_session;
        if (!waiting_for_initial_process_client and
            !self.terminal_worker.started_session and
            !self.terminal_worker.pending_client.active and
            !self.terminal_worker.visible_client.active and
            !self.terminal_worker.session.alive)
        {
            self.terminal_worker.running = false;
        }
    }

    fn sourceListenFd(self: *DispatcherTerminalWorker, daemon_dispatcher: *dispatcher.Dispatcher, listen_fd: c.fd_t) !void {
        try self.ensureAcceptSource(.{
            .daemon_dispatcher = daemon_dispatcher,
            .source = &self.listen_source,
            .fd = listen_fd,
        });
    }
};

// PROCESS_GLOBAL_REGISTRY: the local daemon tracks process-isolated terminal
// workers here so shutdown and cleanup can see whether useful remote work still
// exists. The daemon is single-threaded; mutations happen from dispatcher-owned
// callbacks.
var terminal_worker_handles: std.ArrayList(*TerminalWorkerHandle) = .empty;
const ExitInfo = remote_process.ExitInfo;

const terminal_worker_requests = @import("terminal_worker_requests.zig");
const SessionEnvironment = terminal_worker_requests.SessionEnvironment;
const VisibleClientOpenRequest = terminal_worker_requests.VisibleClientOpenRequest;
const RepaintRequest = terminal_worker_requests.RepaintRequest;
const ResizePayload = terminal_worker_requests.ResizePayload;
const readSessionCreateRequest = terminal_worker_requests.readSessionCreateRequest;
const resizePayloadFromMessage = terminal_worker_requests.resizePayloadFromMessage;
const visibleClientOpenRequestFromOpen = terminal_worker_requests.visibleClientOpenRequestFromOpen;
const repaintRequestFromMessage = terminal_worker_requests.repaintRequestFromMessage;

pub fn startTerminalWorkerInDaemon(
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    session_guid: []const u8,
) !*TerminalWorkerHandle {
    // Start a terminal worker hosted in the daemon process. The handle is the
    // daemon's registry entry; the worker state machine itself owns PTY IO and
    // visible-client handoff.
    const guid = try guid_ref.canonicalSessionGuid(allocator, session_guid);
    errdefer allocator.free(guid);

    const control = try allocator.create(TerminalWorkerHandle);
    errdefer allocator.destroy(control);
    const worker = try allocator.create(DispatcherTerminalWorker);
    errdefer allocator.destroy(worker);

    control.* = TerminalWorkerHandle.initInDaemon(allocator, guid, worker);
    errdefer control.deinit(daemon_dispatcher);

    worker.* = .{
        .allocator = allocator,
        .control = control,
        .terminal_worker = .{ .fixed_session_id = guid },
    };
    worker.initTasks();

    try registerTerminalWorker(control);
    return control;
}

pub fn runTerminalWorkerLoop(blocking: core_blocking.Blocking, session_guid: []const u8, listen_fd: c.fd_t) !void {
    var worker = DispatcherTerminalWorker{
        .allocator = app_allocator.allocator(),
        .terminal_worker = .{
            .fixed_session_id = session_guid,
        },
    };
    worker.initTasks();
    // process-isolated terminal worker. When isolation mode
    // puts the terminal worker outside sesshd, the process Dispatcher owns the
    // worker listen socket, PTY, and visible-client connection.
    const worker_dispatcher = dispatcher.get();
    defer worker.deinit(worker_dispatcher);

    try worker.sourceListenFd(worker_dispatcher, listen_fd);
    try worker.updateWatches(worker_dispatcher);
    try blocking.runLoop();
}

fn connectTerminalWorkerHandle(allocator: std.mem.Allocator, guid: []const u8) !c.fd_t {
    const canonical = try guid_ref.canonicalSessionGuid(allocator, guid);
    defer allocator.free(canonical);

    const control = lookupTerminalWorker(canonical) orelse return error.SessionNotFound;
    return connectTerminalWorkerHandleSocket(control) catch |err| switch (err) {
        error.SocketPathMissing, error.ConnectFailed => {
            forgetTerminalWorker(canonical);
            return error.SessionNotFound;
        },
        else => return err,
    };
}

pub fn connectTerminalWorker(
    allocator: std.mem.Allocator,
    daemon_dispatcher: ?*dispatcher.Dispatcher,
    guid: []const u8,
) !c.fd_t {
    const canonical = try guid_ref.canonicalSessionGuid(allocator, guid);
    defer allocator.free(canonical);

    const control = lookupTerminalWorker(canonical) orelse return error.SessionNotFound;
    return connectTerminalWorkerControl(control, daemon_dispatcher) catch |err| switch (err) {
        error.SocketPathMissing, error.ConnectFailed => {
            forgetTerminalWorker(canonical);
            return error.SessionNotFound;
        },
        else => return err,
    };
}

pub fn connectStartedTerminalWorker(
    control: *TerminalWorkerHandle,
    daemon_dispatcher: ?*dispatcher.Dispatcher,
) !c.fd_t {
    return connectTerminalWorkerControl(control, daemon_dispatcher) catch |err| switch (err) {
        error.SocketPathMissing, error.ConnectFailed => {
            forgetTerminalWorker(control.guid);
            return error.SessionNotFound;
        },
        else => return err,
    };
}

pub fn destroyInDaemonTerminalWorker(control: *TerminalWorkerHandle, daemon_dispatcher: *dispatcher.Dispatcher) void {
    switch (control.kind) {
        .in_daemon => destroyRegisteredTerminalWorker(control, daemon_dispatcher),
        .process => {},
    }
}

fn connectTerminalWorkerHandleSocket(control: *const TerminalWorkerHandle) !c.fd_t {
    return switch (control.kind) {
        .process => |process| socket_transport.connectSocket(process.socket_path),
        .in_daemon => error.MissingDispatcher,
    };
}

fn connectTerminalWorkerControl(
    control: *TerminalWorkerHandle,
    daemon_dispatcher: ?*dispatcher.Dispatcher,
) !c.fd_t {
    return switch (control.kind) {
        .process => connectTerminalWorkerHandleSocket(control),
        .in_daemon => |worker| worker.connect(daemon_dispatcher orelse return error.MissingDispatcher),
    };
}

pub fn requestTerminalWorkerCleanup(
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    guid: []const u8,
) !void {
    var fd = core_fds.OwnedFd.init(try connectTerminalWorker(allocator, daemon_dispatcher, guid));
    errdefer fd.deinit();
    try queueTerminalWorkerHangupAndClose(allocator, daemon_dispatcher, fd.get());
    _ = fd.take();
}

fn queueTerminalWorkerHangupAndClose(
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    fd: c.fd_t,
) !void {
    const payload = try protocol.encodeClientRemoteItemPayload(
        allocator,
        protocol.clientRemoteItem(.{
            .terminal_emulator = .{ .payload = .{ .session_hangup_request = .{} } },
        }),
    );
    defer allocator.free(payload);
    try one_shot_frame_writer.registerFrameAndClose(.{
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .fd = fd,
        .message_type = .client_remote_item,
        .payload = payload,
    });
}

test "terminal worker cleanup sends hangup through foreground frame writer" {
    const protocol_test_helpers = @import("../protocol/test_helpers.zig");
    var fds = try protocol_test_helpers.socketPairForTest();
    defer {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
    }

    var d = try dispatcher.Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    try queueTerminalWorkerHangupAndClose(std.testing.allocator, &d, fds[0]);
    _ = try d.loopForBlocking();
    fds[0] = -1;
    var frame = try protocol_test_helpers.readFrameForTest(std.testing.allocator, fds[1]);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(protocol.MessageType.client_remote_item, frame.message_type);
    var item = try protocol.decodeClientRemoteTerminalEmulatorItemFrame(std.testing.allocator, &frame);
    defer item.deinit(std.testing.allocator);
    try std.testing.expectEqual(protocol.TerminalEmulatorPayload{ .session_hangup_request = .{} }, item.payload.?);
}

pub fn registerTerminalWorker(control: *TerminalWorkerHandle) !void {
    for (terminal_worker_handles.items) |existing| {
        if (std.mem.eql(u8, existing.guid, control.guid)) return error.SessionExists;
    }
    try terminal_worker_handles.append(app_allocator.allocator(), control);
}

pub fn unregisterTerminalWorker(control: *TerminalWorkerHandle) void {
    for (terminal_worker_handles.items, 0..) |existing, index| {
        if (existing == control) {
            _ = terminal_worker_handles.orderedRemove(index);
            return;
        }
    }
}

fn forgetTerminalWorker(guid: []const u8) void {
    for (terminal_worker_handles.items, 0..) |control, index| {
        if (std.mem.eql(u8, control.guid, guid)) {
            const process = switch (control.kind) {
                .process => |process_value| process_value,
                .in_daemon => return,
            };
            _ = terminal_worker_handles.orderedRemove(index);
            _ = remote_process.reapPid(process.pid);
            const allocator = control.allocator;
            control.deinit(null);
            allocator.destroy(control);
            return;
        }
    }
}

pub fn activeTerminalWorkerHandleCount() usize {
    pruneExitedTerminalWorkers();
    return terminal_worker_handles.items.len;
}

fn lookupTerminalWorker(guid: []const u8) ?*TerminalWorkerHandle {
    for (terminal_worker_handles.items) |control| {
        if (std.mem.eql(u8, control.guid, guid)) return control;
    }
    return null;
}

fn pruneExitedTerminalWorkers() void {
    var index: usize = 0;
    while (index < terminal_worker_handles.items.len) {
        const control = terminal_worker_handles.items[index];
        if (terminalWorkerIsExited(control)) {
            _ = terminal_worker_handles.orderedRemove(index);
            const allocator = control.allocator;
            control.deinit(null);
            allocator.destroy(control);
            continue;
        }
        index += 1;
    }
}

fn terminalWorkerIsExited(control: *const TerminalWorkerHandle) bool {
    return switch (control.kind) {
        .process => |process| remote_process.reapPid(process.pid),
        // In-daemon workers own dispatcher watches. Their dispatcher callback
        // destroys them when the worker completes; pruning here has no
        // dispatcher to cancel those watches safely.
        .in_daemon => false,
    };
}

fn destroyRegisteredTerminalWorker(control: *TerminalWorkerHandle, daemon_dispatcher: *dispatcher.Dispatcher) void {
    unregisterTerminalWorker(control);
    const allocator = control.allocator;
    control.deinit(daemon_dispatcher);
    allocator.destroy(control);
}

const PtyOutputWatch = struct {
    source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    fd: c.fd_t = -1,

    fn cancel(self: *PtyOutputWatch, daemon_dispatcher: *dispatcher.Dispatcher) void {
        _ = daemon_dispatcher;
        self.source.deinit();
        self.* = .{};
    }

    fn active(self: *const PtyOutputWatch) bool {
        return self.source.isInitialized();
    }
};

// Terminal-worker callbacks all have the same shape: run maintenance, handle one
// specific readiness edge, then recompute watches because the edge may transfer
// ownership, close a client, or queue output.
fn beginDispatcherTerminalWorkerEvent(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
) bool {
    worker.runMaintenance();
    if (!worker.terminal_worker.running) {
        worker.finish(daemon_dispatcher);
        return false;
    }
    return true;
}

fn finishDispatcherTerminalWorkerEvent(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !dispatch_io.DispatchTaskStatus {
    worker.runMaintenance();
    if (!worker.terminal_worker.running) {
        worker.finish(daemon_dispatcher);
        return .done;
    }
    try worker.updateWatches(daemon_dispatcher);
    return .reschedule;
}

fn handleDispatcherTerminalWorkerPtyOutput(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;

    const terminal_worker = &worker.terminal_worker;
    const session = &terminal_worker.session;
    const source = worker.session_watch.source;
    if (session.alive) {
        var saw_bytes = false;
        while (!source.eof() and source.available()) {
            const bytes = source.readBytes();
            if (bytes.len == 0) continue;
            feedSessionPtyBytes(terminal_worker, bytes) catch {
                endSessionFromPtyClose(terminal_worker);
                return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
            };
            saw_bytes = true;
            if (!session.alive) return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
        }
        if (saw_bytes) {
            const now_ms = terminalWorkerMonotonicMs(terminal_worker);
            if (!shouldDeferSynchronizedOutput(terminal_worker, now_ms)) {
                broadcastSessionPatch(terminal_worker);
                if (session.alive) {
                    session.clearPendingPlainOutput();
                    if (session.synchronized_output_since_ms != 0) {
                        session.synchronized_output_since_ms = now_ms;
                    }
                }
            }
        }
        if (session.alive and source.eof()) {
            endSessionFromPtyEof(terminal_worker);
            return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
        }
    }
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn handleDispatcherTerminalWorkerPtyDrain(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;
    const session = &worker.terminal_worker.session;
    if (session.alive and session.pty_sink.isInitialized() and session.pty_sink.sinkError() != null) {
        endSessionFromPtyClose(&worker.terminal_worker);
    }
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn handleDispatcherTerminalWorkerAccept(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;
    if (try worker.listen_source.accept()) |client_fd| {
        var owned_client_fd = core_fds.OwnedFd.init(client_fd);
        defer owned_client_fd.deinit();
        socket_transport.setCloseOnExec(owned_client_fd.get()) catch return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
        core_fds.setNonBlocking(owned_client_fd.get()) catch return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
        if (!worker.terminal_worker.pending_client.active) {
            worker.terminal_worker.pending_client.start(daemon_dispatcher, owned_client_fd.get()) catch return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
            _ = owned_client_fd.take();
        }
    }
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn handleDispatcherTerminalWorkerVisibleInput(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;
    const terminal_worker = &worker.terminal_worker;
    const visible_client = &terminal_worker.visible_client;
    if (visible_client.active) {
        const session = &terminal_worker.session;
        if (!session.alive or visible_client.eof()) {
            disconnectVisibleClient(terminal_worker);
        } else {
            var frame = (visible_client.readFrame() catch {
                disconnectVisibleClient(terminal_worker);
                return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
            });
            defer frame.deinit(app_allocator.allocator());

            switch (frame.message_type) {
                .client_remote, .client_remote_item => {
                    var item = protocol.decodeClientRemoteTerminalEmulatorItemFrame(app_allocator.allocator(), &frame) catch {
                        disconnectVisibleClient(terminal_worker);
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                    defer item.deinit(app_allocator.allocator());
                    const item_payload = item.payload orelse {
                        disconnectVisibleClient(terminal_worker);
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                    switch (item_payload) {
                        .input => |input| handleInputFrame(terminal_worker, input),
                        .resize => |resize| handleResizeFrame(terminal_worker, resize),
                        .repaint_request => |repaint| handleRepaintFrame(terminal_worker, repaint),
                        .session_hangup_request => requestSessionPtyHangup(terminal_worker),
                        else => {
                            queueVisibleClientProtocolError(visible_client, "unexpected visible-client terminal item") catch {
                                disconnectVisibleClient(terminal_worker);
                                return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                            };
                            closeVisibleClientAfterFlush(terminal_worker);
                        },
                    }
                },
                .daemon_tunnel => {
                    const control = protocol.decodeTransportControlFrame(app_allocator.allocator(), frame.message_type, frame.payload) catch {
                        disconnectVisibleClient(terminal_worker);
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                    if (control) |transport_control| {
                        handleVisibleClientTransportControl(visible_client, transport_control) catch {
                            disconnectVisibleClient(terminal_worker);
                            return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                        };
                    }
                },
                else => {
                    queueVisibleClientProtocolError(visible_client, "unexpected session-ready message") catch {
                        disconnectVisibleClient(terminal_worker);
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                    closeVisibleClientAfterFlush(terminal_worker);
                },
            }
        }
    }
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn handleDispatcherTerminalWorkerVisibleOutput(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;
    flushVisibleClientOutput(&worker.terminal_worker);
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn handleDispatcherTerminalWorkerPendingInput(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;
    const terminal_worker = &worker.terminal_worker;
    const pending_client = &terminal_worker.pending_client;
    if (pending_client.active and !pending_client.close_after_flush) {
        if (pending_client.eof()) {
            pending_client.close();
        } else {
            var frame = (pending_client.readFrame() catch |err| {
                logPendingWorkerClientError(err);
                pending_client.close();
                return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
            });
            defer frame.deinit(app_allocator.allocator());

            var decoded = terminal_worker_protocol.decodePendingClientFrame(app_allocator.allocator(), &frame) catch |err| {
                logPendingWorkerClientError(err);
                pending_client.close();
                return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
            };
            defer decoded.deinit(app_allocator.allocator());

            var frame_result: PendingWorkerFrameResult = .continue_reading;
            switch (decoded) {
                .continue_reading => {},
                .transport_control => |control| switch (control) {
                    .ping => pending_client.writeDaemonTunnelPayload(.{ .pong = .{} }) catch |err| {
                        logPendingWorkerClientError(err);
                        pending_client.close();
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    },
                    .pong => {},
                },
                .terminal_open => |open| {
                    frame_result = openPendingWorkerClient(terminal_worker, pending_client, open) catch |err| {
                        logPendingWorkerClientError(err);
                        pending_client.close();
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                },
                .terminal_item => |*item| {
                    if (item.payload == null) {
                        sendProtocolError(pending_client, "unexpected empty terminal stream item") catch |err| {
                            logPendingWorkerClientError(err);
                            pending_client.close();
                            return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                        };
                        frame_result = .close;
                    } else {
                        switch (terminal_worker_protocol.classifyFirstTerminalItem(item)) {
                            .session_hangup_request => {
                                requestSessionPtyHangup(terminal_worker);
                                frame_result = .close;
                            },
                            .unexpected => {
                                sendProtocolError(pending_client, "unexpected first terminal stream item") catch |err| {
                                    logPendingWorkerClientError(err);
                                    pending_client.close();
                                    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                                };
                                frame_result = .close;
                            },
                        }
                    }
                },
                .unexpected_empty_terminal_item => {
                    sendProtocolError(pending_client, "unexpected empty terminal stream item") catch |err| {
                        logPendingWorkerClientError(err);
                        pending_client.close();
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                    frame_result = .close;
                },
                .unexpected_first_terminal_item => {
                    sendProtocolError(pending_client, "unexpected first terminal stream item") catch |err| {
                        logPendingWorkerClientError(err);
                        pending_client.close();
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                    frame_result = .close;
                },
                .unexpected_first_action => {
                    sendProtocolError(pending_client, "unexpected first action") catch |err| {
                        logPendingWorkerClientError(err);
                        pending_client.close();
                        return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
                    };
                    frame_result = .close;
                },
            }
            switch (frame_result) {
                .continue_reading, .transferred_to_visible_client => {},
                .close => if (!pending_client.hasPendingWrite()) pending_client.close(),
            }
        }
    }
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn handleDispatcherTerminalWorkerPendingOutput(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;
    const pending_client = &worker.terminal_worker.pending_client;
    if (pending_client.active) {
        if (pending_client.sink.sinkError() != null or (!pending_client.hasPendingWrite() and pending_client.close_after_flush)) {
            pending_client.close();
        }
    }
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn handleDispatcherTerminalWorkerTimer(
    worker: *DispatcherTerminalWorker,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
    _: dispatcher.TimerEvent,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    if (!beginDispatcherTerminalWorkerEvent(worker, daemon_dispatcher)) return .done;
    return finishDispatcherTerminalWorkerEvent(worker, daemon_dispatcher);
}

fn runTerminalWorkerMaintenance(terminal_worker: *TerminalWorker) void {
    const now_ms = terminalWorkerMonotonicMs(terminal_worker);
    const now_unix_ms = nowUnixMs();
    flushExpiredSynchronizedOutputSessions(terminal_worker, now_ms);
    if (!reapPtyHangupSessionIfExited(terminal_worker) and
        !reapPtyEofSessionIfExited(terminal_worker, now_ms, now_unix_ms))
    {
        _ = endReapedSessions(terminal_worker, now_unix_ms);
    }
    stopTerminalWorkerIfComplete(terminal_worker);
}

fn terminalWorkerMonotonicMs(terminal_worker: *TerminalWorker) i64 {
    if (terminal_worker.monotonic_clock == null) {
        terminal_worker.monotonic_clock = NonSuspendingTimer.start() catch return std.time.milliTimestamp();
    }
    return if (terminal_worker.monotonic_clock) |*timer|
        @intCast(timer.read() / std.time.ns_per_ms)
    else
        std.time.milliTimestamp();
}

fn terminalWorkerPollClock(terminal_worker: *TerminalWorker) terminal_worker_lifecycle.PollClock {
    return .{
        .monotonic_ms = terminalWorkerMonotonicMs(terminal_worker),
        .unix_ms = nowUnixMs(),
    };
}

fn terminalWorkerPollTimeoutMs(terminal_worker: *const TerminalWorker, clock: terminal_worker_lifecycle.PollClock) i32 {
    return terminal_worker_lifecycle.pollTimeoutMs(.{
        .session = &terminal_worker.session,
        .clock = clock,
        .timing = terminal_worker_poll_timing,
    });
}

fn endReapedSessions(terminal_worker: *TerminalWorker, now_unix_ms: u64) bool {
    const session = &terminal_worker.session;
    if (!terminal_worker_lifecycle.shouldReapDisconnected(session, now_unix_ms)) return false;
    endSession(terminal_worker, 3, .{ .ended_at_unix_ms = now_unix_ms });
    return true;
}

fn flushExpiredSynchronizedOutputSessions(terminal_worker: *TerminalWorker, now_ms: i64) void {
    const session = &terminal_worker.session;
    if (!session.alive or session.synchronized_output_since_ms == 0) return;
    if (now_ms - session.synchronized_output_since_ms < synchronized_output_max_hold_ms) return;
    broadcastSessionPatch(terminal_worker);
    if (session.alive) {
        session.clearPendingPlainOutput();
        session.synchronized_output_since_ms = now_ms;
    }
}

fn logPendingWorkerClientError(err: anyerror) void {
    daemon_log.infof(app_allocator.allocator(), "terminal worker client error: {t}", .{err});
}

const PendingWorkerFrameResult = enum {
    continue_reading,
    close,
    transferred_to_visible_client,
};

// Resolve an open request into either an attach to the worker's existing session
// or creation of the single PTY session this worker will own for its lifetime.
fn openPendingWorkerClient(
    terminal_worker: *TerminalWorker,
    pending_client: *PendingWorkerClient,
    open: pb.TerminalEmulatorItem.Open,
) !PendingWorkerFrameResult {
    if (open.create == null) {
        var request = try visibleClientOpenRequestFromOpen(open);
        defer request.deinit();
        if (request.session_guid.len == 0) return error.MissingSessionGuid;
        const session = findSession(terminal_worker, request.session_guid);
        const resolved_session = session orelse {
            try sendSessionNotFound(pending_client);
            return .close;
        };
        updateSessionSize(resolved_session, request.resize.size);
        return try connectPendingWorkerClient(.{
            .terminal_worker = terminal_worker,
            .pending_client = pending_client,
            .resize = request.resize,
            .capture_tty_transcript = request.capture_tty_transcript,
        });
    }

    const open_payload = try protocol.encodePayload(app_allocator.allocator(), open);
    defer app_allocator.allocator().free(open_payload);
    var request = readSessionCreateRequest(open_payload) catch {
        try sendProtocolError(pending_client, "invalid terminal stream open payload");
        return .close;
    };
    defer request.deinit();
    _ = try createSession(terminal_worker, .{
        .size = request.resize.size,
        .scrollback_row_count = request.scrollback_row_count,
        .environment = request.environment,
        .query_default_colors = request.query_default_colors,
        .session_guid = request.session_guid,
        .command_argv = request.command_argv,
        .shell_command = request.shell_command,
        .tty_settings = request.tty_settings,
        .reap_ms = request.reap_ms,
    });
    return try connectPendingWorkerClient(.{
        .terminal_worker = terminal_worker,
        .pending_client = pending_client,
        .resize = request.resize,
        .capture_tty_transcript = request.capture_tty_transcript,
    });
}

const ConnectPendingWorkerClientOptions = struct {
    terminal_worker: *TerminalWorker,
    pending_client: *PendingWorkerClient,
    resize: ResizePayload,
    capture_tty_transcript: bool,
};

fn connectPendingWorkerClient(options: ConnectPendingWorkerClientOptions) !PendingWorkerFrameResult {
    const terminal_worker = options.terminal_worker;
    const pending_client = options.pending_client;

    var fd = core_fds.OwnedFd.init(pending_client.takeFd());
    defer fd.deinit();
    pending_client.close();
    try connectVisibleClient(.{
        .terminal_worker = terminal_worker,
        .client_fd = fd.get(),
        .resize = options.resize,
        .capture_tty_transcript = options.capture_tty_transcript,
    });
    _ = fd.take();
    return .transferred_to_visible_client;
}

fn sendError(pending_client: *PendingWorkerClient, info: protocol.ErrorInfo) !void {
    try pending_client.queueError(info);
    pending_client.close_after_flush = true;
}

fn sendProtocolError(pending_client: *PendingWorkerClient, message: []const u8) !void {
    try pending_client.queueProtocolError(message);
    pending_client.close_after_flush = true;
}

fn sendSessionNotFound(pending_client: *PendingWorkerClient) !void {
    try pending_client.queueSessionNotFound();
    pending_client.close_after_flush = true;
}

fn flushVisibleClientOutput(terminal_worker: *TerminalWorker) void {
    const visible_client = &terminal_worker.visible_client;
    if (!visible_client.active) return;
    if (visible_client.sink.sinkError() != null) {
        disconnectVisibleClient(terminal_worker);
        return;
    }

    if (!visible_client.hasPendingWrite() and visible_client.close_after_flush) {
        disconnectVisibleClient(terminal_worker);
    }
}

fn queueTtyTranscriptChunkForSession(
    terminal_worker: *TerminalWorker,
    stream: pb.TerminalEmulatorItem.TtyTranscriptChunk.Stream,
    bytes: []const u8,
) void {
    if (bytes.len == 0) return;
    const visible_client = &terminal_worker.visible_client;
    if (!visible_client.active) return;
    if (visible_client.close_after_flush or !visible_client.capture_tty_transcript) return;
    terminal_worker_render.queueTtyTranscriptChunk(visible_client, stream, bytes) catch {
        disconnectVisibleClient(terminal_worker);
    };
}
fn updateSessionSize(session: *Session, size: WindowSize) void {
    const resized = !session.size.eql(size);
    session.size = size;
    if (session.terminal_model) |model| {
        model.resize(size) catch {};
        if (resized) terminal_worker_render.advanceScrollbackEpoch(session);
    }
    session.process.setPtySize(size);
}

const SessionCreateSpec = struct {
    size: WindowSize,
    scrollback_row_count: u32,
    environment: SessionEnvironment,
    query_default_colors: vt.DefaultColors,
    session_guid: []const u8,
    command_argv: []const []const u8,
    shell_command: ?[]const u8,
    tty_settings: ?tty_settings.Settings,
    reap_ms: u64,
};

// Create the worker's one PTY-backed terminal session. The terminal model must
// be initialized before spawning so the first visible client can receive a
// coherent snapshot as soon as the process starts producing output.
fn createSession(
    terminal_worker: *TerminalWorker,
    spec: SessionCreateSpec,
) !*Session {
    if (terminal_worker.started_session or terminal_worker.session.alive or terminal_worker.visible_client.active) return error.TooManySessions;

    const terminal_model = try vt.SessionTerminal.create(.{
        .allocator = app_allocator.allocator(),
        .size = spec.size,
        .scrollback_rows = spec.scrollback_row_count,
        .query_default_colors = spec.query_default_colors,
    });
    errdefer terminal_model.destroy();

    if (!guid_ref.isValidSessionGuid(spec.session_guid)) return error.InvalidSessionGuid;
    const session_guid_z = try app_allocator.allocator().dupeZ(u8, spec.session_guid);
    defer app_allocator.allocator().free(session_guid_z);

    const process = try remote_process.Process.spawn(app_allocator.allocator(), .{
        .size = spec.size,
        .shell = spec.environment.shell,
        .command_argv = spec.command_argv,
        .shell_command = spec.shell_command,
        .environment = spec.environment.entries.items,
        .session_guid = session_guid_z,
        .add_sessh_path_to_env = true,
        .tty_settings = spec.tty_settings,
    });
    errdefer {
        var close_process = process;
        close_process.closePty();
    }
    var pty_sink = try dispatcher.get().byteSink(.{
        .allocator = app_allocator.allocator(),
        .fd = process.pty_fd,
        .max_pending_bytes = terminal_worker_state.max_pty_input_queue_bytes,
        .low_watermark = terminal_worker_state.max_pty_input_queue_bytes / 4,
    });
    errdefer pty_sink.deinit();

    const session = &terminal_worker.session;
    session.* = Session{
        .process = process,
        .pty_sink = pty_sink,
        .terminal_model = terminal_model,
        .size = spec.size,
        .scrollback_row_count = spec.scrollback_row_count,
        .reap_ms = spec.reap_ms,
        .alive = true,
    };
    pty_sink = dispatcher.ByteSink.uninitialized();
    try session.setId(spec.session_guid);
    terminal_worker.started_session = true;
    return session;
}

const ConnectVisibleClientOptions = struct {
    terminal_worker: *TerminalWorker,
    client_fd: c.fd_t,
    resize: ResizePayload,
    capture_tty_transcript: bool,
};

// Promote a pending client fd into the active visible client. This sends
// session-ready plus either an initial snapshot or the requested repaint before
// enabling normal bidirectional traffic.
fn connectVisibleClient(options: ConnectVisibleClientOptions) !void {
    const terminal_worker = options.terminal_worker;
    const client_fd = options.client_fd;
    const resize = options.resize;
    const capture_tty_transcript = options.capture_tty_transcript;

    const session = &terminal_worker.session;
    disconnectVisibleClient(terminal_worker);
    try core_fds.setNonBlocking(client_fd);
    terminal_worker.visible_client_generation +%= 1;
    if (terminal_worker.visible_client_generation == 0) terminal_worker.visible_client_generation = 1;

    const visible_client = &terminal_worker.visible_client;
    const daemon_dispatcher = dispatcher.get();
    var source = try daemon_dispatcher.frameSource(client_fd);
    errdefer source.deinit();
    var sink = try daemon_dispatcher.frameSink(.{ .allocator = app_allocator.allocator(), .fd = client_fd });
    errdefer sink.deinit();
    visible_client.* = .{
        .fd = client_fd,
        .generation = terminal_worker.visible_client_generation,
        .size = resize.size,
        .connected_at_unix_ms = nowUnixMs(),
        .active = true,
        .source = source,
        .sink = sink,
        .capture_tty_transcript = capture_tty_transcript,
    };
    source = dispatcher.FrameSource.uninitialized();
    sink = dispatcher.FrameSink.uninitialized();
    visible_client.presentation.setViewportOffset(resize.viewport_offset);
    errdefer {
        visible_client.source.deinit();
        visible_client.sink.deinit();
        visible_client.* = VisibleClient{};
    }
    try terminal_worker_render.sendSessionReady(visible_client, session);
    const draw_emitter = terminal_worker_render.DrawEmitter.init(visible_client, session);
    if (resize.repaint_request) |request| {
        try draw_emitter.emitRepaintSnapshot(request);
    } else {
        try draw_emitter.emitSessionSnapshot();
    }
    refreshVisibleClientConnectionState(terminal_worker);
    flushVisibleClientOutput(terminal_worker);
}

fn updateSynchronizedOutputState(terminal_worker: *TerminalWorker, now_ms: i64) bool {
    const session = &terminal_worker.session;
    const model = session.terminal_model orelse {
        session.synchronized_output_since_ms = 0;
        return false;
    };
    if (!model.synchronizedOutputActive()) {
        session.synchronized_output_since_ms = 0;
        return false;
    }
    if (session.synchronized_output_since_ms == 0) {
        session.synchronized_output_since_ms = now_ms;
    }
    return true;
}

fn shouldDeferSynchronizedOutput(terminal_worker: *TerminalWorker, now_ms: i64) bool {
    const session = &terminal_worker.session;
    if (!updateSynchronizedOutputState(terminal_worker, now_ms)) return false;
    return now_ms - session.synchronized_output_since_ms < synchronized_output_max_hold_ms;
}

fn feedSessionPtyBytes(terminal_worker: *TerminalWorker, bytes: []const u8) !void {
    if (!terminal_worker.session.alive) return error.SessionEndedDuringPtyDrain;

    try feedSessionOutputBytes(terminal_worker, bytes);

    const session = &terminal_worker.session;
    const model = session.terminal_model orelse return;
    const input_responses = model.pendingInputResponses();
    if (input_responses.len == 0) return;
    terminal_worker.session.queuePtyInput(input_responses) catch return error.SessionPtyResponseWriteFailed;
    model.clearPendingInputResponses();
}

const RenderBarrierContext = struct {
    terminal_worker: *TerminalWorker,
};

fn handleSessionRenderBarrier(context: *anyopaque, model: *vt.SessionTerminal, barrier: vt.RenderBarrier) anyerror!void {
    _ = model;
    const barrier_context: *RenderBarrierContext = @ptrCast(@alignCast(context));
    try flushSessionRenderBarrier(barrier_context.terminal_worker, barrier);
}

fn handleSessionClipboardOperation(context: *anyopaque, clipboard: vt.ClipboardOperation) anyerror!void {
    const barrier_context: *RenderBarrierContext = @ptrCast(@alignCast(context));
    const terminal_worker = barrier_context.terminal_worker;
    // Clipboard operations during detachment must not run on the next attach.
    if (!hasActiveVisibleClient(terminal_worker)) return;
    // Commit preceding output before sending a draw with its scrollback cursor.
    // Otherwise reconnect could treat undelivered scrollback as acknowledged.
    terminal_worker.session.clearPendingPlainOutput();
    broadcastSessionPatch(terminal_worker);
    if (!hasActiveVisibleClient(terminal_worker)) return;
    const emitter = terminal_worker_render.DrawEmitter.init(&terminal_worker.visible_client, &terminal_worker.session);
    emitter.emitClipboardOperation(clipboard) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    flushVisibleClientOutput(terminal_worker);
}

fn flushSessionRenderBarrier(terminal_worker: *TerminalWorker, barrier: vt.RenderBarrier) !void {
    // Render barriers split PTY output around screen-mode transitions. Flush the
    // VT state before applying the transition so the visible client never draws
    // primary-screen bytes as alternate-screen bytes, or vice versa.
    const session = &terminal_worker.session;
    if (!session.alive) return;
    if (session.terminal_model == null) return;

    // A render barrier means the current VT state must be queued before the
    // following terminal transition is applied. Original-byte replay cannot
    // cross this boundary because the bytes before the barrier are already
    // inside the VT model and may not match the bytes buffered here.
    session.clearPendingPlainOutput();
    broadcastSessionPatch(terminal_worker);
    session.clearPendingPlainOutput();

    if (!session.alive) return;
    const visible_client = &terminal_worker.visible_client;
    if (!visible_client.active or visible_client.close_after_flush) return;
    const draw_emitter = terminal_worker_render.DrawEmitter.init(visible_client, session);
    draw_emitter.emitRenderBarrier(barrier) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    flushVisibleClientOutput(terminal_worker);
}

fn feedSessionOutputBytes(terminal_worker: *TerminalWorker, bytes: []const u8) !void {
    // PTY output is both transcript data and terminal-model input. Plain output
    // can be replayed as raw bytes until an escape sequence or render barrier
    // forces us to switch to model-derived draw frames.
    const session = &terminal_worker.session;
    queueTtyTranscriptChunkForSession(terminal_worker, .STREAM_INNER_OUT, bytes);
    if (session.terminal_model) |model| {
        const starts_at_boundary = model.isPlainTextParserBoundary();
        var barrier_context = RenderBarrierContext{
            .terminal_worker = terminal_worker,
        };
        const saw_render_barrier = try model.feedWithRenderBarriers(.{
            .bytes = bytes,
            .context = &barrier_context,
            .callback = handleSessionRenderBarrier,
            .clipboard_operation = handleSessionClipboardOperation,
        });
        if (!saw_render_barrier and hasActiveVisibleClient(terminal_worker)) {
            try session.appendPendingPlainOutput(.{
                .bytes = bytes,
                .starts_at_boundary = starts_at_boundary,
            });
        }
    }
}

fn queueVisibleClientProtocolError(visible_client: *VisibleClient, message: []const u8) !void {
    try visible_client.queueProtocolError(message);
}

fn handleVisibleClientTransportControl(visible_client: *VisibleClient, control: protocol.TransportControl) !void {
    switch (control) {
        .ping => try visible_client.writeDaemonTunnelPayload(.{ .pong = .{} }),
        .pong => {},
    }
}

fn requestSessionPtyHangup(terminal_worker: *TerminalWorker) void {
    const session = &terminal_worker.session;
    if (!session.alive) {
        disconnectVisibleClient(terminal_worker);
        return;
    }

    disconnectVisibleClient(terminal_worker);
    if (session.process.hasOpenPty()) {
        session.closePtyForHangup();
        session.synchronized_output_since_ms = 0;
    }
    _ = reapPtyHangupSessionIfExited(terminal_worker);
}

fn reapPtyHangupSessionIfExited(terminal_worker: *TerminalWorker) bool {
    // After a client hang-up closes the PTY, poll for child exit without
    // blocking the worker loop. A still-running child will be checked again by
    // the worker maintenance timer.
    const session = &terminal_worker.session;
    if (!session.alive or !session.process.pty_closed_for_hangup) return false;
    if (session.process.pid <= 0) {
        endSessionFromPtyClose(terminal_worker);
        return true;
    }

    switch (remote_process.pollExit(session.process.pid, nowUnixMs())) {
        .exited => |exit_info| {
            endSession(terminal_worker, session.end_reason, exit_info);
            return true;
        },
        .interrupted, .running => return false,
        .failed => {
            endSessionFromPtyClose(terminal_worker);
            return true;
        },
    }
}

// After PTY EOF, wait briefly for process exit status so the visible client can
// report the real ssh-like status. If the child does not report in time, treat
// the closed PTY as authoritative and finish the session.
fn reapPtyEofSessionIfExited(terminal_worker: *TerminalWorker, now_ms: i64, now_unix_ms: u64) bool {
    const session = &terminal_worker.session;
    if (!session.alive or session.pty_eof_wait_started_ms == 0) return false;
    if (session.process.pid <= 0) {
        endSessionFromPtyClose(terminal_worker);
        return true;
    }

    switch (remote_process.pollExit(session.process.pid, now_unix_ms)) {
        .exited => |exit_info| {
            endSession(terminal_worker, session.end_reason, exit_info);
            return true;
        },
        .failed => {
            endSessionFromPtyClose(terminal_worker);
            return true;
        },
        .interrupted, .running => {
            if (now_ms - session.pty_eof_wait_started_ms >= pty_eof_exit_status_grace_ms) {
                endSessionFromPtyClose(terminal_worker);
                return true;
            }
            return false;
        },
    }
}

// Acknowledge ordered input from the visible client, translate terminal-specific
// escape reports into the inner PTY's coordinate/key protocol, and queue the
// translated bytes to the PTY writer.
fn handleInputFrame(terminal_worker: *TerminalWorker, input: pb.TerminalEmulatorItem.Input) void {
    const visible_client = &terminal_worker.visible_client;
    const session = &terminal_worker.session;
    if (input.data.len == 0) return;

    if (input.input_seq != 0) {
        visible_client.queueTerminalEmulatorFrame(.{ .input_ack = .{
            .input_seq = input.input_seq,
        } }) catch {
            disconnectVisibleClient(terminal_worker);
            return;
        };
        flushVisibleClientOutput(terminal_worker);
    }

    if (!session.size.eql(visible_client.size)) {
        updateSessionSize(session, visible_client.size);
    }

    var translated = std.ArrayList(u8).empty;
    defer translated.deinit(app_allocator.allocator());
    input_translation.translate(
        app_allocator.allocator(),
        .{
            .pending = &visible_client.input_pending,
            .mode = visible_client.inputModeState(),
            .session_size = session.size,
            .bytes = input.data,
            .out = &translated,
        },
    ) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    if (translated.items.len == 0) return;

    terminal_worker_render.queueTtyTranscriptChunk(visible_client, .STREAM_INNER_IN, translated.items) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    flushVisibleClientOutput(terminal_worker);

    terminal_worker.session.queuePtyInput(translated.items) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
}

fn handleResizeFrame(terminal_worker: *TerminalWorker, message: pb.TerminalEmulatorItem.Resize) void {
    const visible_client = &terminal_worker.visible_client;
    const session = &terminal_worker.session;
    const resize = resizePayloadFromMessage(message) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    const reset_for_screen_repaint = resize.repaint_request != null and
        resize.repaint_request.?.scrollback_cursor == null;
    visible_client.size = resize.size;
    if (reset_for_screen_repaint) visible_client.presentation.resetForScreenRepaint();
    visible_client.presentation.setViewportOffset(resize.viewport_offset);
    updateSessionSize(session, visible_client.size);
    if (resize.repaint_request) |request| {
        handleRepaintRequest(terminal_worker, request);
    }
}

fn handleRepaintFrame(terminal_worker: *TerminalWorker, message: pb.TerminalEmulatorItem.RepaintRequest) void {
    const request = repaintRequestFromMessage(message) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    handleRepaintRequest(terminal_worker, request);
}

fn handleRepaintRequest(terminal_worker: *TerminalWorker, request: RepaintRequest) void {
    const visible_client = &terminal_worker.visible_client;
    const session = &terminal_worker.session;

    const model = session.terminal_model orelse return;
    const clear_for_replace = request.scrollback_cursor != null and
        request.scrollback_cursor.?.per_epoch_cursor == 0;
    const draw_emitter = terminal_worker_render.DrawEmitter.init(visible_client, session);
    const screen_rows = draw_emitter.emitRepaint(request, clear_for_replace) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    model.markRendered(screen_rows);
    flushVisibleClientOutput(terminal_worker);
}

// Push the terminal model's latest scrollback/screen delta to the one visible
// client. Render failures mean the model can no longer produce a trustworthy
// client view, so the worker closes the client instead of sending partial state.
fn broadcastSessionPatch(terminal_worker: *TerminalWorker) void {
    if (!hasActiveVisibleClient(terminal_worker)) return;

    const session = &terminal_worker.session;
    const model = session.terminal_model orelse return;
    var scrollback = model.scrollbackDelta(app_allocator.allocator()) catch {
        endSessionFromPtyClose(terminal_worker);
        return;
    };
    defer scrollback.deinit(app_allocator.allocator());

    var screen = model.renderedScreen(app_allocator.allocator()) catch {
        endSessionFromPtyClose(terminal_worker);
        return;
    };
    defer screen.deinit(app_allocator.allocator());

    if (screen.dirty_state == .none and
        scrollback.rows.len == 0 and
        !screen.title_dirty and
        !screen.default_colors_dirty and
        !screen.retained_scrollback_clear_dirty and
        screen.display_clear == null)
    {
        return;
    }

    const materialize_screen_after_scrollback = scrollback.rows.len > 0 and
        model.lastRenderedRowCount() == 0 and
        screen.display_clear != null;
    const should_send_screen_draw = screen.dirty_state != .none or
        screen.title_dirty or
        screen.default_colors_dirty or
        screen.retained_scrollback_clear_dirty or
        screen.display_clear != null or
        materialize_screen_after_scrollback;
    var primary_screen: ?vt.RenderedScreen = null;
    defer if (primary_screen) |*primary| primary.deinit(app_allocator.allocator());
    if ((should_send_screen_draw or scrollback.rows.len > 0) and screen.active_screen == 1) {
        primary_screen = model.renderedPrimaryScreen(app_allocator.allocator()) catch {
            endSessionFromPtyClose(terminal_worker);
            return;
        };
    }
    if (screen.retained_scrollback_clear_dirty) terminal_worker_render.advanceScrollbackEpochForClear(session);
    var delivered = false;
    const visible_client = &terminal_worker.visible_client;
    if (visible_client.active and !visible_client.close_after_flush) {
        const draw_emitter = terminal_worker_render.DrawEmitter.init(visible_client, session);
        if (screen.retained_scrollback_clear_dirty) {
            draw_emitter.emitRetainedScrollbackClear() catch {
                disconnectVisibleClient(terminal_worker);
                return;
            };
        }
        if (scrollback.rows.len > 0) {
            draw_emitter.emitScrollbackAndScreen(.{
                .rows = scrollback.rows,
                .draw = .{
                    .screen = &screen,
                    .restore_screen = if (primary_screen) |*primary| primary else null,
                    .align_viewport = materialize_screen_after_scrollback,
                    .scrollback_cursor = scrollback.absolute_count,
                },
            }) catch {
                disconnectVisibleClient(terminal_worker);
                return;
            };
        } else if (should_send_screen_draw) {
            _ = draw_emitter.emitScreen(.{
                .materialize = materialize_screen_after_scrollback,
                .draw = .{
                    .screen = &screen,
                    .restore_screen = if (primary_screen) |*primary| primary else null,
                    .align_viewport = materialize_screen_after_scrollback,
                    .scrollback_cursor = scrollback.absolute_count,
                },
            }) catch {
                disconnectVisibleClient(terminal_worker);
                return;
            };
        }
        flushVisibleClientOutput(terminal_worker);
        if (visible_client.active) delivered = true;
    }
    if (delivered) {
        if (scrollback.rows.len > 0) model.markScrollbackReported();
        if (scrollback.rows.len > 0 or
            screen.dirty_state != .none or
            screen.title_dirty or
            screen.default_colors_dirty or
            screen.retained_scrollback_clear_dirty or
            screen.display_clear != null or
            materialize_screen_after_scrollback)
        {
            model.markRendered(screen.rows.len);
        }
    }
}

fn hasActiveVisibleClient(terminal_worker: *const TerminalWorker) bool {
    const visible_client = &terminal_worker.visible_client;
    return visible_client.active and !visible_client.close_after_flush;
}

fn sendSessionEndedToVisibleClient(terminal_worker: *TerminalWorker, reason: u8, exit_info: ExitInfo) void {
    const visible_client = &terminal_worker.visible_client;
    if (!visible_client.active) return;
    terminal_worker_render.sendSessionEnded(visible_client, reason, exit_info) catch {
        disconnectVisibleClient(terminal_worker);
        return;
    };
    closeVisibleClientAfterFlush(terminal_worker);
}

fn disconnectVisibleClient(terminal_worker: *TerminalWorker) void {
    const visible_client = &terminal_worker.visible_client;
    if (!visible_client.active) return;

    visible_client.source.deinit();
    visible_client.sink.deinit();
    _ = c.close(visible_client.fd);
    visible_client.* = VisibleClient{};
    refreshVisibleClientConnectionState(terminal_worker);
}

fn closeVisibleClientAfterFlush(terminal_worker: *TerminalWorker) void {
    const visible_client = &terminal_worker.visible_client;
    if (!visible_client.active) return;
    visible_client.close_after_flush = true;
    flushVisibleClientOutput(terminal_worker);
}

fn refreshVisibleClientConnectionState(terminal_worker: *TerminalWorker) void {
    terminal_worker_lifecycle.applyVisibleClientConnectionState(.{
        .session = &terminal_worker.session,
        .now_connected = hasActiveVisibleClient(terminal_worker),
        .now_unix_ms = nowUnixMs(),
    });
}

fn endSession(terminal_worker: *TerminalWorker, reason: u8, exit_info: ExitInfo) void {
    const session = &terminal_worker.session;
    if (!session.alive) return;

    broadcastSessionPatch(terminal_worker);
    session.clearPendingPlainOutput();
    session.synchronized_output_since_ms = 0;

    sendSessionEndedToVisibleClient(terminal_worker, reason, exit_info);
    session.closePty();
    if (session.terminal_model) |model| {
        model.destroy();
        session.terminal_model = null;
    }
    session.deinit();
    session.alive = false;
    session.visible_client_connected = false;
}

fn stopTerminalWorkerIfComplete(terminal_worker: *TerminalWorker) void {
    if (terminal_worker.fixed_session_id == null or !terminal_worker.started_session) return;
    if (terminal_worker.session.alive) return;
    if (terminal_worker.visible_client.active) return;
    terminal_worker.running = false;
}

fn closeTerminalWorker(terminal_worker: *TerminalWorker) void {
    terminal_worker.pending_client.close();
    disconnectVisibleClient(terminal_worker);
    endSession(terminal_worker, 2, .{});
}

fn findSession(terminal_worker: *TerminalWorker, id: []const u8) ?*Session {
    const session = &terminal_worker.session;
    if (session.alive and
        !session.process.pty_closed_for_hangup and
        session.pty_eof_wait_started_ms == 0 and
        std.mem.eql(u8, session.idSlice(), id))
    {
        return session;
    }
    return null;
}

fn endSessionFromPtyClose(terminal_worker: *TerminalWorker) void {
    endSession(terminal_worker, terminal_worker.session.end_reason, .{ .ended_at_unix_ms = nowUnixMs() });
}

fn endSessionFromPtyEof(terminal_worker: *TerminalWorker) void {
    // Only ask for process status after PTY EOF. Exit status is useful metadata,
    // but checking it before PTY EOF can race with final terminal output that
    // still needs to be drained from the master fd.
    const now_unix_ms = nowUnixMs();
    if (remote_process.waitForExitInfo(terminal_worker.session.process.pid, now_unix_ms)) |exit_info| {
        endSession(terminal_worker, terminal_worker.session.end_reason, exit_info);
        return;
    }

    const session = &terminal_worker.session;
    broadcastSessionPatch(terminal_worker);
    if (!session.alive) return;
    session.clearPendingPlainOutput();
    session.synchronized_output_since_ms = 0;
    session.closePty();
    session.pty_eof_wait_started_ms = terminalWorkerMonotonicMs(terminal_worker);
}

fn nowUnixMs() u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    if (ts.sec < 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}
