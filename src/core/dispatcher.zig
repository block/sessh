const std = @import("std");
const c = std.c;
const posix = std.posix;

const dispatch_io = @import("dispatch_io.zig");
const core_fds = @import("fds.zig");
const core_io = @import("io.zig");
const NonSuspendingTimer = @import("non_suspending_timer.zig").NonSuspendingTimer;
const protocol = @import("../protocol/mod.zig");
const slot_holder = @import("slot_holder.zig");

/// A small single-threaded event dispatcher built on `poll(2)`.
///
/// The public scheduling primitive is `DispatchTask`. Sources describe input
/// work that can grow buffers, sinks describe output queues that must be below
/// their watermark, and task deadlines model timers. That keeps fd readiness,
/// timer expiry, and backpressure as pieces of one scheduling model instead of
/// separate callback APIs that can accidentally block each other.
///
/// Production entrypoints initialize the process-global Dispatcher before role
/// code runs. Helpers use `dispatcher.get()` rather than creating nested event
/// loops.
pub const LoopExit = enum {
    explicit,
    implicit,
};

pub const TimerEvent = struct {
    deadline_ms: u64,
    fired_at_ms: u64,
};

// Concrete source object owned by the Dispatcher for one fd. Byte and frame
// sources read from the fd and retain decoded input until a task consumes it.
// Accept sources retain readiness events for listener fds; accepting the
// connection stays in task code where ownership of the returned fd is explicit.
const SourceStorage = union(enum) {
    byte: *dispatch_io.ByteSource,
    frame: *dispatch_io.FrameSource,
    accept: AcceptSourceState,

    fn sourceFd(self: *const SourceStorage) c.fd_t {
        return switch (self.*) {
            .byte => |source| source.fd,
            .frame => |source| source.fd,
            .accept => |source| source.fd,
        };
    }

    fn pollEvents(self: *const SourceStorage) i16 {
        return switch (self.*) {
            .byte, .frame, .accept => posix.POLL.IN,
        };
    }

    fn readReady(self: *SourceStorage, revents: i16) !dispatch_io.SourceReadStatus {
        return switch (self.*) {
            .byte => |source| source.readReady(),
            .frame => |source| source.readReady(),
            .accept => |*source| source.readReady(revents),
        };
    }

    fn hasReadyUnit(self: *const SourceStorage) bool {
        return switch (self.*) {
            .byte => |source| source.hasReadyUnit(),
            .frame => |source| source.hasReadyUnit(),
            .accept => |*source| source.hasReadyUnit(),
        };
    }

    fn sourceKind(self: *const SourceStorage) SourceKind {
        return switch (self.*) {
            .byte => .byte,
            .frame => .frame,
            .accept => .accept,
        };
    }

    fn deinit(self: *SourceStorage, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .byte => |source| {
                source.deinit();
                allocator.destroy(source);
            },
            .frame => |source| {
                source.deinit();
                allocator.destroy(source);
            },
            .accept => {},
        }
        self.* = undefined;
    }
};

const SourceKind = enum {
    byte,
    frame,
    accept,
};

