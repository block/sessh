// Pooled daemon-to-daemon ssh transport. One OpenSSH process can carry many
// logical terminal/proxy streams, so this module owns pooling, bootstrap,
// mux-frame IO, backpressure, reconnect diagnostics, and cleanup delivery.
const std = @import("std");
const c = std.c;
const posix = std.posix;

const transport_bootstrap = @import("bootstrap.zig");
const bootstrap_client = @import("bootstrap_client.zig");
const client_env = @import("client_environment.zig");
const config = @import("../core/config.zig");
const core_blocking = @import("../core/blocking.zig");
const core_fds = @import("../core/fds.zig");
const daemon_cleanup = @import("../daemon/cleanup.zig");
const daemon_log = @import("../daemon/log.zig");
const daemon_socket_namespace = @import("../daemon/socket_namespace.zig");
const dispatch_io = @import("../core/dispatch_io.zig");
const dispatcher = @import("../core/dispatcher.zig");
const protocol = @import("../protocol/mod.zig");
const pooled_ssh_client = @import("pooled_ssh_client.zig");
const pooled_ssh_identity = @import("pooled_ssh_identity.zig");
const pooled_ssh_model = @import("pooled_ssh_model.zig");
const pooled_ssh_registry = @import("pooled_ssh_registry.zig");
const proxy_diagnostics_router = @import("proxy_diagnostics_router.zig");
const remote_shell = @import("remote_shell.zig");
const ssh_failure = @import("ssh_failure.zig");
const ssh_transport_process = @import("ssh_transport_process.zig");
const mux_tunnel = @import("mux_tunnel.zig");
const guid_ref = @import("../core/guid.zig");
const ssh_transport_acquire = @import("ssh_transport_acquire.zig");
const pb = protocol.pb;

const SshTarget = ssh_transport_process.Target;
const artifactFilenameForPlatform = transport_bootstrap.artifactFilenameForPlatform;
const loadArtifactSet = transport_bootstrap.loadArtifactSet;
const parseMissingPlatform = transport_bootstrap.parseMissingPlatform;
const bootstrapCommand = remote_shell.bootstrapCommand;
const directBridgeCommand = remote_shell.directBridgeCommand;

const pooled_ssh_transport_idle_close_ms: i32 = 60_000;
const bootstrap_process_exit_poll_ms: u64 = 10;
const bootstrap_process_exit_timeout_ms: u64 = 250;

const PooledSshTransportClientState = pooled_ssh_model.ClientState;
const PooledSshTransportClientKind = pooled_ssh_model.ClientKind;
const PooledSshTransportRawWriteKind = pooled_ssh_model.RawWriteKind;
const PooledSshTransportFrameWriteKind = pooled_ssh_model.FrameWriteKind;
const PooledSshTransportRemoteWriteKind = pooled_ssh_model.RemoteWriteKind;
const PooledSshTransportClientWriteKind = pooled_ssh_model.ClientWriteKind;
const PooledSshTransportClientFrameWrites = pooled_ssh_model.ClientFrameWrites;
const RemoteCleanupIdentity = pooled_ssh_model.RemoteCleanupIdentity;
const PooledSshTransportClient = pooled_ssh_model.Client;
const PooledSshTransportClientSourceKind = pooled_ssh_model.ClientSourceKind;
const PooledSshTransportRemoteSourceKind = pooled_ssh_model.RemoteSourceKind;
const PooledSshTransportState = pooled_ssh_model.TransportState;
const PooledSshTransport = pooled_ssh_model.Transport;

pub fn activePooledSshTransportCount() usize {
    return pooled_ssh_registry.activeCount();
}

pub const RegisterPooledSshTransportOptions = struct {
    blocking: core_blocking.Blocking,
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    client_fd: c.fd_t,
    request: pb.ClientDaemonItem.SshTransportAcquire,
    initial_open: pb.ClientRemoteOpen,
};

/// Handle a local client request for an SSH transport. The daemon resolves the
/// ssh target once, folds resolved config into the acquire request, and then
/// attaches the client to a compatible pooled daemon-to-daemon tunnel.
pub fn registerPooledSshTransportFromDaemon(options: RegisterPooledSshTransportOptions) !void {
    const allocator = options.allocator;
    const daemon_dispatcher = options.daemon_dispatcher;
    const client_fd = options.client_fd;
    const request = options.request;
    var resolved_target = try pooled_ssh_identity.resolve(options.blocking, allocator, request.ssh_option.items, request.host);
    defer resolved_target.deinit(allocator);
    var acquire_request = request;
    if (acquire_request.ip_qos.len == 0) {
        if (resolved_target.config.ipqos) |ip_qos| acquire_request.ip_qos = ip_qos;
    }
    const target = resolved_target.target;
    daemon_log.infof(
        allocator,
        "ssh transport opening host={s} resolved={s}@{s}:{s} bootstrap={}",
        .{ target.host, target.resolved_user, target.resolved_host, target.resolved_port, acquire_request.bootstrap },
    );

    try registerPooledSshTransportClientFromDaemon(.{
        .allocator = allocator,
        .daemon_dispatcher = daemon_dispatcher,
        .client_fd = client_fd,
        .target = target,
        .request = acquire_request,
        .initial_open = options.initial_open,
        .send_env = resolved_target.config.send_env,
    });
}

const PooledTransportProcessStartOptions = struct {
    allocator: std.mem.Allocator,
    transport: *PooledSshTransport,
    target: SshTarget,
    request: pb.ClientDaemonItem.SshTransportAcquire,
};

// Spawn the OpenSSH process that carries the daemon tunnel. Bootstrap mode first
// runs the remote bootstrap script; no-bootstrap mode invokes the bridge already
// available in PATH on the remote host.
fn startPooledSshTransportProcessForDaemon(options: PooledTransportProcessStartOptions) !void {
    const allocator = options.allocator;
    const transport = options.transport;
    const target = options.target;
    const request = options.request;
    var bridge_socket_dir: ?[]u8 = null;
    errdefer if (bridge_socket_dir) |dir| allocator.free(dir);
    var bridge_arg_storage: [1][]const u8 = undefined;
    var bridge_args: []const []const u8 = bridge_arg_storage[0..0];
    if (request.bootstrap) {
        transport.bootstrap_artifacts = try loadArtifactSet(allocator);
        bridge_socket_dir = try daemon_socket_namespace.defaultDirName(allocator);
        bridge_arg_storage[0] = bridge_socket_dir.?;
        bridge_args = bridge_arg_storage[0..1];
        daemon_log.infof(
            allocator,
            "remote daemon namespace host={s} namespace={s} env={s}",
            .{ target.host, bridge_socket_dir.?, daemon_socket_namespace.namespace_env },
        );
    }

    const remote_command = if (request.bootstrap)
        try bootstrapCommand(allocator)
    else
        try directBridgeCommand(allocator, bridge_args);
    defer allocator.free(remote_command);

    var ssh_launch_environment = try ssh_transport_acquire.envMap(allocator, request);
    defer ssh_launch_environment.deinit();

    transport.connection = try ssh_transport_process.spawnSshTransportProcess(.{
        .allocator = allocator,
        .target = target,
        .remote_command = remote_command,
        .env_map = &ssh_launch_environment,
        .bootstrap = request.bootstrap,
    });
    errdefer {
        if (transport.connection) |*connection| connection.terminate();
        transport.connection = null;
    }

    transport.stderr_fd = transport.connection.?.stderr_fd;
    transport.connection.?.stderr_fd = -1;
    transport.remote_daemon_namespace = bridge_socket_dir;
    bridge_socket_dir = null;
}

const PooledClientRegistration = struct {
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    client_fd: c.fd_t,
    target: SshTarget,
    request: pb.ClientDaemonItem.SshTransportAcquire,
    initial_open: pb.ClientRemoteOpen,
    send_env: []const []const u8,
};

// Add a framed terminal/proxy client to a pooled transport, creating the
// underlying OpenSSH tunnel if this is the first compatible client.
fn registerPooledSshTransportClientFromDaemon(registration: PooledClientRegistration) !void {
    const allocator = registration.allocator;
    const request = registration.request;
    const client = try pooled_ssh_client.createFromAcquire(allocator, .{
        .fd = registration.client_fd,
        .request = request,
        .initial_open = registration.initial_open,
        .send_env = registration.send_env,
    });
    errdefer {
        client.deinit(allocator);
        allocator.destroy(client);
    }

    const acquire = try pooled_ssh_registry.acquire(.{
        .allocator = allocator,
        .target = registration.target,
        .request = request,
        .client = client,
    });
    client.transport = acquire.transport;
    if (acquire.created) {
        startNewPooledSshTransport(.{
            .allocator = allocator,
            .daemon_dispatcher = registration.daemon_dispatcher,
            .transport = acquire.transport,
            .target = registration.target,
            .request = request,
        }) catch |err| {
            failStartingPooledSshTransport(registration.daemon_dispatcher, acquire.transport, err);
        };
    } else if (acquire.transport.state == .ready) {
        activatePendingPooledSshTransportClients(registration.daemon_dispatcher, acquire.transport);
    }
}

test "pooled mux backpressure is per logical stream" {
    const allocator = std.testing.allocator;
    const key = try allocator.dupe(u8, "key");
    defer allocator.free(key);
    const display_host = try allocator.dupe(u8, "host");
    defer allocator.free(display_host);
    const resolved_user = try allocator.dupe(u8, "user");
    defer allocator.free(resolved_user);
    const resolved_host = try allocator.dupe(u8, "host");
    defer allocator.free(resolved_host);
    const resolved_port = try allocator.dupe(u8, "22");
    defer allocator.free(resolved_port);

    var transport = PooledSshTransport{
        .allocator = allocator,
        .key = key,
        .display_host = display_host,
        .resolved_user = resolved_user,
        .resolved_host = resolved_host,
        .resolved_port = resolved_port,
    };
    defer transport.clients.deinit(allocator);

    var blocked = PooledSshTransportClient{
        .fd = -1,
        .transport = &transport,
        .state = .active,
        .pending_frame_writes = PooledSshTransportClientFrameWrites.init(allocator),
    };
    var open = PooledSshTransportClient{
        .fd = -1,
        .transport = &transport,
        .state = .active,
    };
    try transport.clients.append(allocator, &blocked);
    try transport.clients.append(allocator, &open);

    blocked.write_kind = .forwarded_from_daemon;

    const queued_payload = try protocol.encodeClientDaemonPayload(allocator, .{ .retry_now = .{} });
    defer allocator.free(queued_payload);
    try blocked.pending_frame_writes.appendFrame(.client_daemon, queued_payload, &.{}, .forwarded_from_daemon);
    defer {
        blocked.pending_frame_writes.deinit();
    }

    try std.testing.expect(!pooledSshTransportClientReadable(&blocked));
    try std.testing.expect(pooledSshTransportClientReadable(&open));
    try std.testing.expect(pooledSshTransportHasClientWrites(&transport));
}

fn pooledTransportTarget(transport: *const PooledSshTransport) SshTarget {
    return .{
        .options = transport.ssh_options,
        .host = transport.display_host,
        .resolved_user = transport.resolved_user,
        .resolved_host = transport.resolved_host,
        .resolved_port = transport.resolved_port,
    };
}

const PooledTransportStartOptions = struct {
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    target: SshTarget,
    request: pb.ClientDaemonItem.SshTransportAcquire,
};

// Start a newly-created pooled transport and register the dispatcher sources
// needed for stdout frames, stderr diagnostics, and initial stdin bootstrap or
// handshake writes.
fn startNewPooledSshTransport(options: PooledTransportStartOptions) !void {
    const allocator = options.allocator;
    const daemon_dispatcher = options.daemon_dispatcher;
    const transport = options.transport;
    const target = options.target;
    const request = options.request;
    try startPooledSshTransportProcessForDaemon(.{
        .allocator = allocator,
        .transport = transport,
        .target = target,
        .request = request,
    });
    const remote_read_fd = transport.connection.?.stdoutFd();
    try ensurePooledSshTransportRemoteSource(
        daemon_dispatcher,
        transport,
        remote_read_fd,
        if (request.bootstrap) .bootstrap_byte else .frame,
    );
    try ensurePooledSshTransportStderrSource(daemon_dispatcher, transport);

    if (request.bootstrap) {
        const artifacts = if (transport.bootstrap_artifacts) |*value| value else return error.MissingBootstrapArtifacts;
        const exec_bytes = try bootstrap_client.buildExecBytes(.{
            .allocator = allocator,
            .artifacts = artifacts,
            .entrypoint = .bridge,
            .entrypoint_args = if (transport.remote_daemon_namespace) |namespace| &[_][]const u8{namespace} else &.{},
        });
        try startPooledSshTransportRemoteRawWrite(transport, daemon_dispatcher, .{ .kind = .bootstrap_exec, .bytes = exec_bytes });
        transport.state = .bootstrap_writing_exec;
    } else {
        try startPooledSshTransportHandshake(daemon_dispatcher, transport);
    }
}

