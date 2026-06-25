// Dispatcher-facing IO primitives. Concrete byte/frame sources and sinks hide
// partial read/write state from callers; the Dispatcher owns the mapping from
// fds to these objects and uses their readiness methods to schedule work.
const std = @import("std");
const c = std.c;

const core_blocking = @import("blocking.zig");
const fd_passing = @import("fd_passing.zig");
const io = @import("io.zig");
const protocol = @import("../protocol/mod.zig");

const pb = protocol.pb;

/// Default byte-sink buffering for long-lived dispatcher-owned fds.
///
/// Specific paths can use a tighter or looser bound, but an omitted limit must
/// never mean "unbounded". Once a sink is above its low watermark, tasks that
/// depend on it stop reading more input, which pushes backpressure through the
/// dispatcher instead of letting memory grow without limit.
pub const default_byte_sink_max_pending_bytes: usize = 1024 * 1024;
pub const default_byte_sink_low_watermark: usize = 256 * 1024;

/// Default frame-sink buffering for long-lived dispatcher-owned fds.
///
/// Frames are larger than raw byte bridge chunks because a single repaint or
/// forwarded payload can legitimately be sizeable. The important property is
/// still that every frame sink has a finite queue unless a caller deliberately
/// opts into a different bound.
pub const default_frame_sink_max_pending_bytes: usize = 64 * 1024 * 1024;
pub const default_frame_sink_low_watermark: usize = 16 * 1024 * 1024;
const poll_ready_blocking_write_chunk: usize = 16 * 1024;

pub const SourceReadStatus = enum {
    blocked,
    progress,
    ready,
    eof,
};

pub const SinkWriteStatus = enum {
    /// The fd cannot accept bytes right now. This is transient and must not be
    /// recorded as a sink failure.
    blocked,
    progress,
    drained,
};

pub const ByteSinkWriteMode = enum {
    /// Temporarily set O_NONBLOCK around each write syscall.
    temporary_nonblocking,
    /// The dispatcher has already observed POLLOUT, so write one bounded chunk
    /// without mutating fd status flags. Use this for child-process pipes whose
    /// far end can observe O_NONBLOCK changes.
    poll_ready_blocking,
};

pub const DispatchTaskStatus = enum {
    done,
    pending,
};

/// Non-blocking reader for raw bytes from one fd.
///
/// The dispatcher calls `readReady()` when `poll(2)` says the fd is readable.
/// Any positive read is enough to wake the owning task; callers then use
/// `read()` to take that byte slice. The internal buffer is deliberately not
/// exposed as a queue because task code should reason in terms of "bytes became
/// available", not "how much storage is currently filled".
pub const ByteSource = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,
    buffer: []u8,
    read_options: io.ReadSomeOptions = .{},
    filled: usize = 0,
    eof: bool = false,

    pub const Read = union(enum) {
        bytes: []const u8,
        eof,
    };

    pub fn init(allocator: std.mem.Allocator, fd: c.fd_t, capacity: usize) !ByteSource {
        return initWithOptions(.{
            .allocator = allocator,
            .fd = fd,
            .capacity = capacity,
        });
    }

    pub fn initWithOptions(options: ByteSourceOptions) !ByteSource {
        return .{
            .allocator = options.allocator,
            .fd = options.fd,
            .buffer = try options.allocator.alloc(u8, options.capacity),
            .read_options = options.read_options,
        };
    }

    pub fn deinit(self: *ByteSource) void {
        self.allocator.free(self.buffer);
        self.* = undefined;
    }

    /// Takes the currently available bytes or EOF marker.
    ///
    /// Returning bytes transfers that slice to the caller until the next
    /// `readReady()` call. The source has a single consumer, so clearing
    /// `filled` here is the transfer; no explicit discard API should exist.
    pub fn read(self: *ByteSource) ?Read {
        if (self.filled != 0) {
            const bytes = self.buffer[0..self.filled];
            self.filled = 0;
            return .{ .bytes = bytes };
        }
        if (self.eof) {
            self.eof = false;
            return .eof;
        }
        return null;
    }

    /// Pull at most one readiness unit from the fd.
    ///
    /// A short read is not treated as "try again immediately"; on a
    /// non-blocking fd the next read may block, and fairness is better if the
    /// dispatcher gets a chance to run other ready tasks first.
    pub fn readReady(self: *ByteSource) !SourceReadStatus {
        if (self.filled != 0 or self.eof) return .ready;
        switch (try io.readSomeNonBlockingWithOptions(self.fd, self.buffer[self.filled..], self.read_options)) {
            .would_block => return .blocked,
            .eof => {
                std.debug.assert(self.filled == 0);
                self.eof = true;
                return .eof;
            },
            .bytes => |bytes| {
                self.filled += bytes.len;
                return .ready;
            },
        }
    }
    pub fn hasReadyUnit(self: *const ByteSource) bool {
        return self.filled != 0 or self.eof;
    }
};

pub const ByteSourceOptions = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,
    capacity: usize,
    read_options: io.ReadSomeOptions = .{},
};

