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

    fn available(self: *const AcceptSourceState) bool {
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

const SourceKind = enum {
    byte,
    frame,
    accept,
};

// Concrete source object owned by the Dispatcher for one fd. Byte and frame
// sources read from the fd and retain decoded input until a task consumes it.
// Accept sources retain readiness events for listener fds; accepting the
// connection stays in task code where ownership of the returned fd is explicit.
const SourceStorage = union(SourceKind) {
    byte: dispatch_io.ByteSourceState,
    frame: dispatch_io.FrameSourceState,
    accept: AcceptSourceState,

    fn sourceFd(self: *const SourceStorage) c.fd_t {
        return switch (self.*) {
            .byte => |*source| source.fd,
            .frame => |*source| source.fd,
            .accept => |*source| source.fd,
        };
    }

    fn deinit(self: *SourceStorage) void {
        switch (self.*) {
            .byte => |*source| source.deinit(),
            .frame => |*source| source.deinit(),
            .accept => {},
        }
        self.* = undefined;
    }
};

const SourceSlots = slot_holder.SlotHolder(SourceStorage);

/// Scheduler-facing handle to one Dispatcher-owned input object.
///
/// Callers do not construct Sources directly. They ask the Dispatcher for the
/// source for a fd, and the Dispatcher enforces "at most one source per fd".
/// The concrete typed handles below carry generation-checked typed slot handles;
/// this union exists only so scheduling code can store heterogeneous sources.
pub const Source = union(enum) {
    none,
    byte: ByteSource,
    frame: FrameSource,
    accept: AcceptSource,

    pub fn uninitialized() Source {
        return .none;
    }

    pub fn isInitialized(self: Source) bool {
        return switch (self) {
            .none => false,
            .byte => |source| source.isInitialized(),
            .frame => |source| source.isInitialized(),
            .accept => |source| source.isInitialized(),
        };
    }

    pub fn eql(self: Source, other: Source) bool {
        return switch (self) {
            .none => false,
            .byte => |source| switch (other) {
                .byte => |other_source| source.eql(other_source),
                else => false,
            },
            .frame => |source| switch (other) {
                .frame => |other_source| source.eql(other_source),
                else => false,
            },
            .accept => |source| switch (other) {
                .accept => |other_source| source.eql(other_source),
                else => false,
            },
        };
    }

    pub fn deinit(self: *Source) void {
        switch (self.*) {
            .none => {},
            .byte => |*source| source.deinit(),
            .frame => |*source| source.deinit(),
            .accept => |*source| source.deinit(),
        }
        self.* = .none;
    }

    pub fn asByteSource(self: Source) ?ByteSource {
        return switch (self) {
            .byte => |source| source,
            else => null,
        };
    }

    pub fn asFrameSource(self: Source) ?FrameSource {
        return switch (self) {
            .frame => |source| source,
            else => null,
        };
    }

    fn fd(self: Source) ?c.fd_t {
        return switch (self) {
            .none => null,
            .byte => |source| source.descriptor(),
            .frame => |source| source.descriptor(),
            .accept => |source| source.descriptor(),
        };
    }

    pub fn available(self: Source) bool {
        return switch (self) {
            .none => false,
            .byte => |source| source.available(),
            .frame => |source| source.available(),
            .accept => |source| source.available(),
        };
    }

    pub fn descriptor(self: Source) ?c.fd_t {
        return self.fd();
    }

    fn pollEvents(self: Source) i16 {
        _ = self;
        return posix.POLL.IN;
    }

    fn readReady(self: Source, revents: i16) !dispatch_io.SourceReadStatus {
        return switch (self) {
            .none => .blocked,
            .byte => |source| source.readReady(),
            .frame => |source| source.readReady(),
            .accept => |source| source.readReady(revents),
        };
    }
};

pub const ByteSource = struct {
    handle: ?SourceSlots.Handle(.byte) = null,

    pub fn uninitialized() ByteSource {
        return .{};
    }

    pub fn asSource(self: ByteSource) Source {
        return .{ .byte = self };
    }

    pub fn isInitialized(self: ByteSource) bool {
        return self.ptrOrNull() != null;
    }

    pub fn eql(self: ByteSource, other: ByteSource) bool {
        const lhs = self.handle orelse return false;
        const rhs = other.handle orelse return false;
        return lhs.eql(rhs);
    }

    pub fn deinit(self: *ByteSource) void {
        const handle = self.handle orelse return;
        if (handle.get()) |source| {
            source.deinit();
            handle.release();
        }
        self.* = ByteSource.uninitialized();
    }

    pub fn readBytes(self: ByteSource) []const u8 {
        return self.ptr().readBytes();
    }

    pub fn readReady(self: ByteSource) !dispatch_io.SourceReadStatus {
        const source = self.ptrOrNull() orelse return .blocked;
        return source.readReady();
    }

    pub fn available(self: ByteSource) bool {
        const source = self.ptrOrNull() orelse return false;
        return source.available();
    }

    pub fn eof(self: ByteSource) bool {
        const source = self.ptrOrNull() orelse return false;
        return source.hasEof();
    }

    pub fn descriptor(self: ByteSource) ?c.fd_t {
        const source = self.ptrOrNull() orelse return null;
        return source.fd;
    }

    fn ptr(self: ByteSource) *dispatch_io.ByteSourceState {
        return self.ptrOrNull() orelse @panic("uninitialized or stale ByteSource");
    }

    fn ptrOrNull(self: ByteSource) ?*dispatch_io.ByteSourceState {
        const handle = self.handle orelse return null;
        return handle.get();
    }
};

pub const FrameSource = struct {
    handle: ?SourceSlots.Handle(.frame) = null,

    pub fn uninitialized() FrameSource {
        return .{};
    }

    pub fn asSource(self: FrameSource) Source {
        return .{ .frame = self };
    }

    pub fn isInitialized(self: FrameSource) bool {
        return self.ptrOrNull() != null;
    }

    pub fn eql(self: FrameSource, other: FrameSource) bool {
        const lhs = self.handle orelse return false;
        const rhs = other.handle orelse return false;
        return lhs.eql(rhs);
    }

    pub fn deinit(self: *FrameSource) void {
        const handle = self.handle orelse return;
        if (handle.get()) |source| {
            source.deinit();
            handle.release();
        }
        self.* = FrameSource.uninitialized();
    }

    pub fn readFrame(self: FrameSource) !protocol.OwnedFrame {
        return self.ptr().readFrame();
    }

    pub fn readReady(self: FrameSource) !dispatch_io.SourceReadStatus {
        const source = self.ptrOrNull() orelse return .blocked;
        return source.readReady();
    }

    pub fn available(self: FrameSource) bool {
        const source = self.ptrOrNull() orelse return false;
        return source.available();
    }

    pub fn eof(self: FrameSource) bool {
        const source = self.ptrOrNull() orelse return false;
        return source.hasEof();
    }

    pub fn descriptor(self: FrameSource) ?c.fd_t {
        const source = self.ptrOrNull() orelse return null;
        return source.fd;
    }

    fn ptr(self: FrameSource) *dispatch_io.FrameSourceState {
        return self.ptrOrNull() orelse @panic("uninitialized or stale FrameSource");
    }

    fn ptrOrNull(self: FrameSource) ?*dispatch_io.FrameSourceState {
        const handle = self.handle orelse return null;
        return handle.get();
    }
};

/// Source-side readiness for listener fds. Prefer ByteSource/FrameSource when
/// the Dispatcher should read from the fd, and ByteSink/FrameSink for queued
/// writes. AcceptSource is for listening sockets where readiness is consumed by
/// `accept()`, which can create more buffered work.
pub const AcceptSource = struct {
    handle: ?SourceSlots.Handle(.accept) = null,

    pub fn uninitialized() AcceptSource {
        return .{};
    }

    pub fn asSource(self: AcceptSource) Source {
        return .{ .accept = self };
    }

    pub fn isInitialized(self: AcceptSource) bool {
        return self.ptrOrNull() != null;
    }

    pub fn eql(self: AcceptSource, other: AcceptSource) bool {
        const lhs = self.handle orelse return false;
        const rhs = other.handle orelse return false;
        return lhs.eql(rhs);
    }

    pub fn deinit(self: *AcceptSource) void {
        const handle = self.handle orelse return;
        handle.release();
        self.* = AcceptSource.uninitialized();
    }

    pub fn accept(self: AcceptSource) !?c.fd_t {
        const source = self.ptrOrNull() orelse return null;
        return source.accept();
    }

    fn readReady(self: AcceptSource, revents: i16) dispatch_io.SourceReadStatus {
        const source = self.ptrOrNull() orelse return .blocked;
        return source.readReady(revents);
    }

    pub fn available(self: AcceptSource) bool {
        const source = self.ptrOrNull() orelse return false;
        return source.available();
    }

    pub fn descriptor(self: AcceptSource) ?c.fd_t {
        const source = self.ptrOrNull() orelse return null;
        return source.fd;
    }

    fn ptrOrNull(self: AcceptSource) ?*AcceptSourceState {
        const handle = self.handle orelse return null;
        return handle.get();
    }
};

fn genericSource(source: anytype) Source {
    return switch (@TypeOf(source)) {
        Source => source,
        ByteSource, FrameSource, AcceptSource => source.asSource(),
        else => @compileError("expected dispatcher Source, ByteSource, FrameSource, or AcceptSource"),
    };
}

const SinkKind = enum {
    byte,
    frame,
};

// Concrete output object owned by the Dispatcher for one fd. The Dispatcher
// treats byte and frame sinks uniformly for scheduling, but the sink itself
// owns the write queue and progress state for its representation.
const SinkStorage = union(SinkKind) {
    byte: dispatch_io.ByteSinkState,
    frame: dispatch_io.FrameSinkState,

    fn sinkFd(self: *const SinkStorage) c.fd_t {
        return switch (self.*) {
            .byte => |*sink| sink.fd,
            .frame => |*sink| sink.fd,
        };
    }

    fn deinit(self: *SinkStorage) void {
        switch (self.*) {
            .byte => |*sink| sink.deinit(),
            .frame => |*sink| sink.deinit(),
        }
        self.* = undefined;
    }
};

const SinkSlots = slot_holder.SlotHolder(SinkStorage);

/// Stable handle to one Dispatcher-owned output object.
///
/// As with Source, callers get sinks from the Dispatcher rather than building
/// them by hand. That keeps each fd's write side serialized through exactly one
/// object, which prevents byte/frame writes from interleaving accidentally.
pub const Sink = union(enum) {
    none,
    byte: ByteSink,
    frame: FrameSink,

    pub fn uninitialized() Sink {
        return .none;
    }

    pub fn isInitialized(self: Sink) bool {
        return switch (self) {
            .none => false,
            .byte => |sink| sink.isInitialized(),
            .frame => |sink| sink.isInitialized(),
        };
    }

    pub fn eql(self: Sink, other: Sink) bool {
        return switch (self) {
            .none => false,
            .byte => |sink| switch (other) {
                .byte => |other_sink| sink.eql(other_sink),
                else => false,
            },
            .frame => |sink| switch (other) {
                .frame => |other_sink| sink.eql(other_sink),
                else => false,
            },
        };
    }

    pub fn deinit(self: *Sink) void {
        switch (self.*) {
            .none => {},
            .byte => |*sink| sink.deinit(),
            .frame => |*sink| sink.deinit(),
        }
        self.* = .none;
    }

    pub fn hasPendingWrite(self: Sink) bool {
        return switch (self) {
            .none => false,
            .byte => |sink| sink.hasPendingWrite(),
            .frame => |sink| sink.hasPendingWrite(),
        };
    }

    pub fn belowWatermark(self: Sink) bool {
        return switch (self) {
            .none => false,
            .byte => |sink| sink.belowWatermark(),
            .frame => |sink| sink.belowWatermark(),
        };
    }

    pub fn sinkError(self: Sink) ?anyerror {
        return switch (self) {
            .none => null,
            .byte => |sink| sink.sinkError(),
            .frame => |sink| sink.sinkError(),
        };
    }

    pub fn descriptor(self: Sink) ?c.fd_t {
        return self.fd();
    }

    fn fd(self: Sink) ?c.fd_t {
        return switch (self) {
            .none => null,
            .byte => |sink| sink.descriptor(),
            .frame => |sink| sink.descriptor(),
        };
    }

    fn writeReady(self: Sink) !dispatch_io.SinkWriteStatus {
        return switch (self) {
            .none => .drained,
            .byte => |sink| sink.writeReady(),
            .frame => |sink| sink.writeReady(),
        };
    }

    fn markSinkError(self: Sink, err: anyerror) void {
        switch (self) {
            .none => {},
            .byte => |sink| sink.markSinkError(err),
            .frame => |sink| sink.markSinkError(err),
        }
    }
};

pub const ByteSink = struct {
    handle: ?SinkSlots.Handle(.byte) = null,

    pub fn uninitialized() ByteSink {
        return .{};
    }

    pub fn asSink(self: ByteSink) Sink {
        return .{ .byte = self };
    }

    pub fn isInitialized(self: ByteSink) bool {
        return self.ptrOrNull() != null;
    }

    pub fn eql(self: ByteSink, other: ByteSink) bool {
        const lhs = self.handle orelse return false;
        const rhs = other.handle orelse return false;
        return lhs.eql(rhs);
    }

    pub fn deinit(self: *ByteSink) void {
        const handle = self.handle orelse return;
        if (handle.get()) |sink| {
            sink.deinit();
            handle.release();
        }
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
        const sink = self.ptrOrNull() orelse return false;
        return sink.hasPendingWrite();
    }

    pub fn belowWatermark(self: ByteSink) bool {
        const sink = self.ptrOrNull() orelse return false;
        return sink.belowWatermark();
    }

    pub fn sinkError(self: ByteSink) ?anyerror {
        const sink = self.ptrOrNull() orelse return null;
        return sink.sinkError();
    }

    pub fn descriptor(self: ByteSink) ?c.fd_t {
        const sink = self.ptrOrNull() orelse return null;
        return sink.fd;
    }

    fn markSinkError(self: ByteSink, err: anyerror) void {
        const sink = self.ptrOrNull() orelse return;
        sink.markSinkError(err);
    }

    fn ptr(self: ByteSink) *dispatch_io.ByteSinkState {
        return self.ptrOrNull() orelse @panic("uninitialized or stale ByteSink");
    }

    fn ptrOrNull(self: ByteSink) ?*dispatch_io.ByteSinkState {
        const handle = self.handle orelse return null;
        return handle.get();
    }
};

pub const FrameSink = struct {
    handle: ?SinkSlots.Handle(.frame) = null,

    pub fn uninitialized() FrameSink {
        return .{};
    }

    pub fn asSink(self: FrameSink) Sink {
        return .{ .frame = self };
    }

    pub fn isInitialized(self: FrameSink) bool {
        return self.ptrOrNull() != null;
    }

    pub fn eql(self: FrameSink, other: FrameSink) bool {
        const lhs = self.handle orelse return false;
        const rhs = other.handle orelse return false;
        return lhs.eql(rhs);
    }

    pub fn deinit(self: *FrameSink) void {
        const handle = self.handle orelse return;
        if (handle.get()) |sink| {
            sink.deinit();
            handle.release();
        }
        self.* = FrameSink.uninitialized();
    }

    pub fn pendingBytes(self: FrameSink) usize {
        return self.ptr().pendingBytes();
    }

    pub fn allocator(self: FrameSink) std.mem.Allocator {
        return self.ptr().allocator;
    }

    pub fn writeFrame(
        self: FrameSink,
        message_type: protocol.MessageType,
        payload: []const u8,
    ) !void {
        const state = self.ptr();
        const frame = try protocol.encodeFrame(state.allocator, message_type, payload);
        try state.writeEncodedFrameBytes(frame, null);
    }

    pub fn writeEncoded(
        self: FrameSink,
        message_type: protocol.MessageType,
        message: anytype,
    ) !void {
        const state = self.ptr();
        const payload = try protocol.encodePayload(state.allocator, message);
        defer state.allocator.free(payload);
        try self.writeFrame(message_type, payload);
    }

    pub fn writeFrameBounded(self: FrameSink, request: dispatch_io.BoundedFrameWrite) !void {
        const state = self.ptr();
        const frame = try protocol.encodeFrame(state.allocator, request.message_type, request.payload);
        try state.writeEncodedFrameBytes(frame, request.max_pending_bytes);
    }

    pub fn writeFrameWithRawAttachment(
        self: FrameSink,
        message_type: protocol.MessageType,
        payload: []const u8,
        attached_bytes: []const u8,
    ) !void {
        try self.writeFrameWithAttachment(message_type, payload, .RAW, attached_bytes);
    }

    pub fn writeFrameWithAttachment(
        self: FrameSink,
        message_type: protocol.MessageType,
        payload: []const u8,
        attachment_kind: protocol.pb.Frame.Attachment.Kind,
        attached_bytes: []const u8,
    ) !void {
        const state = self.ptr();
        const frame = try protocol.encodeFrameWithAttachment(state.allocator, .{
            .message_type = message_type,
            .payload = payload,
            .attachment_kind = attachment_kind,
            .attached_bytes = attached_bytes,
        });
        try state.writeEncodedFrameBytes(frame, null);
    }

    pub fn writeFrameWithAttachmentBounded(self: FrameSink, request: dispatch_io.BoundedFrameAttachmentWrite) !void {
        const state = self.ptr();
        const frame = try protocol.encodeFrameWithAttachment(state.allocator, .{
            .message_type = request.message_type,
            .payload = request.payload,
            .attachment_kind = request.attachment_kind,
            .attached_bytes = request.attached_bytes,
        });
        try state.writeEncodedFrameBytes(frame, request.max_pending_bytes);
    }

    pub fn writeEncodedFrameBytes(self: FrameSink, encoded_frame: []const u8) !void {
        const state = self.ptr();
        const owned = try state.allocator.dupe(u8, encoded_frame);
        try state.writeEncodedFrameBytes(owned, null);
    }

    pub fn writeOwnedFrame(self: FrameSink, owned_frame: *protocol.OwnedFrame) !void {
        if (owned_frame.fd) |fd| {
            owned_frame.fd = null;
            try self.writeFrameWithScmRightsFd(owned_frame.message_type, owned_frame.payload, fd);
            return;
        }
        try self.writeFrameWithAttachment(owned_frame.message_type, owned_frame.payload, owned_frame.attachment_kind, owned_frame.attached_bytes);
    }

    pub fn writeFrameWithScmRightsFd(
        self: FrameSink,
        message_type: protocol.MessageType,
        payload: []const u8,
        passed_fd: c.fd_t,
    ) !void {
        const state = self.ptr();
        const carrier = try protocol.encodeScmRightsCarrierFrame(state.allocator, message_type, payload);
        try state.writeScmRightsCarrierFrame(carrier, passed_fd);
    }

    pub fn writeReadyTo(self: FrameSink, fd: c.fd_t) !dispatch_io.SinkWriteStatus {
        return self.ptr().writeReadyTo(fd);
    }

    pub fn writeReady(self: FrameSink) !dispatch_io.SinkWriteStatus {
        return self.ptr().writeReady();
    }

    pub fn hasPendingWrite(self: FrameSink) bool {
        const sink = self.ptrOrNull() orelse return false;
        return sink.hasPendingWrite();
    }

    pub fn belowWatermark(self: FrameSink) bool {
        const sink = self.ptrOrNull() orelse return false;
        return sink.belowWatermark();
    }

    pub fn sinkError(self: FrameSink) ?anyerror {
        const sink = self.ptrOrNull() orelse return null;
        return sink.sinkError();
    }

    pub fn descriptor(self: FrameSink) ?c.fd_t {
        const sink = self.ptrOrNull() orelse return null;
        return sink.fd;
    }

    fn markSinkError(self: FrameSink, err: anyerror) void {
        const sink = self.ptrOrNull() orelse return;
        sink.markSinkError(err);
    }

    fn ptr(self: FrameSink) *dispatch_io.FrameSinkState {
        return self.ptrOrNull() orelse @panic("uninitialized or stale FrameSink");
    }

    fn ptrOrNull(self: FrameSink) ?*dispatch_io.FrameSinkState {
        const handle = self.handle orelse return null;
        return handle.get();
    }
};

fn genericSink(sink: anytype) Sink {
    return switch (@TypeOf(sink)) {
        Sink => sink,
        ByteSink, FrameSink => sink.asSink(),
        else => @compileError("expected dispatcher Sink, ByteSink, or FrameSink"),
    };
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
    scheduled_epoch: u64 = 0,
    last_dispatch_generation: u64 = 0,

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
        d.schedule_epoch +%= 1;
        self.scheduled_epoch = d.schedule_epoch;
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

    fn eql(self: TaskPollRef, other: TaskPollRef) bool {
        return switch (self) {
            .source => |source| switch (other) {
                .source => |other_source| source.eql(other_source),
                else => false,
            },
            .sink => |sink| switch (other) {
                .sink => |other_sink| sink.eql(other_sink),
                else => false,
            },
        };
    }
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
    schedule_epoch: u64 = 0,
    dispatch_generation: u64 = 0,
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
            if (self.sink_slots.valueAt(sink_index)) |sink| sink.deinit();
        }
        var source_index: usize = 0;
        while (source_index < self.source_slots.len()) : (source_index += 1) {
            if (self.source_slots.valueAt(source_index)) |source| source.deinit();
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
        if (self.sourceForFd(fd)) |source| {
            return switch (source) {
                .accept => |accept_source| accept_source,
                else => @panic("fd already registered as non-accept Source"),
            };
        }
        const handle = try self.source_slots.add(.accept, .{ .fd = fd });
        return .{ .handle = handle };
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
        if (self.sourceForFd(fd)) |source| {
            return switch (source) {
                .byte => |byte_source| byte_source,
                else => @panic("fd already registered as non-byte Source"),
            };
        }
        var source = try dispatch_io.ByteSourceState.initWithOptions(.{
            .allocator = self.allocator,
            .fd = fd,
            .capacity = options.capacity,
            .read_options = options.read_options,
        });
        errdefer source.deinit();

        const handle = try self.source_slots.add(.byte, source);
        return .{ .handle = handle };
    }

    pub fn frameSource(self: *Dispatcher, fd: c.fd_t) !FrameSource {
        // See byteSourceWithOptions: registering a dispatcher frame source
        // owns buffered read state, not persistent fd status flags.
        if (self.sourceForFd(fd)) |source| {
            return switch (source) {
                .frame => |frame_source| frame_source,
                else => @panic("fd already registered as non-frame Source"),
            };
        }
        var source = dispatch_io.FrameSourceState.init(self.allocator, fd);
        errdefer source.deinit();

        const handle = try self.source_slots.add(.frame, source);
        return .{ .handle = handle };
    }

    pub fn byteSink(self: *Dispatcher, options: dispatch_io.ByteSinkOptions) !ByteSink {
        // Dispatcher sinks own queued write state. Low-level write helpers
        // decide temporary would-block versus terminal failure without requiring
        // persistent non-blocking mode on borrowed fds.
        if (self.sinkForFd(options.fd)) |sink| {
            return switch (sink) {
                .byte => |byte_sink| byte_sink,
                else => @panic("fd already registered as non-byte Sink"),
            };
        }
        var sink = dispatch_io.ByteSinkState.init(options);
        errdefer sink.deinit();

        const handle = try self.sink_slots.add(.byte, sink);
        return .{ .handle = handle };
    }

    pub fn frameSink(self: *Dispatcher, options: dispatch_io.FrameSinkOptions) !FrameSink {
        // See byteSink: frame sinks serialize protocol writes without taking
        // ownership of fd status flags.
        if (self.sinkForFd(options.fd)) |sink| {
            return switch (sink) {
                .frame => |frame_sink| frame_sink,
                else => @panic("fd already registered as non-frame Sink"),
            };
        }
        var sink = dispatch_io.FrameSinkState.init(options);
        errdefer sink.deinit();

        const handle = try self.sink_slots.add(.frame, sink);
        return .{ .handle = handle };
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

    fn sourceForFd(self: *Dispatcher, fd: c.fd_t) ?Source {
        if (fd < 0) return null;
        var index: usize = 0;
        while (index < self.source_slots.len()) : (index += 1) {
            const source = self.source_slots.valueAt(index) orelse continue;
            if (source.sourceFd() != fd) continue;
            return switch (source.*) {
                .byte => .{ .byte = .{ .handle = self.source_slots.handleAt(.byte, index).? } },
                .frame => .{ .frame = .{ .handle = self.source_slots.handleAt(.frame, index).? } },
                .accept => .{ .accept = .{ .handle = self.source_slots.handleAt(.accept, index).? } },
            };
        }
        return null;
    }

    fn sinkForFd(self: *Dispatcher, fd: c.fd_t) ?Sink {
        if (fd < 0) return null;
        var index: usize = 0;
        while (index < self.sink_slots.len()) : (index += 1) {
            const sink = self.sink_slots.valueAt(index) orelse continue;
            if (sink.sinkFd() != fd) continue;
            return switch (sink.*) {
                .byte => .{ .byte = .{ .handle = self.sink_slots.handleAt(.byte, index).? } },
                .frame => .{ .frame = .{ .handle = self.sink_slots.handleAt(.frame, index).? } },
            };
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
            removed.scheduled_epoch = 0;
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
                if (sink.sinkError() != null) continue;
                if (!sink.hasPendingWrite()) continue;
                const fd = sink.fd() orelse continue;
                try self.appendPollRef(.{ .sink = sink }, fd, posix.POLL.OUT);
            }

            if (!taskReadyForSourcePoll(task, now_ms)) continue;
            for (task.sources.items) |source| {
                if (source.available()) continue;
                const fd = source.descriptor() orelse continue;
                try self.appendPollRef(.{ .source = source }, fd, source.pollEvents());
            }
        }
    }

    fn appendPollRef(self: *Dispatcher, ref: TaskPollRef, fd: c.fd_t, events: i16) !void {
        for (self.task_poll_refs.items, 0..) |existing, index| {
            if (!existing.eql(ref)) continue;
            self.poll_scratch.items[index].events |= events;
            return;
        }
        try self.task_poll_refs.append(self.allocator, ref);
        try self.poll_scratch.append(self.allocator, .{
            .fd = fd,
            .events = events,
            .revents = 0,
        });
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
                            sink.markSinkError(err);
                            continue;
                        };
                    }
                },
            }
        }
    }

    fn dispatchReadyTasks(self: *Dispatcher, now_ms: u64) !usize {
        if (self.dispatch_tasks.items.len == 0) return 0;

        self.dispatch_generation +%= 1;
        const dispatch_generation = self.dispatch_generation;
        const eligible_schedule_epoch = self.schedule_epoch;
        const dispatch_limit = self.dispatch_tasks.items.len;
        var dispatched: usize = 0;
        while (dispatched < dispatch_limit and self.dispatch_tasks.items.len != 0) {
            const index = self.nextReadyTaskIndexForDispatch(now_ms, eligible_schedule_epoch, dispatch_generation) orelse break;
            const task = self.dispatch_tasks.items[index];
            // `.reschedule` leaves the task in this circular set; advancing the
            // cursor before running the callback gives later ready tasks the
            // next chance without physically moving the task.
            self.next_task_dispatch_index = if (self.dispatch_tasks.items.len == 0)
                0
            else
                (index + 1) % self.dispatch_tasks.items.len;
            task.last_dispatch_generation = dispatch_generation;
            const status = try task.runFn(task.ctx, self, task);
            if (status == .done) {
                self.removeTaskPointer(task, true);
            }
            dispatched += 1;
        }
        return dispatched;
    }

    fn nextReadyTaskIndexForDispatch(
        self: *Dispatcher,
        now_ms: u64,
        eligible_schedule_epoch: u64,
        dispatch_generation: u64,
    ) ?usize {
        if (self.dispatch_tasks.items.len == 0) return null;
        var offset: usize = 0;
        while (offset < self.dispatch_tasks.items.len) : (offset += 1) {
            const index = (self.next_task_dispatch_index + offset) % self.dispatch_tasks.items.len;
            const task = self.dispatch_tasks.items[index];
            if (task.scheduled_epoch > eligible_schedule_epoch) continue;
            if (task.last_dispatch_generation == dispatch_generation) continue;
            if (taskReadyAt(task, now_ms)) return index;
        }
        return null;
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
    if (taskHasSinkError(task)) return false;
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

fn taskHasSinkError(task: *const DispatchTask) bool {
    for (task.sinks.items) |dependency| {
        if (dependency.sink.sinkError() != null) return true;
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
    if (taskHasSinkError(task)) return true;
    if (task.not_before_ms) |deadline| {
        if (deadline > now_ms) return false;
    }
    if (!taskSinksHaveCapacity(task)) return false;
    switch (task.source_readiness) {
        .all => {
            for (task.sources.items) |source| {
                if (!source.available()) return false;
            }
            if (!task.hasSources()) {
                if (taskHasDrainDependency(task)) return taskHasReadySinkDrain(task);
                return task.sinks.items.len == 0;
            }
            return true;
        },
        .any => {
            for (task.sources.items) |source| {
                if (source.available()) return true;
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
            self.value = self.source.readBytes();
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

test "dispatcher exposes byte eof through byte source" {
    const Context = struct {
        source: ByteSource,
        saw_eof: bool = false,

        fn run(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            try std.testing.expect(self.source.available());
            try std.testing.expect(self.source.eof());
            self.saw_eof = true;
            d.stop();
            return .done;
        }
    };

    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    posix.close(fds[1]);

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();

    var source = try d.byteSource(fds[0], 8);
    defer source.deinit();
    var context = Context{ .source = source };
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    task.setSourceReadiness(.any);
    try task.requireSource(source);
    try task.schedule(&d);

    try std.testing.expectEqual(LoopExit.explicit, try d.loopForBlocking());
    try std.testing.expect(context.saw_eof);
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
            return .reschedule;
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
            if (self.sink.sinkError()) |_| {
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
    sink.markSinkError(error.WriteFailed);
    try std.testing.expect(!sink.belowWatermark());

    var context = Context{ .sink = sink };
    var task = initTask(Context, std.testing.allocator, &context, Context.run);
    defer task.deinit();
    try task.requireSinkCapacity(sink);
    try task.schedule(&d);

    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expect(context.saw_error);
    try std.testing.expectEqual(error.WriteFailed, sink.sinkError().?);
}

test "rescheduled task runs at most once per dispatch pass" {
    const Context = struct {
        runs: usize = 0,

        fn runReady(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = d;
            _ = task;
            self.runs += 1;
            return .reschedule;
        }

        fn runDelayed(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = self;
            _ = d;
            _ = task;
            return error.UnexpectedDelayedTask;
        }
    };

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var context = Context{};
    var ready_task = initTask(Context, std.testing.allocator, &context, Context.runReady);
    defer ready_task.deinit();
    var delayed_task = initTask(Context, std.testing.allocator, &context, Context.runDelayed);
    defer delayed_task.deinit();
    delayed_task.setTimerAfter(&d, 60_000);
    try ready_task.schedule(&d);
    try delayed_task.schedule(&d);

    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expectEqual(@as(usize, 1), context.runs);
    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expectEqual(@as(usize, 2), context.runs);
}

test "task scheduled during dispatch waits for next pass" {
    const Context = struct {
        child_task: *DispatchTask,
        parent_ran: bool = false,
        child_ran: bool = false,

        fn runParent(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = task;
            self.parent_ran = true;
            try self.child_task.schedule(d);
            return .done;
        }

        fn runChild(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = d;
            _ = task;
            self.child_ran = true;
            return .done;
        }

        fn runDelayed(self: *@This(), d: *Dispatcher, task: *DispatchTask) !dispatch_io.DispatchTaskStatus {
            _ = self;
            _ = d;
            _ = task;
            return error.UnexpectedDelayedTask;
        }
    };

    var d = try Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var child_task = DispatchTask.uninitialized();
    var context = Context{ .child_task = &child_task };
    child_task = initTask(Context, std.testing.allocator, &context, Context.runChild);
    defer child_task.deinit();
    var parent_task = initTask(Context, std.testing.allocator, &context, Context.runParent);
    defer parent_task.deinit();
    var delayed_task = initTask(Context, std.testing.allocator, &context, Context.runDelayed);
    defer delayed_task.deinit();
    delayed_task.setTimerAfter(&d, 60_000);
    try parent_task.schedule(&d);
    try delayed_task.schedule(&d);

    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expect(context.parent_ran);
    try std.testing.expect(!context.child_ran);
    try std.testing.expectEqual(@as(usize, 1), try d.runOnce());
    try std.testing.expect(context.child_ran);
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
            return .reschedule;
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
