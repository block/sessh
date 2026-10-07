// Proxy-stream worker and reconnect loop. It keeps OpenSSH's byte stream clean
// while bridging local proxy payload frames and presenting diagnostics on a
// separate local channel when available.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;

const core_blocking = @import("../core/blocking.zig");
const core_fds = @import("../core/fds.zig");
const dispatcher = @import("../core/dispatcher.zig");
const app_allocator = @import("../core/app_allocator.zig");
const non_suspending_timer = @import("../core/non_suspending_timer.zig");
const daemon_log = @import("../daemon/log.zig");
const protocol = @import("../protocol/mod.zig");
const frame_sink_writer = @import("../protocol/frame_sink_writer.zig");
const protocol_test_helpers = if (builtin.is_test) @import("../protocol/test_helpers.zig") else struct {};
const dispatch_io = @import("../core/dispatch_io.zig");
const client_log = @import("../core/client_log.zig");
const proxy_diagnostics = @import("proxy_diagnostics_channel.zig");
const reconnect = @import("../reconnect/mod.zig");
const byte_stream = @import("byte_stream.zig");
const local_stream_interrupt = @import("local_stream_interrupt.zig");
const mux_proxy = @import("mux_proxy.zig");
const proxy_remote = @import("proxy_remote.zig");
const raw_bridge = @import("raw_bridge.zig");
const status_output = @import("status_output.zig");
const stream_input_control = @import("stream_input_control.zig");
const stream_liveness = @import("stream_liveness.zig");
const pb = protocol.pb;

const max_buffered_bytes = 1024 * 1024;
const max_chunk_bytes = 16 * 1024;
const interrupt_source_bytes = 64;
const proxy_mux_stream_id: u64 = 1;
const StreamState = byte_stream.StreamState;
const StreamInputControl = stream_input_control.StreamInputControl;
const StreamControlAction = stream_input_control.StreamControlAction;
const StreamLiveness = stream_liveness.StreamLiveness;
const LocalStreamInterrupt = local_stream_interrupt.LocalStreamInterrupt;

const ProxyDataPayload = struct {
    offset: u64,
    data: []const u8,
};

const StreamOutcome = union(enum) {
    complete,
    transport_closed,
    unresponsive,
    replacement: c.fd_t,
};

pub const StreamReconnectStatusMode = status_output.Mode;
pub const forwardRawDuplex = raw_bridge.forwardRawDuplex;
pub const ProxyMuxContext = mux_proxy.ProxyMuxContext;
pub const ProxyMuxStream = mux_proxy.ProxyMuxStream;
pub const closeProxyMuxStreams = mux_proxy.closeProxyMuxStreams;
pub const closeProxyMuxStream = mux_proxy.closeProxyMuxStream;
pub const handleProxyMuxEnvelope = mux_proxy.handleProxyMuxEnvelope;
pub const handleProxyMuxOpen = mux_proxy.handleProxyMuxOpen;
pub const forwardProxyRemoteFrameToMux = mux_proxy.forwardProxyRemoteFrameToMux;
pub const handleProxyRemoteControlFrame = mux_proxy.handleProxyRemoteControlFrame;
pub const findProxyMuxStreamIndex = mux_proxy.findProxyMuxStreamIndex;
pub const findProxyMuxStreamIndexBySource = mux_proxy.findProxyMuxStreamIndexBySource;
pub const drainProxyProcessWrites = mux_proxy.drainProxyProcessWrites;
const StreamReconnectStatus = status_output.Status;

const LocalStreamFds = struct {
    source: c.fd_t,
    sink: c.fd_t,
};

pub const LocalStreamOptions = struct {
    guid: []const u8 = "",
    proxy_host: []const u8 = "",
    proxy_port: u16 = 0,
    transport: ?pb.ClientDaemonItem.SshTransportAcquire = null,
    stream_fds: LocalStreamFds,
    reconnect_input_fd: c.fd_t = -1,
    status_mode: StreamReconnectStatusMode,
    intercept_ctrl_r: bool,
    intercept_escape: bool = false,
    control_fd: c.fd_t = -1,
    status_fd: c.fd_t = -1,
    ctrl_r_status_enabled: ?bool = null,
    title_fallback: []const u8 = "",
    reset_on_source_eof: bool = false,
};

const StreamStepOutcome = union(enum) {
    idle,
    progress,
    complete,
    interrupted,
    transport_closed,
    unresponsive,
    replacement: c.fd_t,
};

const StreamSource = struct {
    fd: c.fd_t = -1,
    input_control: ?*StreamInputControl = null,
};

const StreamSink = struct {
    fd: c.fd_t = -1,
    close_fd_on_eof: ?*c.fd_t = null,
    shutdown_on_eof: bool = false,
};

fn sinkWithFd(stdin_fd: c.fd_t, close_fd_on_eof: ?*c.fd_t) StreamSink {
    return .{
        .fd = stdin_fd,
        .close_fd_on_eof = close_fd_on_eof,
    };
}

const StreamActiveClientOptions = struct {
    blocking: core_blocking.Blocking,
    source: StreamSource = .{},
    sink: StreamSink = .{},
    reconnect_input_fd: c.fd_t = -1,
    reconnect_status: ?*StreamReconnectStatus = null,
    control_fd: c.fd_t = -1,
    control_input: ?*StreamInputControl = null,
    replacement_listen_fd: c.fd_t = -1,
    close_outbound_on_inbound_eof: bool = false,
    reset_on_source_eof: bool = false,
    send_proxy_open: bool = false,
    transport: ?pb.ClientDaemonItem.SshTransportAcquire = null,
};

// Owns one active transport. The byte-offset state is outside this type so a
// caller can drop this transport and resume the same stream over a replacement
// without duplicating or losing bytes.
const TransportFds = struct {
    read: c.fd_t,
    write: c.fd_t,
};