/// Non-blocking writer for raw bytes to one fd.
///
/// `writeBytes()` accepts ownership of a copy of the bytes into bounded
/// internal storage. The dispatcher calls `writeReady()` while the fd is
/// writable until the stored bytes drain below task watermarks.
pub const ByteSinkState = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,
    bytes: std.ArrayList(u8) = .empty,
    written: usize = 0,
    max_pending_bytes: usize,
    low_watermark: usize,
    terminal_write_error: ?anyerror = null,
    write_mode: ByteSinkWriteMode = .temporary_nonblocking,

    pub fn init(options: ByteSinkOptions) ByteSinkState {
        return .{
            .allocator = options.allocator,
            .fd = options.fd,
            .max_pending_bytes = options.max_pending_bytes,
            .low_watermark = options.low_watermark,
            .write_mode = options.write_mode,
        };
    }

    pub fn deinit(self: *ByteSinkState) void {
        self.bytes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn pendingBytes(self: *const ByteSinkState) usize {
        return self.bytes.items.len - self.written;
    }

    pub fn hasPendingWrite(self: *const ByteSinkState) bool {
        return self.pendingBytes() != 0;
    }

    pub fn belowWatermark(self: *const ByteSinkState) bool {
        return self.pendingBytes() <= self.low_watermark;
    }

    pub fn writeBytes(self: *ByteSinkState, bytes: []const u8) !void {
        if (self.terminal_write_error != null) return error.ByteSinkFailed;
        if (bytes.len > self.max_pending_bytes or self.pendingBytes() > self.max_pending_bytes - bytes.len) {
            return error.ByteSinkFull;
        }
        if (self.written == self.bytes.items.len) {
            self.bytes.clearRetainingCapacity();
            self.written = 0;
        }
        try self.bytes.appendSlice(self.allocator, bytes);
    }

    pub fn writeReady(self: *ByteSinkState) !SinkWriteStatus {
        var made_progress = false;
        while (self.written < self.bytes.items.len) {
            const remaining = self.bytes.items[self.written..];
            switch (try self.writeSome(remaining)) {
                .would_block => return if (made_progress) .progress else .blocked,
                .wrote => |count| {
                    if (count == 0) return error.WriteFailed;
                    self.written += count;
                    made_progress = true;
                    if (self.written < self.bytes.items.len) return .progress;
                },
            }
        }
        self.bytes.clearRetainingCapacity();
        self.written = 0;
        return .drained;
    }

    fn writeSome(self: *ByteSinkState, remaining: []const u8) !io.WriteSomeResult {
        return switch (self.write_mode) {
            .temporary_nonblocking => io.writeSomeNonBlocking(self.fd, remaining),
            .poll_ready_blocking => io.writeSome(
                self.fd,
                remaining[0..@min(remaining.len, poll_ready_blocking_write_chunk)],
            ),
        };
    }

    pub fn hasWriteError(self: *const ByteSinkState) bool {
        return self.terminal_write_error != null;
    }

    pub fn markWriteError(self: *ByteSinkState, err: anyerror) void {
        self.terminal_write_error = err;
    }

    pub fn takeWriteError(self: *ByteSinkState) ?anyerror {
        const err = self.terminal_write_error orelse return null;
        self.terminal_write_error = null;
        return err;
    }
};

pub const ByteSinkOptions = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,
    max_pending_bytes: usize = default_byte_sink_max_pending_bytes,
    low_watermark: usize = default_byte_sink_low_watermark,
    write_mode: ByteSinkWriteMode = .temporary_nonblocking,
};