// Source for listener fds. Readiness means the owner can try accept(2), not
// that the Dispatcher should read bytes from the fd.
const AcceptSourceState = struct {
    fd: c.fd_t,
    ready: ?AcceptSourceReadiness = null,

    fn readReady(self: *AcceptSourceState, revents: i16) dispatch_io.SourceReadStatus {
        if ((revents & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
            self.ready = .failed;
            return .ready;
        }
        if ((revents & posix.POLL.IN) != 0) {
            self.ready = .readable;
            return .ready;
        }
        if ((revents & posix.POLL.HUP) != 0) {
            self.ready = .failed;
            return .ready;
        }
        return .blocked;
    }

    fn hasReadyUnit(self: *const AcceptSourceState) bool {
        return self.ready != null;
    }

    fn accept(self: *AcceptSourceState) !?c.fd_t {
        const readiness = self.ready orelse return null;
        self.ready = null;
        return switch (readiness) {
            .readable => acceptNonBlocking(self.fd),
            .failed => error.AcceptSourceFailed,
        };
    }
};

const AcceptSourceReadiness = enum {
    readable,
    failed,
};

fn acceptNonBlocking(fd: c.fd_t) !?c.fd_t {
    var flags_guard = core_fds.StatusFlagsGuard.setNonBlocking(fd) catch return error.AcceptSourceFailed;
    defer flags_guard.restore();
    while (true) {
        const accepted_fd = c.accept(fd, null, null);
        if (accepted_fd >= 0) return accepted_fd;
        switch (posix.errno(accepted_fd)) {
            .AGAIN => return null,
            .INTR => continue,
            else => return error.AcceptSourceFailed,
        }
    }
}

const SourceSlots = slot_holder.SlotHolder(SourceStorage);

/// Stable handle to one Dispatcher-owned input object.
///
/// Callers do not construct Sources directly. They ask the Dispatcher for the
/// source for a fd, and the Dispatcher enforces "at most one source per fd".
/// Internally this is a generation-checked slot handle, so stale copies become
/// inert after `deinit()` instead of accidentally pointing at a reused fd slot.
pub const Source = struct {
    handle: ?SourceSlots.Handle = null,

    pub fn uninitialized() Source {
        return .{};
    }

    pub fn isInitialized(self: Source) bool {
        const handle = self.handle orelse return false;
        return handle.get() != null;
    }

    pub fn eql(self: Source, other: Source) bool {
        const lhs = self.handle orelse return false;
        const rhs = other.handle orelse return false;
        return lhs.eql(rhs);
    }

    pub fn deinit(self: *Source) void {
        const handle = self.handle orelse return;
        if (handle.get()) |storage| storage.deinit(handle.holder.allocator);
        handle.release();
        self.* = Source.uninitialized();
    }

    fn byteSource(self: Source) *dispatch_io.ByteSource {
        const storage = sourceStorage(self) orelse @panic("uninitialized or stale ByteSource");
        return switch (storage.*) {
            .byte => |source| source,
            else => unreachable,
        };
    }

    fn frameSource(self: Source) *dispatch_io.FrameSource {
        const storage = sourceStorage(self) orelse @panic("uninitialized or stale FrameSource");
        return switch (storage.*) {
            .frame => |source| source,
            else => unreachable,
        };
    }

    fn fd(self: Source) ?c.fd_t {
        const storage = sourceStorage(self) orelse return null;
        return storage.sourceFd();
    }

    fn pollEvents(self: Source) ?i16 {
        const storage = sourceStorage(self) orelse return null;
        return storage.pollEvents();
    }

    fn readReady(self: Source, revents: i16) !dispatch_io.SourceReadStatus {
        const storage = sourceStorage(self) orelse return .blocked;
        return storage.readReady(revents);
    }

    pub fn hasReadyUnit(self: Source) bool {
        const storage = sourceStorage(self) orelse return false;
        return storage.hasReadyUnit();
    }

    pub fn descriptor(self: Source) ?c.fd_t {
        return self.fd();
    }

    fn accept(self: Source) !?c.fd_t {
        const storage = sourceStorage(self) orelse return null;
        return switch (storage.*) {
            .accept => |*source| source.accept(),
            else => unreachable,
        };
    }
};

pub const ByteSource = struct {
    source: Source = .{},

    pub fn uninitialized() ByteSource {
        return .{};
    }

    pub fn asSource(self: ByteSource) Source {
        return self.source;
    }

    pub fn isInitialized(self: ByteSource) bool {
        return self.source.isInitialized();
    }

    pub fn eql(self: ByteSource, other: ByteSource) bool {
        return self.source.eql(other.source);
    }

    pub fn deinit(self: *ByteSource) void {
        self.source.deinit();
        self.* = ByteSource.uninitialized();
    }

    pub fn read(self: ByteSource) ?dispatch_io.ByteSource.Read {
        return self.source.byteSource().read();
    }

    pub fn readReady(self: ByteSource) !dispatch_io.SourceReadStatus {
        return self.source.byteSource().readReady();
    }

    pub fn hasReadyUnit(self: ByteSource) bool {
        return self.source.hasReadyUnit();
    }

    pub fn descriptor(self: ByteSource) ?c.fd_t {
        return self.source.descriptor();
    }
};

pub const FrameSource = struct {
    source: Source = .{},

    pub fn uninitialized() FrameSource {
        return .{};
    }

    pub fn asSource(self: FrameSource) Source {
        return self.source;
    }

    pub fn isInitialized(self: FrameSource) bool {
        return self.source.isInitialized();
    }

    pub fn eql(self: FrameSource, other: FrameSource) bool {
        return self.source.eql(other.source);
    }

    pub fn deinit(self: *FrameSource) void {
        self.source.deinit();
        self.* = FrameSource.uninitialized();
    }

    pub fn popFrame(self: FrameSource) ?protocol.OwnedFrame {
        return self.source.frameSource().popFrame();
    }

    pub fn takeReadyRead(self: FrameSource) ?dispatch_io.FrameSource.ReadyRead {
        return self.source.frameSource().takeReadyRead();
    }

    pub fn readFrame(self: FrameSource) !dispatch_io.FrameSource.Read {
        return self.source.frameSource().readFrame();
    }

    pub fn readReady(self: FrameSource) !dispatch_io.SourceReadStatus {
        return self.source.frameSource().readReady();
    }

    pub fn hasReadyUnit(self: FrameSource) bool {
        return self.source.hasReadyUnit();
    }

    pub fn descriptor(self: FrameSource) ?c.fd_t {
        return self.source.descriptor();
    }
};

/// Source-side readiness for listener fds. Prefer ByteSource/FrameSource when
/// the Dispatcher should read from the fd, and ByteSink/FrameSink for queued
/// writes. AcceptSource is for listening sockets where readiness is consumed by
/// `accept()`, which can create more buffered work.
pub const AcceptSource = struct {
    source: Source = .{},

    pub fn uninitialized() AcceptSource {
        return .{};
    }

    pub fn asSource(self: AcceptSource) Source {
        return self.source;
    }

    pub fn isInitialized(self: AcceptSource) bool {
        return self.source.isInitialized();
    }

    pub fn eql(self: AcceptSource, other: AcceptSource) bool {
        return self.source.eql(other.source);
    }

    pub fn deinit(self: *AcceptSource) void {
        self.source.deinit();
        self.* = AcceptSource.uninitialized();
    }

    pub fn accept(self: AcceptSource) !?c.fd_t {
        return self.source.accept();
    }

    pub fn hasReadyUnit(self: AcceptSource) bool {
        return self.source.hasReadyUnit();
    }

    pub fn descriptor(self: AcceptSource) ?c.fd_t {
        return self.source.descriptor();
    }
};

fn genericSource(source: anytype) Source {
    return switch (@TypeOf(source)) {
        Source => source,
        ByteSource, FrameSource, AcceptSource => source.asSource(),
        else => @compileError("expected dispatcher Source, ByteSource, FrameSource, or AcceptSource"),
    };
}

fn sourceStorage(source: Source) ?*SourceStorage {
    const handle = source.handle orelse return null;
    return handle.get();
}

// Concrete output object owned by the Dispatcher for one fd. The Dispatcher
// treats byte and frame sinks uniformly for scheduling, but the sink itself
// owns the protocol-specific write state.
const SinkStorage = union(enum) {
    byte: *dispatch_io.ByteSinkState,
    frame: *dispatch_io.FrameSinkState,

    fn sinkFd(self: *const SinkStorage) c.fd_t {
        return switch (self.*) {
            .byte => |sink| sink.fd,
            .frame => |sink| sink.fd,
        };
    }

    fn writeReady(self: *SinkStorage) !dispatch_io.SinkWriteStatus {
        return switch (self.*) {
            .byte => |sink| sink.writeReady(),
            .frame => |sink| sink.writeReady(),
        };
    }

    fn markWriteError(self: *SinkStorage, err: anyerror) void {
        switch (self.*) {
            .byte => |sink| sink.markWriteError(err),
            .frame => |sink| sink.markWriteError(err),
        }
    }

    fn hasPendingWrite(self: *const SinkStorage) bool {
        return switch (self.*) {
            .byte => |sink| sink.hasPendingWrite(),
            .frame => |sink| sink.hasPendingWrite(),
        };
    }

    fn belowWatermark(self: *const SinkStorage) bool {
        return switch (self.*) {
            .byte => |sink| sink.belowWatermark(),
            .frame => |sink| sink.belowWatermark(),
        };
    }

    fn hasWriteError(self: *const SinkStorage) bool {
        return switch (self.*) {
            .byte => |sink| sink.hasWriteError(),
            .frame => |sink| sink.hasWriteError(),
        };
    }

    fn takeWriteError(self: *SinkStorage) ?anyerror {
        return switch (self.*) {
            .byte => |sink| sink.takeWriteError(),
            .frame => |sink| sink.takeWriteError(),
        };
    }

    fn sinkKind(self: *const SinkStorage) SinkKind {
        return switch (self.*) {
            .byte => .byte,
            .frame => .frame,
        };
    }

    fn deinit(self: *SinkStorage, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .byte => |sink| {
                sink.deinit();
                allocator.destroy(sink);
            },
            .frame => |sink| {
                sink.deinit();
                allocator.destroy(sink);
            },
        }
        self.* = undefined;
    }
};

const SinkKind = enum {
    byte,
    frame,
};

const SinkSlots = slot_holder.SlotHolder(SinkStorage);