fn ensurePooledSshTransportRemoteSource(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    fd: c.fd_t,
    kind: PooledSshTransportRemoteSourceKind,
) !void {
    if (transport.remote_source.isInitialized() and transport.remote_source_kind != kind) {
        transport.remote_task.deinit();
        transport.remote_source.deinit();
        transport.remote_source_kind = .none;
    }
    if (!transport.remote_source.isInitialized()) {
        transport.remote_source = switch (kind) {
            .none => return error.InvalidPooledSshTransportRemoteSource,
            // Bootstrap output is line-oriented and immediately followed by
            // framed protocol. Reading one byte at a time avoids consuming the
            // first frame bytes before we switch this fd to a FrameSource.
            .bootstrap_byte => (try daemon_dispatcher.byteSource(fd, 1)).asSource(),
            .frame => (try daemon_dispatcher.frameSource(fd)).asSource(),
        };
        transport.remote_source_kind = kind;
        transport.remote_task = dispatcher.initTask(
            PooledSshTransport,
            transport.allocator,
            transport,
            readPooledSshTransportRemote,
        );
        transport.remote_task.setSourceReadiness(.any);
    }
    try updatePooledSshTransportRemoteReadSource(daemon_dispatcher, transport);
}

fn ensurePooledSshTransportStderrSource(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    if (!transport.stderr_source.isInitialized()) {
        transport.stderr_source = try daemon_dispatcher.byteSource(transport.stderr_fd, 4096);
        transport.stderr_task = dispatcher.initTask(
            PooledSshTransport,
            transport.allocator,
            transport,
            readPooledSshTransportStderr,
        );
        transport.stderr_task.setSourceReadiness(.any);
        try transport.stderr_task.requireSource(transport.stderr_source);
    }
    try transport.stderr_task.schedule(daemon_dispatcher);
}

fn failStartingPooledSshTransport(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    err: anyerror,
) void {
    // Startup failure belongs to every client waiting on this pool. Notify each
    // one with a transport error before the shared SSH process is closed.
    daemon_log.infof(
        transport.allocator,
        "pooled ssh transport startup failed host={s} pool={s} error={t}",
        .{ transport.display_host, transport.key, err },
    );
    beginClosingPooledSshTransport(daemon_dispatcher, transport);
    var index: usize = 0;
    while (index < transport.clients.items.len) {
        const client = transport.clients.items[index];
        _ = failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
            .code = "SSH_TRANSPORT_FAILED",
            .message = "ssh transport failed",
        });
        if (index < transport.clients.items.len and transport.clients.items[index] == client) {
            index += 1;
        }
    }
    if (transport.clients.items.len == 0) finishPooledSshTransport(daemon_dispatcher, transport);
}

/// Queue a cleanup request for a stale remote process, using the same pooled
/// transport machinery as user traffic. This may create a transport whose only
/// purpose is to deliver cleanup bookkeeping.
pub fn enqueueCleanupRequestToRemote(
    allocator: std.mem.Allocator,
    daemon_dispatcher: *dispatcher.Dispatcher,
    record: daemon_cleanup.Record,
) !void {
    var options = [_][]const u8{ "-l", record.endpoint.user, "-p", record.endpoint.port };
    const target = SshTarget{
        .options = &options,
        .host = record.endpoint.host,
        .resolved_user = record.endpoint.user,
        .resolved_host = record.endpoint.host,
        .resolved_port = record.endpoint.port,
    };
    var request = pb.ClientDaemonItem.SshTransportAcquire{
        .host = record.endpoint.host,
        .bootstrap = true,
    };
    defer ssh_transport_acquire.deinitOwnedFields(allocator, &request);
    try ssh_transport_acquire.appendCurrentSshAgent(allocator, &request);

    const acquire = try pooled_ssh_registry.findOrCreate(allocator, target, request);
    try acquire.transport.cleanup_queue.enqueueRecord(allocator, record);

    if (acquire.created) {
        startNewPooledSshTransport(.{
            .allocator = allocator,
            .daemon_dispatcher = daemon_dispatcher,
            .transport = acquire.transport,
            .target = target,
            .request = request,
        }) catch |err| {
            finishPooledSshTransport(daemon_dispatcher, acquire.transport);
            return err;
        };
    } else if (acquire.transport.state == .ready) {
        try startNextPendingCleanupRequest(daemon_dispatcher, acquire.transport);
    }
}

fn readPooledSshTransportRemote(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    readPooledSshTransportRemoteInner(transport, daemon_dispatcher) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "pooled ssh transport failed host={s} pool={s} error={t}",
            .{ transport.display_host, transport.key, err },
        );
        notifyPooledSshTransportRemoteClosed(daemon_dispatcher, transport);
        return .done;
    };
    return .pending;
}

// Read one readiness unit from the OpenSSH stdout side of the pooled tunnel.
// Startup states consume bootstrap lines or hello frames; ready state consumes
// one multiplexed daemon frame so dispatcher round-robin fairness remains the
// only place that decides which busy fd runs next.
fn readPooledSshTransportRemoteInner(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !void {
    switch (transport.state) {
        .bootstrap_writing_exec, .bootstrap_writing_upload => return,
        .bootstrap_wait_line => {
            try readPooledSshTransportBootstrapLine(daemon_dispatcher, transport);
            return;
        },
        .handshake_wait_hello_ok, .handshake_wait_peer_hello => {
            try readPooledSshTransportHandshake(daemon_dispatcher, transport);
            return;
        },
        .starting, .ready, .closing, .closed => {},
    }

    if (transport.remote_read_paused) return;
    const source = transport.remote_source.asFrameSource() orelse return error.ExpectedFrameSource;
    if (source.eof()) {
        notifyPooledSshTransportRemoteClosed(daemon_dispatcher, transport);
        return;
    }
    if (!source.available()) return;
    var frame = try source.readFrame();
    defer frame.deinit(transport.allocator);
    if (!try handlePooledRemoteFrame(daemon_dispatcher, transport, frame)) {
        notifyPooledSshTransportRemoteClosed(daemon_dispatcher, transport);
    }
}

fn readPooledSshTransportBootstrapLine(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    // The remote bootstrapper emits line-oriented progress before the sessh
    // framed tunnel exists. Accumulate one bounded line at a time from SSH
    // stdout, then feed it to the bootstrap state machine.
    const source = transport.remote_source.asByteSource() orelse return error.ExpectedByteSource;
    while (transport.bootstrap_line.items.len < 4096) {
        if (source.eof()) {
            failPooledSshTransportBootstrapRead(daemon_dispatcher, transport, error.EndOfStream);
            return;
        }
        if (!source.available()) return;
        const bytes = source.readBytes();
        for (bytes) |byte| {
            if (byte == '\n') {
                const line = try transport.bootstrap_line.toOwnedSlice(transport.allocator);
                defer transport.allocator.free(line);
                transport.bootstrap_line = .empty;
                try handlePooledSshTransportBootstrapLine(daemon_dispatcher, transport, line);
                return;
            }
            try transport.bootstrap_line.append(transport.allocator, byte);
            if (transport.bootstrap_line.items.len >= 4096) break;
        }
    }
    failPooledSshTransportBootstrapRead(daemon_dispatcher, transport, error.BootstrapLineTooLong);
}

// The remote bootstrap protocol is intentionally line-oriented until the
// daemon tunnel can begin. This handler is the boundary between that simple
// setup language and the framed sessh protocol: it either starts the daemon
// handshake, uploads the matching artifact, or fails every client waiting on
// this pooled transport.
fn handlePooledSshTransportBootstrapLine(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    line: []const u8,
) !void {
    transport.bootstrap_failure_task.cancel();
    transport.bootstrap_failure_started_ms = 0;
    transport.bootstrap_failure_error = null;

    if (std.mem.eql(u8, line, "OK")) {
        if (transport.uploaded_bootstrap_artifact) {
            daemon_log.infof(transport.allocator, "bootstrap completed host={s} uploaded=true", .{transport.display_host});
        } else {
            daemon_log.infof(transport.allocator, "bootstrap skipped host={s} reason=remote_artifact_present", .{transport.display_host});
        }
        try startPooledSshTransportHandshake(daemon_dispatcher, transport);
        return;
    }

    if (std.mem.startsWith(u8, line, "MISSING ")) {
        const remote_platform = parseMissingPlatform(line) catch {
            failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.SshBootstrapInvalidResponse });
            return;
        };
        const artifacts = if (transport.bootstrap_artifacts) |*value| value else {
            failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.SshBootstrapFailed });
            return;
        };
        const artifact = artifacts.find(remote_platform) orelse {
            if (artifactFilenameForPlatform(remote_platform) == null) {
                for (transport.clients.items) |client| {
                    _ = failPooledSshTransportClientWithError(
                        pooledClientContext(daemon_dispatcher, client),
                        .{
                            .code = "UNSUPPORTED_REMOTE_PLATFORM",
                            .message = "remote platform is unsupported and no matching sessh binary is available",
                        },
                    );
                }
                failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.UnsupportedRemotePlatform });
                return;
            }
            failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.SshBootstrapFailed });
            return;
        };
        daemon_log.infof(
            transport.allocator,
            "bootstrap upload required host={s} platform={s}/{s}",
            .{ transport.display_host, remote_platform.os, remote_platform.arch },
        );
        sendPooledSshTransportConnectionEvent(daemon_dispatcher, transport, .{ .binary_bootstrapping = .{} });
        const upload = try bootstrap_client.buildUploadBytes(transport.allocator, artifact);
        try startPooledSshTransportRemoteRawWrite(transport, daemon_dispatcher, .{ .kind = .bootstrap_upload, .bytes = upload });
        transport.state = .bootstrap_writing_upload;
        transport.uploaded_bootstrap_artifact = true;
        return;
    }

    if (std.mem.startsWith(u8, line, "ERR UNSUPPORTED_PLATFORM ")) {
        for (transport.clients.items) |client| {
            _ = failPooledSshTransportClientWithError(
                pooledClientContext(daemon_dispatcher, client),
                .{
                    .code = "UNSUPPORTED_REMOTE_PLATFORM",
                    .message = "remote platform is unsupported and no matching sessh binary is available",
                },
            );
        }
        failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.UnsupportedRemotePlatform });
        return;
    }

    if (std.mem.startsWith(u8, line, "ERR ")) {
        daemon_log.infof(transport.allocator, "remote bootstrap failed host={s} line={s}", .{ transport.display_host, line });
        failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.SshBootstrapFailed });
        return;
    }

    daemon_log.infof(transport.allocator, "unexpected bootstrap response host={s} line={s}", .{ transport.display_host, line });
    failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.SshBootstrapInvalidResponse });
}

fn startPooledSshTransportHandshake(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    try ensurePooledSshTransportRemoteSource(
        daemon_dispatcher,
        transport,
        transport.connection.?.stdoutFd(),
        .frame,
    );
    sendPooledSshTransportConnectionEvent(daemon_dispatcher, transport, .{ .daemon_connecting = .{} });
    const request = protocol.hpb.HelloRequest{
        .protocol_major = config.protocol_major,
        .protocol_minor = config.protocol_minor,
        .version = config.version,
    };
    try startPooledSshTransportRemoteEncoded(transport, daemon_dispatcher, protocol.helloMessageType(request), request, pooledHelloWriteKind(request));
}

fn pooledHelloWriteKind(message: anytype) PooledSshTransportFrameWriteKind {
    return switch (@TypeOf(message)) {
        protocol.hpb.HelloRequest => .hello_request,
        protocol.hpb.HelloOk => .hello_ok,
        protocol.hpb.Error => .hello_error,
        else => @compileError("expected hpb.HelloRequest, hpb.HelloOk, or hpb.Error"),
    };
}