/// Non-blocking reader for sessh frames from one fd.
///
/// The source owns the incremental decode state for one frame at a time:
/// four-byte length, protobuf `Frame` message, optional attached raw bytes, and
/// the one-byte SCM_RIGHTS marker used by local daemon IPC. Task code only sees
/// complete `OwnedFrame` values.
pub const FrameSource = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,
    header: [protocol.frame_header_len]u8 = undefined,
    header_filled: usize = 0,
    message: []u8 = &.{},
    message_filled: usize = 0,
    decoded_frame: ?protocol.OwnedFrame = null,
    ready_frame: ?protocol.OwnedFrame = null,
    attached_filled: usize = 0,
    attached_kind: pb.Frame.Attached.Kind = .RAW,
    scm_rights_progress: fd_passing.RecvFdByteProgress = .{},
    eof: bool = false,

    pub const Read = union(enum) {
        blocked,
        eof,
        frame: protocol.OwnedFrame,
    };

    pub const ReadyRead = union(enum) {
        eof,
        frame: protocol.OwnedFrame,
    };

    pub fn init(allocator: std.mem.Allocator, fd: c.fd_t) FrameSource {
        return .{
            .allocator = allocator,
            .fd = fd,
        };
    }

    pub fn deinit(self: *FrameSource) void {
        self.resetPartial();
        if (self.ready_frame) |*frame| {
            frame.deinit(self.allocator);
            self.ready_frame = null;
        }
        self.* = undefined;
    }

    pub fn popFrame(self: *FrameSource) ?protocol.OwnedFrame {
        const frame = self.ready_frame orelse return null;
        self.ready_frame = null;
        return frame;
    }

    pub fn takeReadyRead(self: *FrameSource) ?ReadyRead {
        if (self.popFrame()) |frame| return .{ .frame = frame };
        if (self.eof) {
            self.eof = false;
            return .eof;
        }
        return null;
    }

    pub fn readFrame(self: *FrameSource) !Read {
        if (self.takeReadyRead()) |read| return switch (read) {
            .frame => |frame| .{ .frame = frame },
            .eof => .eof,
        };
        const status = try self.readReady();
        return switch (status) {
            .blocked, .progress => .blocked,
            .ready => .{ .frame = self.popFrame() orelse return error.ExpectedFrame },
            .eof => blk: {
                self.eof = false;
                break :blk .eof;
            },
        };
    }

    pub fn readReady(self: *FrameSource) !SourceReadStatus {
        // Read at most one logical frame per dispatcher readiness event. A
        // frame can involve several syscalls, but stopping at one completed
        // frame gives the DispatchTask scheduler a chance to run unrelated
        // ready work before this connection consumes more input.
        if (self.ready_frame != null) return .ready;
        if (self.eof) return .eof;

        if (self.header_filled < protocol.frame_header_len) {
            switch (try io.readSomeNonBlocking(self.fd, self.header[self.header_filled..])) {
                .would_block => return .blocked,
                .eof => {
                    if (self.header_filled == 0) {
                        self.eof = true;
                        return .eof;
                    }
                    self.resetPartialStorageOnly();
                    return error.TruncatedFrame;
                },
                .bytes => |bytes| {
                    self.header_filled += bytes.len;
                    io.noteRead(self.fd, bytes);
                    if (self.header_filled < protocol.frame_header_len) return .progress;
                },
            }
        }

        if (self.message.len == 0 and self.header_filled == protocol.frame_header_len) {
            const message_len = protocol.messageLenFromHeader(&self.header);
            if (message_len == 0) {
                self.resetPartialStorageOnly();
                return error.UnknownFrame;
            }
            self.message = try self.allocator.alloc(u8, message_len);
            self.message_filled = 0;
        }

        if (self.message_filled < self.message.len) {
            switch (try io.readSomeNonBlocking(self.fd, self.message[self.message_filled..])) {
                .would_block => return .blocked,
                .eof => {
                    self.resetPartialStorageOnly();
                    return error.TruncatedFrame;
                },
                .bytes => |bytes| {
                    self.message_filled += bytes.len;
                    io.noteRead(self.fd, bytes);
                    if (self.message_filled < self.message.len) return .progress;
                },
            }
        }

        if (self.decoded_frame == null) {
            const decoded = protocol.decodeMessageEnvelopeAlloc(self.allocator, self.message) catch |err| {
                self.resetPartialStorageOnly();
                return err;
            };
            if (decoded.attached_bytes_len == 0) {
                self.ready_frame = decoded.frame;
                self.resetPartialStorageOnly();
                return .ready;
            }

            var frame = decoded.frame;
            self.attached_kind = decoded.attached_kind;
            switch (decoded.attached_kind) {
                .RAW => {
                    frame.attached_bytes = self.allocator.alloc(u8, decoded.attached_bytes_len) catch |err| {
                        frame.deinit(self.allocator);
                        self.resetPartialStorageOnly();
                        return err;
                    };
                },
                .SCM_RIGHTS => {
                    if (decoded.attached_bytes_len != 1) {
                        frame.deinit(self.allocator);
                        self.resetPartialStorageOnly();
                        return error.InvalidFileDescriptorCarrierFrame;
                    }
                    self.scm_rights_progress = .{};
                },
                _ => {
                    frame.deinit(self.allocator);
                    self.resetPartialStorageOnly();
                    return error.InvalidFrame;
                },
            }
            self.decoded_frame = frame;
            self.attached_filled = 0;
        }

        var frame = &(self.decoded_frame.?);
        switch (self.attached_kind) {
            .RAW => {
                if (self.attached_filled < frame.attached_bytes.len) {
                    switch (try io.readSomeNonBlocking(self.fd, frame.attached_bytes[self.attached_filled..])) {
                        .would_block => return .blocked,
                        .eof => {
                            self.resetPartial();
                            return error.TruncatedFrame;
                        },
                        .bytes => |bytes| {
                            self.attached_filled += bytes.len;
                            io.noteRead(self.fd, bytes);
                            if (self.attached_filled < frame.attached_bytes.len) return .progress;
                        },
                    }
                }
            },
            .SCM_RIGHTS => {
                if (!self.scm_rights_progress.complete()) {
                    switch (try self.scm_rights_progress.recv(self.fd)) {
                        .blocked => return .blocked,
                        .eof => {
                            self.resetPartial();
                            return error.TruncatedFrame;
                        },
                        .complete => {},
                    }
                }
                frame.fd = self.scm_rights_progress.takeFd() orelse {
                    self.resetPartial();
                    return error.MissingFileDescriptor;
                };
                const valid_carrier = protocol.frameCanCarryScmRightsFd(self.allocator, frame) catch |err| {
                    self.resetPartial();
                    return err;
                };
                if (!valid_carrier) {
                    self.resetPartial();
                    return error.InvalidFileDescriptorCarrierFrame;
                }
            },
            _ => {
                self.resetPartial();
                return error.InvalidFrame;
            },
        }

        self.ready_frame = self.decoded_frame.?;
        self.decoded_frame = null;
        self.resetPartialStorageOnly();
        return .ready;
    }

    pub fn hasReadyUnit(self: *const FrameSource) bool {
        return self.ready_frame != null or self.eof;
    }

    fn resetPartial(self: *FrameSource) void {
        self.resetPartialStorageOnly();
        if (self.decoded_frame) |*frame| {
            frame.deinit(self.allocator);
            self.decoded_frame = null;
        }
    }

    fn resetPartialStorageOnly(self: *FrameSource) void {
        self.allocator.free(self.message);
        self.message = &.{};
        self.header_filled = 0;
        self.message_filled = 0;
        self.attached_filled = 0;
        self.scm_rights_progress.deinit();
        self.scm_rights_progress = .{};
        self.attached_kind = .RAW;
    }
};