const StreamActiveClient = struct {
    state: *StreamState,
    transport_fds: TransportFds,
    transport_source: dispatcher.FrameSource = dispatcher.FrameSource.uninitialized(),
    transport_writer: dispatcher.FrameSink = dispatcher.FrameSink.uninitialized(),
    local_source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    local_sink: dispatcher.ByteSink = dispatcher.ByteSink.uninitialized(),
    reconnect_input_source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    replacement_source: dispatcher.AcceptSource = dispatcher.AcceptSource.uninitialized(),
    interrupt_source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    control_reader: proxy_diagnostics.Reader,
    options: StreamActiveClientOptions,
    liveness: StreamLiveness,
    interrupt_fd: c.fd_t = -1,
    pending_sink_delivery_len: usize = 0,
    transport_write_shutdown_requested: bool = false,

    fn init(
        state: *StreamState,
        transport_fds: TransportFds,
        options: StreamActiveClientOptions,
    ) !StreamActiveClient {
        // A new active transport starts with the peer unready and no EOF sent.
        // Resume/open frames will re-establish offsets before source bytes are
        // allowed to drain onto the mux tunnel.
        state.beginTransport();
        try core_fds.setNonBlocking(transport_fds.read);
        try core_fds.setNonBlocking(transport_fds.write);
        if (options.replacement_listen_fd >= 0) try core_fds.setNonBlocking(options.replacement_listen_fd);
        const now_ms = nowMillis();
        const d = dispatcher.get();
        var client = StreamActiveClient{
            .state = state,
            .transport_fds = transport_fds,
            .transport_source = try d.frameSource(transport_fds.read),
            .transport_writer = try d.frameSink(.{ .allocator = state.allocator, .fd = transport_fds.write }),
            .local_source = if (options.source.fd >= 0) try d.byteSource(options.source.fd, max_chunk_bytes) else dispatcher.ByteSource.uninitialized(),
            .local_sink = if (options.sink.fd >= 0) try d.byteSink(.{
                .allocator = state.allocator,
                .fd = options.sink.fd,
                .max_pending_bytes = max_chunk_bytes,
                .low_watermark = 0,
            }) else dispatcher.ByteSink.uninitialized(),
            .reconnect_input_source = if (options.reconnect_input_fd >= 0) try d.byteSource(options.reconnect_input_fd, max_chunk_bytes) else dispatcher.ByteSource.uninitialized(),
            .replacement_source = if (options.replacement_listen_fd >= 0) try d.acceptSource(options.replacement_listen_fd) else dispatcher.AcceptSource.uninitialized(),
            .control_reader = proxy_diagnostics.Reader.init(state.allocator),
            .options = options,
            .liveness = StreamLiveness.init(now_ms),
        };
        errdefer client.deinit();
        // Client/daemon proxy IPC is socket ordered. Replacements rebuild the
        // stream with a fresh proxy open; daemon-to-daemon mux replay is owned
        // below this boundary.
        if (options.send_proxy_open) client.writeProxyOpen() catch return error.StreamTransportClosed;
        state.peer_ready = true;
        client.queuePending() catch return error.StreamTransportClosed;
        _ = client.drainTransportWrites() catch {};
        return client;
    }

    fn deinit(self: *StreamActiveClient) void {
        self.interrupt_source.deinit();
        self.replacement_source.deinit();
        self.reconnect_input_source.deinit();
        self.local_sink.deinit();
        self.local_source.deinit();
        self.transport_source.deinit();
        self.transport_writer.deinit();
        self.control_reader.deinit();
        self.* = undefined;
    }

    fn ensureTransportWriter(self: *StreamActiveClient) void {
        if (!self.transport_writer.isInitialized()) @panic("proxy transport writer is not initialized");
    }

    fn hasPendingTransportWrite(self: *StreamActiveClient) bool {
        return self.transport_writer.hasPendingWrite();
    }

    fn writeDaemonTunnelPayload(self: *StreamActiveClient, payload: protocol.DaemonTunnelPayload) !void {
        self.ensureTransportWriter();
        try frame_sink_writer.writeDaemonTunnelPayload(self.transport_writer, payload);
    }

    fn writeProxyStreamItem(self: *StreamActiveClient, item: pb.ProxyStreamItem) !void {
        self.ensureTransportWriter();
        try frame_sink_writer.writeClientRemotePayload(self.transport_writer, .{ .proxy = item });
    }

    fn writeProxyOpen(self: *StreamActiveClient) !void {
        self.ensureTransportWriter();
        const request = protocol.clientRemoteOpenProxy(.{
            .proxy_guid = self.state.guid,
            .proxy_host = self.state.proxy_host,
            .proxy_port = self.state.proxy_port,
            .recv_next_byte = self.state.inbound.recv_next_index,
        });
        const envelope = if (self.options.transport) |transport|
            protocol.clientRemoteEnvelopeOpenWithTransport(transport, request)
        else
            protocol.clientRemoteEnvelopeOpen(request);
        const payload = try protocol.encodeClientRemoteEnvelopePayload(self.state.allocator, envelope);
        defer self.state.allocator.free(payload);
        try self.transport_writer.writeFrame(.client_remote, payload);
    }

    fn queueAck(self: *StreamActiveClient, offset: u64) !void {
        try self.writeProxyStreamItem(protocol.proxyStreamAckItem(offset));
    }

    fn queueData(self: *StreamActiveClient, payload: ProxyDataPayload) !void {
        try frame_sink_writer.writeClientRemoteProxyData(self.transport_writer, payload.offset, payload.data);
    }

    fn queueEof(self: *StreamActiveClient) !void {
        try frame_sink_writer.writeClientRemoteEnvelope(self.transport_writer, protocol.clientRemoteEnvelopeEof());
        self.transport_write_shutdown_requested = true;
    }

    fn queueReset(self: *StreamActiveClient, code: []const u8, message: []const u8) !void {
        try frame_sink_writer.writeClientRemoteEnvelope(self.transport_writer, protocol.clientRemoteEnvelopeReset(code, message));
        self.transport_write_shutdown_requested = true;
    }

    // Queue outbound data/EOS that the peer has not acknowledged yet. The same
    // StreamState survives reconnects, so offsets are absolute within the proxy
    // stream rather than relative to one TCP/SSH transport instance.
    fn queuePending(self: *StreamActiveClient) !void {
        if (!self.state.peer_ready) return;
        const outbound = &self.state.outbound;
        if (outbound.peer_recv < outbound.outbound_base or
            outbound.peer_recv > outbound.outboundNext())
        {
            return error.StreamAckOutOfRange;
        }
        if (outbound.outbound_sent_next < outbound.outbound_base or
            outbound.outbound_sent_next > outbound.outboundNext())
        {
            return error.StreamAckOutOfRange;
        }
        // ACKs tell us what the peer has durably received. Separately remember
        // how far this transport has been queued to send so appending new source
        // bytes does not cause an overlapping resend on the same still-live
        // transport. On a replacement transport, the resume frame resets
        // outbound_sent_next to the peer's reported receive offset, which is
        // when retransmission is needed.
        var index: usize = @intCast(outbound.outbound_sent_next - outbound.outbound_base);
        while (index < outbound.outbound.items.len) {
            const len = @min(max_chunk_bytes, outbound.outbound.items.len - index);
            const offset = outbound.outbound_base + index;
            try self.queueData(.{
                .offset = offset,
                .data = outbound.outbound.items[index .. index + len],
            });
            index += len;
            outbound.outbound_sent_next = offset + len;
        }
        if (outbound.outbound_eof and !outbound.outbound_eof_acked and !outbound.outbound_eof_sent) {
            try self.queueEof();
            outbound.outbound_eof_sent = true;
        }
    }

    fn drainTransportWrites(self: *StreamActiveClient) !dispatch_io.SinkWriteStatus {
        if (!self.transport_writer.isInitialized()) return .drained;
        const status = try self.transport_writer.writeReady();
        if (status == .drained) {
            self.shutdownTransportWriteIfReady();
        }
        return status;
    }

    fn shutdownTransportWriteIfReady(self: *StreamActiveClient) void {
        if (!self.transport_write_shutdown_requested) return;
        if (self.transport_writer.hasPendingWrite()) return;
        _ = c.shutdown(self.transport_fds.write, c.SHUT.WR);
        self.transport_write_shutdown_requested = false;
    }

    fn hasPendingSinkWrite(self: *const StreamActiveClient) bool {
        return self.pending_sink_delivery_len != 0 or self.state.pendingInboundData().len != 0;
    }

    fn canReadTransport(self: *const StreamActiveClient) bool {
        return self.state.pendingInboundData().len < max_buffered_bytes;
    }

    fn drainSinkWrites(self: *StreamActiveClient) !bool {
        // Queue ordered inbound bytes to the local sink and advance receive
        // offset only after the dispatcher confirms those bytes drained. That
        // offset is what future reconnects use to suppress duplicate delivery.
        var made_progress = false;
        var ack_needed = false;
        if (self.local_sink.isInitialized() and self.local_sink.hasPendingWrite()) {
            switch (try self.local_sink.writeReady()) {
                .blocked => {},
                .progress, .drained => made_progress = true,
            }
        }
        while (true) {
            if (self.pending_sink_delivery_len != 0 and !self.local_sink.hasPendingWrite()) {
                const delivered_len = self.pending_sink_delivery_len;
                const delivered = self.state.pendingInboundData()[0..delivered_len];
                if (self.options.reconnect_status) |status| status.observeInbound(delivered);
                try self.state.noteInboundDelivered(delivered_len);
                self.pending_sink_delivery_len = 0;
                made_progress = true;
                ack_needed = true;
                continue;
            }

            if (self.pending_sink_delivery_len == 0 and self.state.pendingInboundData().len != 0) {
                if (!self.local_sink.isInitialized()) return error.StreamSinkClosed;
                const pending = self.state.pendingInboundData();
                const len = @min(max_chunk_bytes, pending.len);
                try self.local_sink.writeBytes(pending[0..len]);
                self.pending_sink_delivery_len = len;
                made_progress = true;
                _ = try self.local_sink.writeReady();
                continue;
            }

            break;
        }

        if (try self.applyInboundEofIfReady()) {
            made_progress = true;
            ack_needed = true;
        }
        if (ack_needed) try self.queueAck(self.state.inbound.recv_next_index);
        return made_progress;
    }

    fn applyInboundEofIfReady(self: *StreamActiveClient) !bool {
        if (!self.state.inbound.inbound_eof or self.state.inbound_eof_applied) return false;
        if (self.pending_sink_delivery_len != 0 or self.state.pendingInboundData().len != 0) return false;
        const sink = self.options.sink;
        if (sink.shutdown_on_eof and sink.fd >= 0) _ = c.shutdown(sink.fd, c.SHUT.WR);
        if (sink.close_fd_on_eof) |sink_fd_ptr| {
            if (sink_fd_ptr.* >= 0) {
                _ = c.close(sink_fd_ptr.*);
                sink_fd_ptr.* = -1;
            }
        }
        if (self.options.close_outbound_on_inbound_eof) {
            self.state.completeOutboundAfterInboundEof();
        }
        self.state.inbound_eof_applied = true;
        return true;
    }

    // Advance one proxy-stream owner by servicing whichever fd is ready:
    // local OpenSSH bytes, daemon-tunnel frames, diagnostics control, reconnect
    // input, or liveness timers. Keeping this as one explicit state transition
    // prevents the shared transport fd from blocking on any one local stream.
    fn step(self: *StreamActiveClient, requested_timeout_ms: i32) !StreamStepOutcome {
        const state = self.state;
        if (state.complete()) return .complete;

        const now_before_poll_ms = nowMillis();
        const timeout_ms = self.liveness.pollTimeoutMs(now_before_poll_ms, requested_timeout_ms);
        var wait = StreamActiveClientStepWait{ .client = self };
        return wait.run(timeout_ms);
    }

    fn completeAfterSourceReset(self: *StreamActiveClient) !bool {
        if (!self.options.reset_on_source_eof or !self.state.source_eof) return false;
        try self.queueReset("SOURCE_CLOSED", "local proxy stream closed");
        _ = self.drainTransportWrites() catch {};
        return true;
    }

    fn handleFrame(self: *StreamActiveClient, frame: protocol.OwnedFrame) !void {
        try handleTransportFrame(
            self,
            &self.options,
            frame,
        );
    }

    fn ensureInterruptSource(self: *StreamActiveClient, d: *dispatcher.Dispatcher) !void {
        if (self.interrupt_fd < 0) {
            self.interrupt_source.deinit();
            return;
        }
        if (self.interrupt_source.isInitialized() and self.interrupt_source.descriptor() == self.interrupt_fd) return;
        self.interrupt_source.deinit();
        self.interrupt_source = try d.byteSource(self.interrupt_fd, interrupt_source_bytes);
    }

    fn configureStepTask(self: *StreamActiveClient, d: *dispatcher.Dispatcher, task: *dispatcher.DispatchTask) !void {
        try self.ensureInterruptSource(d);
        task.clearSources();
        task.clearSinks();
        if (self.canReadTransport()) {
            try task.requireSource(self.transport_source);
        }
        if (self.hasPendingTransportWrite()) {
            try task.requireSinkCapacity(self.transport_writer);
            try task.requireSinkDrain(self.transport_writer);
        }
        if (self.local_sink.isInitialized() and self.local_sink.hasPendingWrite()) {
            try task.requireSinkCapacity(self.local_sink);
            try task.requireSinkDrain(self.local_sink);
        }

        if (self.local_source.isInitialized() and
            !self.state.outbound.outbound_eof and
            self.state.bufferedBytes() < max_buffered_bytes)
        {
            try task.requireSource(self.local_source);
        }
        if (self.replacement_source.isInitialized()) try task.requireSource(self.replacement_source);
        if (self.options.control_fd >= 0 and self.options.control_input != null) {
            const control_source = try self.control_reader.source(self.options.control_fd);
            try task.requireSource(control_source);
        }
        if (self.reconnect_input_source.isInitialized() and self.options.control_input != null) {
            if (self.options.control_input) |control| {
                // Observe dedicated terminal input even while connected so a
                // partial report cannot acquire reconnect meaning after loss.
                if (control.enabled or control.control_enabled or control.escape_enabled) {
                    try task.requireSource(self.reconnect_input_source);
                }
            }
        }
        if (self.interrupt_source.isInitialized()) {
            try task.requireSource(self.interrupt_source);
        }
    }

    fn handleStepReady(self: *StreamActiveClient) !StreamStepOutcome {
        if (self.sinkErrorOutcome()) |outcome| return outcome;
        if (try self.handleReadyControlSources()) |outcome| return outcome;

        var made_progress = false;
        if (try self.drainReadyWrites(&made_progress)) |outcome| return outcome;
        if (self.transport_source.available()) {
            return try self.handleReadyTransportSource();
        }
        if (!self.hasPendingTransportWrite() and self.local_source.isInitialized() and
            (self.local_source.available()))
        {
            return try self.handleReadyLocalSource();
        }
        return if (made_progress) .progress else .idle;
    }

    fn sinkErrorOutcome(self: *StreamActiveClient) ?StreamStepOutcome {
        if (self.transport_writer.sinkError() != null) return .transport_closed;
        if (self.local_sink.isInitialized() and self.local_sink.sinkError() != null) return .complete;
        return null;
    }

    fn handleReadyControlSources(self: *StreamActiveClient) !?StreamStepOutcome {
        if (self.replacement_source.isInitialized() and self.replacement_source.available()) {
            if (try self.replacement_source.accept()) |fd| {
                if (prepareAcceptedWorkerClient(fd)) |client_fd| {
                    return .{ .replacement = client_fd };
                }
            }
        }
        if (self.interrupt_source.isInitialized() and self.interrupt_source.eof()) {
            self.interrupt_source.deinit();
        } else if (self.interrupt_source.isInitialized() and self.interrupt_source.available()) {
            discardReadyBytes(self.interrupt_source);
            return .interrupted;
        }
        if (self.options.control_fd >= 0 and self.options.control_input != null) {
            const control_source = try self.control_reader.source(self.options.control_fd);
            if (control_source.available()) {
                if (self.options.control_input) |control| {
                    if (!readBufferedControlInput(self.options.control_fd, control, &self.control_reader)) self.options.control_fd = -1;
                }
            }
        }
        if (self.reconnect_input_source.isInitialized() and self.options.control_input != null and
            !self.reconnect_input_source.eql(self.local_source) and self.reconnect_input_source.eof())
        {
            self.reconnect_input_source.deinit();
        } else if (self.reconnect_input_source.isInitialized() and self.options.control_input != null and
            !self.reconnect_input_source.eql(self.local_source) and self.reconnect_input_source.available())
        {
            if (self.options.control_input) |control| {
                readReconnectControlSource(self.reconnect_input_source, control);
            }
        }

        return null;
    }

    fn drainReadyWrites(self: *StreamActiveClient, made_progress: *bool) !?StreamStepOutcome {
        if (self.hasPendingTransportWrite()) {
            switch (self.drainTransportWrites() catch return .transport_closed) {
                .blocked => {},
                .progress, .drained => made_progress.* = true,
            }
        }
        if (self.pending_sink_delivery_len != 0 or (self.local_sink.isInitialized() and self.local_sink.hasPendingWrite())) {
            const sink_progress = self.drainSinkWrites() catch |err| switch (err) {
                error.StreamSinkClosed => return .complete,
                else => return err,
            };
            _ = self.drainTransportWrites() catch return .transport_closed;
            if (sink_progress) made_progress.* = true;
        }
        return null;
    }

    fn handleReadyTransportSource(self: *StreamActiveClient) !StreamStepOutcome {
        if (self.transport_source.eof()) {
            return try handleTransportEof(self);
        }
        if (!self.transport_source.available()) return .idle;
        const frame = try self.transport_source.readFrame();
        self.liveness.noteIncoming(nowMillis());
        self.handleFrame(frame) catch |err| switch (err) {
            error.StreamReset => return .complete,
            else => return err,
        };
        _ = self.drainSinkWrites() catch |err| switch (err) {
            error.StreamSinkClosed => return .complete,
            else => return err,
        };
        _ = self.drainTransportWrites() catch return .transport_closed;
        return try self.queueReadyTransportWritesAfterRead();
    }

    fn handleReadyLocalSource(self: *StreamActiveClient) !StreamStepOutcome {
        _ = try self.readLocalSource();
        return try self.queueReadyTransportWritesAfterRead();
    }

    fn queueReadyTransportWritesAfterRead(self: *StreamActiveClient) !StreamStepOutcome {
        if (try self.completeAfterSourceReset()) return .complete;
        if (self.state.complete()) return .complete;
        if (self.state.peer_ready) {
            try self.queuePending();
            _ = self.drainTransportWrites() catch return .transport_closed;
        }
        return .progress;
    }

    fn handleStepTimer(self: *StreamActiveClient) !StreamStepOutcome {
        const now_ms = nowMillis();
        if (self.liveness.timedOut(now_ms)) return .unresponsive;
        if (self.liveness.pingDue(now_ms)) {
            if (!self.hasPendingTransportWrite()) try self.writeDaemonTunnelPayload(.{ .ping = .{} });
            self.liveness.notePingSent(now_ms);
            return .progress;
        }
        return .idle;
    }

    fn readLocalSource(self: *StreamActiveClient) !bool {
        if (!self.local_source.isInitialized()) return false;
        if (self.local_source.eof()) {
            self.state.source_eof = true;
            self.state.outbound.outbound_eof = true;
            return true;
        }
        if (!self.local_source.available()) return false;
        const bytes = self.local_source.readBytes();
        try appendStreamSourceBytes(self.state, self.options.source, bytes);
        return true;
    }
};