fn readPooledSshTransportHandshake(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    // Once bootstrap has exec'd the remote bridge, stdout becomes framed sessh
    // protocol. Consume one hello/control frame per dispatcher callback before
    // activating queued logical clients on the pooled transport.
    const source = transport.remote_source.asFrameSource() orelse return error.ExpectedFrameSource;
    if (source.eof()) {
        failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.EndOfStream });
        return;
    }
    if (!source.available()) return;
    var frame = try source.readFrame();
    defer frame.deinit(transport.allocator);
    try handlePooledSshTransportHandshakeFrame(daemon_dispatcher, transport, &frame);
}

// Complete the daemon-to-daemon compatibility handshake on a pooled transport.
// The transport becomes ready only after both directions have accepted hello.
fn handlePooledSshTransportHandshakeFrame(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    frame: *const protocol.OwnedFrame,
) !void {
    switch (transport.state) {
        .handshake_wait_hello_ok => switch (frame.message_type) {
            .hello_ok => {
                var ok = try protocol.decodePayload(protocol.hpb.HelloOk, transport.allocator, frame.payload);
                defer ok.deinit(transport.allocator);
                transport.state = .handshake_wait_peer_hello;
            },
            .hello_error => {
                failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.VersionMismatch });
            },
            .daemon_tunnel => {
                _ = try handlePooledTransportControlFrame(daemon_dispatcher, transport, frame);
            },
            else => return error.UnexpectedHandshakeFrame,
        },
        .handshake_wait_peer_hello => switch (frame.message_type) {
            .hello_request => {
                var peer_hello = try protocol.decodePayload(protocol.hpb.HelloRequest, transport.allocator, frame.payload);
                defer peer_hello.deinit(transport.allocator);
                if (!protocol.helloRequestIsCompatible(peer_hello, config.min_protocol_major, config.min_protocol_minor)) {
                    const err = protocol.hpb.Error{
                        .code = "VERSION_MISMATCH",
                        .message = "sesshd is incompatible with this client",
                    };
                    try startPooledSshTransportRemoteEncoded(transport, daemon_dispatcher, protocol.helloMessageType(err), err, pooledHelloWriteKind(err));
                    return;
                }
                const ok = protocol.hpb.HelloOk{};
                try startPooledSshTransportRemoteEncoded(transport, daemon_dispatcher, protocol.helloMessageType(ok), ok, pooledHelloWriteKind(ok));
            },
            .daemon_tunnel => {
                _ = try handlePooledTransportControlFrame(daemon_dispatcher, transport, frame);
            },
            else => return error.UnexpectedPeerHandshakeFrame,
        },
        else => return error.UnexpectedTransportHandshakeState,
    }
}

fn completePooledSshTransportStartup(daemon_dispatcher: *dispatcher.Dispatcher, transport: *PooledSshTransport) void {
    // The remote daemon tunnel is ready. Wake queued clients, emit connection
    // diagnostics, and then drain any cleanup work that was waiting for a live
    // transport to this host.
    transport.state = .ready;
    daemon_log.infof(
        transport.allocator,
        "pooled ssh transport remote hello completed host={s} pool={s}",
        .{ transport.display_host, transport.key },
    );
    daemon_log.infof(
        transport.allocator,
        "ssh transport ready host={s} remote_namespace={s}",
        .{ transport.display_host, transport.remote_daemon_namespace orelse "remote-default" },
    );
    sendPooledSshTransportConnectionEvent(daemon_dispatcher, transport, .{ .daemon_connected = .{} });
    activatePendingPooledSshTransportClients(daemon_dispatcher, transport);
    startNextPendingCleanupRequest(daemon_dispatcher, transport) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "cleanup request enqueue failed host={s} error={t}",
            .{ transport.display_host, err },
        );
    };
}

const PooledSshTransportFailure = struct {
    err: anyerror,
    term: ?std.process.Child.Term = null,
};

// Fail every client waiting on a transport that never reached ready. Where
// possible, report ssh's own exit/stderr shape so visible sessh behavior remains
// close to plain ssh.
fn failPooledSshTransportStartup(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    failure: PooledSshTransportFailure,
) void {
    const err = failure.err;
    const term = failure.term;
    daemon_log.infof(transport.allocator, "ssh transport failed host={s} error={t}", .{ transport.display_host, err });
    const target = pooledTransportTarget(transport);
    beginClosingPooledSshTransport(daemon_dispatcher, transport);
    var index: usize = 0;
    while (index < transport.clients.items.len) {
        const client = transport.clients.items[index];
        const reported = startPooledClientSshFailure(pooledClientContext(daemon_dispatcher, client), target, term) catch false;
        if (!reported and err == error.VersionMismatch) {
            _ = failPooledSshTransportClientWithError(
                pooledClientContext(daemon_dispatcher, client),
                .{
                    .code = "VERSION_MISMATCH",
                    .message = "sesshd is incompatible with this client",
                },
            );
        } else if (!reported and err != error.UnsupportedRemotePlatform) {
            _ = failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
                .code = "SSH_TRANSPORT_FAILED",
                .message = "ssh transport failed",
            });
        } else if (!reported) {
            if (!finishPooledClientAfterCurrentWrite(client, .none)) {
                destroyPooledSshTransportClient(daemon_dispatcher, transport, client);
            }
        }
        if (index < transport.clients.items.len and transport.clients.items[index] == client) {
            index += 1;
        }
    }
    if (transport.clients.items.len == 0) finishPooledSshTransport(daemon_dispatcher, transport);
}

fn failPooledSshTransportBootstrapRead(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    err: anyerror,
) void {
    daemon_log.infof(transport.allocator, "bootstrap read failed host={s} error={t}", .{ transport.display_host, err });
    if (pollPooledSshTransportExit(transport)) |term| {
        daemon_log.infof(transport.allocator, "bootstrap read observed ssh exit host={s}", .{transport.display_host});
        failPooledSshTransportBootstrap(daemon_dispatcher, transport, .{ .err = err, .term = term });
        return;
    }
    schedulePooledSshTransportBootstrapExitPoll(daemon_dispatcher, transport, err);
}

fn failPooledSshTransportBootstrap(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    failure: PooledSshTransportFailure,
) void {
    const err = failure.err;
    const stage: []const u8 = if (transport.uploaded_bootstrap_artifact) "after upload" else "before response";
    daemon_log.infof(
        transport.allocator,
        "bootstrap failed {s} host={s} error={t}",
        .{ stage, transport.display_host, err },
    );
    if (transport.connection) |*connection| connection.closeStdin();
    _ = forwardPooledSshTransportStderr(daemon_dispatcher, transport) catch {};
    failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.SshBootstrapFailed, .term = failure.term });
}

fn pooledSshTransportIsBootstrapping(transport: *const PooledSshTransport) bool {
    return switch (transport.state) {
        .bootstrap_writing_exec,
        .bootstrap_writing_upload,
        .bootstrap_wait_line,
        => true,
        else => false,
    };
}

fn pollPooledSshTransportExit(transport: *PooledSshTransport) ?std.process.Child.Term {
    if (transport.connection) |*connection| return connection.pollExit();
    return null;
}

fn schedulePooledSshTransportBootstrapExitPoll(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    err: anyerror,
) void {
    // After bootstrap read failure, briefly poll the SSH process for its final
    // exit term so the user sees the best available failure message.
    const now_ms = daemon_dispatcher.nowMs();
    if (transport.bootstrap_failure_started_ms == 0) {
        transport.bootstrap_failure_started_ms = now_ms;
        transport.bootstrap_failure_error = err;
    }
    const elapsed_ms = now_ms -| transport.bootstrap_failure_started_ms;
    if (elapsed_ms >= bootstrap_process_exit_timeout_ms) {
        failPooledSshTransportBootstrap(daemon_dispatcher, transport, .{ .err = transport.bootstrap_failure_error orelse err });
        return;
    }
    const remaining_ms = bootstrap_process_exit_timeout_ms - elapsed_ms;
    if (!transport.bootstrap_failure_task.isInitialized()) {
        transport.bootstrap_failure_task = dispatcher.initTimerTask(
            PooledSshTransport,
            transport.allocator,
            transport,
            pollPooledSshTransportBootstrapExit,
        );
    }
    transport.bootstrap_failure_task.setTimerAfter(daemon_dispatcher, @min(bootstrap_process_exit_poll_ms, remaining_ms));
    transport.bootstrap_failure_task.schedule(daemon_dispatcher) catch {
        failPooledSshTransportBootstrap(daemon_dispatcher, transport, .{ .err = transport.bootstrap_failure_error orelse err });
        return;
    };
}

fn schedulePooledSshTransportBootstrapExitWatch(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) void {
    // The usual bootstrap failure signal is stdout EOF, but some ssh
    // implementations and tests can exit before that pipe reports hangup to
    // poll(2). While we are waiting for the line-oriented bootstrap response,
    // poll the child too so failures still carry ssh's stderr and exit status.
    if (transport.bootstrap_failure_error != null) return;
    if (!transport.bootstrap_failure_task.isInitialized()) {
        transport.bootstrap_failure_task = dispatcher.initTimerTask(
            PooledSshTransport,
            transport.allocator,
            transport,
            pollPooledSshTransportBootstrapExit,
        );
    }
    transport.bootstrap_failure_task.setTimerAfter(daemon_dispatcher, bootstrap_process_exit_poll_ms);
    transport.bootstrap_failure_task.schedule(daemon_dispatcher) catch {};
}

fn pollPooledSshTransportBootstrapExit(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
    _: dispatcher.TimerEvent,
) !dispatch_io.DispatchTaskStatus {
    const err = transport.bootstrap_failure_error orelse {
        if (transport.state != .bootstrap_wait_line) return .done;
        if (pollPooledSshTransportExit(transport)) |term| {
            failPooledSshTransportBootstrap(daemon_dispatcher, transport, .{ .err = error.EndOfStream, .term = term });
            return .done;
        }
        task.setTimerAfter(daemon_dispatcher, bootstrap_process_exit_poll_ms);
        return .pending;
    };
    if (pollPooledSshTransportExit(transport)) |term| {
        daemon_log.infof(transport.allocator, "bootstrap exit poll observed ssh exit host={s}", .{transport.display_host});
        failPooledSshTransportBootstrap(daemon_dispatcher, transport, .{ .err = err, .term = term });
        return .done;
    }
    schedulePooledSshTransportBootstrapExitPoll(daemon_dispatcher, transport, err);
    return .pending;
}

fn sendPooledSshTransportConnectionEvent(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    event: pb.ConnectionEvent.event_union,
) void {
    // Pause remote reads if starting those writes consumed the shared write
    // slot, preserving mux ordering.
    var started_write = false;
    for (transport.clients.items) |client| {
        if (client.state == .done) continue;
        if (client.write_kind != null or client.sink.hasPendingWrite()) continue;
        startPooledClientConnectionEvent(pooledClientContext(daemon_dispatcher, client), event, .forwarded_from_daemon) catch |err| {
            daemon_log.infof(
                transport.allocator,
                "pooled ssh transport connection event dropped host={s} stream_id={} error={t}",
                .{ transport.display_host, client.stream_id, err },
            );
            continue;
        };
        started_write = true;
    }
    if (started_write) pausePooledSshTransportRemoteRead(daemon_dispatcher, transport) catch {};
}

fn readPooledSshTransportStderr(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    // OpenSSH stderr is diagnostic data that may arrive before, during, or after
    // mux startup. Forward what is readable, then cancel the stderr task once
    // the pipe closes.
    forwardPooledSshTransportStderr(daemon_dispatcher, transport) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "pooled ssh transport stderr failed host={s} pool={s} error={t}",
            .{ transport.display_host, transport.key, err },
        );
        transport.stderr_task.cancel();
        return .done;
    };
    return if (transport.stderr_source.isInitialized()) .pending else .done;
}

fn writePooledSshTransportRemote(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    writePooledSshTransportRemoteInner(transport, daemon_dispatcher) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "pooled ssh transport remote write failed host={s} pool={s} error={t}",
            .{ transport.display_host, transport.key, err },
        );
        if (pooledSshTransportIsBootstrapping(transport)) {
            waitForBootstrapReadAfterWriteFailure(daemon_dispatcher, transport);
        } else {
            failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = err, .term = pollPooledSshTransportExit(transport) });
        }
        return .done;
    };
    return .pending;
}