/// Stable handle to one Dispatcher-owned output object.
///
/// As with Source, callers get sinks from the Dispatcher rather than building
/// them by hand. That keeps each fd's write side serialized through exactly one
/// object, which prevents byte/frame writes from interleaving accidentally.
pub const Sink = struct {
    handle: ?SinkSlots.Handle = null,

    pub fn uninitialized() Sink {
        return .{};
    }

    pub fn isInitialized(self: Sink) bool {
        const handle = self.handle orelse return false;
        return handle.get() != null;
    }

    pub fn eql(self: Sink, other: Sink) bool {
        const lhs = self.handle orelse return false;
        const rhs = other.handle orelse return false;
        return lhs.eql(rhs);
    }

    pub fn deinit(self: *Sink) void {
        const handle = self.handle orelse return;
        if (handle.get()) |storage| storage.deinit(handle.holder.allocator);
        handle.release();
        self.* = Sink.uninitialized();
    }

    pub fn hasPendingWrite(self: Sink) bool {
        const storage = sinkStorage(self) orelse return false;
        return storage.hasPendingWrite();
    }

    pub fn belowWatermark(self: Sink) bool {
        const storage = sinkStorage(self) orelse return false;
        return storage.belowWatermark();
    }

    pub fn hasWriteError(self: Sink) bool {
        const storage = sinkStorage(self) orelse return false;
        return storage.hasWriteError();
    }

    pub fn takeWriteError(self: Sink) ?anyerror {
        const storage = sinkStorage(self) orelse return null;
        return storage.takeWriteError();
    }

    pub fn descriptor(self: Sink) ?c.fd_t {
        return self.fd();
    }

    fn fd(self: Sink) ?c.fd_t {
        const storage = sinkStorage(self) orelse return null;
        return storage.sinkFd();
    }

    fn writeReady(self: Sink) !dispatch_io.SinkWriteStatus {
        const storage = sinkStorage(self) orelse return .drained;
        return storage.writeReady();
    }

    fn markWriteError(self: Sink, err: anyerror) void {
        const storage = sinkStorage(self) orelse return;
        storage.markWriteError(err);
    }
};

pub const ByteSink = struct {
    sink: Sink = .{},

    pub fn uninitialized() ByteSink {
        return .{};
    }

    pub fn asSink(self: ByteSink) Sink {
        return self.sink;
    }

    pub fn isInitialized(self: ByteSink) bool {
        return self.sink.isInitialized();
    }

    pub fn eql(self: ByteSink, other: ByteSink) bool {
        return self.sink.eql(other.sink);
    }

    pub fn deinit(self: *ByteSink) void {
        self.sink.deinit();
        self.* = ByteSink.uninitialized();
    }

    pub fn pendingBytes(self: ByteSink) usize {
        return self.ptr().pendingBytes();
    }

    pub fn writeBytes(self: ByteSink, bytes: []const u8) !void {
        try self.ptr().writeBytes(bytes);
    }

    pub fn writeReady(self: ByteSink) !dispatch_io.SinkWriteStatus {
        return self.ptr().writeReady();
    }

    pub fn ensureMaxPendingBytes(self: ByteSink, min_pending_bytes: usize) void {
        const state = self.ptr();
        state.max_pending_bytes = @max(state.max_pending_bytes, min_pending_bytes);
    }

    pub fn hasPendingWrite(self: ByteSink) bool {
        return self.sink.hasPendingWrite();
    }

    pub fn belowWatermark(self: ByteSink) bool {
        return self.sink.belowWatermark();
    }

    pub fn hasWriteError(self: ByteSink) bool {
        return self.sink.hasWriteError();
    }

    pub fn takeWriteError(self: ByteSink) ?anyerror {
        return self.ptr().takeWriteError();
    }

    pub fn descriptor(self: ByteSink) ?c.fd_t {
        return self.sink.descriptor();
    }

    fn markWriteError(self: ByteSink, err: anyerror) void {
        self.sink.markWriteError(err);
    }

    fn ptr(self: ByteSink) *dispatch_io.ByteSinkState {
        const storage = sinkStorage(self.sink) orelse @panic("uninitialized or stale ByteSink");
        return switch (storage.*) {
            .byte => |sink| sink,
            else => unreachable,
        };
    }
};

pub const FrameSink = struct {
    sink: Sink = .{},

    pub fn uninitialized() FrameSink {
        return .{};
    }

    pub fn asSink(self: FrameSink) Sink {
        return self.sink;
    }

    pub fn isInitialized(self: FrameSink) bool {
        return self.sink.isInitialized();
    }

    pub fn eql(self: FrameSink, other: FrameSink) bool {
        return self.sink.eql(other.sink);
    }

    pub fn deinit(self: *FrameSink) void {
        self.sink.deinit();
        self.* = FrameSink.uninitialized();
    }

    pub fn pendingBytes(self: FrameSink) usize {
        return self.ptr().pendingBytes();
    }

    pub fn writeFrame(
        self: FrameSink,
        message_type: protocol.MessageType,
        payload: []const u8,
    ) !void {
        try self.ptr().writeFrame(message_type, payload);
    }

    pub fn writeEncoded(
        self: FrameSink,
        message_type: protocol.MessageType,
        message: anytype,
    ) !void {
        try self.ptr().writeEncoded(message_type, message);
    }

    pub fn writeProtocolError(self: FrameSink, message: []const u8) !void {
        try self.ptr().writeProtocolError(message);
    }

    pub fn writeFrameBounded(self: FrameSink, request: dispatch_io.BoundedFrameWrite) !void {
        try self.ptr().writeFrameBounded(request);
    }

    pub fn writeFrameWithAttachedBytes(
        self: FrameSink,
        message_type: protocol.MessageType,
        payload: []const u8,
        attached_bytes: []const u8,
    ) !void {
        try self.ptr().writeFrameWithAttachedBytes(message_type, payload, attached_bytes);
    }

    pub fn writeFrameWithAttachedBytesBounded(self: FrameSink, request: dispatch_io.BoundedAttachedFrameWrite) !void {
        try self.ptr().writeFrameWithAttachedBytesBounded(request);
    }

    pub fn writeOwnedFrame(self: FrameSink, owned_frame: *protocol.OwnedFrame) !void {
        try self.ptr().writeOwnedFrame(owned_frame);
    }

    pub fn writeDaemonTunnelPayload(
        self: FrameSink,
        payload: protocol.DaemonTunnelPayload,
    ) !void {
        try self.ptr().writeDaemonTunnelPayload(payload);
    }

    pub fn writeClientRemotePayload(
        self: FrameSink,
        payload: protocol.ClientRemotePayload,
    ) !void {
        try self.ptr().writeClientRemotePayload(payload);
    }

    pub fn writeClientRemoteItem(
        self: FrameSink,
        item: protocol.pb.ClientRemoteItem,
    ) !void {
        try self.ptr().writeClientRemoteItem(item);
    }

    pub fn writeTerminalEmulatorPayload(
        self: FrameSink,
        payload: protocol.TerminalEmulatorPayload,
    ) !void {
        try self.ptr().writeTerminalEmulatorPayload(payload);
    }

    pub fn writeMuxEnvelope(
        self: FrameSink,
        message: protocol.pb.DaemonTunnelItem.MuxEnvelope,
    ) !void {
        try self.ptr().writeMuxEnvelope(message);
    }

    pub fn writeMuxEnvelopeItem(
        self: FrameSink,
        client_stream_id: u64,
        item: protocol.pb.ClientRemoteItem,
    ) !void {
        try self.ptr().writeMuxEnvelopeItem(client_stream_id, item);
    }

    pub fn writeReadyTo(self: FrameSink, fd: c.fd_t) !dispatch_io.SinkWriteStatus {
        return self.ptr().writeReadyTo(fd);
    }

    pub fn writeReady(self: FrameSink) !dispatch_io.SinkWriteStatus {
        return self.ptr().writeReady();
    }

    pub fn hasPendingWrite(self: FrameSink) bool {
        return self.sink.hasPendingWrite();
    }

    pub fn belowWatermark(self: FrameSink) bool {
        return self.sink.belowWatermark();
    }

    pub fn hasWriteError(self: FrameSink) bool {
        return self.sink.hasWriteError();
    }

    pub fn takeWriteError(self: FrameSink) ?anyerror {
        return self.ptr().takeWriteError();
    }

    pub fn descriptor(self: FrameSink) ?c.fd_t {
        return self.sink.descriptor();
    }

    fn markWriteError(self: FrameSink, err: anyerror) void {
        self.sink.markWriteError(err);
    }

    fn ptr(self: FrameSink) *dispatch_io.FrameSinkState {
        const storage = sinkStorage(self.sink) orelse @panic("uninitialized or stale FrameSink");
        return switch (storage.*) {
            .frame => |sink| sink,
            else => unreachable,
        };
    }
};