const StreamActiveClientStepWait = struct {
    client: *StreamActiveClient,
    outcome: ?StreamStepOutcome = null,
    io_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    timer_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),

    fn run(self: *StreamActiveClientStepWait, timeout_ms: i32) !StreamStepOutcome {
        const d = dispatcher.get();
        self.io_task = dispatcher.initTask(StreamActiveClientStepWait, self.client.state.allocator, self, runIo);
        defer self.io_task.deinit();
        self.io_task.setSourceReadiness(.any);
        try self.client.configureStepTask(d, &self.io_task);
        const has_io = self.io_task.hasSources() or self.io_task.sinks.items.len != 0;
        if (has_io) try self.io_task.schedule(d);

        if (timeout_ms >= 0) {
            self.timer_task = dispatcher.initTimerTask(StreamActiveClientStepWait, self.client.state.allocator, self, runTimer);
            self.timer_task.setTimerAfter(d, @intCast(timeout_ms));
            try self.timer_task.schedule(d);
        }
        defer self.timer_task.deinit();

        if (!has_io and timeout_ms < 0) return .idle;
        while (self.outcome == null) {
            if (try d.runOnce() == 0 and d.activeTaskCount() == 0) return .idle;
        }
        return self.outcome.?;
    }

    fn runIo(
        self: *StreamActiveClientStepWait,
        d: *dispatcher.Dispatcher,
        task: *dispatcher.DispatchTask,
    ) !dispatch_io.DispatchTaskStatus {
        _ = d;
        _ = task;
        self.outcome = try self.client.handleStepReady();
        return .done;
    }

    fn runTimer(
        self: *StreamActiveClientStepWait,
        d: *dispatcher.Dispatcher,
        task: *dispatcher.DispatchTask,
        event: dispatcher.TimerEvent,
    ) !dispatch_io.DispatchTaskStatus {
        _ = d;
        _ = task;
        _ = event;
        self.outcome = try self.client.handleStepTimer();
        return .done;
    }
};

fn readStreamSourceFromDispatcher(
    state: *StreamState,
    stream_source: StreamSource,
    source: dispatcher.ByteSource,
) !bool {
    if (state.outbound.outbound_eof) return false;
    if (source.eof()) {
        state.source_eof = true;
        state.outbound.outbound_eof = true;
        return true;
    }
    if (!source.available()) return false;
    try appendStreamSourceBytes(state, stream_source, source.readBytes());
    return true;
}

fn discardReadyBytes(source: dispatcher.ByteSource) void {
    if (source.eof()) return;
    if (!source.available()) return;
    _ = source.readBytes();
}

fn drainStreamSourceFromDispatcher(
    state: *StreamState,
    stream_source: StreamSource,
    source: dispatcher.ByteSource,
) !void {
    while (!state.outbound.outbound_eof and state.bufferedBytes() < max_buffered_bytes) {
        if (try readStreamSourceFromDispatcher(state, stream_source, source)) continue;
        switch (try source.readReady()) {
            .blocked, .progress => break,
            .ready, .eof => {},
        }
        if (!try readStreamSourceFromDispatcher(state, stream_source, source)) break;
    }
}

fn appendStreamSourceBytes(state: *StreamState, source: StreamSource, bytes: []const u8) !void {
    if (source.input_control) |control| {
        var filtered: [max_chunk_bytes + stream_input_control.filter_extra_bytes]u8 = undefined;
        const filtered_bytes = control.filter(bytes, &filtered);
        try state.appendOutbound(filtered_bytes);
    } else {
        try state.appendOutbound(bytes);
    }
}