fn waitForBootstrapReadAfterWriteFailure(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) void {
    transport.stdin_task.cancel();
    if (transport.remote_write_kind) |*kind| {
        kind.deinit(transport.allocator);
        transport.remote_write_kind = null;
    }
    transport.stdin_sink.deinit();
    if (transport.connection) |*connection| connection.closeStdin();
    transport.state = .bootstrap_wait_line;
    schedulePooledSshTransportBootstrapExitWatch(daemon_dispatcher, transport);
}

// Advance the single pending write to the remote daemon tunnel. There is only
// one transport-level write in flight at a time so mux envelope ordering on
// the shared SSH stdin pipe stays explicit.
fn writePooledSshTransportRemoteInner(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !void {
    if (transport.stdin_sink.takeWriteError()) |err| return err;
    if (transport.stdin_sink.hasPendingWrite()) return;

    var completed = transport.remote_write_kind.?;
    transport.remote_write_kind = null;
    transport.stdin_task.cancel();

    switch (completed) {
        .raw => |kind| {
            switch (kind) {
                .bootstrap_exec, .bootstrap_upload => {
                    transport.state = .bootstrap_wait_line;
                    schedulePooledSshTransportBootstrapExitWatch(daemon_dispatcher, transport);
                },
            }
        },
        .frame => |*frame| try completePooledSshTransportRemoteFrameWrite(transport, daemon_dispatcher, frame),
    }
}

// Apply the state transition associated with a completed remote frame write.
// During stream startup, client reads stay paused until the mux open is on the
// daemon-to-daemon tunnel.
fn completePooledSshTransportRemoteFrameWrite(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    frame: *PooledSshTransportFrameWriteKind,
) !void {
    switch (frame.*) {
        .hello_request => transport.state = .handshake_wait_hello_ok,
        .hello_ok => completePooledSshTransportStartup(daemon_dispatcher, transport),
        .hello_error => failPooledSshTransportStartup(daemon_dispatcher, transport, .{ .err = error.VersionMismatch }),
        .pong => {
            try resumePooledSshTransportClientReads(daemon_dispatcher, transport);
            try resumePooledSshTransportRemoteRead(daemon_dispatcher, transport);
            try startNextPendingCleanupRequest(daemon_dispatcher, transport);
        },
        .client_mux_envelope_open => |client| {
            if (client.state == .opening_stream) client.state = .active;
            try resumePooledSshTransportClientReads(daemon_dispatcher, transport);
            if (!pooledSshTransportHasClientWrites(transport)) {
                try resumePooledSshTransportRemoteRead(daemon_dispatcher, transport);
            }
            try startNextPendingCleanupRequest(daemon_dispatcher, transport);
        },
        .client_to_daemon => |client| {
            if (client.state == .opening_stream) client.state = .active;
            try resumePooledSshTransportClientReads(daemon_dispatcher, transport);
            if (!pooledSshTransportHasClientWrites(transport)) {
                try resumePooledSshTransportRemoteRead(daemon_dispatcher, transport);
            }
            try startNextPendingCleanupRequest(daemon_dispatcher, transport);
        },
        .client_to_daemon_finish => |finish| {
            finishPooledSshTransportClient(
                pooledClientContext(daemon_dispatcher, finish.client),
                RemoteHangup.fromBool(finish.send_hangup),
            );
        },
        .proxy_ack, .remote_process_recorded, .cleanup_request => {
            if (frame.* == .cleanup_request) {
                daemon_log.infof(
                    transport.allocator,
                    "cleanup request sent host={s} in_flight={}",
                    .{ transport.display_host, transport.cleanup_queue.inFlightCount() },
                );
            }
            try resumePooledSshTransportClientReads(daemon_dispatcher, transport);
            try resumePooledSshTransportRemoteRead(daemon_dispatcher, transport);
            try startNextPendingCleanupRequest(daemon_dispatcher, transport);
        },
    }
}

const PooledRemoteRawWriteRequest = struct {
    kind: PooledSshTransportRawWriteKind,
    bytes: []u8,
};

fn startPooledSshTransportRemoteRawWrite(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    request: PooledRemoteRawWriteRequest,
) !void {
    if (transport.remote_write_kind != null) return error.PooledSshTransportWriteAlreadyQueued;
    defer transport.allocator.free(request.bytes);
    try queuePooledSshTransportRemoteBytes(transport, daemon_dispatcher, request.bytes, .{ .raw = request.kind });
}

const PooledRemoteFrameWriteRequest = struct {
    message_type: protocol.MessageType,
    payload: []const u8,
    kind: PooledSshTransportFrameWriteKind,
};

fn startPooledSshTransportRemoteFrameWrite(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    request: PooledRemoteFrameWriteRequest,
) !void {
    const frame_bytes = try protocol.encodeFrame(transport.allocator, request.message_type, request.payload);
    defer transport.allocator.free(frame_bytes);
    try queuePooledSshTransportRemoteBytes(transport, daemon_dispatcher, frame_bytes, .{ .frame = request.kind });
}

fn startPooledSshTransportRemoteEncoded(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    message_type: protocol.MessageType,
    message: anytype,
    kind: PooledSshTransportFrameWriteKind,
) !void {
    const payload = try protocol.encodePayload(transport.allocator, message);
    defer transport.allocator.free(payload);
    try startPooledSshTransportRemoteFrameWrite(transport, daemon_dispatcher, .{
        .message_type = message_type,
        .payload = payload,
        .kind = kind,
    });
}

const PooledRemoteFrameBytesRequest = struct {
    bytes: []u8,
    kind: PooledSshTransportFrameWriteKind,
};

fn startPooledSshTransportRemoteFrameBytes(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    request: PooledRemoteFrameBytesRequest,
) !void {
    defer transport.allocator.free(request.bytes);
    try queuePooledSshTransportRemoteBytes(transport, daemon_dispatcher, request.bytes, .{ .frame = request.kind });
}

fn ensurePooledSshTransportRemoteWritable(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    min_pending_bytes: usize,
) !void {
    const max_pending_bytes = @max(dispatch_io.default_byte_sink_max_pending_bytes, min_pending_bytes);
    if (!transport.stdin_sink.isInitialized()) {
        transport.stdin_sink = try daemon_dispatcher.byteSink(.{
            .allocator = transport.allocator,
            .fd = transport.connection.?.stdinFd(),
            .max_pending_bytes = max_pending_bytes,
            .write_mode = .poll_ready_blocking,
        });
        transport.stdin_task = dispatcher.initTask(
            PooledSshTransport,
            transport.allocator,
            transport,
            writePooledSshTransportRemote,
        );
        transport.stdin_task.setSourceReadiness(.any);
        try transport.stdin_task.requireSinkDrain(transport.stdin_sink);
    } else {
        // Bootstrap upload is a single shell-protocol line containing the
        // base64 artifact. It can be larger than the default byte-sink bound,
        // but it is still a one-shot startup write rather than unbounded
        // steady-state buffering. Grow this sink only to the current write.
        transport.stdin_sink.ensureMaxPendingBytes(max_pending_bytes);
    }
}

fn queuePooledSshTransportRemoteBytes(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    bytes: []const u8,
    kind: PooledSshTransportRemoteWriteKind,
) !void {
    var queued_kind = kind;
    var kind_moved = false;
    errdefer if (!kind_moved) queued_kind.deinit(transport.allocator);
    if (transport.remote_write_kind != null or transport.stdin_sink.hasPendingWrite()) {
        return error.PooledSshTransportWriteAlreadyQueued;
    }
    errdefer {
        if (transport.remote_write_kind) |*pending_kind| {
            pending_kind.deinit(transport.allocator);
            transport.remote_write_kind = null;
        }
    }
    try ensurePooledSshTransportRemoteWritable(transport, daemon_dispatcher, bytes.len);
    transport.remote_write_kind = queued_kind;
    kind_moved = true;
    try transport.stdin_sink.writeBytes(bytes);
    try transport.stdin_task.schedule(daemon_dispatcher);
}

fn readPooledSshTransportClient(
    client: *PooledSshTransportClient,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
) !dispatch_io.DispatchTaskStatus {
    const transport = client.transport;
    _ = task;
    readPooledSshTransportClientInner(client, daemon_dispatcher) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "pooled ssh transport client failed host={s} pool={s} stream_id={} error={t}",
            .{ transport.display_host, transport.key, client.stream_id, err },
        );
        finishPooledSshTransportClient(pooledClientContext(daemon_dispatcher, client), .send);
        return .done;
    };
    return .pending;
}

// Service one local client attached to the pool. Reads are paused whenever the
// shared remote tunnel already has an in-flight write, preserving frame order and
// giving backpressure a single place to act.
fn readPooledSshTransportClientInner(
    client: *PooledSshTransportClient,
    daemon_dispatcher: *dispatcher.Dispatcher,
) !void {
    const transport = client.transport;
    if (client.write_kind != null and !try writePooledSshTransportClient(pooledClientContext(daemon_dispatcher, client))) return;
    if (client.read_paused or transport.remote_write_kind != null or client.write_kind != null) {
        if (transport.remote_write_kind != null) client.read_paused = true;
        try updatePooledSshTransportClientSource(daemon_dispatcher, client);
        return;
    }
    // Clients may pipeline acquire + terminal/proxy open before the pooled SSH
    // transport is ready. Do not read that open while still pending transport;
    // the pending-state handler intentionally has no remote stream to attach it
    // to yet.
    if (!pooledSshTransportClientReadable(client)) {
        try updatePooledSshTransportClientSource(daemon_dispatcher, client);
        return;
    }

    if (client.source.eof()) {
        finishPooledSshTransportClient(pooledClientContext(daemon_dispatcher, client), .send);
        return;
    }
    if (!client.source.available()) return;
    var frame = try client.source.readFrame();
    defer frame.deinit(transport.allocator);
    _ = try handlePooledSshTransportClientFrame(pooledClientContext(daemon_dispatcher, client), &frame);
}

// Advance a queued write back to one local client. Completing a client write can
// unblock remote reads or emit a mux ACK, so the caller uses the boolean to know
// whether the client survived the write.
fn writePooledSshTransportClient(ctx: PooledClientContext) !bool {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    if (client.sink.takeWriteError() != null) {
        finishPooledSshTransportClient(ctx, .send);
        return false;
    }
    if (client.sink.hasPendingWrite()) return true;
    const kind = client.write_kind orelse return true;
    client.write_kind = null;

    var proxy_ack_needed = false;
    switch (kind) {
        .forwarded_from_daemon => {},
        .proxy_payload => proxy_ack_needed = true,
        .finish_after_write => |finish| {
            finishPooledSshTransportClient(ctx, RemoteHangup.fromBool(finish.send_hangup));
            return false;
        },
    }
    if (try startNextQueuedPooledSshTransportClientFrameWrite(ctx)) {
        return true;
    }
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);

    if (proxy_ack_needed and client.kind == .proxy and client.state != .done) {
        try sendPooledProxyAck(ctx);
    } else if (!pooledSshTransportHasClientWrites(transport)) {
        try resumePooledSshTransportRemoteRead(daemon_dispatcher, transport);
    }
    return true;
}

fn pooledSshTransportHasClientWrites(transport: *const PooledSshTransport) bool {
    for (transport.clients.items) |client| {
        if (client.state != .done and (client.write_kind != null or client.pending_frame_writes.hasPending() or client.sink.hasPendingWrite())) return true;
    }
    return false;
}

fn sendPooledProxyAck(ctx: PooledClientContext) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    var bytes: ?[]u8 = try mux_tunnel.encodeAckFrameBytes(transport.allocator, client.stream_id, client.inbound_next_index);
    errdefer if (bytes) |value| transport.allocator.free(value);
    const owned_bytes = bytes.?;
    bytes = null;
    try startPooledSshTransportRemoteFrameBytes(transport, daemon_dispatcher, .{ .bytes = owned_bytes, .kind = .proxy_ack });
}

const PooledClientFrameWriteRequest = struct {
    message_type: protocol.MessageType,
    payload: []const u8,
    attached_bytes: []const u8 = &.{},
    kind: PooledSshTransportClientWriteKind,
};

fn startPooledSshTransportClientFrameWrite(ctx: PooledClientContext, request: PooledClientFrameWriteRequest) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const client = ctx.client;
    if (client.write_kind != null or client.sink.hasPendingWrite()) {
        try client.pending_frame_writes.appendFrame(request.message_type, request.payload, request.attached_bytes, request.kind);
        try ensurePooledSshTransportClientSource(daemon_dispatcher, client);
        return;
    }
    try ensurePooledSshTransportClientSource(daemon_dispatcher, client);
    if (request.attached_bytes.len == 0) {
        try client.sink.writeFrame(request.message_type, request.payload);
    } else {
        try client.sink.writeFrameWithAttachedBytes(request.message_type, request.payload, request.attached_bytes);
    }
    client.write_kind = request.kind;
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);
}