fn genericSink(sink: anytype) Sink {
    return switch (@TypeOf(sink)) {
        Sink => sink,
        ByteSink, FrameSink => sink.asSink(),
        else => @compileError("expected dispatcher Sink, ByteSink, or FrameSink"),
    };
}

fn sinkStorage(sink: Sink) ?*SinkStorage {
    const handle = sink.handle orelse return null;
    return handle.get();
}

const SinkDependency = struct {
    sink: Sink,
    capacity: bool = false,
    drain: bool = false,
};

/// Unit of work scheduled by the Dispatcher.
///
/// A task can require Sources, require Sinks for capacity/drain dependencies,
/// and/or set a timer. AcceptSource is a Source dependency even though it does not
/// read bytes: handling it can accept/create work and grow buffers. Capacity
/// dependencies hold back source polling while the sink is over its low-watermark. Drain
/// dependencies wake a task when queued output finishes. Terminal sink write
/// errors implicitly wake any task that depends on that sink for either reason.
///
/// The owner stores the DispatchTask field and controls its lifetime; deiniting
/// the task cancels any pending schedule entry.
pub const DispatchTask = struct {
    allocator: std.mem.Allocator = undefined,
    ctx: *anyopaque = undefined,
    runFn: *const fn (*anyopaque, *Dispatcher, *DispatchTask) anyerror!dispatch_io.DispatchTaskStatus = undefined,
    initialized: bool = false,
    sources: std.ArrayList(Source) = .empty,
    sinks: std.ArrayList(SinkDependency) = .empty,
    source_readiness: SourceReadiness = .all,
    not_before_ms: ?u64 = null,
    scheduled_dispatcher: ?*Dispatcher = null,
    scheduled_index: usize = 0,

    pub fn uninitialized() DispatchTask {
        return .{};
    }

    pub fn isInitialized(self: *const DispatchTask) bool {
        return self.initialized;
    }

    pub fn init(
        allocator: std.mem.Allocator,
        ctx: *anyopaque,
        runFn: *const fn (*anyopaque, *Dispatcher, *DispatchTask) anyerror!dispatch_io.DispatchTaskStatus,
    ) DispatchTask {
        return .{
            .allocator = allocator,
            .ctx = ctx,
            .runFn = runFn,
            .initialized = true,
        };
    }

    pub fn deinit(self: *DispatchTask) void {
        if (!self.initialized) return;
        self.cancel();
        self.sources.deinit(self.allocator);
        self.sinks.deinit(self.allocator);
        self.* = DispatchTask.uninitialized();
    }

    pub fn schedule(self: *DispatchTask, d: *Dispatcher) !void {
        self.requireInitialized();
        if (self.scheduled_dispatcher) |existing| {
            if (existing == d) return;
            @panic("DispatchTask scheduled on multiple Dispatchers");
        }
        self.scheduled_index = d.dispatch_tasks.items.len;
        try d.dispatch_tasks.append(d.allocator, self);
        self.scheduled_dispatcher = d;
    }

    pub fn cancel(self: *DispatchTask) void {
        if (!self.initialized) return;
        const d = self.scheduled_dispatcher orelse return;
        d.removeTaskAt(self.scheduled_index, true);
    }

    pub fn isScheduled(self: *const DispatchTask) bool {
        return self.initialized and self.scheduled_dispatcher != null;
    }

    pub fn requireSource(self: *DispatchTask, typed_source: anytype) !void {
        const source = genericSource(typed_source);
        self.requireInitialized();
        if (!source.isInitialized()) @panic("uninitialized Source required by DispatchTask");
        for (self.sources.items) |existing| {
            if (existing.eql(source)) return;
        }
        try self.sources.append(self.allocator, source);
    }

    pub fn requireSinkCapacity(self: *DispatchTask, sink: anytype) !void {
        const dependency = try self.requireSinkDependency(genericSink(sink));
        dependency.capacity = true;
    }

    pub fn requireSinkDrain(self: *DispatchTask, sink: anytype) !void {
        const dependency = try self.requireSinkDependency(genericSink(sink));
        dependency.drain = true;
    }

    fn requireSinkDependency(self: *DispatchTask, sink: Sink) !*SinkDependency {
        self.requireInitialized();
        if (!sink.isInitialized()) @panic("uninitialized Sink required by DispatchTask");
        for (self.sinks.items) |*existing| {
            if (existing.sink.eql(sink)) return existing;
        }
        try self.sinks.append(self.allocator, .{
            .sink = sink,
        });
        return &self.sinks.items[self.sinks.items.len - 1];
    }

    pub fn clearSources(self: *DispatchTask) void {
        self.requireInitialized();
        self.sources.clearRetainingCapacity();
    }

    pub fn hasSources(self: *const DispatchTask) bool {
        self.requireInitialized();
        return self.sources.items.len != 0;
    }

    pub fn setSourceReadiness(self: *DispatchTask, readiness: SourceReadiness) void {
        self.requireInitialized();
        self.source_readiness = readiness;
    }

    pub fn clearSinks(self: *DispatchTask) void {
        self.requireInitialized();
        self.sinks.clearRetainingCapacity();
    }

    pub fn clearTimer(self: *DispatchTask) void {
        self.requireInitialized();
        self.not_before_ms = null;
    }

    pub fn setTimerAt(self: *DispatchTask, deadline_ms: u64) void {
        self.requireInitialized();
        self.not_before_ms = deadline_ms;
    }

    pub fn setTimerAfter(self: *DispatchTask, d: *Dispatcher, delay_ms: u64) void {
        self.requireInitialized();
        self.not_before_ms = d.nowMs() +| delay_ms;
    }

    fn requireInitialized(self: *const DispatchTask) void {
        if (!self.initialized) @panic("uninitialized DispatchTask");
    }
};