const ProxyEndpoint = struct {
    stream: std.net.Stream,
    fd: c.fd_t,

    fn connect(allocator: std.mem.Allocator, host: []const u8, port: u16) !ProxyEndpoint {
        daemon_log.infof(allocator, "proxy tcp connection starting host={s} port={}", .{ host, port });
        const stream = try std.net.tcpConnectToHost(allocator, host, port);
        daemon_log.infof(allocator, "proxy tcp connection ready host={s} port={}", .{ host, port });
        return .{
            .stream = stream,
            .fd = stream.handle,
        };
    }

    fn activeClientOptions(self: *ProxyEndpoint, blocking: core_blocking.Blocking, replacement_listen_fd: c.fd_t) StreamActiveClientOptions {
        return .{
            .blocking = blocking,
            .source = .{ .fd = self.fd },
            .sink = .{
                .fd = self.fd,
                .shutdown_on_eof = true,
            },
            .replacement_listen_fd = replacement_listen_fd,
        };
    }

    fn deinit(self: *ProxyEndpoint) void {
        if (self.fd >= 0) {
            self.stream.close();
            self.fd = -1;
        }
        self.* = undefined;
    }
};

pub const RemoteWorkerOptions = struct {
    blocking: core_blocking.Blocking,
    allocator: std.mem.Allocator,
    guid: []const u8,
    replacement_listen_fd: c.fd_t,
    proxy_host: []const u8,
    proxy_port: u16,
};

/// Run the remote proxy worker that connects to the real proxy destination
/// socket. When the daemon tunnel drops, the worker keeps StreamState and waits
/// for a replacement local-daemon connection so unacknowledged bytes can resume.
pub fn runRemoteWorker(options: RemoteWorkerOptions) !void {
    _ = options.blocking;
    const allocator = options.allocator;
    const replacement_listen_fd = options.replacement_listen_fd;
    var endpoint = try ProxyEndpoint.connect(allocator, options.proxy_host, options.proxy_port);
    defer endpoint.deinit();

    var state = StreamState.init(.{
        .allocator = allocator,
        .guid = options.guid,
    });
    defer state.deinit();

    var transport_fd = core_fds.OwnedFd{};
    defer transport_fd.deinit();
    while (true) {
        if (transport_fd.get() < 0) {
            var disconnected_options = endpoint.activeClientOptions(options.blocking, replacement_listen_fd);
            transport_fd = core_fds.OwnedFd.init(try waitForReplacementWhileDisconnected(&state, replacement_listen_fd, &disconnected_options));
        }

        const outcome = try runConnectedStream(
            &state,
            .{
                .read = transport_fd.get(),
                .write = transport_fd.get(),
            },
            endpoint.activeClientOptions(options.blocking, replacement_listen_fd),
        );
        switch (outcome) {
            .complete => return,
            .replacement => |replacement_fd| {
                transport_fd.deinit();
                transport_fd = core_fds.OwnedFd.init(replacement_fd);
            },
            .transport_closed, .unresponsive => {
                transport_fd.deinit();
            },
        }
    }
}

fn waitForReplacementWhileDisconnected(
    state: *StreamState,
    replacement_listen_fd: c.fd_t,
    options: *const StreamActiveClientOptions,
) !c.fd_t {
    // While disconnected, the worker keeps buffering remote-side bytes and waits
    // for the next daemon transport to attach. Returning the accepted fd hands
    // those durable offsets to the replacement active-client loop.
    var wait = try DisconnectedReplacementWait.init(state, replacement_listen_fd, options);
    defer wait.deinit();
    return wait.run();
}

// Disconnected process-isolated proxy worker wait. While no transport is
// connected, the worker still drains the local source into durable byte offsets
// and waits for a replacement transport.
const DisconnectedReplacementWait = struct {
    state: *StreamState,
    replacement_listen_fd: c.fd_t,
    options: *const StreamActiveClientOptions,
    replacement_source: dispatcher.AcceptSource = dispatcher.AcceptSource.uninitialized(),
    source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    replacement_fd: c.fd_t = -1,

    fn init(
        state: *StreamState,
        replacement_listen_fd: c.fd_t,
        options: *const StreamActiveClientOptions,
    ) !DisconnectedReplacementWait {
        if (replacement_listen_fd >= 0) try core_fds.setNonBlocking(replacement_listen_fd);
        const d = dispatcher.get();
        return .{
            .state = state,
            .replacement_listen_fd = replacement_listen_fd,
            .options = options,
            .replacement_source = try d.acceptSource(replacement_listen_fd),
            .source = if (options.source.fd >= 0) try d.byteSource(options.source.fd, max_chunk_bytes) else dispatcher.ByteSource.uninitialized(),
        };
    }

    fn deinit(self: *DisconnectedReplacementWait) void {
        self.task.deinit();
        self.source.deinit();
        self.replacement_source.deinit();
    }

    fn run(self: *DisconnectedReplacementWait) !c.fd_t {
        const d = dispatcher.get();
        self.task = dispatcher.initTask(DisconnectedReplacementWait, self.state.allocator, self, runTask);
        defer self.task.deinit();
        self.task.setSourceReadiness(.any);
        while (self.replacement_fd < 0) {
            try self.configureTask(d);
            try self.task.schedule(d);
            while (self.replacement_fd < 0 and self.task.isScheduled()) {
                _ = try d.runOnce();
            }
        }
        return self.replacement_fd;
    }

    fn configureTask(self: *DisconnectedReplacementWait, d: *dispatcher.Dispatcher) !void {
        _ = d;
        self.task.clearSources();
        self.task.clearSinks();
        try self.task.requireSource(self.replacement_source);
        if (self.source.isInitialized() and
            !self.state.outbound.outbound_eof and
            self.state.bufferedBytes() < max_buffered_bytes)
        {
            try self.task.requireSource(self.source);
        }
    }

    fn runTask(
        self: *DisconnectedReplacementWait,
        d: *dispatcher.Dispatcher,
        task: *dispatcher.DispatchTask,
    ) !dispatch_io.DispatchTaskStatus {
        _ = d;
        _ = task;
        if (self.replacement_source.available()) {
            if (try self.replacement_source.accept()) |fd| {
                if (prepareAcceptedWorkerClient(fd)) |client_fd| {
                    self.replacement_fd = client_fd;
                    return .done;
                }
            }
        }
        if (self.source.isInitialized() and (self.source.available())) {
            _ = try readStreamSourceFromDispatcher(self.state, self.options.source, self.source);
        }
        return .done;
    }
};

fn prepareAcceptedWorkerClient(fd: c.fd_t) ?c.fd_t {
    var owned_fd = core_fds.OwnedFd.init(fd);
    defer owned_fd.deinit();
    core_fds.setCloseOnExec(owned_fd.get()) catch return null;
    return owned_fd.take();
}