/// Non-blocking writer for sessh frames to one fd.
///
/// Callers ask to write logical frames. The sink serializes them one at a time
/// so protobuf bytes, attached raw bytes, and SCM_RIGHTS descriptor markers
/// never interleave with bytes from another frame.
pub const FrameSinkState = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,
    entries: std.ArrayList(FrameSinkEntry) = .empty,
    max_pending_bytes: usize,
    low_watermark: usize,
    terminal_write_error: ?anyerror = null,

    pub fn init(options: FrameSinkOptions) FrameSinkState {
        return .{
            .allocator = options.allocator,
            .fd = options.fd,
            .max_pending_bytes = options.max_pending_bytes,
            .low_watermark = options.low_watermark,
        };
    }

    pub fn deinit(self: *FrameSinkState) void {
        for (self.entries.items) |*entry| entry.deinit();
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn hasPendingWrite(self: *const FrameSinkState) bool {
        return self.entries.items.len != 0;
    }

    pub fn pendingBytes(self: *const FrameSinkState) usize {
        var total: usize = 0;
        for (self.entries.items) |*entry| total += entry.pendingBytes();
        return total;
    }

    pub fn belowWatermark(self: *const FrameSinkState) bool {
        return self.pendingBytes() <= self.low_watermark;
    }

    pub fn writeFrame(
        self: *FrameSinkState,
        message_type: protocol.MessageType,
        payload: []const u8,
    ) !void {
        var entry = try FrameSinkEntry.initFrame(self.allocator, message_type, payload);
        errdefer entry.deinit();
        try self.appendEntry(entry, null);
    }

    pub fn writeEncoded(
        self: *FrameSinkState,
        message_type: protocol.MessageType,
        message: anytype,
    ) !void {
        const payload = try protocol.encodePayload(self.allocator, message);
        defer self.allocator.free(payload);
        try self.writeFrame(message_type, payload);
    }

    pub fn writeProtocolError(self: *FrameSinkState, message: []const u8) !void {
        const payload = try protocol.encodeErrorPayload(self.allocator, .{
            .code = "PROTOCOL_ERROR",
            .message = message,
        });
        defer self.allocator.free(payload);
        try self.writeFrame(.error_message, payload);
    }

    pub fn writeFrameBounded(self: *FrameSinkState, request: BoundedFrameWrite) !void {
        var entry = try FrameSinkEntry.initFrame(self.allocator, request.message_type, request.payload);
        errdefer entry.deinit();
        try self.appendEntry(entry, request.max_pending_bytes);
    }

    pub fn writeFrameWithScmRightsFd(
        self: *FrameSinkState,
        message_type: protocol.MessageType,
        payload: []const u8,
        passed_fd: c.fd_t,
    ) !void {
        var entry = try FrameSinkEntry.initScmRightsFrame(self.allocator, message_type, payload, passed_fd);
        errdefer entry.deinit();
        try self.appendEntry(entry, null);
    }

    pub fn writeFrameWithAttachedBytes(
        self: *FrameSinkState,
        message_type: protocol.MessageType,
        payload: []const u8,
        attached_bytes: []const u8,
    ) !void {
        var entry = try FrameSinkEntry.initWithAttachedKindAndBytes(self.allocator, .{
            .message_type = message_type,
            .payload = payload,
            .attached_bytes = attached_bytes,
        });
        errdefer entry.deinit();
        try self.appendEntry(entry, null);
    }

    pub fn writeFrameWithAttachedBytesBounded(self: *FrameSinkState, request: BoundedAttachedFrameWrite) !void {
        var entry = try FrameSinkEntry.initWithAttachedKindAndBytes(self.allocator, .{
            .message_type = request.message_type,
            .payload = request.payload,
            .attached_bytes = request.attached_bytes,
        });
        errdefer entry.deinit();
        try self.appendEntry(entry, request.max_pending_bytes);
    }

    pub fn writeOwnedFrame(self: *FrameSinkState, frame: *protocol.OwnedFrame) !void {
        if (frame.fd) |fd| {
            frame.fd = null;
            try self.writeFrameWithScmRightsFd(frame.message_type, frame.payload, fd);
            return;
        }
        var entry = try FrameSinkEntry.initOwnedFrame(self.allocator, frame.*);
        errdefer entry.deinit();
        try self.appendEntry(entry, null);
    }

    pub fn writeDaemonTunnelPayload(
        self: *FrameSinkState,
        payload: protocol.DaemonTunnelPayload,
    ) !void {
        const encoded = try protocol.encodeDaemonTunnelPayload(self.allocator, payload);
        defer self.allocator.free(encoded);
        try self.writeFrame(.daemon_tunnel, encoded);
    }

    pub fn writeClientRemotePayload(
        self: *FrameSinkState,
        payload: protocol.ClientRemotePayload,
    ) !void {
        try self.writeClientRemoteItem(protocol.clientRemoteItemPayload(0, payload));
    }

    pub fn writeClientRemoteItem(
        self: *FrameSinkState,
        stream: protocol.pb.ClientRemoteItem,
    ) !void {
        const envelope = try protocol.encodeClientRemoteEnvelopePayload(self.allocator, protocol.clientRemoteEnvelopeContent());
        defer self.allocator.free(envelope);
        const attached = try protocol.encodeClientRemoteItemPayload(self.allocator, stream);
        defer self.allocator.free(attached);
        try self.writeFrameWithAttachedBytes(.client_remote, envelope, attached);
    }

    pub fn writeTerminalEmulatorPayload(
        self: *FrameSinkState,
        payload: protocol.TerminalEmulatorPayload,
    ) !void {
        try self.writeClientRemotePayload(.{ .terminal_emulator = .{ .payload = payload } });
    }

    pub fn writeMuxEnvelope(
        self: *FrameSinkState,
        message: pb.DaemonTunnelItem.MuxEnvelope,
    ) !void {
        try self.writeDaemonTunnelPayload(.{ .mux_envelope = message });
    }

    pub fn writeMuxEnvelopeItem(
        self: *FrameSinkState,
        client_stream_id: u64,
        item: protocol.pb.ClientRemoteItem,
    ) !void {
        const envelope = protocol.muxEnvelopeContent(client_stream_id);
        const payload = try protocol.encodeMuxEnvelopePayload(self.allocator, envelope);
        defer self.allocator.free(payload);
        const attached = try protocol.encodeClientRemoteItemPayload(self.allocator, item);
        defer self.allocator.free(attached);
        try self.writeFrameWithAttachedBytes(.daemon_tunnel, payload, attached);
    }

    pub fn writeReadyTo(self: *FrameSinkState, fd: c.fd_t) !SinkWriteStatus {
        self.fd = fd;
        return self.writeReady();
    }

    pub fn writeReady(self: *FrameSinkState) !SinkWriteStatus {
        var made_progress = false;
        while (self.entries.items.len != 0) {
            const entry = &self.entries.items[0];
            switch (try entry.writeReady(self.fd)) {
                .blocked => return if (made_progress) .progress else .blocked,
                .progress => return .progress,
                .done => {
                    made_progress = true;
                    entry.deinit();
                    _ = self.entries.orderedRemove(0);
                },
            }
        }
        return .drained;
    }

    fn appendEntry(self: *FrameSinkState, entry: FrameSinkEntry, override_limit: ?usize) !void {
        if (self.terminal_write_error != null) return error.FrameSinkFailed;
        const limit = override_limit orelse self.max_pending_bytes;
        const entry_len = entry.pendingBytes();
        if (entry_len > limit or self.pendingBytes() > limit - entry_len) {
            return error.FrameSinkFull;
        }
        try self.entries.append(self.allocator, entry);
    }

    pub fn hasWriteError(self: *const FrameSinkState) bool {
        return self.terminal_write_error != null;
    }

    pub fn markWriteError(self: *FrameSinkState, err: anyerror) void {
        self.terminal_write_error = err;
    }

    pub fn takeWriteError(self: *FrameSinkState) ?anyerror {
        const err = self.terminal_write_error orelse return null;
        self.terminal_write_error = null;
        return err;
    }
};