fn startPooledSshTransportClientRemoteItemWrite(
    ctx: PooledClientContext,
    stream: pb.ClientRemoteItem,
    kind: PooledSshTransportClientWriteKind,
) !void {
    const allocator = ctx.transport.allocator;
    const payload = try protocol.encodeClientRemoteEnvelopePayload(allocator, protocol.clientRemoteEnvelopeContent());
    defer allocator.free(payload);
    const attached = try protocol.encodeClientRemoteItemPayload(allocator, stream);
    defer allocator.free(attached);
    try startPooledSshTransportClientFrameWrite(ctx, .{
        .message_type = .client_remote,
        .payload = payload,
        .attached_bytes = attached,
        .kind = kind,
    });
}

fn startPooledSshTransportClientRemoteEnvelopeWrite(
    ctx: PooledClientContext,
    envelope: pb.ClientRemoteEnvelope,
    kind: PooledSshTransportClientWriteKind,
) !void {
    const allocator = ctx.transport.allocator;
    const payload = try protocol.encodeClientRemoteEnvelopePayload(allocator, envelope);
    defer allocator.free(payload);
    try startPooledSshTransportClientFrameWrite(ctx, .{
        .message_type = .client_remote,
        .payload = payload,
        .kind = kind,
    });
}

fn startNextQueuedPooledSshTransportClientFrameWrite(ctx: PooledClientContext) !bool {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const client = ctx.client;
    if (client.write_kind != null or client.sink.hasPendingWrite()) return false;
    var next = client.pending_frame_writes.popFirst() orelse return false;
    defer next.deinit(client.transport.allocator);
    try ensurePooledSshTransportClientSource(daemon_dispatcher, client);
    if (next.attached_bytes.len == 0) {
        try client.sink.writeFrame(next.message_type, next.payload);
    } else {
        try client.sink.writeFrameWithAttachedBytes(next.message_type, next.payload, next.attached_bytes);
    }
    client.write_kind = next.kind;
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);
    return true;
}

fn startPooledClientConnectionEvent(
    ctx: PooledClientContext,
    event: pb.ConnectionEvent.event_union,
    kind: PooledSshTransportClientWriteKind,
) !void {
    const client = ctx.client;
    const payload = try protocol.encodeConnectionEventPayload(client.transport.allocator, event);
    defer client.transport.allocator.free(payload);
    try startPooledSshTransportClientFrameWrite(ctx, .{ .message_type = .client_daemon, .payload = payload, .kind = kind });
}

const PooledClientTransportError = struct {
    code: []const u8,
    message: []const u8,
    kind: PooledSshTransportClientWriteKind,
};

fn startPooledClientTransportError(ctx: PooledClientContext, error_info: PooledClientTransportError) !void {
    const client = ctx.client;
    const payload = try protocol.encodeErrorPayload(client.transport.allocator, .{
        .code = error_info.code,
        .message = error_info.message,
    });
    defer client.transport.allocator.free(payload);
    try startPooledSshTransportClientFrameWrite(ctx, .{ .message_type = .error_message, .payload = payload, .kind = error_info.kind });
}

const RemoteHangup = enum {
    none,
    send,

    fn shouldSend(self: RemoteHangup) bool {
        return self == .send;
    }

    fn fromBool(send_hangup: bool) RemoteHangup {
        return if (send_hangup) .send else .none;
    }
};

fn finishPooledClientAfterCurrentWrite(client: *PooledSshTransportClient, hangup: RemoteHangup) bool {
    if (client.write_kind != null or client.sink.hasPendingWrite()) {
        client.write_kind = .{ .finish_after_write = .{ .send_hangup = hangup.shouldSend() } };
        return true;
    }
    return false;
}

const PooledClientError = struct {
    code: []const u8,
    message: []const u8,
    // Some protocol errors must finish the current frame before telling the
    // remote side the stream is done. That preserves frame ordering while still
    // letting the failure path request a clean hang up.
    send_hangup: bool = false,
};

const PooledClientContext = struct {
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    client: *PooledSshTransportClient,
};

fn pooledClientContext(
    daemon_dispatcher: *dispatcher.Dispatcher,
    client: *PooledSshTransportClient,
) PooledClientContext {
    return .{
        .daemon_dispatcher = daemon_dispatcher,
        .transport = client.transport,
        .client = client,
    };
}

fn failPooledSshTransportClientWithError(ctx: PooledClientContext, error_info: PooledClientError) bool {
    const client = ctx.client;
    const hangup = RemoteHangup.fromBool(error_info.send_hangup);
    if (finishPooledClientAfterCurrentWrite(client, hangup)) return false;
    startPooledClientTransportError(ctx, .{
        .code = error_info.code,
        .message = error_info.message,
        .kind = .{ .finish_after_write = .{ .send_hangup = error_info.send_hangup } },
    }) catch {
        finishPooledSshTransportClient(ctx, hangup);
    };
    return false;
}

fn closeIdlePooledSshTransport(
    transport: *PooledSshTransport,
    daemon_dispatcher: *dispatcher.Dispatcher,
    task: *dispatcher.DispatchTask,
    _: dispatcher.TimerEvent,
) !dispatch_io.DispatchTaskStatus {
    _ = task;
    // Idle close is delayed so short sequential sessh invocations can reuse the
    // SSH connection. Any active client, cleanup request, or non-idle state
    // cancels the close attempt.
    if (transport.clients.items.len != 0 or
        transport.cleanup_queue.hasWork() or
        transport.state == .closed) return .done;
    daemon_log.infof(
        transport.allocator,
        "pooled ssh transport idle host={s} pool={s}",
        .{ transport.display_host, transport.key },
    );
    finishPooledSshTransport(daemon_dispatcher, transport);
    return .done;
}

// Move clients waiting on transport startup into stream-opening state once the
// pooled tunnel is ready. Each client gets a fresh remote stream id from the
// transport's pool.
fn activatePendingPooledSshTransportClients(daemon_dispatcher: *dispatcher.Dispatcher, transport: *PooledSshTransport) void {
    transport.idle_task.cancel();
    transport.bootstrap_failure_task.cancel();
    var index: usize = 0;
    while (index < transport.clients.items.len) {
        const client = transport.clients.items[index];
        if (client.state != .pending_transport) {
            index += 1;
            continue;
        }
        client.stream_id = transport.stream_ids.take();
        client.state = .opening_stream;
        client.read_paused = false;
        var initial_open = client.initial_open orelse {
            destroyPooledSshTransportClient(daemon_dispatcher, transport, client);
            continue;
        };
        client.initial_open = null;
        _ = openPooledSshTransportClientStreamFromOpen(
            pooledClientContext(daemon_dispatcher, client),
            &initial_open,
        ) catch {
            initial_open.deinit(transport.allocator);
            destroyPooledSshTransportClient(daemon_dispatcher, transport, client);
            continue;
        };
        initial_open.deinit(transport.allocator);
        index += 1;
    }
}

fn schedulePooledSshTransportIdleClose(daemon_dispatcher: *dispatcher.Dispatcher, transport: *PooledSshTransport) void {
    if (transport.state == .closed or
        transport.state == .closing or
        transport.clients.items.len != 0 or
        transport.cleanup_queue.hasWork() or
        transport.remote_write_kind != null or
        transport.idle_task.isScheduled()) return;
    if (!transport.idle_task.isInitialized()) {
        transport.idle_task = dispatcher.initTimerTask(
            PooledSshTransport,
            transport.allocator,
            transport,
            closeIdlePooledSshTransport,
        );
    }
    transport.idle_task.setTimerAfter(daemon_dispatcher, @intCast(pooled_ssh_transport_idle_close_ms));
    transport.idle_task.schedule(daemon_dispatcher) catch {
        finishPooledSshTransport(daemon_dispatcher, transport);
        return;
    };
}

fn beginClosingPooledSshTransport(daemon_dispatcher: *dispatcher.Dispatcher, transport: *PooledSshTransport) void {
    // Stop observing the SSH process before closing it so no further callbacks
    // race against teardown. Clients are failed/finished by the caller or close
    // path that requested this transition.
    _ = daemon_dispatcher;
    if (transport.state == .closed or transport.state == .closing) return;
    transport.state = .closing;
    transport.remote_task.cancel();
    transport.stderr_task.cancel();
    transport.stdin_task.cancel();
    transport.idle_task.cancel();
    transport.bootstrap_failure_task.cancel();
    pooled_ssh_registry.remove(transport);
}

fn updatePooledSshTransportRemoteReadSource(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    if (!transport.remote_source.isInitialized()) return;
    if (!transport.remote_task.isInitialized()) return;
    transport.remote_task.clearSources();
    if (!transport.remote_read_paused) {
        try transport.remote_task.requireSource(transport.remote_source);
    }
    if (transport.remote_task.sources.items.len == 0) {
        transport.remote_task.cancel();
    } else {
        try transport.remote_task.schedule(daemon_dispatcher);
    }
}

fn pausePooledSshTransportRemoteRead(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    if (transport.remote_read_paused) return;
    transport.remote_read_paused = true;
    try updatePooledSshTransportRemoteReadSource(daemon_dispatcher, transport);
}

fn resumePooledSshTransportRemoteRead(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    if (!transport.remote_read_paused) return;
    transport.remote_read_paused = false;
    try updatePooledSshTransportRemoteReadSource(daemon_dispatcher, transport);
}

fn updatePooledSshTransportClientSource(
    daemon_dispatcher: *dispatcher.Dispatcher,
    client: *PooledSshTransportClient,
) !void {
    if (!client.source.isInitialized()) return;
    if (!client.task.isInitialized()) return;
    client.task.clearSources();
    client.task.clearSinks();
    if (pooledSshTransportClientReadable(client)) {
        try client.task.requireSource(client.source);
    }
    if (client.write_kind != null or client.sink.hasPendingWrite()) {
        try client.task.requireSinkDrain(client.sink);
    }
    if (client.task.sources.items.len == 0 and client.task.sinks.items.len == 0) {
        client.task.cancel();
    } else {
        try client.task.schedule(daemon_dispatcher);
    }
}

fn pooledSshTransportClientReadable(client: *const PooledSshTransportClient) bool {
    return !client.read_paused and client.write_kind == null and !client.sink.hasPendingWrite() and switch (client.state) {
        .opening_stream, .active => true,
        .pending_transport, .done => false,
    };
}

fn ensurePooledSshTransportClientSource(
    daemon_dispatcher: *dispatcher.Dispatcher,
    client: *PooledSshTransportClient,
) !void {
    // A pooled client's local fd is framed sessh IPC. The Dispatcher owns the
    // matching Source/Sink pair so no other state machine can interleave writes
    // to the same fd.
    const desired_kind: PooledSshTransportClientSourceKind = .frame;
    if (client.source.isInitialized() and client.source_kind != desired_kind) {
        client.task.deinit();
        client.source.deinit();
        client.sink.deinit();
        client.source_kind = .none;
    }
    if (client.source.isInitialized()) {
        try updatePooledSshTransportClientSource(daemon_dispatcher, client);
        return;
    }
    switch (desired_kind) {
        .frame => {
            client.source = try daemon_dispatcher.frameSource(client.fd);
            errdefer client.source.deinit();
            client.sink = try daemon_dispatcher.frameSink(.{ .allocator = client.transport.allocator, .fd = client.fd });
            client.source_kind = .frame;
        },
        .none => unreachable,
    }
    client.task = dispatcher.initTask(
        PooledSshTransportClient,
        client.transport.allocator,
        client,
        readPooledSshTransportClient,
    );
    client.task.setSourceReadiness(.any);
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);
}

fn pausePooledSshTransportClientReads(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    for (transport.clients.items) |client| {
        if (client.state == .done or client.read_paused) continue;
        client.read_paused = true;
        try updatePooledSshTransportClientSource(daemon_dispatcher, client);
    }
}

fn resumePooledSshTransportClientReads(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    for (transport.clients.items) |client| {
        if (client.state == .done or !client.read_paused) continue;
        client.read_paused = false;
        try updatePooledSshTransportClientSource(daemon_dispatcher, client);
    }
}