/// Runs in the local `sessh` process. `start_transport` creates daemon-tunnel
/// ssh transports to the remote host; this loop owns local stdin/stdout and the
/// reconnect policy.
pub fn runLocalStream(
    blocking: core_blocking.Blocking,
    allocator: std.mem.Allocator,
    start_transport: anytype,
    options: LocalStreamOptions,
) !u8 {
    const Transport = @TypeOf(start_transport.start() catch unreachable);
    var control_fd = options.control_fd;

    var state = StreamState.init(.{
        .allocator = allocator,
        .guid = options.guid,
        .proxy_host = options.proxy_host,
        .proxy_port = options.proxy_port,
    });
    defer state.deinit();
    var input_control = StreamInputControl{
        .enabled = options.intercept_ctrl_r,
        .control_enabled = options.reconnect_input_fd >= 0,
        .escape_enabled = options.intercept_escape,
    };
    const ctrl_r_status_enabled = options.ctrl_r_status_enabled orelse (options.intercept_ctrl_r or options.reconnect_input_fd >= 0);
    const status_fd = if (options.status_fd >= 0) options.status_fd else control_fd;
    var reconnect_status = StreamReconnectStatus.init(.{
        .blocking = blocking,
        .mode = options.status_mode,
        .ctrl_r_enabled = ctrl_r_status_enabled,
        .title_fallback = options.title_fallback,
        .status_fd = status_fd,
    });
    defer reconnect_status.deinit();
    var local_interrupt = try LocalStreamInterrupt.install();
    defer local_interrupt.deinit();
    var reconnect_context = ProxyReconnectControlContext.init(.{
        .blocking = blocking,
        .state = &state,
        .source_fd = options.stream_fds.source,
        .reconnect_input_fd = options.reconnect_input_fd,
        .control_fd = &control_fd,
        .input_control = &input_control,
        .interrupt = &local_interrupt,
    });
    defer reconnect_context.deinit();

    var attempt: usize = 0;
    var had_transport = false;
    var retrying = false;

    client_loop: while (true) {
        var transport: Transport = undefined;
        if (retrying) reconnect_status.showReconnecting();
        transport = start_transport.start() catch |err| {
            // Before the first successful transport, a start failure usually
            // means ssh could not authenticate in BatchMode. The error goes to
            // the outer ssh instead of retrying forever.
            if (!had_transport and !state.hasProgress()) {
                reconnect_status.flushDiagnostics();
                return err;
            }
            if (try disconnectedSourceClosed(blocking, &state, options.stream_fds.source, &input_control)) return 0;
            const delay_ms = reconnect.delayMs(attempt);
            const action = waitBeforeReconnect(&reconnect_status, delay_ms, &reconnect_context);
            if (options.reset_on_source_eof and state.source_eof) return 0;
            if (action == .disconnect) return 0;
            if (action == .interrupt) return 255;
            attempt = reconnect.nextAttempt(attempt, if (action == .reconnect) .reset else .increment);
            retrying = true;
            continue;
        };
        had_transport = true;
        reconnect_status.flushDiagnostics();
        reconnect_status.clear();
        input_control.status_visible = false;

        transport_loop: while (true) {
            var active_client = StreamActiveClient.init(
                &state,
                .{
                    .read = transport.readFd(),
                    .write = transport.writeFd(),
                },
                .{
                    .blocking = blocking,
                    .source = .{
                        .fd = options.stream_fds.source,
                        .input_control = &input_control,
                    },
                    .sink = .{ .fd = options.stream_fds.sink },
                    .reconnect_input_fd = options.reconnect_input_fd,
                    .reconnect_status = &reconnect_status,
                    .control_fd = control_fd,
                    .control_input = &input_control,
                    // Once the remote side closes its output stream there is
                    // no peer left to consume local input, so close the local
                    // outbound side too.
                    .close_outbound_on_inbound_eof = true,
                    .reset_on_source_eof = options.reset_on_source_eof,
                    .send_proxy_open = true,
                    .transport = options.transport,
                },
            ) catch {
                transport.close();
                retrying = true;
                continue :client_loop;
            };
            defer active_client.deinit();
            if (options.status_mode == .client_control and options.control_fd < 0 and options.status_fd < 0) {
                reconnect_status.setFd(transport.writeFd());
                reconnect_status.clear();
            }
            var old_unresponsive = false;
            while (true) {
                active_client.interrupt_fd = local_interrupt.read_fd;
                const outcome = active_client.step(-1) catch .transport_closed;
                switch (outcome) {
                    .complete => {
                        transport.close();
                        return 0;
                    },
                    .progress => {
                        if (old_unresponsive) {
                            old_unresponsive = false;
                            attempt = 0;
                            reconnect_status.clear();
                            input_control.status_visible = false;
                        }
                    },
                    .unresponsive => {
                        if (!old_unresponsive) {
                            old_unresponsive = true;
                            reconnect_status.showReconnecting();
                            input_control.status_visible = true;
                        }
                        const new_transport = start_transport.start() catch |err| {
                            client_log.userDiagnosticInfo("stream reconnect failed: transport: {t}", .{err});
                            const delay_ms = reconnect.delayMs(attempt);
                            const action = waitBeforeReconnect(&reconnect_status, delay_ms, &reconnect_context);
                            if (action == .disconnect) return 0;
                            if (action == .interrupt) return 255;
                            attempt = reconnect.nextAttempt(attempt, if (action == .reconnect) .reset else .increment);
                            continue;
                        };
                        abortTransport(&transport);
                        transport = new_transport;
                        attempt = 0;
                        retrying = false;
                        reconnect_status.clear();
                        input_control.status_visible = false;
                        continue :transport_loop;
                    },
                    .transport_closed => {
                        transport.close();
                        if (options.status_mode == .client_control and options.control_fd < 0 and options.status_fd < 0) {
                            reconnect_status.setFd(-1);
                        }
                        if (try disconnectedSourceClosed(blocking, &state, options.stream_fds.source, &input_control)) return 0;
                        break :transport_loop;
                    },
                    .interrupted => {
                        local_interrupt.consume();
                        abortTransport(&transport);
                        return 255;
                    },
                    .replacement => |fd| {
                        _ = c.close(fd);
                    },
                    .idle => {},
                }
                switch (input_control.consumeAction()) {
                    .disconnect => {
                        active_client.queueReset("CLIENT_DISCONNECT", "local proxy stream disconnected") catch {};
                        _ = active_client.drainTransportWrites() catch {};
                        abortTransport(&transport);
                        return 0;
                    },
                    .reconnect => if (old_unresponsive) {
                        const new_transport = start_transport.start() catch |err| {
                            client_log.userDiagnosticInfo("stream reconnect failed: transport: {t}", .{err});
                            continue;
                        };
                        abortTransport(&transport);
                        transport = new_transport;
                        attempt = 0;
                        retrying = false;
                        reconnect_status.clear();
                        input_control.status_visible = false;
                        continue :transport_loop;
                    },
                    .help => reconnect_status.showEscapeHelp(),
                    .none => {},
                    .interrupt => unreachable,
                }
            }
        }

        const delay_ms = reconnect.delayMs(attempt);
        const action = waitBeforeReconnect(&reconnect_status, delay_ms, &reconnect_context);
        if (options.reset_on_source_eof and state.source_eof) return 0;
        if (action == .disconnect) return 0;
        if (action == .interrupt) return 255;
        attempt = reconnect.nextAttempt(attempt, if (action == .reconnect) .reset else .increment);
        retrying = true;
    }
}

fn disconnectedSourceClosed(
    blocking: core_blocking.Blocking,
    state: *StreamState,
    source_fd: c.fd_t,
    input_control: *StreamInputControl,
) !bool {
    if (source_fd < 0) return false;
    _ = blocking;
    const d = dispatcher.get();
    var source = try d.byteSource(source_fd, max_chunk_bytes);
    defer source.deinit();
    try drainStreamSourceFromDispatcher(state, .{
        .fd = source_fd,
        .input_control = input_control,
    }, source);
    return state.source_eof;
}

// Drive a proxy stream while one transport connection is alive. Completion means
// the logical stream ended; transport_closed/unresponsive means callers should
// reconnect and reuse the same StreamState.
fn runConnectedStream(
    state: *StreamState,
    transport_fds: TransportFds,
    options: StreamActiveClientOptions,
) !StreamOutcome {
    var active_client = StreamActiveClient.init(
        state,
        transport_fds,
        options,
    ) catch return .transport_closed;
    defer active_client.deinit();

    while (true) {
        switch (try active_client.step(-1)) {
            .complete => return .complete,
            .transport_closed => return .transport_closed,
            .unresponsive => return .unresponsive,
            .interrupted => return .transport_closed,
            .replacement => |fd| return .{ .replacement = fd },
            .idle, .progress => {},
        }
    }
}

// Decode one frame from the local daemon side. Proxy bytes arrive as
// ClientRemoteItem proxy payloads; daemon-tunnel mux controls are
// deliberately below this boundary.
fn handleTransportFrame(
    active_client: *StreamActiveClient,
    options: *const StreamActiveClientOptions,
    frame: protocol.OwnedFrame,
) !void {
    var mutable = frame;
    defer mutable.deinit(active_client.state.allocator);

    if (try handleTransportControlFrame(active_client, mutable.message_type, mutable.payload)) return;

    switch (mutable.message_type) {
        .client_remote_item => {
            var content = try protocol.decodeClientRemoteContent(active_client.state.allocator, &mutable);
            defer content.deinit(active_client.state.allocator);
            const proxy = switch (content.item.item orelse return error.StreamUnexpectedFrame) {
                .proxy => |proxy_item| proxy_item,
                else => return error.StreamUnexpectedFrame,
            };
            try handleProxyStreamPayload(.{
                .active_client = active_client,
                .options = options,
                .item = proxy,
                .attached_bytes = content.attached_bytes,
            });
        },
        .client_remote => {
            var envelope = try protocol.decodeClientRemoteEnvelope(active_client.state.allocator, mutable.payload);
            defer envelope.deinit(active_client.state.allocator);
            switch (envelope.message orelse return error.StreamUnexpectedFrame) {
                .content => {
                    var content = try protocol.decodeClientRemoteContent(active_client.state.allocator, &mutable);
                    defer content.deinit(active_client.state.allocator);
                    const proxy = switch (content.item.item orelse return error.StreamUnexpectedFrame) {
                        .proxy => |proxy_item| proxy_item,
                        else => return error.StreamUnexpectedFrame,
                    };
                    try handleProxyStreamPayload(.{
                        .active_client = active_client,
                        .options = options,
                        .item = proxy,
                        .attached_bytes = content.attached_bytes,
                    });
                },
                .eof => {
                    try handleInboundEof(active_client, active_client.state.inboundQueuedNext());
                },
                .reset => {
                    return error.StreamReset;
                },
                .open, .open_ok => return error.StreamUnexpectedFrame,
            }
        },
        .error_message => {
            var message = try protocol.decodePayload(protocol.hpb.Error, active_client.state.allocator, mutable.payload);
            defer message.deinit(active_client.state.allocator);
            try options.blocking.stderrPrint("sessh: {s}\n", .{message.message});
            return error.StreamReset;
        },
        .client_daemon => {
            var item = try protocol.decodePayload(pb.ClientDaemonItem, active_client.state.allocator, mutable.payload);
            defer item.deinit(active_client.state.allocator);
            switch (item.payload orelse return error.StreamUnexpectedFrame) {
                .connection_event => |event| {
                    if (options.reconnect_status) |status| status.handleConnectionEvent(event);
                },
                .retry_now => {
                    if (options.control_input) |control| {
                        control.reconnect_requested = true;
                    }
                },
                else => return error.StreamUnexpectedFrame,
            }
        },
        .daemon_tunnel => return error.StreamUnexpectedFrame,
        else => return error.StreamUnexpectedFrame,
    }
}

fn handleTransportControlFrame(
    active_client: *StreamActiveClient,
    message_type: protocol.MessageType,
    payload: []const u8,
) !bool {
    switch (try protocol.decodeTransportControlFrame(active_client.state.allocator, message_type, payload) orelse return false) {
        .ping => {
            // A ping response must not make frame decoding depend on a
            // successful write to the same fd. Queueing keeps transport
            // liveness on the same nonblocking path as other control output.
            try active_client.writeDaemonTunnelPayload(.{ .pong = .{} });
        },
        .pong => {},
    }
    return true;
}

const ProxyStreamPayloadContext = struct {
    active_client: *StreamActiveClient,
    options: *const StreamActiveClientOptions,
    item: pb.ProxyStreamItem,
    attached_bytes: []const u8,
};

const InboundProxyDataContext = struct {
    active_client: *StreamActiveClient,
    options: *const StreamActiveClientOptions,
    offset: u64,
    data: []const u8,
};

fn handleProxyStreamPayload(context: ProxyStreamPayloadContext) !void {
    const payload = context.item.payload orelse return error.StreamUnexpectedFrame;
    switch (payload) {
        .data => |data| try handleInboundData(.{
            .active_client = context.active_client,
            .options = context.options,
            .offset = data.offset,
            .data = context.attached_bytes,
        }),
        .ack => |ack| try context.active_client.state.ackOutbound(ack.recv_next_byte),
    }
}