pub const FrameSinkOptions = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,
    max_pending_bytes: usize = default_frame_sink_max_pending_bytes,
    low_watermark: usize = default_frame_sink_low_watermark,
};

pub const BoundedFrameWrite = struct {
    message_type: protocol.MessageType,
    payload: []const u8,
    max_pending_bytes: usize,
};

pub const BoundedAttachedFrameWrite = struct {
    message_type: protocol.MessageType,
    payload: []const u8,
    attached_bytes: []const u8,
    max_pending_bytes: usize,
};

const FrameEntryWriteStatus = enum {
    blocked,
    progress,
    done,
};

const FrameBytesEntry = struct {
    allocator: std.mem.Allocator,
    bytes: []u8 = &.{},
    written: usize = 0,

    fn init(
        allocator: std.mem.Allocator,
        message_type: protocol.MessageType,
        payload: []const u8,
    ) !FrameBytesEntry {
        return initWithAttachedKindAndBytes(allocator, .{
            .message_type = message_type,
            .payload = payload,
        });
    }

    fn initWithAttachedKindAndBytes(
        allocator: std.mem.Allocator,
        options: protocol.AttachedFrameOptions,
    ) !FrameBytesEntry {
        return .{
            .allocator = allocator,
            .bytes = try protocol.encodeFrameWithAttachedKindAndBytes(allocator, options),
        };
    }

    fn initOwnedFrame(allocator: std.mem.Allocator, frame: protocol.OwnedFrame) !FrameBytesEntry {
        if (frame.fd != null) return error.FdSendUnsupported;
        return initWithAttachedKindAndBytes(allocator, .{
            .message_type = frame.message_type,
            .payload = frame.payload,
            .attached_bytes = frame.attached_bytes,
        });
    }

    fn deinit(self: *FrameBytesEntry) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    fn pendingBytes(self: *const FrameBytesEntry) usize {
        return self.bytes.len - self.written;
    }

    fn writeReady(self: *FrameBytesEntry, fd: c.fd_t) !FrameEntryWriteStatus {
        if (self.written == self.bytes.len) return .done;
        const remaining = self.bytes[self.written..];
        switch (try io.writeSomeNonBlocking(fd, remaining)) {
            .would_block => return .blocked,
            .wrote => |count| {
                if (count == 0) return error.WriteFailed;
                io.noteWrite(fd, remaining[0..count]);
                self.written += count;
                return if (self.written == self.bytes.len) .done else .progress;
            },
        }
    }
};