fn handlePooledSshTransportClientFrame(
    ctx: PooledClientContext,
    frame: *const protocol.OwnedFrame,
) !bool {
    if (try handlePooledSshTransportClientControlFrame(ctx.daemon_dispatcher, ctx.client, frame)) return true;
    return switch (ctx.client.state) {
        .opening_stream => try openPooledSshTransportClientStream(ctx, frame),
        .active => try forwardPooledSshTransportClientFrame(ctx, frame),
        .pending_transport => true,
        .done => false,
    };
}

fn handlePooledSshTransportClientControlFrame(
    daemon_dispatcher: *dispatcher.Dispatcher,
    client: *PooledSshTransportClient,
    frame: *const protocol.OwnedFrame,
) !bool {
    if (frame.message_type != .daemon_tunnel) return false;
    var item = try protocol.decodePayload(pb.DaemonTunnelItem, client.transport.allocator, frame.payload);
    defer item.deinit(client.transport.allocator);
    switch (item.payload orelse return false) {
        .ping => {
            const pong_payload = try protocol.encodeDaemonTunnelPayload(client.transport.allocator, .{ .pong = .{} });
            defer client.transport.allocator.free(pong_payload);
            try startPooledSshTransportClientFrameWrite(pooledClientContext(daemon_dispatcher, client), .{ .message_type = .daemon_tunnel, .payload = pong_payload, .kind = .forwarded_from_daemon });
            return true;
        },
        .pong => return true,
        else => return false,
    }
}

// Interpret the first frame from a local client as its logical stream open. This
// sets the stream kind, injects filtered environment for terminal creates, and
// starts the mux-open sequence on the shared transport.
fn openPooledSshTransportClientStream(
    ctx: PooledClientContext,
    frame: *const protocol.OwnedFrame,
) !bool {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const client = ctx.client;
    const transport = ctx.transport;
    if (frame.message_type != .client_remote) {
        return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
            .code = "PROTOCOL_ERROR",
            .message = "expected terminal or proxy stream open",
        });
    }
    var envelope = try protocol.decodeClientRemoteEnvelope(transport.allocator, frame.payload);
    defer envelope.deinit(transport.allocator);
    const open = switch (envelope.message orelse {
        return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
            .code = "PROTOCOL_ERROR",
            .message = "expected terminal or proxy stream open",
        });
    }) {
        .open => |value| value,
        else => return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
            .code = "PROTOCOL_ERROR",
            .message = "expected terminal or proxy stream open",
        }),
    };
    var request = open.request orelse {
        return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
            .code = "PROTOCOL_ERROR",
            .message = "expected terminal or proxy stream open",
        });
    };
    return openPooledSshTransportClientStreamFromOpen(ctx, &request);
}

fn openPooledSshTransportClientStreamFromOpen(
    ctx: PooledClientContext,
    request: *pb.ClientRemoteOpen,
) !bool {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    switch (request.payload orelse {
        return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
            .code = "PROTOCOL_ERROR",
            .message = "expected terminal or proxy stream open",
        });
    }) {
        .terminal_emulator => |*open| {
            client.kind = .te;
            try appendFilteredClientEnvironmentToTerminalOpen(transport.allocator, client, open);
            open.isolation_mode = client.isolation_mode;
            try sendPooledTerminalMuxOpen(ctx, open.*);
        },
        .proxy => |open| {
            try sendPooledProxyMuxOpen(ctx, open);
        },
    }
    return true;
}

// Forward an active client's frames to the matching mux stream. Terminal,
// proxy, and proxy-diagnostics frames are deliberately separated so a client
// cannot switch protocols after opening its stream.
fn forwardPooledSshTransportClientFrame(
    ctx: PooledClientContext,
    frame: *const protocol.OwnedFrame,
) !bool {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    switch (frame.message_type) {
        .daemon_tunnel => {
            return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
                .code = "PROTOCOL_ERROR",
                .message = "local clients must not send daemon tunnel mux frames",
                .send_hangup = true,
            });
        },
        .client_remote => {
            switch (client.kind) {
                .te => {
                    var item = try protocol.decodeClientRemoteTerminalEmulatorItemFrame(transport.allocator, frame);
                    defer item.deinit(transport.allocator);
                    try sendPooledTerminalMuxPayload(ctx, item);
                },
                .proxy => {
                    try forwardPooledProxyClientItem(ctx, frame);
                },
                .unknown => {
                    return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
                        .code = "PROTOCOL_ERROR",
                        .message = "unexpected client remote frame",
                        .send_hangup = true,
                    });
                },
            }
        },
        .client_daemon => {
            if (client.kind != .proxy or !client.proxy_guid.isSet()) {
                return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
                    .code = "PROTOCOL_ERROR",
                    .message = "unexpected proxy diagnostics frame",
                    .send_hangup = true,
                });
            }
            try proxy_diagnostics_router.forwardFromStream(.{
                .allocator = transport.allocator,
                .daemon_dispatcher = daemon_dispatcher,
                .guid = client.proxy_guid.slice(),
                .frame = frame.*,
            });
        },
        else => {
            return failPooledSshTransportClientWithError(pooledClientContext(daemon_dispatcher, client), .{
                .code = "PROTOCOL_ERROR",
                .message = "unexpected terminal client frame",
                .send_hangup = true,
            });
        },
    }
    return true;
}

fn appendFilteredClientEnvironmentToTerminalOpen(
    allocator: std.mem.Allocator,
    client: *const PooledSshTransportClient,
    open: *pb.TerminalEmulatorItem.Open,
) !void {
    if (open.create) |*create| {
        try client_env.appendFilteredToTerminalCreate(
            allocator,
            client.client_environment.items,
            client.send_env,
            create,
        );
    }
}

// Send terminal stream startup as one mux open carrying the typed terminal
// request. Ordered stream payload indices start with the first post-open item.
fn sendPooledTerminalMuxOpen(
    ctx: PooledClientContext,
    request: pb.TerminalEmulatorItem.Open,
) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    var envelope_open_bytes: ?[]u8 = try mux_tunnel.encodeMuxEnvelopeOpenFrameBytes(
        transport.allocator,
        client.stream_id,
        protocol.clientRemoteOpenTerminal(request),
    );
    errdefer if (envelope_open_bytes) |value| transport.allocator.free(value);
    client.read_paused = true;
    try ensurePooledSshTransportClientSource(daemon_dispatcher, client);
    try pausePooledSshTransportClientReads(daemon_dispatcher, transport);
    const owned_envelope_open_bytes = envelope_open_bytes.?;
    envelope_open_bytes = null;
    try startPooledSshTransportRemoteFrameBytes(transport, daemon_dispatcher, .{
        .bytes = owned_envelope_open_bytes,
        .kind = .{ .client_mux_envelope_open = client },
    });
    client.startup_timing.noteMuxOpenSent();
}

// Send proxy stream startup as one mux open carrying the typed proxy request.
fn sendPooledProxyMuxOpen(
    ctx: PooledClientContext,
    request: pb.ProxyStreamItem.Open,
) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    const canonical = try guid_ref.canonicalProxyGuid(transport.allocator, request.proxy_guid);
    defer transport.allocator.free(canonical);
    client.kind = .proxy;
    try client.proxy_guid.set(canonical);
    try proxy_diagnostics_router.registerStream(.{
        .allocator = transport.allocator,
        .guid = canonical,
        .fd = client.fd,
        .sink = .{
            .ctx = client,
            .writeFrame = queueProxyDiagnosticsFrameToPooledClient,
        },
    });
    var envelope_open_bytes: ?[]u8 = try mux_tunnel.encodeMuxEnvelopeOpenFrameBytes(
        transport.allocator,
        client.stream_id,
        protocol.clientRemoteOpenProxy(request),
    );
    errdefer if (envelope_open_bytes) |value| transport.allocator.free(value);
    client.read_paused = true;
    try ensurePooledSshTransportClientSource(daemon_dispatcher, client);
    try pausePooledSshTransportClientReads(daemon_dispatcher, transport);
    const owned_envelope_open_bytes = envelope_open_bytes.?;
    envelope_open_bytes = null;
    try startPooledSshTransportRemoteFrameBytes(transport, daemon_dispatcher, .{
        .bytes = owned_envelope_open_bytes,
        .kind = .{ .client_mux_envelope_open = client },
    });
    client.startup_timing.noteMuxOpenSent();
}

fn forwardPooledProxyClientItem(
    ctx: PooledClientContext,
    frame: *const protocol.OwnedFrame,
) !void {
    const transport = ctx.transport;
    const client = ctx.client;
    var envelope = try protocol.decodeClientRemoteEnvelope(transport.allocator, frame.payload);
    defer envelope.deinit(transport.allocator);
    switch (envelope.message orelse return error.MissingClientRemoteItemMessage) {
        .content => {
            var stream_frame = try protocol.decodeClientRemoteItem(transport.allocator, frame.attached_bytes);
            defer stream_frame.deinit(transport.allocator);
            switch (stream_frame.message orelse return error.MissingClientRemoteItemMessage) {
                .payload => |stream_payload| {
                    const proxy = switch (stream_payload.item orelse return error.MissingClientRemotePayloadItem) {
                        .proxy => |proxy_item| proxy_item,
                        else => return error.UnexpectedClientRemotePayloadItem,
                    };
                    try sendPooledProxyMuxPayload(ctx, proxy);
                },
                .@"resume", .resume_ok, .ack => {
                    _ = failPooledSshTransportClientWithError(pooledClientContext(ctx.daemon_dispatcher, client), .{
                        .code = "PROTOCOL_ERROR",
                        .message = "unexpected proxy stream control frame",
                        .send_hangup = true,
                    });
                    return;
                },
            }
        },
        .eof => try sendPooledProxyMuxEof(ctx),
        .reset => |reset| try sendPooledProxyMuxReset(ctx, reset),
        .open, .open_ok => {
            _ = failPooledSshTransportClientWithError(pooledClientContext(ctx.daemon_dispatcher, client), .{
                .code = "PROTOCOL_ERROR",
                .message = "unexpected proxy stream envelope",
                .send_hangup = true,
            });
            return;
        },
    }
}

fn sendPooledProxyMuxPayload(
    ctx: PooledClientContext,
    item: pb.ProxyStreamItem,
) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    var bytes: ?[]u8 = try mux_tunnel.encodeMuxEnvelopeContentFrameBytes(
        transport.allocator,
        client.stream_id,
        protocol.clientRemoteItemPayload(client.outbound_next_index, .{ .proxy = item }),
    );
    errdefer if (bytes) |value| transport.allocator.free(value);
    client.read_paused = true;
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);
    try pausePooledSshTransportClientReads(daemon_dispatcher, transport);
    const owned_bytes = bytes.?;
    bytes = null;
    try startPooledSshTransportRemoteFrameBytes(transport, daemon_dispatcher, .{ .bytes = owned_bytes, .kind = .{ .client_to_daemon = client } });
    client.outbound_next_index +|= 1;
}

fn sendPooledProxyMuxEof(ctx: PooledClientContext) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    var bytes: ?[]u8 = try mux_tunnel.encodeMuxEnvelopeFrameBytes(
        transport.allocator,
        protocol.muxEnvelopeEof(client.stream_id),
    );
    errdefer if (bytes) |value| transport.allocator.free(value);
    client.read_paused = true;
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);
    try pausePooledSshTransportClientReads(daemon_dispatcher, transport);
    const owned_bytes = bytes.?;
    bytes = null;
    try startPooledSshTransportRemoteFrameBytes(transport, daemon_dispatcher, .{
        .bytes = owned_bytes,
        .kind = .{ .client_to_daemon_finish = .{
            .client = client,
            .send_hangup = false,
        } },
    });
}

fn sendPooledProxyMuxReset(
    ctx: PooledClientContext,
    reset: pb.ClientRemoteEnvelope.Reset,
) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    var bytes: ?[]u8 = try mux_tunnel.encodeMuxEnvelopeFrameBytes(
        transport.allocator,
        protocol.muxEnvelopeReset(client.stream_id, reset.code, reset.message),
    );
    errdefer if (bytes) |value| transport.allocator.free(value);
    client.read_paused = true;
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);
    try pausePooledSshTransportClientReads(daemon_dispatcher, transport);
    const owned_bytes = bytes.?;
    bytes = null;
    try startPooledSshTransportRemoteFrameBytes(transport, daemon_dispatcher, .{
        .bytes = owned_bytes,
        .kind = .{ .client_to_daemon_finish = .{
            .client = client,
            .send_hangup = false,
        } },
    });
}