fn handleInboundData(context: InboundProxyDataContext) !void {
    const sink = context.options.sink;
    const queued = try context.active_client.state.queueInboundData(context.offset, context.data);
    if (queued == 0) {
        try context.active_client.queueAck(context.active_client.state.inbound.recv_next_index);
        return;
    }
    if (queued != 0 and sink.fd < 0) return error.StreamSinkClosed;
    _ = try context.active_client.drainSinkWrites();
}

fn handleTransportEof(active_client: *StreamActiveClient) !StreamStepOutcome {
    _ = active_client;
    return .transport_closed;
}

fn handleInboundEof(
    active_client: *StreamActiveClient,
    final_index: u64,
) !void {
    const state = active_client.state;
    try state.markInboundEof(final_index);
    _ = try active_client.drainSinkWrites();
}

const test_frames = if (builtin.is_test) struct {
    // Test helpers use blocking writes only to build pipe fixtures. Production
    // proxy-stream output goes through StreamActiveClient's FrameSink so a
    // stalled transport cannot block the worker state machine.
    const SendDataRequest = struct {
        state: *StreamState,
        fd: c.fd_t,
        payload: ProxyDataPayload,
    };

    fn sendData(request: SendDataRequest) !void {
        const content_frame = try protocol.encodeClientRemoteItemFrame(
            request.state.allocator,
            protocol.clientRemoteItem(.{
                .proxy = protocol.proxyStreamDataItem(request.payload.offset),
            }),
            request.payload.data,
        );
        defer request.state.allocator.free(content_frame);
        const envelope = try protocol.encodeClientRemoteEnvelopePayload(
            request.state.allocator,
            protocol.clientRemoteEnvelopeContent(),
        );
        defer request.state.allocator.free(envelope);
        try protocol_test_helpers.sendFrameWithAttachmentBlocking(request.fd, .{
            .message_type = .client_remote,
            .payload = envelope,
            .attachment_kind = .FRAME,
            .attached_bytes = content_frame,
        });
    }

    fn sendPending(state: *StreamState, transport_write_fd: c.fd_t) !void {
        // Test helper that sends exactly the frames the live relay would emit:
        // new bytes from the outbound window, followed by EOF once source EOF
        // has advanced past all pending data.
        if (!state.peer_ready) return;
        const outbound = &state.outbound;
        if (outbound.peer_recv < outbound.outbound_base or
            outbound.peer_recv > outbound.outboundNext())
        {
            return error.StreamAckOutOfRange;
        }
        if (outbound.outbound_sent_next < outbound.outbound_base or
            outbound.outbound_sent_next > outbound.outboundNext())
        {
            return error.StreamAckOutOfRange;
        }
        // ACKs tell us what the peer has durably received. Separately remember
        // how far this transport has already been sent so appending new source
        // bytes does not cause an overlapping resend on the same still-live
        // transport. On a replacement transport, the resume frame resets
        // outbound_sent_next to the peer's reported receive offset, which is
        // when retransmission is needed.
        var index: usize = @intCast(outbound.outbound_sent_next - outbound.outbound_base);
        while (index < outbound.outbound.items.len) {
            const len = @min(max_chunk_bytes, outbound.outbound.items.len - index);
            const offset = outbound.outbound_base + index;
            try sendData(.{
                .state = state,
                .fd = transport_write_fd,
                .payload = .{
                    .offset = offset,
                    .data = outbound.outbound.items[index .. index + len],
                },
            });
            index += len;
            outbound.outbound_sent_next = offset + len;
        }
        if (outbound.outbound_eof and !outbound.outbound_eof_acked and !outbound.outbound_eof_sent) {
            outbound.outbound_eof_sent = true;
        }
    }
} else struct {};

fn abortTransport(transport: anytype) void {
    const Transport = @TypeOf(transport.*);
    if (@hasDecl(Transport, "terminate")) {
        transport.terminate();
    } else {
        transport.close();
    }
}

pub fn requestProxyRemoteCleanup(allocator: std.mem.Allocator, guid: []const u8) !void {
    return proxy_remote.requestCleanup(allocator, guid);
}

pub fn activeProxyRemoteProcessCount() usize {
    return proxy_remote.activeCount();
}

pub fn proxyRemoteProcessRegistered(guid: []const u8) bool {
    return proxy_remote.registeredProcessAlive(guid);
}

fn nowMillis() u64 {
    return non_suspending_timer.nowMs() catch {
        const ms = std.time.milliTimestamp();
        if (ms < 0) return 0;
        return @intCast(ms);
    };
}

fn elapsedMs(start_ms: u64, end_ms: u64) u64 {
    return if (end_ms >= start_ms) end_ms - start_ms else 0;
}

fn remainingDelayMs(deadline_ms: u64, now_ms: u64) ?u64 {
    if (now_ms >= deadline_ms) return null;
    return deadline_ms - now_ms;
}

const ProxyReconnectControlContext = struct {
    blocking: core_blocking.Blocking,
    state: *StreamState,
    source_fd: c.fd_t,
    reconnect_input_fd: c.fd_t,
    control_fd: *c.fd_t,
    input_control: *StreamInputControl,
    control_reader: proxy_diagnostics.Reader,
    interrupt: ?*LocalStreamInterrupt,

    const Init = struct {
        blocking: core_blocking.Blocking,
        state: *StreamState,
        source_fd: c.fd_t,
        reconnect_input_fd: c.fd_t,
        control_fd: *c.fd_t,
        input_control: *StreamInputControl,
        interrupt: ?*LocalStreamInterrupt,
    };

    fn init(init_options: Init) ProxyReconnectControlContext {
        return .{
            .blocking = init_options.blocking,
            .state = init_options.state,
            .source_fd = init_options.source_fd,
            .reconnect_input_fd = init_options.reconnect_input_fd,
            .control_fd = init_options.control_fd,
            .input_control = init_options.input_control,
            .control_reader = proxy_diagnostics.Reader.init(init_options.state.allocator),
            .interrupt = init_options.interrupt,
        };
    }

    fn deinit(self: *ProxyReconnectControlContext) void {
        self.control_reader.deinit();
    }
};

fn waitBeforeReconnect(
    status: *StreamReconnectStatus,
    delay_ms: u64,
    control: *ProxyReconnectControlContext,
) StreamControlAction {
    // Proxy reconnect delay is user-interruptible. Update diagnostics at coarse
    // intervals, but let Ctrl-R, help, interrupt, or disconnect break the wait
    // immediately.
    const deadline_ms = nowMillis() +| delay_ms;
    while (remainingDelayMs(deadline_ms, nowMillis())) |remaining_ms| {
        status.showRetry(remaining_ms);
        control.input_control.status_visible = true;
        const step_ms = @min(remaining_ms, 1_000);
        const action = pollReconnectInput(control, @intCast(step_ms));
        if (action == .help) {
            status.showEscapeHelp();
            continue;
        }
        if (action != .none) return action;
        status.flushDiagnostics();
    }
    const action = control.input_control.consumeAction();
    if (action == .help) {
        status.showEscapeHelp();
        return .none;
    }
    return action;
}

fn pollReconnectInput(
    control: *ProxyReconnectControlContext,
    timeout_ms: i32,
) StreamControlAction {
    var poll = ReconnectInputDispatcherPoll.init(control) catch return control.input_control.consumeAction();
    defer poll.deinit();
    poll.run(timeout_ms) catch return control.input_control.consumeAction();
    return poll.result;
}