pub const SourceReadiness = enum {
    all,
    any,
};

/// Builds a typed task without requiring call sites to hand-write pointer casts.
pub fn initTask(
    comptime Context: type,
    allocator: std.mem.Allocator,
    ctx: *Context,
    comptime run: fn (*Context, *Dispatcher, *DispatchTask) anyerror!dispatch_io.DispatchTaskStatus,
) DispatchTask {
    const Wrapper = struct {
        fn callback(raw_ctx: *anyopaque, d: *Dispatcher, task: *DispatchTask) anyerror!dispatch_io.DispatchTaskStatus {
            const typed_ctx: *Context = @ptrCast(@alignCast(raw_ctx));
            return run(typed_ctx, d, task);
        }
    };
    return DispatchTask.init(allocator, ctx, Wrapper.callback);
}

/// Builds a typed task that runs after `DispatchTask.setTimerAt/After`.
pub fn initTimerTask(
    comptime Context: type,
    allocator: std.mem.Allocator,
    ctx: *Context,
    comptime run: fn (*Context, *Dispatcher, *DispatchTask, TimerEvent) anyerror!dispatch_io.DispatchTaskStatus,
) DispatchTask {
    const Wrapper = struct {
        fn callback(raw_ctx: *anyopaque, d: *Dispatcher, task: *DispatchTask) anyerror!dispatch_io.DispatchTaskStatus {
            const typed_ctx: *Context = @ptrCast(@alignCast(raw_ctx));
            const deadline = task.not_before_ms orelse d.nowMs();
            return run(typed_ctx, d, task, .{
                .deadline_ms = deadline,
                .fired_at_ms = d.nowMs(),
            });
        }
    };
    return DispatchTask.init(allocator, ctx, Wrapper.callback);
}

const TaskPollRef = union(enum) {
    source: Source,
    sink: Sink,
};

// One Dispatcher per process. Role code calls `dispatcher.get()` instead of
// accepting a dispatcher parameter everywhere; nested dispatch loops are still
// explicit because only main/test code should initialize the global instance.
var global_dispatcher: ?Dispatcher = null;

pub fn initGlobal(allocator: std.mem.Allocator) !void {
    if (global_dispatcher != null) @panic("global Dispatcher initialized twice");
    global_dispatcher = try Dispatcher.init(allocator);
}

pub fn get() *Dispatcher {
    if (global_dispatcher == null) @panic("global Dispatcher used before initialization");
    return &global_dispatcher.?;
}

pub fn deinitGlobal() void {
    if (global_dispatcher) |*instance| {
        instance.deinit();
        global_dispatcher = null;
    }
}