fn queueProxyDiagnosticsFrameToPooledClient(ctx: *anyopaque, daemon_dispatcher: *dispatcher.Dispatcher, frame: protocol.OwnedFrame) !void {
    const client: *PooledSshTransportClient = @ptrCast(@alignCast(ctx));
    try startPooledSshTransportClientFrameWrite(pooledClientContext(daemon_dispatcher, client), .{ .message_type = frame.message_type, .payload = frame.payload, .kind = .forwarded_from_daemon });
}

fn sendPooledTerminalMuxPayload(
    ctx: PooledClientContext,
    item: pb.TerminalEmulatorItem,
) !void {
    // Convert a client_remote terminal item into a daemon-tunnel mux payload and
    // pause client reads until that frame is accepted by the shared SSH writer.
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    var bytes: ?[]u8 = try mux_tunnel.encodeMuxEnvelopeContentFrameBytes(
        transport.allocator,
        client.stream_id,
        protocol.clientRemoteItemPayload(client.outbound_next_index, .{ .terminal_emulator = item }),
    );
    errdefer if (bytes) |value| transport.allocator.free(value);
    client.read_paused = true;
    try updatePooledSshTransportClientSource(daemon_dispatcher, client);
    try pausePooledSshTransportClientReads(daemon_dispatcher, transport);
    const owned_bytes = bytes.?;
    bytes = null;
    try startPooledSshTransportRemoteFrameBytes(transport, daemon_dispatcher, .{ .bytes = owned_bytes, .kind = .{ .client_to_daemon = client } });
    client.outbound_next_index +|= 1;
}

// Dispatch one frame from the remote daemon. Tunnel-level cleanup/control is
// handled on the transport; mux envelopes are routed to the client that owns
// the remote stream id.
fn handlePooledRemoteFrame(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    frame: protocol.OwnedFrame,
) !bool {
    if (frame.message_type != .daemon_tunnel) return error.UnexpectedRemoteFrameType;
    var item = try protocol.decodePayload(pb.DaemonTunnelItem, transport.allocator, frame.payload);
    defer item.deinit(transport.allocator);
    const payload = item.payload orelse return error.MissingDaemonTunnelPayload;
    switch (payload) {
        .remote_process_started => |started| {
            try handlePooledRemoteProcessStarted(daemon_dispatcher, transport, started);
            return true;
        },
        .remote_process_cleanup_response => |response| {
            transport.cleanup_queue.noteResponse();
            if (response.process) |process| {
                daemon_log.infof(
                    transport.allocator,
                    "cleanup response received host={s} guid={s}",
                    .{ transport.display_host, process.guid },
                );
            }
            daemon_cleanup.handleRemoteProcessCleanupResponse(transport.allocator, response);
            try startNextPendingCleanupRequest(daemon_dispatcher, transport);
            return true;
        },
        .mux_envelope => |mux| {
            item.payload = null;
            return handlePooledRemoteMuxEnvelope(daemon_dispatcher, transport, mux, &frame);
        },
        .ping => {
            try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
            const pong_payload = try protocol.encodeDaemonTunnelPayload(transport.allocator, .{ .pong = .{} });
            defer transport.allocator.free(pong_payload);
            try startPooledSshTransportRemoteFrameWrite(transport, daemon_dispatcher, .{ .message_type = .daemon_tunnel, .payload = pong_payload, .kind = .pong });
            return true;
        },
        .pong => return true,
        else => {
            daemon_log.infof(
                transport.allocator,
                "unexpected daemon tunnel payload host={s} payload={s}",
                .{ transport.display_host, @tagName(std.meta.activeTag(payload)) },
            );
            return error.UnexpectedDaemonTunnelPayload;
        },
    }
}

fn handlePooledTransportControlFrame(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    frame: *const protocol.OwnedFrame,
) !bool {
    // Transport-control frames are tunnel-level health checks, not logical
    // stream payloads. Handle ping/pong here before stream routing tries to
    // decode the frame as terminal or proxy traffic.
    if (frame.message_type != .daemon_tunnel) return false;
    var item = try protocol.decodePayload(pb.DaemonTunnelItem, transport.allocator, frame.payload);
    defer item.deinit(transport.allocator);
    switch (item.payload orelse return false) {
        .ping => {
            try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
            const pong_payload = try protocol.encodeDaemonTunnelPayload(transport.allocator, .{ .pong = .{} });
            defer transport.allocator.free(pong_payload);
            try startPooledSshTransportRemoteFrameWrite(transport, daemon_dispatcher, .{ .message_type = .daemon_tunnel, .payload = pong_payload, .kind = .pong });
            return true;
        },
        .pong => return true,
        else => return false,
    }
}

fn handlePooledRemoteMuxEnvelope(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    mux_frame: pb.DaemonTunnelItem.MuxEnvelope,
    frame: *const protocol.OwnedFrame,
) !bool {
    var owned_mux_frame = mux_frame;
    defer owned_mux_frame.deinit(transport.allocator);
    const client = findPooledSshTransportClient(transport, owned_mux_frame.client_stream_id) orelse {
        return true;
    };
    const client_ctx = pooledClientContext(daemon_dispatcher, client);
    const message = owned_mux_frame.message orelse return error.MissingMuxEnvelopeMessage;
    if (client.kind == .proxy) {
        return handlePooledRemoteProxyMuxEnvelope(client_ctx, message, frame);
    }
    return handlePooledRemoteTerminalMuxEnvelope(client_ctx, message, frame);
}

fn notePooledMuxOpenOk(client: *PooledSshTransportClient) void {
    client.startup_timing.noteOpenOk();
}

fn notePooledMuxFirstPayload(transport: *PooledSshTransport, client: *PooledSshTransportClient) void {
    if (!client.startup_timing.noteFirstPayload()) return;
    logPooledSshTransportClientStartupTiming(transport, client);
}

// Apply remote proxy mux controls locally. Payloads are unwrapped into local
// client-remote proxy items; mux ACKs stay inside the daemon-to-daemon
// layer.
fn handlePooledRemoteProxyMuxEnvelope(
    ctx: PooledClientContext,
    message: protocol.MuxEnvelopeMessage,
    frame: *const protocol.OwnedFrame,
) !bool {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    switch (message) {
        .open_ok => {
            notePooledMuxOpenOk(client);
        },
        .content => {
            var stream = try protocol.decodeMuxEnvelopeContentItem(transport.allocator, frame);
            defer stream.deinit(transport.allocator);
            switch (stream.message orelse return error.MissingReturnedMuxContentItemMessage) {
                .payload => |payload| try handlePooledRemoteProxyMuxPayload(ctx, payload),
                .@"resume", .resume_ok, .ack => {},
            }
        },
        .reset => |reset| {
            notePooledMuxFirstPayload(transport, client);
            daemon_log.infof(
                transport.allocator,
                "pooled proxy stream reset host={s} stream_id={}",
                .{ transport.display_host, client.stream_id },
            );
            startPooledClientProxyReset(ctx, reset) catch finishPooledSshTransportClient(ctx, .none);
            return true;
        },
        .eof => {
            notePooledMuxFirstPayload(transport, client);
            daemon_log.infof(
                transport.allocator,
                "pooled proxy stream eof host={s} stream_id={}",
                .{ transport.display_host, client.stream_id },
            );
            startPooledClientProxyEof(ctx) catch finishPooledSshTransportClient(ctx, .none);
            return true;
        },
        .window_update => {},
        .open => return error.UnexpectedReturnedMuxOpen,
    }
    _ = daemon_dispatcher;
    return true;
}

fn handlePooledRemoteProxyMuxPayload(
    ctx: PooledClientContext,
    payload: pb.ClientRemoteItem.Payload,
) !void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    notePooledMuxFirstPayload(transport, client);
    const proxy_item = switch (payload.item orelse return error.MissingMuxPayloadItem) {
        .proxy => |proxy| proxy,
        else => return error.UnexpectedMuxPayloadItem,
    };
    if (payload.index < client.inbound_next_index) {
        try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
        try sendPooledProxyAck(ctx);
        return;
    }
    if (payload.index > client.inbound_next_index) return error.StreamOffsetGap;
    client.inbound_next_index +|= 1;
    try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
    try startPooledSshTransportClientRemoteItemWrite(
        ctx,
        protocol.clientRemoteItemPayload(payload.index, .{ .proxy = proxy_item }),
        .proxy_payload,
    );
}

fn startPooledClientProxyEof(ctx: PooledClientContext) !void {
    try startPooledSshTransportClientRemoteEnvelopeWrite(
        ctx,
        protocol.clientRemoteEnvelopeEof(),
        .{ .finish_after_write = .{ .send_hangup = false } },
    );
}

fn startPooledClientProxyReset(
    ctx: PooledClientContext,
    reset: pb.DaemonTunnelItem.MuxEnvelope.Reset,
) !void {
    try startPooledSshTransportClientRemoteEnvelopeWrite(
        ctx,
        protocol.clientRemoteEnvelopeReset(reset.code, reset.message),
        .{ .finish_after_write = .{ .send_hangup = false } },
    );
}

// Forward terminal mux output to the visible client. Reset and EOF are terminal
// stream endings, while payload frames are rewrapped as client_remote messages.
fn handlePooledRemoteTerminalMuxEnvelope(
    ctx: PooledClientContext,
    message: protocol.MuxEnvelopeMessage,
    frame: *const protocol.OwnedFrame,
) !bool {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    switch (message) {
        .open_ok => notePooledMuxOpenOk(client),
        .content => {
            var stream = try protocol.decodeMuxEnvelopeContentItem(transport.allocator, frame);
            defer stream.deinit(transport.allocator);
            switch (stream.message orelse return error.MissingReturnedMuxContentItemMessage) {
                .payload => |payload| try handlePooledRemoteTerminalMuxPayload(ctx, payload),
                .@"resume", .resume_ok, .ack => {},
            }
        },
        .reset => |reset| {
            try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
            try startPooledClientTransportError(ctx, .{
                .code = reset.code,
                .message = reset.message,
                .kind = .{ .finish_after_write = .{ .send_hangup = false } },
            });
        },
        .eof => {
            notePooledMuxFirstPayload(transport, client);
            if (finishPooledClientAfterCurrentWrite(client, .none)) return true;
            finishPooledSshTransportClient(ctx, .none);
        },
        .window_update => {},
        .open => return error.UnexpectedReturnedMuxOpen,
    }
    return true;
}

fn handlePooledRemoteTerminalMuxPayload(
    ctx: PooledClientContext,
    payload: pb.ClientRemoteItem.Payload,
) !void {
    // Terminal mux payloads become client_remote frames for the visible client.
    // The mux payload index is tracked before forwarding so reconnect can
    // resume from the correct terminal stream point.
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    notePooledMuxFirstPayload(transport, client);
    const te_item = switch (payload.item orelse return error.MissingMuxPayloadItem) {
        .terminal_emulator => |terminal_emulator| terminal_emulator,
        else => return error.UnexpectedMuxPayloadItem,
    };
    client.inbound_next_index = @max(client.inbound_next_index, payload.index +| 1);
    try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
    try startPooledSshTransportClientRemoteItemWrite(
        ctx,
        protocol.clientRemoteItemPayload(payload.index, .{ .terminal_emulator = te_item }),
        .forwarded_from_daemon,
    );
    if (te_item.payload) |te_payload| {
        if (te_payload == .session_ended) client.session_ended = true;
    }
}