// One queued logical frame. Ordinary frames are a contiguous byte string, while
// SCM_RIGHTS frames have to write a normal prefix first and then a one-byte
// marker with sendmsg so the descriptor is attached to that exact byte.
const FrameSinkEntry = union(enum) {
    frame: FrameBytesEntry,
    scm_rights_frame: ScmRightsFrameEntry,

    fn initFrame(
        allocator: std.mem.Allocator,
        message_type: protocol.MessageType,
        payload: []const u8,
    ) !FrameSinkEntry {
        return .{ .frame = try FrameBytesEntry.init(allocator, message_type, payload) };
    }

    fn initWithAttachedKindAndBytes(
        allocator: std.mem.Allocator,
        options: protocol.AttachedFrameOptions,
    ) !FrameSinkEntry {
        return .{ .frame = try FrameBytesEntry.initWithAttachedKindAndBytes(allocator, options) };
    }

    fn initOwnedFrame(allocator: std.mem.Allocator, frame: protocol.OwnedFrame) !FrameSinkEntry {
        return .{ .frame = try FrameBytesEntry.initOwnedFrame(allocator, frame) };
    }

    fn initScmRightsFrame(
        allocator: std.mem.Allocator,
        message_type: protocol.MessageType,
        payload: []const u8,
        passed_fd: c.fd_t,
    ) !FrameSinkEntry {
        return .{
            .scm_rights_frame = try ScmRightsFrameEntry.init(allocator, message_type, payload, passed_fd),
        };
    }

    fn deinit(self: *FrameSinkEntry) void {
        switch (self.*) {
            .frame => |*frame| frame.deinit(),
            .scm_rights_frame => |*frame| frame.deinit(),
        }
        self.* = undefined;
    }

    fn pendingBytes(self: *const FrameSinkEntry) usize {
        return switch (self.*) {
            .frame => |*frame| frame.pendingBytes(),
            .scm_rights_frame => |*frame| frame.pendingBytes(),
        };
    }

    fn writeReady(self: *FrameSinkEntry, fd: c.fd_t) !FrameEntryWriteStatus {
        return switch (self.*) {
            .frame => |*frame| frame.writeReady(fd),
            .scm_rights_frame => |*frame| frame.writeReady(fd),
        };
    }
};