/// Process-global, single-threaded scheduler.
///
/// `loop()` builds a poll set from Sources and Sinks required by
/// ready tasks, waits for fd readiness or the next timer, then runs tasks round-robin. The
/// round-robin index matters for fairness: a busy fd should not repeatedly run
/// before other ready tasks get a chance to make progress.
pub const Dispatcher = struct {
    allocator: std.mem.Allocator,
    clock: NonSuspendingTimer,
    source_slots: SourceSlots,
    sink_slots: SinkSlots,
    dispatch_tasks: std.ArrayList(*DispatchTask) = .empty,
    poll_scratch: std.ArrayList(posix.pollfd) = .empty,
    task_poll_refs: std.ArrayList(TaskPollRef) = .empty,
    next_task_dispatch_index: usize = 0,
    running: bool = false,

    pub fn init(allocator: std.mem.Allocator) !Dispatcher {
        if (global_dispatcher != null) @panic("Dispatcher.init called while global Dispatcher is initialized");
        return .{
            .allocator = allocator,
            .clock = try NonSuspendingTimer.start(),
            .source_slots = SourceSlots.init(allocator),
            .sink_slots = SinkSlots.init(allocator),
        };
    }

    pub fn deinit(self: *Dispatcher) void {
        var sink_index: usize = 0;
        while (sink_index < self.sink_slots.len()) : (sink_index += 1) {
            if (self.sink_slots.valueAt(sink_index)) |storage| storage.deinit(self.allocator);
        }
        var source_index: usize = 0;
        while (source_index < self.source_slots.len()) : (source_index += 1) {
            if (self.source_slots.valueAt(source_index)) |storage| storage.deinit(self.allocator);
        }
        for (self.dispatch_tasks.items) |task| {
            task.scheduled_dispatcher = null;
            task.scheduled_index = 0;
        }
        self.task_poll_refs.deinit(self.allocator);
        self.poll_scratch.deinit(self.allocator);
        self.dispatch_tasks.deinit(self.allocator);
        self.sink_slots.deinit();
        self.source_slots.deinit();
        self.* = undefined;
    }

    pub fn nowMs(self: *Dispatcher) u64 {
        return @intCast(self.clock.read() / std.time.ns_per_ms);
    }

    pub fn acceptSource(self: *Dispatcher, fd: c.fd_t) !AcceptSource {
        if (self.sourceHandleForFd(fd)) |source| {
            const storage = sourceStorage(source).?;
            if (storage.sourceKind() != .accept) @panic("fd already registered as non-accept Source");
            return .{ .source = source };
        }
        const handle = try self.source_slots.add(.{ .accept = .{ .fd = fd } });
        return .{ .source = .{ .handle = handle } };
    }

    pub fn byteSource(self: *Dispatcher, fd: c.fd_t, capacity: usize) !ByteSource {
        return self.byteSourceWithOptions(.{
            .fd = fd,
            .capacity = capacity,
        });
    }

    pub const ByteSourceOptions = struct {
        fd: c.fd_t,
        capacity: usize,
        read_options: core_io.ReadSomeOptions = .{},
    };

    pub fn byteSourceWithOptions(self: *Dispatcher, options: ByteSourceOptions) !ByteSource {
        // Byte/frame dispatcher IO performs temporary non-blocking syscalls
        // internally; callers do not need to persistently mutate O_NONBLOCK
        // unless they own the fd mode outside the Dispatcher too.
        const fd = options.fd;
        if (self.sourceHandleForFd(fd)) |source| {
            const storage = sourceStorage(source).?;
            if (storage.sourceKind() != .byte) @panic("fd already registered as non-byte Source");
            return .{ .source = source };
        }
        const source = try self.allocator.create(dispatch_io.ByteSource);
        errdefer self.allocator.destroy(source);
        source.* = try dispatch_io.ByteSource.initWithOptions(.{
            .allocator = self.allocator,
            .fd = fd,
            .capacity = options.capacity,
            .read_options = options.read_options,
        });
        errdefer source.deinit();

        const handle = try self.source_slots.add(.{ .byte = source });
        return .{ .source = .{ .handle = handle } };
    }

    pub fn frameSource(self: *Dispatcher, fd: c.fd_t) !FrameSource {
        // See byteSourceWithOptions: registering a dispatcher frame source
        // owns buffered read state, not persistent fd status flags.
        if (self.sourceHandleForFd(fd)) |source| {
            const storage = sourceStorage(source).?;
            if (storage.sourceKind() != .frame) @panic("fd already registered as non-frame Source");
            return .{ .source = source };
        }
        const source = try self.allocator.create(dispatch_io.FrameSource);
        errdefer self.allocator.destroy(source);
        source.* = dispatch_io.FrameSource.init(self.allocator, fd);
        errdefer source.deinit();

        const handle = try self.source_slots.add(.{ .frame = source });
        return .{ .source = .{ .handle = handle } };
    }

    pub fn byteSink(self: *Dispatcher, options: dispatch_io.ByteSinkOptions) !ByteSink {
        // Dispatcher sinks own queued write state. Low-level write helpers
        // decide temporary would-block versus terminal failure without requiring
        // persistent non-blocking mode on borrowed fds.
        if (self.sinkHandleForFd(options.fd)) |sink| {
            const storage = sinkStorage(sink).?;
            if (storage.sinkKind() != .byte) @panic("fd already registered as non-byte Sink");
            return .{ .sink = sink };
        }
        const sink = try self.allocator.create(dispatch_io.ByteSinkState);
        errdefer self.allocator.destroy(sink);
        sink.* = dispatch_io.ByteSinkState.init(options);
        errdefer sink.deinit();

        const handle = try self.sink_slots.add(.{ .byte = sink });
        return .{ .sink = .{ .handle = handle } };
    }

    pub fn frameSink(self: *Dispatcher, options: dispatch_io.FrameSinkOptions) !FrameSink {
        // See byteSink: frame sinks serialize protocol writes without taking
        // ownership of fd status flags.
        if (self.sinkHandleForFd(options.fd)) |sink| {
            const storage = sinkStorage(sink).?;
            if (storage.sinkKind() != .frame) @panic("fd already registered as non-frame Sink");
            return .{ .sink = sink };
        }
        const sink = try self.allocator.create(dispatch_io.FrameSinkState);
        errdefer self.allocator.destroy(sink);
        sink.* = dispatch_io.FrameSinkState.init(options);
        errdefer sink.deinit();

        const handle = try self.sink_slots.add(.{ .frame = sink });
        return .{ .sink = .{ .handle = handle } };
    }

    pub fn stop(self: *Dispatcher) void {
        self.running = false;
    }

    pub fn activeTaskCount(self: *const Dispatcher) usize {
        return self.dispatch_tasks.items.len;
    }

    pub fn loopForBlocking(self: *Dispatcher) !LoopExit {
        if (self.running) return error.DispatcherAlreadyRunning;
        self.running = true;
        defer self.running = false;
        while (self.running and self.dispatch_tasks.items.len != 0) {
            _ = try self.runOnce();
        }
        return if (self.running) .implicit else .explicit;
    }

    /// Poll readiness for all scheduled task dependencies, give Source/Sink
    /// objects a chance to make bounded progress, then run ready tasks in a
    /// rotating order. The rotation is the fairness point: a constantly-ready
    /// connection cannot monopolize every pass through the loop.
    pub fn runOnce(self: *Dispatcher) !usize {
        if (self.dispatch_tasks.items.len == 0) return 0;

        const now_before_poll = self.nowMs();
        const task_ready = self.anyTaskReady(now_before_poll);
        const timeout_ms = pollTimeoutMs(now_before_poll, self.nearestTaskDeadline());
        try self.rebuildPollScratch(now_before_poll);
        if (self.poll_scratch.items.len == 0 and timeout_ms < 0 and !task_ready) return 0;
        for (self.poll_scratch.items) |*pollfd| pollfd.revents = 0;
        const ready = try posix.poll(self.poll_scratch.items, if (task_ready) 0 else timeout_ms);
        const now_after_poll = self.nowMs();

        if (ready > 0) {
            try self.dispatchReadyTaskIo();
        }
        return try self.dispatchReadyTasks(now_after_poll);
    }

    fn sourceHandleForFd(self: *Dispatcher, fd: c.fd_t) ?Source {
        if (fd < 0) return null;
        var index: usize = 0;
        while (index < self.source_slots.len()) : (index += 1) {
            const storage = self.source_slots.valueAt(index) orelse continue;
            if (storage.sourceFd() != fd) continue;
            return .{ .handle = .{
                .holder = &self.source_slots,
                .index = index,
                .generation = self.source_slots.slots.items[index].generation,
            } };
        }
        return null;
    }

    fn sinkHandleForFd(self: *Dispatcher, fd: c.fd_t) ?Sink {
        if (fd < 0) return null;
        var index: usize = 0;
        while (index < self.sink_slots.len()) : (index += 1) {
            const storage = self.sink_slots.valueAt(index) orelse continue;
            if (storage.sinkFd() != fd) continue;
            return .{ .handle = .{
                .holder = &self.sink_slots,
                .index = index,
                .generation = self.sink_slots.slots.items[index].generation,
            } };
        }
        return null;
    }

    fn removeTaskAt(self: *Dispatcher, index: usize, clear_task: bool) void {
        if (index >= self.dispatch_tasks.items.len) return;
        const removed = self.dispatch_tasks.items[index];
        const last_index = self.dispatch_tasks.items.len - 1;
        if (index != last_index) {
            const moved = self.dispatch_tasks.items[last_index];
            self.dispatch_tasks.items[index] = moved;
            moved.scheduled_index = index;
        }
        _ = self.dispatch_tasks.pop();
        if (clear_task) {
            removed.scheduled_dispatcher = null;
            removed.scheduled_index = 0;
        }
        if (self.next_task_dispatch_index > index and self.next_task_dispatch_index != 0) {
            self.next_task_dispatch_index -= 1;
        }
        if (self.dispatch_tasks.items.len == 0) {
            self.next_task_dispatch_index = 0;
        } else if (self.next_task_dispatch_index >= self.dispatch_tasks.items.len) {
            self.next_task_dispatch_index = 0;
        }
    }

    fn removeTaskPointer(self: *Dispatcher, task: *DispatchTask, clear_task: bool) void {
        var index: usize = 0;
        while (index < self.dispatch_tasks.items.len) : (index += 1) {
            if (self.dispatch_tasks.items[index] == task) {
                self.removeTaskAt(index, clear_task);
                return;
            }
        }
    }

    fn rebuildPollScratch(self: *Dispatcher, now_ms: u64) !void {
        self.poll_scratch.clearRetainingCapacity();
        self.task_poll_refs.clearRetainingCapacity();

        for (self.dispatch_tasks.items) |task| {
            for (task.sinks.items) |dependency| {
                const sink = dependency.sink;
                if (sink.hasWriteError()) continue;
                if (!sink.hasPendingWrite()) continue;
                const fd = sink.fd() orelse continue;
                try self.task_poll_refs.append(self.allocator, .{ .sink = sink });
                try self.poll_scratch.append(self.allocator, .{
                    .fd = fd,
                    .events = posix.POLL.OUT,
                    .revents = 0,
                });
            }

            if (!taskReadyForSourcePoll(task, now_ms)) continue;
            for (task.sources.items) |source| {
                if (source.hasReadyUnit()) continue;
                const fd = source.fd() orelse continue;
                const events = source.pollEvents() orelse continue;
                try self.task_poll_refs.append(self.allocator, .{ .source = source });
                try self.poll_scratch.append(self.allocator, .{
                    .fd = fd,
                    .events = events,
                    .revents = 0,
                });
            }
        }
    }

    fn dispatchReadyTaskIo(self: *Dispatcher) !void {
        for (self.poll_scratch.items, self.task_poll_refs.items) |pollfd, ref| {
            if (pollfd.revents == 0) continue;
            switch (ref) {
                .source => |source| {
                    if ((pollfd.revents & (posix.POLL.IN | posix.POLL.OUT | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
                        _ = try source.readReady(pollfd.revents);
                    }
                },
                .sink => |sink| {
                    if ((pollfd.revents & (posix.POLL.OUT | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
                        _ = sink.writeReady() catch |err| {
                            // `writeReady` reports transient no-capacity as
                            // SinkWriteStatus.blocked. Any error here is a
                            // terminal sink failure for task scheduling.
                            sink.markWriteError(err);
                            continue;
                        };
                    }
                },
            }
        }
    }

    fn dispatchReadyTasks(self: *Dispatcher, now_ms: u64) !usize {
        if (self.dispatch_tasks.items.len == 0) return 0;

        const dispatch_limit = self.dispatch_tasks.items.len;
        var dispatched: usize = 0;
        while (dispatched < dispatch_limit and self.dispatch_tasks.items.len != 0) {
            const index = self.nextReadyTaskIndex(now_ms) orelse break;
            const task = self.dispatch_tasks.items[index];
            self.next_task_dispatch_index = if (self.dispatch_tasks.items.len == 0)
                0
            else
                (index + 1) % self.dispatch_tasks.items.len;
            const status = try task.runFn(task.ctx, self, task);
            if (status == .done) {
                self.removeTaskPointer(task, true);
            }
            dispatched += 1;
        }
        return dispatched;
    }

    fn nextReadyTaskIndex(self: *Dispatcher, now_ms: u64) ?usize {
        if (self.dispatch_tasks.items.len == 0) return null;
        var offset: usize = 0;
        while (offset < self.dispatch_tasks.items.len) : (offset += 1) {
            const index = (self.next_task_dispatch_index + offset) % self.dispatch_tasks.items.len;
            const task = self.dispatch_tasks.items[index];
            if (taskReadyAt(task, now_ms)) return index;
        }
        return null;
    }

    fn anyTaskReady(self: *Dispatcher, now_ms: u64) bool {
        return self.nextReadyTaskIndex(now_ms) != null;
    }

    fn nearestTaskDeadline(self: *Dispatcher) ?u64 {
        var nearest: ?u64 = null;
        for (self.dispatch_tasks.items) |task| {
            const deadline = task.not_before_ms orelse continue;
            nearest = minOptionalDeadline(nearest, deadline);
        }
        return nearest;
    }
};

fn taskReadyForSourcePoll(task: *const DispatchTask, now_ms: u64) bool {
    if (taskHasSinkWriteError(task)) return false;
    if (task.not_before_ms) |deadline| {
        if (deadline > now_ms) return false;
    }
    return taskSinksHaveCapacity(task);
}

fn taskSinksHaveCapacity(task: *const DispatchTask) bool {
    for (task.sinks.items) |dependency| {
        if (!dependency.capacity) continue;
        if (!dependency.sink.belowWatermark()) return false;
    }
    return true;
}

fn taskHasSinkWriteError(task: *const DispatchTask) bool {
    for (task.sinks.items) |dependency| {
        if (dependency.sink.hasWriteError()) return true;
    }
    return false;
}

fn taskHasDrainDependency(task: *const DispatchTask) bool {
    for (task.sinks.items) |dependency| {
        if (dependency.drain) return true;
    }
    return false;
}

fn taskHasReadySinkDrain(task: *const DispatchTask) bool {
    for (task.sinks.items) |dependency| {
        if (!dependency.drain) continue;
        if (!dependency.sink.hasPendingWrite()) return true;
    }
    return false;
}

fn taskReadyAt(task: *const DispatchTask, now_ms: u64) bool {
    if (taskHasSinkWriteError(task)) return true;
    if (task.not_before_ms) |deadline| {
        if (deadline > now_ms) return false;
    }
    if (!taskSinksHaveCapacity(task)) return false;
    switch (task.source_readiness) {
        .all => {
            for (task.sources.items) |source| {
                if (!source.hasReadyUnit()) return false;
            }
            if (!task.hasSources()) {
                if (taskHasDrainDependency(task)) return taskHasReadySinkDrain(task);
                return task.sinks.items.len == 0;
            }
            return true;
        },
        .any => {
            for (task.sources.items) |source| {
                if (source.hasReadyUnit()) return true;
            }
            if (taskHasReadySinkDrain(task)) return true;
            if (!task.hasSources() and task.sinks.items.len == 0) return true;
            return false;
        },
    }
}

fn pollTimeoutMs(now_ms: u64, nearest_deadline: ?u64) i32 {
    const deadline = nearest_deadline orelse return -1;
    if (deadline <= now_ms) return 0;
    return @intCast(@min(deadline - now_ms, @as(u64, @intCast(std.math.maxInt(i32)))));
}

fn minOptionalDeadline(lhs: ?u64, rhs: ?u64) ?u64 {
    if (lhs) |lhs_value| {
        if (rhs) |rhs_value| return @min(lhs_value, rhs_value);
        return lhs_value;
    }
    return rhs;
}

test "dispatcher fires timer task" {
    const Context = struct {
        fired: bool = false,

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            self.fired = true;
            d.stop();
            return .done;
        }
    };

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var context = Context{};
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    task.setTimerAfter(&d, 1);
    try task.schedule(&d);
    _ = try d.loopForBlocking();
    try std.testing.expect(context.fired);
}

test "dispatcher runs task when byte source has bytes" {
    const Context = struct {
        source: ByteSource,
        value: []const u8 = &.{},

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = d;
            _ = task;
            switch (self.source.read() orelse return error.ExpectedSourceRead) {
                .bytes => |bytes| self.value = bytes,
                .eof => return error.UnexpectedEof,
            }
            return .done;
        }
    };

    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();

    var source = try d.byteSource(fds[0], 8);
    defer source.deinit();
    var context = Context{ .source = source };
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    try task.requireSource(source);
    try task.schedule(&d);

    try std.testing.expectEqual(@as(usize, 1), try posix.write(fds[1], "x"));
    try std.testing.expectEqual(LoopExit.implicit, try d.loopForBlocking());
    try std.testing.expectEqualStrings("x", context.value);
}

test "dispatcher dispatches accept source listener readability" {
    const Context = struct {
        source: AcceptSource,
        accepted_fd: c.fd_t = -1,

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            self.accepted_fd = (try self.source.accept()) orelse return error.ExpectedAcceptedFd;
            d.stop();
            return .done;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);
    const socket_path = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "source.sock" });
    defer std.testing.allocator.free(socket_path);
    defer std.fs.deleteFileAbsolute(socket_path) catch {};

    const listen_fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    defer posix.close(listen_fd);
    var addr = try std.net.Address.initUnix(socket_path);
    try posix.bind(listen_fd, &addr.any, addr.getOsSockLen());
    try posix.listen(listen_fd, 1);

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var source = try d.acceptSource(listen_fd);
    defer source.deinit();
    var context = Context{ .source = source };
    defer if (context.accepted_fd >= 0) posix.close(context.accepted_fd);
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    try task.requireSource(source);
    try task.schedule(&d);

    const client_fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    defer posix.close(client_fd);
    try posix.connect(client_fd, &addr.any, addr.getOsSockLen());

    _ = try d.loopForBlocking();
    try std.testing.expect(context.accepted_fd >= 0);
}