// Persist cleanup identity for the remote worker/session before acknowledging it
// to the remote daemon. If the local client dies later, this record is what lets
// another daemon ask the remote side to hang up the process.
fn handlePooledRemoteProcessStarted(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    started: pb.DaemonTunnelItem.RemoteProcessStarted,
) !void {
    const process = started.process orelse return error.UnexpectedDaemonFrame;
    const client = findPooledSshTransportClient(transport, started.stream_id) orelse return;
    if (client.remote_cleanup) |*existing| existing.deinit(transport.allocator);
    client.remote_cleanup = try RemoteCleanupIdentity.fromProto(transport.allocator, process);
    const local_cleanup = client.local_cleanup orelse {
        daemon_log.infof(
            transport.allocator,
            "cleanup record skipped host={s} guid={s} reason=missing-local-process-identity",
            .{ transport.display_host, process.guid },
        );
        return;
    };
    daemon_cleanup.recordRemoteProcessStarted(.{
        .allocator = transport.allocator,
        .local = local_cleanup,
        .endpoint = .{
            .user = transport.resolved_user,
            .host = transport.resolved_host,
            .port = transport.resolved_port,
        },
        .process = process,
    }) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "cleanup record failed host={s} guid={s} error={t}",
            .{ transport.display_host, process.guid, err },
        );
        return;
    };
    try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
    const payload = try protocol.encodeDaemonTunnelPayload(transport.allocator, .{ .remote_process_recorded = .{
        .stream_id = started.stream_id,
    } });
    defer transport.allocator.free(payload);
    try startPooledSshTransportRemoteFrameWrite(transport, daemon_dispatcher, .{ .message_type = .daemon_tunnel, .payload = payload, .kind = .remote_process_recorded });
    daemon_log.infof(
        transport.allocator,
        "cleanup record stored host={s} guid={s}",
        .{ transport.display_host, process.guid },
    );
}

fn startPooledRemoteProcessCleanupRequest(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    remote: RemoteCleanupIdentity,
) !void {
    daemon_log.infof(
        transport.allocator,
        "cleanup request sending host={s} guid={s}",
        .{ transport.display_host, remote.guid },
    );
    const payload = try protocol.encodeDaemonTunnelPayload(transport.allocator, .{
        .remote_process_cleanup_request = .{ .process = remote.toProto() },
    });
    defer transport.allocator.free(payload);
    try startPooledSshTransportRemoteFrameWrite(transport, daemon_dispatcher, .{ .message_type = .daemon_tunnel, .payload = payload, .kind = .cleanup_request });
    transport.cleanup_queue.noteStarted();
}

// Serialize cleanup requests on the same remote write slot used by mux traffic.
// This avoids interleaving a cleanup request with a partially-written stream
// frame on the shared SSH stdin pipe.
fn startNextPendingCleanupRequest(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    if (transport.state != .ready) return;
    if (transport.remote_write_kind != null) return;
    var request = transport.cleanup_queue.popPending() orelse {
        if (transport.cleanup_queue.hasInFlight()) return;
        schedulePooledSshTransportIdleClose(daemon_dispatcher, transport);
        return;
    };
    defer request.deinit(transport.allocator);
    daemon_log.infof(
        transport.allocator,
        "cleanup record queued remote cleanup host={s} guid={s}",
        .{ transport.display_host, request.remote.guid },
    );
    try startPooledRemoteProcessCleanupRequest(daemon_dispatcher, transport, request.remote);
}

fn queuePendingRemoteCleanupRequest(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    remote: RemoteCleanupIdentity,
) void {
    // Cleanup requests share the pooled SSH transport with user streams. Queue
    // them behind any active write so local client teardown never blocks on a
    // remote cleanup command.
    transport.cleanup_queue.enqueueRemote(transport.allocator, remote) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "client disconnect remote cleanup queue failed host={s} guid={s} error={t}",
            .{ transport.display_host, remote.guid, err },
        );
        return;
    };
    startNextPendingCleanupRequest(daemon_dispatcher, transport) catch |err| {
        daemon_log.infof(
            transport.allocator,
            "client disconnect remote cleanup request queued host={s} guid={s} wait_reason={t}",
            .{ transport.display_host, remote.guid, err },
        );
    };
}

fn findPooledSshTransportClient(transport: *PooledSshTransport, stream_id: u64) ?*PooledSshTransportClient {
    for (transport.clients.items) |client| {
        if (client.stream_id == stream_id and client.state != .done) return client;
    }
    return null;
}

// Finish one local client and decide whether remote cleanup is required. Normal
// terminal/proxy completion deletes the durable record; local disconnect before
// remote end sends or queues a cleanup request.
fn finishPooledSshTransportClient(ctx: PooledClientContext, hangup: RemoteHangup) void {
    const daemon_dispatcher = ctx.daemon_dispatcher;
    const transport = ctx.transport;
    const client = ctx.client;
    const send_hangup = hangup.shouldSend();

    if (client.kind == .proxy) proxy_diagnostics_router.unregisterStream(client.fd);
    if (send_hangup and client.state == .active and transport.state != .closing and transport.state != .closed) {
        if (!client.session_ended) {
            if (client.remote_cleanup) |remote| {
                daemon_log.infof(
                    transport.allocator,
                    "client disconnected; requesting remote cleanup host={s} guid={s}",
                    .{ transport.display_host, remote.guid },
                );
                startPooledRemoteProcessCleanupRequest(daemon_dispatcher, transport, remote) catch |err| {
                    daemon_log.infof(
                        transport.allocator,
                        "client disconnect remote cleanup request queued host={s} guid={s} error={t}",
                        .{ transport.display_host, remote.guid, err },
                    );
                    queuePendingRemoteCleanupRequest(daemon_dispatcher, transport, remote);
                };
            } else {
                daemon_log.infof(
                    transport.allocator,
                    "client disconnected before cleanup identity was recorded host={s}",
                    .{transport.display_host},
                );
            }
        }
    } else if (!send_hangup) {
        if (client.remote_cleanup) |remote| {
            daemon_cleanup.deleteRecordByGuid(transport.allocator, remote.guid);
        }
    }
    destroyPooledSshTransportClient(daemon_dispatcher, transport, client);
    if (transport.state == .closing) {
        if (transport.clients.items.len == 0) finishPooledSshTransport(daemon_dispatcher, transport);
        return;
    }
    if (transport.remote_write_kind == null and !pooledSshTransportHasClientWrites(transport)) {
        resumePooledSshTransportRemoteRead(daemon_dispatcher, transport) catch |err| {
            daemon_log.infof(
                transport.allocator,
                "pooled ssh transport remote read resume failed host={s} pool={s} error={t}",
                .{ transport.display_host, transport.key, err },
            );
        };
    }
    schedulePooledSshTransportIdleClose(daemon_dispatcher, transport);
}

// Handle loss of the pooled daemon tunnel. Queue the disconnect event behind any
// ordinary in-flight client write so reconnectable clients see transport loss
// before EOF. If a client was already finishing after a terminal stream reset or
// EOF, that final-write state still closes the client before this queued event.
fn notifyPooledSshTransportRemoteClosed(daemon_dispatcher: *dispatcher.Dispatcher, transport: *PooledSshTransport) void {
    daemon_log.infof(transport.allocator, "ssh transport disconnected from daemon host={s}", .{transport.display_host});
    beginClosingPooledSshTransport(daemon_dispatcher, transport);
    var index: usize = 0;
    while (index < transport.clients.items.len) {
        const client = transport.clients.items[index];
        startPooledClientConnectionEvent(
            pooledClientContext(daemon_dispatcher, client),
            .{ .daemon_disconnected = .{} },
            .{ .finish_after_write = .{ .send_hangup = false } },
        ) catch {
            destroyPooledSshTransportClient(daemon_dispatcher, transport, client);
            continue;
        };
        index += 1;
    }
    if (transport.clients.items.len == 0) finishPooledSshTransport(daemon_dispatcher, transport);
}

fn forwardPooledSshTransportStderr(
    daemon_dispatcher: *dispatcher.Dispatcher,
    transport: *PooledSshTransport,
) !void {
    // Fan one OpenSSH stderr chunk to visible clients as connection diagnostics.
    if (transport.stderr_source.eof()) {
        transport.stderr_task.cancel();
        transport.stderr_source.deinit();
        return;
    }
    if (!transport.stderr_source.available()) return;
    const bytes = transport.stderr_source.readBytes();
    var started_write = false;
    for (transport.clients.items) |client| {
        if (client.state == .done) continue;
        if (client.write_kind != null or client.sink.hasPendingWrite()) continue;
        try startPooledClientConnectionEvent(pooledClientContext(daemon_dispatcher, client), .{ .ssh_stderr = .{ .data = bytes } }, .forwarded_from_daemon);
        started_write = true;
    }
    if (started_write) try pausePooledSshTransportRemoteRead(daemon_dispatcher, transport);
}

// Tear down a pooled transport and all clients still attached to it. This is the
// only path that decrements the active transport count and frees the registry
// entry.
fn finishPooledSshTransport(daemon_dispatcher: *dispatcher.Dispatcher, transport: *PooledSshTransport) void {
    _ = daemon_dispatcher;
    if (transport.state == .closed) return;
    daemon_log.infof(
        transport.allocator,
        "pooled ssh transport closed host={s} pool={s}",
        .{ transport.display_host, transport.key },
    );
    transport.state = .closed;
    transport.remote_task.cancel();
    transport.stderr_task.cancel();
    transport.stdin_task.cancel();
    transport.idle_task.cancel();
    transport.bootstrap_failure_task.cancel();
    pooled_ssh_registry.remove(transport);
    while (transport.clients.items.len > 0) {
        const client = transport.clients.items[0];
        destroyPooledSshTransportClient(null, transport, client);
    }
    pooled_ssh_registry.finishDestroy(transport);
}

fn destroyPooledSshTransportClient(
    daemon_dispatcher: ?*dispatcher.Dispatcher,
    transport: *PooledSshTransport,
    client: *PooledSshTransportClient,
) void {
    // A pooled transport can outlive any individual visible client. Destroying a
    // client therefore only removes its fd/source and stream bookkeeping; the
    // shared SSH process stays alive until idle policy closes the pool.
    if (client.done) return;
    logPooledSshTransportClientStartupTiming(transport, client);
    daemon_log.infof(
        transport.allocator,
        "pooled ssh transport client finished host={s} pool={s} stream_id={}",
        .{ transport.display_host, transport.key, client.stream_id },
    );
    _ = daemon_dispatcher;
    client.state = .done;
    client.done = true;
    client.task.cancel();
    var index: usize = 0;
    while (index < transport.clients.items.len) : (index += 1) {
        if (transport.clients.items[index] != client) continue;
        _ = transport.clients.swapRemove(index);
        break;
    }
    if (client.fd >= 0) {
        _ = c.close(client.fd);
        client.fd = -1;
    }
    client.deinit(transport.allocator);
    transport.allocator.destroy(client);
}

fn logPooledSshTransportClientStartupTiming(transport: *PooledSshTransport, client: *PooledSshTransportClient) void {
    if (!client.startup_timing.markLogged()) return;
    const measurements = client.startup_timing.measurements();
    daemon_log.infof(
        transport.allocator,
        "pooled ssh transport client startup host={s} pool={s} stream_id={} kind={s} request_to_open_ms={} open_to_open_ok_ms={} open_ok_to_first_payload_ms={} request_to_first_payload_ms={}",
        .{
            transport.display_host,
            transport.key,
            client.stream_id,
            pooledSshTransportClientKindName(client.kind),
            measurements.request_to_open_ms,
            measurements.open_to_open_ok_ms,
            measurements.open_ok_to_first_payload_ms,
            measurements.request_to_first_payload_ms,
        },
    );
}

fn pooledSshTransportClientKindName(kind: PooledSshTransportClientKind) []const u8 {
    return switch (kind) {
        .unknown => "unknown",
        .te => "te",
        .proxy => "proxy",
    };
}

fn startPooledClientSshFailure(ctx: PooledClientContext, target: SshTarget, term: ?std.process.Child.Term) !bool {
    // If SSH fails before the mux tunnel is ready, surface that failure to the
    // waiting client as a daemon error frame. Once SSH exits successfully or
    // after the tunnel is established, normal stream close handling takes over.
    const client = ctx.client;
    const value = term orelse return false;
    switch (value) {
        .Exited => |code| {
            if (code == 0) return false;
            const message = try ssh_failure.visibleMessage(client.transport.allocator, target, value);
            defer client.transport.allocator.free(message);
            var code_buf: [64]u8 = undefined;
            const error_code = try std.fmt.bufPrint(&code_buf, "SSH_TRANSPORT_EXITED_{}", .{@min(code, 255)});
            try startPooledClientTransportError(ctx, .{
                .code = error_code,
                .message = message,
                .kind = .{ .finish_after_write = .{ .send_hangup = false } },
            });
            return true;
        },
        .Signal => |_| {
            const message = try ssh_failure.visibleMessage(client.transport.allocator, target, value);
            defer client.transport.allocator.free(message);
            try startPooledClientTransportError(ctx, .{
                .code = "SSH_TRANSPORT_EXITED_255",
                .message = message,
                .kind = .{ .finish_after_write = .{ .send_hangup = false } },
            });
            return true;
        },
        else => return false,
    }
}