// foreground proxy reconnect UI wait. It observes local
// control input and diagnostics while the process is between transport
// attempts, outside sesshd's daemon Dispatcher.
const ReconnectInputDispatcherPoll = struct {
    control: *ProxyReconnectControlContext,
    result: StreamControlAction = .none,
    done: bool = false,
    input_source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    reconnect_source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    interrupt_source: dispatcher.ByteSource = dispatcher.ByteSource.uninitialized(),
    io_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),
    timer_task: dispatcher.DispatchTask = dispatcher.DispatchTask.uninitialized(),

    fn init(control: *ProxyReconnectControlContext) !ReconnectInputDispatcherPoll {
        return .{
            .control = control,
            .result = control.input_control.consumeAction(),
        };
    }

    fn deinit(self: *ReconnectInputDispatcherPoll) void {
        self.io_task.deinit();
        self.timer_task.deinit();
        self.interrupt_source.deinit();
        self.reconnect_source.deinit();
        self.input_source.deinit();
    }

    // Wait for reconnect-control input while disconnected. This small foreground
    // dispatcher wait is separate from the active stream loop because there may
    // be no transport fd to watch yet.
    fn run(self: *ReconnectInputDispatcherPoll, timeout_ms: i32) !void {
        const d = dispatcher.get();
        self.io_task = dispatcher.initTask(ReconnectInputDispatcherPoll, self.control.state.allocator, self, runIo);
        self.io_task.setSourceReadiness(.any);
        try self.configureIoTask(d);
        const has_io = self.io_task.hasSources();
        if (has_io) try self.io_task.schedule(d);

        if (timeout_ms >= 0) {
            self.timer_task = dispatcher.initTimerTask(ReconnectInputDispatcherPoll, self.control.state.allocator, self, runTimer);
            self.timer_task.setTimerAfter(d, @intCast(timeout_ms));
            try self.timer_task.schedule(d);
        }
        if (!has_io and timeout_ms < 0) return;
        while (!self.done) {
            if (try d.runOnce() == 0 and d.activeTaskCount() == 0) {
                self.finish(self.control.input_control.consumeAction());
            }
        }
    }

    fn finish(self: *ReconnectInputDispatcherPoll, result: StreamControlAction) void {
        self.result = result;
        self.done = true;
    }

    fn configureIoTask(self: *ReconnectInputDispatcherPoll, d: *dispatcher.Dispatcher) !void {
        self.io_task.clearSources();
        if (self.control.interrupt) |local_interrupt| {
            if (local_interrupt.read_fd >= 0) {
                self.interrupt_source = try d.byteSource(local_interrupt.read_fd, interrupt_source_bytes);
                try self.io_task.requireSource(self.interrupt_source);
            }
        }
        if (reconnectInputPollEnabled(self.control.input_control)) {
            if (self.control.source_fd >= 0 and
                !self.control.state.outbound.outbound_eof and
                self.control.state.bufferedBytes() < max_buffered_bytes)
            {
                self.input_source = try d.byteSource(self.control.source_fd, max_chunk_bytes);
                try self.io_task.requireSource(self.input_source);
            }
            if (self.control.reconnect_input_fd >= 0) {
                self.reconnect_source = try d.byteSource(self.control.reconnect_input_fd, max_chunk_bytes);
                try self.io_task.requireSource(self.reconnect_source);
            }
        }
        if (self.control.control_fd.* >= 0) {
            const control_source = try self.control.control_reader.source(self.control.control_fd.*);
            try self.io_task.requireSource(control_source);
        }
    }

    fn runIo(
        self: *ReconnectInputDispatcherPoll,
        d: *dispatcher.Dispatcher,
        task: *dispatcher.DispatchTask,
    ) !dispatch_io.DispatchTaskStatus {
        _ = d;
        _ = task;
        if (self.interrupt_source.isInitialized() and self.interrupt_source.eof()) {
            self.finish(self.control.input_control.consumeAction());
            return .done;
        }
        if (self.interrupt_source.isInitialized() and self.interrupt_source.available()) {
            discardReadyBytes(self.interrupt_source);
            if (self.control.interrupt) |local_interrupt| local_interrupt.consume();
            self.finish(.interrupt);
            return .done;
        }
        if (self.input_source.isInitialized() and
            (self.input_source.available()))
        {
            self.finish(readReconnectInputSource(self.control.state, self.input_source, self.control.input_control));
            return .done;
        }
        if (self.reconnect_source.isInitialized() and !self.reconnect_source.eql(self.input_source) and
            (self.reconnect_source.available()))
        {
            readReconnectControlSource(self.reconnect_source, self.control.input_control);
            self.finish(self.control.input_control.consumeAction());
            return .done;
        }
        if (self.control.control_fd.* >= 0) {
            const control_source = try self.control.control_reader.source(self.control.control_fd.*);
            if (control_source.available()) {
                if (!readBufferedControlInput(self.control.control_fd.*, self.control.input_control, &self.control.control_reader)) self.control.control_fd.* = -1;
                self.finish(self.control.input_control.consumeAction());
                return .done;
            }
        }
        self.finish(self.control.input_control.consumeAction());
        return .done;
    }

    fn runTimer(
        self: *ReconnectInputDispatcherPoll,
        d: *dispatcher.Dispatcher,
        task: *dispatcher.DispatchTask,
        event: dispatcher.TimerEvent,
    ) !dispatch_io.DispatchTaskStatus {
        _ = d;
        _ = task;
        _ = event;
        self.finish(self.control.input_control.consumeAction());
        return .done;
    }
};

fn reconnectInputPollEnabled(input_control: *const StreamInputControl) bool {
    return (input_control.enabled or input_control.control_enabled or input_control.escape_enabled) and input_control.status_visible;
}

fn readReconnectInputSource(
    state: *StreamState,
    source: dispatcher.ByteSource,
    input_control: *StreamInputControl,
) StreamControlAction {
    if (source.eof()) {
        state.source_eof = true;
        state.outbound.outbound_eof = true;
        return input_control.consumeAction();
    }
    if (!source.available()) return input_control.consumeAction();
    var filtered: [max_chunk_bytes + stream_input_control.filter_extra_bytes]u8 = undefined;
    const filtered_bytes = input_control.filter(source.readBytes(), &filtered);
    state.appendOutbound(filtered_bytes) catch {};
    return input_control.consumeAction();
}

fn readReconnectControlSource(
    source: dispatcher.ByteSource,
    input_control: *StreamInputControl,
) void {
    if (source.eof()) return;
    if (!source.available()) return;
    input_control.observeControlOnly(source.readBytes());
}

fn readControlInput(control_fd: c.fd_t, input_control: *StreamInputControl, reader: *proxy_diagnostics.Reader) bool {
    if (control_fd < 0) return false;
    const allocator = app_allocator.allocator();
    while (true) {
        var message = switch (reader.readReady(allocator, control_fd) catch return false) {
            .not_ready, .progress => return true,
            .eof, .truncated_frame => return false,
            .message => |value| value,
        };
        defer message.deinit(allocator);
        switch (message.message) {
            .retry_now => input_control.reconnect_requested = true,
            else => {},
        }
    }
}

fn readBufferedControlInput(
    control_fd: c.fd_t,
    input_control: *StreamInputControl,
    reader: *proxy_diagnostics.Reader,
) bool {
    if (control_fd < 0) return false;
    const allocator = app_allocator.allocator();
    var message = switch (reader.readReadyFromTask(allocator, control_fd) catch return false) {
        .not_ready, .progress => return true,
        .eof, .truncated_frame => return false,
        .message => |value| value,
    };
    defer message.deinit(allocator);
    switch (message.message) {
        .retry_now => input_control.reconnect_requested = true,
        else => {},
    }
    return true;
}