test "dispatcher wakes any-ready task after sink drains" {
    const Context = struct {
        sink: ByteSink,
        runs: usize = 0,

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            self.runs += 1;
            if (!self.sink.hasPendingWrite()) {
                d.stop();
                return .done;
            }
            return .pending;
        }
    };

    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var sink = try d.byteSink(.{ .allocator = std.testing.allocator, .fd = fds[1] });
    defer sink.deinit();
    try sink.writeBytes("x");

    var context = Context{ .sink = sink };
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    task.setSourceReadiness(.any);
    try task.requireSinkDrain(sink);
    try task.schedule(&d);

    _ = try d.loopForBlocking();
    try std.testing.expectEqual(@as(usize, 1), context.runs);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try posix.read(fds[0], &buf));
    try std.testing.expectEqual(@as(u8, 'x'), buf[0]);
}

test "sink-only all-ready task runs when sink is drained" {
    const Context = struct {
        sink: ByteSink,
        runs: usize = 0,

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            self.runs += 1;
            if (!self.sink.hasPendingWrite()) d.stop();
            return .done;
        }
    };

    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var sink = try d.byteSink(.{ .allocator = std.testing.allocator, .fd = fds[1] });
    defer sink.deinit();

    var context = Context{ .sink = sink };
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    try task.requireSinkDrain(sink);
    try task.schedule(&d);

    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expectEqual(@as(usize, 1), context.runs);
}