// Write state for one frame that carries an SCM_RIGHTS descriptor.
//
// The encoded frame is still one sessh frame: a length-prefixed protobuf
// message followed by one attached marker byte. Only that marker byte is sent
// with sendmsg/SCM_RIGHTS; the prefix is ordinary stream data. Splitting the
// state this way keeps fd passing localized without making every frame write
// use sendmsg.
const ScmRightsFrameEntry = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    attached_start: usize,
    prefix_written: usize = 0,
    marker: fd_passing.SendFdByteProgress,

    fn init(
        allocator: std.mem.Allocator,
        message_type: protocol.MessageType,
        payload: []const u8,
        passed_fd: c.fd_t,
    ) !ScmRightsFrameEntry {
        var owned_fd = @import("fds.zig").OwnedFd.init(passed_fd);
        errdefer owned_fd.deinit();

        const marker = [_]u8{0};
        const bytes = try protocol.encodeFrameWithAttachedKindAndBytes(allocator, .{
            .message_type = message_type,
            .payload = payload,
            .attached_kind = protocol.pb.Frame.Attached.Kind.SCM_RIGHTS,
            .attached_bytes = &marker,
        });
        errdefer allocator.free(bytes);

        var header: [protocol.frame_header_len]u8 = undefined;
        @memcpy(&header, bytes[0..protocol.frame_header_len]);
        const message_len = protocol.messageLenFromHeader(&header);
        const attached_start = protocol.frame_header_len + message_len;
        if (bytes.len != attached_start + marker.len) return error.InvalidFileDescriptorCarrierFrame;

        return .{
            .allocator = allocator,
            .bytes = bytes,
            .attached_start = attached_start,
            .marker = fd_passing.SendFdByteProgress.init(0, owned_fd.take()),
        };
    }

    fn deinit(self: *ScmRightsFrameEntry) void {
        self.marker.deinit();
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    fn pendingBytes(self: *const ScmRightsFrameEntry) usize {
        const prefix_pending = self.attached_start - self.prefix_written;
        const marker_pending: usize = if (self.marker.complete()) 0 else 1;
        return prefix_pending + marker_pending;
    }

    fn writeReady(self: *ScmRightsFrameEntry, fd: c.fd_t) !FrameEntryWriteStatus {
        if (self.prefix_written < self.attached_start) {
            const remaining = self.bytes[self.prefix_written..self.attached_start];
            switch (try io.writeSomeNonBlocking(fd, remaining)) {
                .would_block => return .blocked,
                .wrote => |count| {
                    if (count == 0) return error.WriteFailed;
                    io.noteWrite(fd, remaining[0..count]);
                    self.prefix_written += count;
                    if (self.prefix_written < self.attached_start) return .progress;
                },
            }
        }
        switch (try self.marker.send(fd)) {
            .blocked => return .blocked,
            .complete => return .done,
        }
    }
};

test "byte sink preserves pending byte order" {
    const posix = std.posix;
    const pipe = try posix.pipe();
    defer {
        _ = c.close(pipe[0]);
        _ = c.close(pipe[1]);
    }

    var sink = ByteSinkState.init(.{
        .allocator = std.testing.allocator,
        .fd = pipe[1],
        .max_pending_bytes = 64,
    });
    defer sink.deinit();

    try sink.writeBytes("ab");
    try sink.writeBytes("cd");
    try std.testing.expect(sink.hasPendingWrite());
    try std.testing.expectEqual(SinkWriteStatus.drained, try sink.writeReady());

    var buf: [4]u8 = undefined;
    const n = c.read(pipe[0], &buf, buf.len);
    if (n < 0) return error.ReadFailed;
    try std.testing.expectEqualStrings("abcd", buf[0..@intCast(n)]);
}

test "byte source is ready after any bytes are read" {
    const posix = std.posix;
    const pipe = try posix.pipe();
    defer {
        _ = c.close(pipe[0]);
        _ = c.close(pipe[1]);
    }

    var source = try ByteSource.init(std.testing.allocator, pipe[0], 8);
    defer source.deinit();

    try core_blocking.fromTest().writeAll(pipe[1], "x");
    try std.testing.expectEqual(SourceReadStatus.ready, try source.readReady());
    switch (source.read() orelse return error.ExpectedRead) {
        .bytes => |bytes| try std.testing.expectEqualStrings("x", bytes),
        .eof => return error.UnexpectedEof,
    }
}

test "sink defaults are finite" {
    try std.testing.expect(default_byte_sink_max_pending_bytes < std.math.maxInt(usize));
    try std.testing.expect(default_frame_sink_max_pending_bytes < std.math.maxInt(usize));
    try std.testing.expect(default_byte_sink_low_watermark < default_byte_sink_max_pending_bytes);
    try std.testing.expect(default_frame_sink_low_watermark < default_frame_sink_max_pending_bytes);
}

test "byte sink write errors are separate from capacity" {
    var sink = ByteSinkState.init(.{
        .allocator = std.testing.allocator,
        .fd = -1,
        .max_pending_bytes = 64,
        .low_watermark = 0,
    });
    defer sink.deinit();

    try sink.writeBytes("pending");
    try std.testing.expect(!sink.belowWatermark());
    sink.markWriteError(error.WriteFailed);
    try std.testing.expect(!sink.belowWatermark());
    try std.testing.expect(sink.hasWriteError());
    try std.testing.expectEqual(error.WriteFailed, sink.takeWriteError().?);
}