const test_support = if (builtin.is_test) struct {
    fn expectMuxEnvelope(fd: c.fd_t) !pb.DaemonTunnelItem.MuxEnvelope {
        var frame = try protocol_test_helpers.readFrameForTest(std.testing.allocator, fd);
        defer frame.deinit(std.testing.allocator);
        try std.testing.expectEqual(protocol.MessageType.daemon_tunnel, frame.message_type);
        var mux = try protocol.decodeDaemonMuxEnvelope(std.testing.allocator, frame.payload);
        errdefer mux.deinit(std.testing.allocator);
        try std.testing.expectEqual(proxy_mux_stream_id, mux.client_stream_id);
        return mux;
    }

    fn expectProxyDataFrame(fd: c.fd_t, expected_data: []const u8) !void {
        var frame = try protocol_test_helpers.readFrameForTest(std.testing.allocator, fd);
        defer frame.deinit(std.testing.allocator);
        try std.testing.expectEqual(protocol.MessageType.client_remote, frame.message_type);
        var content = try protocol.decodeClientRemoteContent(std.testing.allocator, &frame);
        defer content.deinit(std.testing.allocator);
        const item = switch (content.item.item orelse return error.UnexpectedProxyFrame) {
            .proxy => |proxy| proxy,
            else => return error.UnexpectedProxyFrame,
        };
        const payload = item.payload orelse return error.UnexpectedProxyFrame;
        switch (payload) {
            .data => try std.testing.expectEqualStrings(expected_data, content.attached_bytes),
            else => return error.UnexpectedProxyFrame,
        }
    }

    fn expectResetFrame(fd: c.fd_t, expected_code: []const u8) !void {
        var mux = try expectMuxEnvelope(fd);
        defer mux.deinit(std.testing.allocator);
        const message = mux.message orelse return error.UnexpectedMuxFrame;
        switch (message) {
            .reset => |reset| try std.testing.expectEqualStrings(expected_code, reset.code),
            else => return error.UnexpectedMuxFrame,
        }
    }

    fn activeClient(
        state: *StreamState,
        transport_write_fd: c.fd_t,
        options: StreamActiveClientOptions,
    ) !StreamActiveClient {
        return activeClientWithTransport(state, -1, transport_write_fd, options);
    }

    fn activeClientWithTransport(
        state: *StreamState,
        transport_read_fd: c.fd_t,
        transport_write_fd: c.fd_t,
        options: StreamActiveClientOptions,
    ) !StreamActiveClient {
        // Construct the smallest active client needed by state-machine tests:
        // optional readable/writable transport fds plus caller-owned source/sink
        // fds. The dispatcher still owns the source/sink handles, matching
        // production ownership.
        if (transport_read_fd >= 0) try core_fds.setNonBlocking(transport_read_fd);
        if (transport_write_fd >= 0) try core_fds.setNonBlocking(transport_write_fd);
        const d = dispatcher.get();
        return .{
            .state = state,
            .transport_fds = .{
                .read = transport_read_fd,
                .write = transport_write_fd,
            },
            .transport_source = if (transport_read_fd >= 0) try d.frameSource(transport_read_fd) else dispatcher.FrameSource.uninitialized(),
            .transport_writer = if (transport_write_fd >= 0) try d.frameSink(.{ .allocator = std.testing.allocator, .fd = transport_write_fd }) else dispatcher.FrameSink.uninitialized(),
            .local_source = if (options.source.fd >= 0) try d.byteSource(options.source.fd, max_chunk_bytes) else dispatcher.ByteSource.uninitialized(),
            .local_sink = if (options.sink.fd >= 0) try d.byteSink(.{
                .allocator = std.testing.allocator,
                .fd = options.sink.fd,
                .max_pending_bytes = max_chunk_bytes,
                .low_watermark = 0,
            }) else dispatcher.ByteSink.uninitialized(),
            .control_reader = proxy_diagnostics.Reader.init(std.testing.allocator),
            .options = options,
            .liveness = StreamLiveness.init(1_000),
        };
    }

    fn drainActiveClient(active_client: *StreamActiveClient) !void {
        try std.testing.expectEqual(dispatch_io.SinkWriteStatus.drained, try active_client.drainTransportWrites());
    }

    fn fillPipe(write_fd: c.fd_t) !void {
        try core_fds.setNonBlocking(write_fd);
        const bytes = [_]u8{'x'} ** 4096;
        while (true) {
            const n = c.write(write_fd, &bytes, bytes.len);
            if (n > 0) continue;
            if (n == 0) return error.WriteFailed;
            switch (posix.errno(n)) {
                .AGAIN => return,
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }

    fn fdIsNonBlocking(fd: c.fd_t) !bool {
        const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
        if (flags < 0) return error.FcntlFailed;
        const nonblocking_flag = @as(c_int, @bitCast(c.O{ .NONBLOCK = true }));
        return (flags & nonblocking_flag) != 0;
    }

    fn expectNoReadable(blocking: core_blocking.Blocking, fd: c.fd_t) !void {
        var pollfds = [_]posix.pollfd{.{
            .fd = fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        try std.testing.expectEqual(@as(usize, 0), try blocking.poll(&pollfds, 0));
    }

    fn streamState() StreamState {
        return StreamState.init(.{
            .allocator = std.testing.allocator,
            .guid = "p-550e8400-e29b-41d4-a716-446655440000",
        });
    }
} else struct {};

test "proxy byte stream frames round trip through a pipe" {
    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    var state = test_support.streamState();
    defer state.deinit();
    try test_frames.sendData(.{
        .state = &state,
        .fd = fds[1],
        .payload = .{ .offset = 42, .data = "hello" },
    });
    try test_support.expectProxyDataFrame(fds[0], "hello");
}

test "proxy reconnect delay helper expires at deadline" {
    try std.testing.expectEqual(@as(?u64, 500), remainingDelayMs(1_500, 1_000));
    try std.testing.expectEqual(@as(?u64, null), remainingDelayMs(1_500, 1_500));
    try std.testing.expectEqual(@as(?u64, null), remainingDelayMs(1_500, 1_501));
}

test "stream sender sends only newly appended bytes on a live transport" {
    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    var state = test_support.streamState();
    defer state.deinit();
    state.peer_ready = true;

    try state.appendOutbound("first");
    try test_frames.sendPending(&state, fds[1]);
    try test_support.expectProxyDataFrame(fds[0], "first");

    try state.appendOutbound("second");
    try test_frames.sendPending(&state, fds[1]);
    try test_support.expectProxyDataFrame(fds[0], "second");
}

test "stream active client leaves local fd status flags unchanged" {
    const source = try posix.pipe();
    defer posix.close(source[0]);
    defer posix.close(source[1]);
    const sink = try posix.pipe();
    defer posix.close(sink[0]);
    defer posix.close(sink[1]);
    const transport_in = try posix.pipe();
    defer posix.close(transport_in[0]);
    defer posix.close(transport_in[1]);
    const transport_out = try posix.pipe();
    defer posix.close(transport_out[0]);
    defer posix.close(transport_out[1]);
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();

    try std.testing.expect(!try test_support.fdIsNonBlocking(source[0]));
    try std.testing.expect(!try test_support.fdIsNonBlocking(sink[1]));

    var state = test_support.streamState();
    defer state.deinit();
    var active_client = try StreamActiveClient.init(
        &state,
        .{
            .read = transport_in[0],
            .write = transport_out[1],
        },
        .{
            .blocking = core_blocking.fromTest(),
            .source = .{ .fd = source[0] },
            .sink = .{ .fd = sink[1] },
        },
    );
    defer active_client.deinit();

    try std.testing.expect(!try test_support.fdIsNonBlocking(source[0]));
    try std.testing.expect(!try test_support.fdIsNonBlocking(sink[1]));
}

test "stream source eof can reset proxy stream" {
    const source = try posix.pipe();
    defer posix.close(source[0]);
    posix.close(source[1]);

    const transport_in = try posix.pipe();
    defer posix.close(transport_in[0]);
    defer posix.close(transport_in[1]);
    const transport_out = try posix.pipe();
    defer posix.close(transport_out[0]);
    defer posix.close(transport_out[1]);
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();

    var state = test_support.streamState();
    defer state.deinit();
    state.peer_ready = true;

    var active_client = try test_support.activeClientWithTransport(
        &state,
        transport_in[0],
        transport_out[1],
        .{
            .blocking = core_blocking.fromTest(),
            .source = .{ .fd = source[0] },
            .reset_on_source_eof = true,
        },
    );
    defer active_client.deinit();

    try std.testing.expectEqual(StreamStepOutcome.complete, try active_client.step(1_000));
}

test "disconnected proxy stream notices source eof before retry" {
    const source = try posix.pipe();
    defer posix.close(source[0]);
    posix.close(source[1]);
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();

    var state = test_support.streamState();
    defer state.deinit();
    var input_control = StreamInputControl{ .enabled = false };

    try std.testing.expect(try disconnectedSourceClosed(core_blocking.fromTest(), &state, source[0], &input_control));
    try std.testing.expect(state.source_eof);
    try std.testing.expect(state.outbound.outbound_eof);
}

test "disconnected proxy stream drains open source without eof" {
    const source = try posix.pipe();
    defer posix.close(source[0]);
    defer posix.close(source[1]);
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();

    var state = test_support.streamState();
    defer state.deinit();
    var input_control = StreamInputControl{ .enabled = false };

    try std.testing.expectEqual(@as(usize, 5), try posix.write(source[1], "after"));
    try std.testing.expect(!try disconnectedSourceClosed(core_blocking.fromTest(), &state, source[0], &input_control));
    try std.testing.expect(!state.source_eof);
    try std.testing.expect(!state.outbound.outbound_eof);
    try std.testing.expectEqualStrings("after", state.outbound.outbound.items);
}

test "disconnected raw proxy traffic stays opaque with a diagnostics key in progress" {
    const source = try posix.pipe();
    defer posix.close(source[0]);
    defer posix.close(source[1]);
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();
    var state = test_support.streamState();
    defer state.deinit();
    var control = StreamInputControl{ .enabled = false, .control_enabled = true, .status_visible = true };
    control.observeControlOnly("\x1b[114;");
    const raw = "5u\x00\x12\x1b[114;5u\xff";
    try core_blocking.fromTest().writeAll(source[1], raw);
    try std.testing.expect(!try disconnectedSourceClosed(core_blocking.fromTest(), &state, source[0], &control));
    try std.testing.expectEqualStrings(raw, state.outbound.outbound.items);
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
    control.observeControlOnly("5u");
    try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());
}

test "connected proxy observes diagnostics framing before reconnect UI becomes active" {
    const diagnostics = try posix.pipe();
    defer posix.close(diagnostics[0]);
    defer posix.close(diagnostics[1]);
    const transport_in = try posix.pipe();
    defer posix.close(transport_in[0]);
    defer posix.close(transport_in[1]);
    const transport_out = try posix.pipe();
    defer posix.close(transport_out[0]);
    defer posix.close(transport_out[1]);
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();
    var state = test_support.streamState();
    defer state.deinit();
    var control = StreamInputControl{ .enabled = false, .control_enabled = true };
    var client = try StreamActiveClient.init(&state, .{ .read = transport_in[0], .write = transport_out[1] }, .{
        .blocking = core_blocking.fromTest(),
        .reconnect_input_fd = diagnostics[0],
        .control_input = &control,
    });
    defer client.deinit();
    try core_blocking.fromTest().writeAll(diagnostics[1], "\x1b[114;");
    _ = try client.step(1000);
    try std.testing.expect(control.control_filter.decoder.inReport());
    control.status_visible = true;
    try core_blocking.fromTest().writeAll(diagnostics[1], "5u");
    _ = try client.step(1000);
    try std.testing.expect(!control.control_filter.decoder.inReport());
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
    try core_blocking.fromTest().writeAll(diagnostics[1], "\x1b[114;5u");
    _ = try client.step(1000);
    try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());
}

test "proxy stream treats fd eof as transport closed" {
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();

    var state = test_support.streamState();
    defer state.deinit();
    var active_client = try test_support.activeClientWithTransport(&state, -1, -1, .{
        .blocking = core_blocking.fromTest(),
    });
    defer active_client.deinit();

    try std.testing.expectEqual(StreamStepOutcome.transport_closed, try handleTransportEof(&active_client));
    try std.testing.expect(!state.source_eof);
    try std.testing.expect(!state.complete());
}

test "proxy stream handles client remote eof envelope as logical inbound eof" {
    const transport_out = try posix.pipe();
    defer posix.close(transport_out[0]);
    defer posix.close(transport_out[1]);
    try dispatcher.initGlobal(std.testing.allocator);
    defer dispatcher.deinitGlobal();

    var state = test_support.streamState();
    defer state.deinit();
    var active_client = try test_support.activeClientWithTransport(&state, -1, transport_out[1], .{
        .blocking = core_blocking.fromTest(),
    });
    defer active_client.deinit();

    const payload = try protocol.encodeClientRemoteEnvelopePayload(std.testing.allocator, protocol.clientRemoteEnvelopeEof());
    try handleTransportFrame(
        &active_client,
        &active_client.options,
        .{
            .message_type = .client_remote,
            .payload = payload,
        },
    );

    try std.testing.expect(state.inbound.inbound_eof);
    try std.testing.expect(state.inbound_eof_applied);
}

test "proxy mux close queues startup reset through dispatcher" {
    const fds = try posix.pipe();
    defer posix.close(fds[0]);

    var d = try dispatcher.Dispatcher.init(std.testing.allocator);
    defer d.deinit();

    closeProxyMuxStream(.{
        .allocator = std.testing.allocator,
        .stream = .{
            .stream_id = 42,
            .endpoint = .{ .fd = fds[1] },
            .cleanup_recorded = false,
        },
        .send_startup_failed = true,
        .daemon_dispatcher = &d,
    });
    _ = try d.loopForBlocking();

    try test_support.expectResetFrame(fds[0], "STARTUP_FAILED");
}

test "proxy mux close after cleanup record sends no startup reset" {
    const fds = try posix.pipe();
    defer posix.close(fds[0]);

    var d = try dispatcher.Dispatcher.init(std.testing.allocator);
    defer d.deinit();

    closeProxyMuxStream(.{
        .allocator = std.testing.allocator,
        .stream = .{
            .stream_id = 42,
            .endpoint = .{ .fd = fds[1] },
            .cleanup_recorded = true,
        },
        .send_startup_failed = true,
        .daemon_dispatcher = &d,
    });

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), c.read(fds[0], &byte, byte.len));
}