test "sink-only all-ready task waits while sink has pending output" {
    const Context = struct {
        sink: ByteSink,
        runs: usize = 0,

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            self.runs += 1;
            if (!self.sink.hasPendingWrite()) d.stop();
            return .done;
        }
    };

    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var sink = try d.byteSink(.{ .allocator = std.testing.allocator, .fd = fds[1] });
    defer sink.deinit();
    try sink.writeBytes("y");

    var context = Context{ .sink = sink };
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    try task.requireSinkDrain(sink);
    try task.schedule(&d);

    _ = try d.loopForBlocking();
    try std.testing.expectEqual(@as(usize, 1), context.runs);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try posix.read(fds[0], &buf));
    try std.testing.expectEqual(@as(u8, 'y'), buf[0]);
}

test "sink write error wakes owner without granting capacity" {
    const Context = struct {
        sink: ByteSink,
        saw_error: bool = false,

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            if (self.sink.takeWriteError()) |_| {
                self.saw_error = true;
                d.stop();
                return .done;
            }
            return error.ExpectedWriteError;
        }
    };

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var sink = try d.byteSink(.{
        .allocator = std.testing.allocator,
        .fd = -1,
        .low_watermark = 0,
    });
    defer sink.deinit();
    try sink.writeBytes("pending");
    try std.testing.expect(!sink.belowWatermark());
    sink.markWriteError(error.WriteFailed);
    try std.testing.expect(!sink.belowWatermark());

    var context = Context{ .sink = sink };
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    try task.requireSinkCapacity(sink);
    try task.schedule(&d);

    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expect(context.saw_error);
}

test "dispatcher rotates ready task order" {
    const Context = struct {
        sources: [3]AcceptSource,
        accepted_fds: [3]c.fd_t,
        seen: std.ArrayList(u8) = .empty,

        fn run0(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            return self.runIndex(d, task, 0);
        }

        fn run1(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            return self.runIndex(d, task, 1);
        }

        fn run2(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            return self.runIndex(d, task, 2);
        }

        fn runIndex(self: *@This(), d: *Dispatcher, task: *DispatchTask, index: u8) !dispatch_io.DispatchTaskStatus {
            _ = task;
            self.accepted_fds[index] = (try self.sources[index].accept()) orelse return error.ExpectedAcceptedFd;
            try self.seen.append(std.testing.allocator, index);
            if (self.seen.items.len == 3) d.stop();
            return .pending;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(tmp_path);

    var listen_fds = [_]c.fd_t{-1} ** 3;
    defer for (listen_fds) |fd| {
        if (fd >= 0) posix.close(fd);
    };
    var client_fds = [_]c.fd_t{-1} ** 3;
    defer for (client_fds) |fd| {
        if (fd >= 0) posix.close(fd);
    };

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();

    var sources: [3]AcceptSource = undefined;
    for (&sources, 0..) |*source, index| {
        const socket_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/source-{}.sock", .{ tmp_path, index });
        defer std.testing.allocator.free(socket_path);

        listen_fds[index] = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
        var addr = try std.net.Address.initUnix(socket_path);
        try posix.bind(listen_fds[index], &addr.any, addr.getOsSockLen());
        try posix.listen(listen_fds[index], 1);
        source.* = try d.acceptSource(listen_fds[index]);
    }
    defer for (&sources) |*source| source.deinit();

    var context = Context{
        .sources = sources,
        .accepted_fds = [_]c.fd_t{-1} ** 3,
    };
    defer context.seen.deinit(std.testing.allocator);
    defer for (context.accepted_fds) |fd| {
        if (fd >= 0) posix.close(fd);
    };

    var tasks = [_]DispatchTask{
        initTask(Context, std.testing.allocator, &context, Context.run0),
        initTask(Context, std.testing.allocator, &context, Context.run1),
        initTask(Context, std.testing.allocator, &context, Context.run2),
    };
    defer for (&tasks) |*task| task.deinit();
    for (&tasks, sources) |*task, source| {
        try task.requireSource(source);
        try task.schedule(&d);
    }

    for (&client_fds, 0..) |*client_fd, index| {
        const socket_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/source-{}.sock", .{ tmp_path, index });
        defer std.testing.allocator.free(socket_path);
        var addr = try std.net.Address.initUnix(socket_path);
        client_fd.* = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
        try posix.connect(client_fd.*, &addr.any, addr.getOsSockLen());
    }
    _ = try d.loopForBlocking();
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, context.seen.items);
}