test "frame source and sink preserve frame order" {
    const posix = std.posix;
    const pipe = try posix.pipe();
    defer {
        _ = c.close(pipe[0]);
        _ = c.close(pipe[1]);
    }

    var sink = FrameSinkState.init(.{
        .allocator = std.testing.allocator,
        .fd = pipe[1],
    });
    defer sink.deinit();

    const first = try protocol.encodeClientDaemonPayload(std.testing.allocator, .{ .log_request = .{} });
    defer std.testing.allocator.free(first);
    const second = try protocol.encodeClientDaemonPayload(std.testing.allocator, .{ .log_entry = .{
        .unix_ms = 1,
        .message = "ordered",
    } });
    defer std.testing.allocator.free(second);

    try sink.writeFrame(.client_daemon, first);
    try sink.writeFrame(.client_daemon, second);
    try std.testing.expectEqual(SinkWriteStatus.drained, try sink.writeReady());

    var source = FrameSource.init(std.testing.allocator, pipe[0]);
    defer source.deinit();

    try std.testing.expectEqual(SourceReadStatus.ready, try source.readReady());
    var first_frame = source.popFrame() orelse return error.ExpectedFrame;
    defer first_frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(protocol.MessageType.client_daemon, first_frame.message_type);

    try std.testing.expectEqual(SourceReadStatus.ready, try source.readReady());
    var second_frame = source.popFrame() orelse return error.ExpectedFrame;
    defer second_frame.deinit(std.testing.allocator);
    var decoded = try protocol.decodePayload(protocol.pb.ClientDaemonItem, std.testing.allocator, second_frame.payload);
    defer decoded.deinit(std.testing.allocator);
    switch (decoded.payload orelse return error.MissingClientDaemonPayload) {
        .log_entry => |entry| try std.testing.expectEqualStrings("ordered", entry.message),
        else => return error.UnexpectedClientDaemonPayload,
    }
}

test "frame sink rejects writes above its pending limit" {
    const posix = std.posix;
    const pipe = try posix.pipe();
    defer {
        _ = c.close(pipe[0]);
        _ = c.close(pipe[1]);
    }

    var sink = FrameSinkState.init(.{
        .allocator = std.testing.allocator,
        .fd = pipe[1],
        .max_pending_bytes = 0,
    });
    defer sink.deinit();

    const payload = try protocol.encodeClientDaemonPayload(std.testing.allocator, .{ .log_request = .{} });
    defer std.testing.allocator.free(payload);
    try std.testing.expectError(error.FrameSinkFull, sink.writeFrame(.client_daemon, payload));
}

test "frame sink write errors are separate from capacity" {
    var sink = FrameSinkState.init(.{
        .allocator = std.testing.allocator,
        .fd = -1,
        .max_pending_bytes = 1024,
        .low_watermark = 0,
    });
    defer sink.deinit();

    const payload = try protocol.encodeClientDaemonPayload(std.testing.allocator, .{ .log_request = .{} });
    defer std.testing.allocator.free(payload);
    try sink.writeFrame(.client_daemon, payload);
    try std.testing.expect(!sink.belowWatermark());
    sink.markWriteError(error.WriteFailed);
    try std.testing.expect(!sink.belowWatermark());
    try std.testing.expect(sink.hasWriteError());
    try std.testing.expectEqual(error.WriteFailed, sink.takeWriteError().?);
}

test "frame sink can send an SCM_RIGHTS frame" {
    const blocking = core_blocking.fromTest();
    var control: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &control) != 0) return error.SocketPairFailed;
    defer {
        _ = c.close(control[0]);
        _ = c.close(control[1]);
    }

    var raw: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &raw) != 0) return error.SocketPairFailed;
    defer _ = c.close(raw[1]);

    var sink = FrameSinkState.init(.{
        .allocator = std.testing.allocator,
        .fd = control[0],
    });
    defer sink.deinit();

    const payload = try protocol.encodeClientDaemonPayload(std.testing.allocator, .{ .proxy_fd_pass_open = .{} });
    defer std.testing.allocator.free(payload);
    try sink.writeFrameWithScmRightsFd(.client_daemon, payload, raw[0]);
    try std.testing.expectEqual(SinkWriteStatus.drained, try sink.writeReady());

    var source = FrameSource.init(std.testing.allocator, control[1]);
    defer source.deinit();
    try std.testing.expectEqual(SourceReadStatus.ready, try source.readReady());

    var frame = source.popFrame() orelse return error.ExpectedFrame;
    defer frame.deinit(std.testing.allocator);
    const received_fd = frame.takeFd() orelse return error.ExpectedFileDescriptor;
    defer _ = c.close(received_fd);

    try blocking.writeAll(received_fd, "raw");
    var buf: [3]u8 = undefined;
    const n = c.read(raw[1], &buf, buf.len);
    if (n < 0) return error.ReadFailed;
    try std.testing.expectEqualStrings("raw", buf[0..@intCast(n)]);
}

test "frame source rejects SCM_RIGHTS on non fd-pass frames" {
    var control: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &control) != 0) return error.SocketPairFailed;
    defer {
        _ = c.close(control[0]);
        _ = c.close(control[1]);
    }

    var raw: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &raw) != 0) return error.SocketPairFailed;
    defer _ = c.close(raw[1]);

    var sink = FrameSinkState.init(.{
        .allocator = std.testing.allocator,
        .fd = control[0],
    });
    defer sink.deinit();

    const payload = try protocol.encodeClientDaemonPayload(std.testing.allocator, .{ .log_request = .{} });
    defer std.testing.allocator.free(payload);
    try sink.writeFrameWithScmRightsFd(.client_daemon, payload, raw[0]);
    try std.testing.expectEqual(SinkWriteStatus.drained, try sink.writeReady());

    var source = FrameSource.init(std.testing.allocator, control[1]);
    defer source.deinit();
    try std.testing.expectError(error.InvalidFileDescriptorCarrierFrame, source.readReady());
    try std.testing.expect(!source.hasReadyUnit());
}
