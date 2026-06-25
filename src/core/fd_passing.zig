// Unix-domain socket fd-passing helpers. This module hides the SCM_RIGHTS ABI
// details behind marker-byte progress objects so callers can use non-blocking
// sendmsg and recvmsg without leaking descriptor ownership.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;

const core_blocking = @import("blocking.zig");
const io = @import("io.zig");

// Local reimplementation of the small `sys/socket.h` CMSG_* macro subset we
// need for SCM_RIGHTS. `struct msghdr` has a msg_control pointer to a raw byte
// buffer; that buffer contains one or more `struct cmsghdr` records plus their
// payload bytes and padding. Zig 0.15's libc surface does not expose a
// portable cmsghdr path for every target we support here, but the kernel ABI
// still requires the same header/data/padding layout as CMSG_DATA, CMSG_LEN,
// and CMSG_SPACE. Darwin's cmsghdr is 12-byte/4-aligned; Linux is typically
// 16-byte/8-aligned.
//
// The definitions below deliberately mirror the C macros instead of inventing
// a sessh-specific encoding. Ancillary data is interpreted by the kernel, so
// these sizes and alignments must match the platform socket ABI exactly.
const CmsgLen = @FieldType(c.msghdr, "controllen");

// Local ABI mirror of `struct cmsghdr` from `sys/socket.h`. This is not
// `struct msghdr`; it is the header stored inside msghdr.msg_control.
const CmsgHdr = extern struct {
    len: CmsgLen,
    level: c_int,
    type: c_int,
};

// CMSG_SPACE(sizeof(fd)): total control-buffer capacity for one descriptor,
// including cmsghdr, descriptor payload, and trailing alignment padding.
const fd_control_space = cmsgSpace(@sizeOf(c.fd_t));

// CMSG_LEN(sizeof(fd)): value written into cmsghdr.cmsg_len for one descriptor.
// This includes the header and descriptor payload, but not trailing padding.
const fd_control_len = cmsgLen(@sizeOf(c.fd_t));

// CMSG_DATA(cmsg) expressed as an offset from the start of cmsghdr.
const cmsg_data_offset = cmsgAlign(@sizeOf(CmsgHdr));

// SCM_RIGHTS is the ancillary-data type used by Unix-domain sockets to pass
// open file descriptions. Darwin and Linux use 1; illumos/Solaris differ.
const scm_rights = switch (builtin.os.tag) {
    .solaris, .illumos => 0x1010,
    else => 1,
};

/// Progress state for sending one protocol marker byte with one SCM_RIGHTS fd.
///
/// Unix stream sockets associate ancillary data with ordinary bytes. sessh's
/// framed protocol makes that association explicit by reserving a one-byte
/// attached marker for SCM_RIGHTS frames, so the public API here is deliberately
/// marker-sized instead of a generic "buffer with optional fd" abstraction.
pub const SendFdByteProgress = struct {
    byte: u8,
    fd: ?c.fd_t,
    sent: bool = false,

    pub fn init(byte: u8, fd: c.fd_t) SendFdByteProgress {
        return .{ .byte = byte, .fd = fd };
    }

    pub fn complete(self: *const SendFdByteProgress) bool {
        return self.sent;
    }

    /// Try to send the marker byte with the descriptor. On success the
    /// descriptor has been duplicated into the receiver, so this object closes
    /// its local fd. `blocked` means neither the byte nor the descriptor was
    /// accepted.
    pub fn send(self: *SendFdByteProgress, sock_fd: c.fd_t) !SendFdByteStatus {
        if (self.complete()) return .complete;
        const passed_fd = self.fd orelse return error.MissingFileDescriptor;
        const byte = [_]u8{self.byte};
        // SCM_RIGHTS does not send an integer fd value. The kernel duplicates
        // the underlying open file description into the receiver and reports
        // the new fd number as ancillary data on recvmsg.
        var iov: c.iovec_const = .{
            .base = byte[0..].ptr,
            .len = byte.len,
        };
        var control: [fd_control_space]u8 align(@alignOf(CmsgHdr)) = undefined;
        @memset(&control, 0);

        // `control` is the raw ancillary-data byte buffer passed through
        // msghdr.msg_control. It is sized as CMSG_SPACE(sizeof(fd)): exactly
        // enough room for one cmsghdr, one fd payload, and any trailing padding
        // required by the platform ABI. The trailing padding belongs to
        // msg_controllen capacity, not cmsghdr.len.
        const header = std.mem.bytesAsValue(CmsgHdr, control[0..@sizeOf(CmsgHdr)]);
        header.* = .{
            .len = @intCast(fd_control_len),
            .level = c.SOL.SOCKET,
            .type = scm_rights,
        };
        std.mem.bytesAsValue(c.fd_t, control[cmsg_data_offset..][0..@sizeOf(c.fd_t)]).* = passed_fd;

        var msg: c.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = (&iov)[0..1].ptr,
            .iovlen = 1,
            .control = control[0..].ptr,
            .controllen = @intCast(control.len),
            .flags = 0,
        };

        while (true) {
            const n = c.sendmsg(sock_fd, &msg, c.MSG.DONTWAIT);
            if (n >= 0) {
                const sent: usize = @intCast(n);
                if (sent == 0) return error.WriteFailed;
                if (sent != byte.len) return error.InvalidSendmsg;
                io.noteWrite(sock_fd, byte[0..]);
                _ = c.close(passed_fd);
                self.fd = null;
                self.sent = true;
                return .complete;
            }
            switch (posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return .blocked,
                .BADF => return error.BadFileDescriptor,
                .INVAL => return error.InvalidSendmsg,
                .MSGSIZE => return error.InvalidSendmsg,
                .NOTSOCK => return error.NotSocket,
                .PIPE => return error.BrokenPipe,
                else => return error.SendmsgFailed,
            }
        }
    }

    pub fn deinit(self: *SendFdByteProgress) void {
        if (self.fd) |fd| {
            _ = c.close(fd);
            self.fd = null;
        }
    }
};

/// Progress state for receiving one protocol marker byte and any SCM_RIGHTS fd
/// attached to it. The received fd is owned by this object until `takeFd()`.
pub const RecvFdByteProgress = struct {
    byte: u8 = 0,
    received: bool = false,
    fd: ?c.fd_t = null,

    pub fn complete(self: *const RecvFdByteProgress) bool {
        return self.received;
    }

    pub fn takeFd(self: *RecvFdByteProgress) ?c.fd_t {
        const fd = self.fd;
        self.fd = null;
        return fd;
    }

    /// Receive the marker byte and any SCM_RIGHTS descriptor delivered with it.
    /// Malformed control data is socket-fatal: recvmsg may already have
    /// advanced the stream before we can validate ancillary contents, so this
    /// method closes any installed descriptors before reporting the error.
    pub fn recv(self: *RecvFdByteProgress, sock_fd: c.fd_t) !RecvFdByteStatus {
        if (self.complete()) return .complete;
        var byte: [1]u8 = undefined;
        var iov: c.iovec = .{
            .base = byte[0..].ptr,
            .len = byte.len,
        };
        var control: [fd_control_space]u8 align(@alignOf(CmsgHdr)) = undefined;
        @memset(&control, 0);
        var msg: c.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = (&iov)[0..1].ptr,
            .iovlen = 1,
            .control = control[0..].ptr,
            .controllen = @intCast(control.len),
            .flags = 0,
        };

        while (true) {
            const n = c.recvmsg(sock_fd, &msg, c.MSG.DONTWAIT);
            if (n > 0) {
                const received_len: usize = @intCast(n);
                if (received_len != byte.len) return error.InvalidRecvmsg;
                const received_control = control[0..@intCast(msg.controllen)];
                if ((msg.flags & c.MSG.CTRUNC) != 0) {
                    // MSG_CTRUNC means our control buffer was too small. Some
                    // kernels may still have installed descriptors from the
                    // non-truncated prefix, so close anything parseable before
                    // reporting failure.
                    closeReceivedFdsFromControl(received_control);
                    self.deinit();
                    return error.ControlMessageTruncated;
                }
                const fd = receivedFdFromControl(received_control) catch |err| {
                    self.deinit();
                    return err;
                };
                if (fd) |received_fd| {
                    self.fd = received_fd;
                }
                io.noteRead(sock_fd, byte[0..]);
                self.byte = byte[0];
                self.received = true;
                return .complete;
            }
            if (n == 0) return .eof;
            switch (posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return .blocked,
                else => return error.RecvmsgFailed,
            }
        }
    }

    pub fn deinit(self: *RecvFdByteProgress) void {
        if (self.fd) |fd| {
            _ = c.close(fd);
            self.fd = null;
        }
    }
};

pub const SendFdByteStatus = enum {
    blocked,
    complete,
};

pub const RecvFdByteStatus = enum {
    blocked,
    complete,
    eof,
};

// Parse the raw msghdr.msg_control buffer after recvmsg. The successful case is
// exactly zero or one SCM_RIGHTS descriptor; every invalid multi-fd shape closes
// the descriptors it already installed into this process before returning.
fn receivedFdFromControl(control: []u8) !?c.fd_t {
    var offset: usize = 0;
    var received_fd: ?c.fd_t = null;
    errdefer {
        if (received_fd) |fd| _ = c.close(fd);
    }
    while (offset + @sizeOf(CmsgHdr) <= control.len) {
        const header = std.mem.bytesAsValue(CmsgHdr, control[offset..][0..@sizeOf(CmsgHdr)]);
        const len: usize = @intCast(header.len);
        if (len < @sizeOf(CmsgHdr) or offset + len > control.len) return error.InvalidControlMessage;
        if (header.level == c.SOL.SOCKET and header.type == scm_rights) {
            const data = control[offset + cmsg_data_offset .. offset + len];
            if (data.len != @sizeOf(c.fd_t)) {
                // We intentionally accept exactly one descriptor per sessh
                // request. A larger SCM_RIGHTS payload may still contain live
                // descriptors already installed into this process, so reject
                // it only after closing them.
                closeReceivedFdsFromData(data);
                return error.MultipleFileDescriptors;
            }
            const fd = std.mem.bytesAsValue(c.fd_t, data[0..@sizeOf(c.fd_t)]).*;
            if (received_fd) |old_fd| {
                // Multiple SCM_RIGHTS control messages are just as invalid as
                // multiple fds in one message. Neither descriptor belongs to
                // the caller because the request is ambiguous.
                _ = c.close(old_fd);
                _ = c.close(fd);
                return error.MultipleFileDescriptors;
            }
            received_fd = fd;
        }
        offset += cmsgAlign(len);
    }
    return received_fd;
}

fn closeReceivedFdsFromControl(control: []const u8) void {
    // Best-effort cleanup for receive-side error paths. Once recvmsg returns,
    // any descriptors present in SCM_RIGHTS data are owned by this process even
    // if the overall message is malformed.
    var offset: usize = 0;
    while (offset + @sizeOf(CmsgHdr) <= control.len) {
        const header = std.mem.bytesAsValue(CmsgHdr, control[offset..][0..@sizeOf(CmsgHdr)]);
        const len: usize = @intCast(header.len);
        if (len < @sizeOf(CmsgHdr) or offset + len > control.len) return;
        if (header.level == c.SOL.SOCKET and header.type == scm_rights) {
            closeReceivedFdsFromData(control[offset + cmsg_data_offset .. offset + len]);
        }
        offset += cmsgAlign(len);
    }
}

fn closeReceivedFdsFromData(data: []const u8) void {
    var offset: usize = 0;
    while (offset + @sizeOf(c.fd_t) <= data.len) : (offset += @sizeOf(c.fd_t)) {
        const fd = std.mem.bytesAsValue(c.fd_t, data[offset..][0..@sizeOf(c.fd_t)]).*;
        _ = c.close(fd);
    }
}

// CMSG_ALIGN(len): round up to the alignment used for cmsghdr records on this
// target. This is what separates one control message from the next.
fn cmsgAlign(len: usize) usize {
    const alignment = @alignOf(CmsgHdr);
    return (len + alignment - 1) & ~@as(usize, alignment - 1);
}

// CMSG_LEN(payload_len): header plus payload, without the final padding that
// may be needed before another cmsghdr.
fn cmsgLen(payload_len: usize) usize {
    return cmsg_data_offset + payload_len;
}

// CMSG_SPACE(payload_len): how much control-buffer storage is required for a
// cmsghdr carrying payload_len bytes, including final padding.
fn cmsgSpace(payload_len: usize) usize {
    return cmsg_data_offset + cmsgAlign(payload_len);
}

test "sendFdByte transfers a usable descriptor" {
    const blocking = core_blocking.fromTest();
    var control: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &control) != 0) return error.SocketPairFailed;
    defer _ = c.close(control[0]);
    defer _ = c.close(control[1]);

    var raw: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &raw) != 0) return error.SocketPairFailed;
    defer _ = c.close(raw[1]);

    var send_progress = SendFdByteProgress.init('x', raw[0]);
    defer send_progress.deinit();
    while (true) {
        switch (try send_progress.send(control[0])) {
            .blocked => continue,
            .complete => break,
        }
    }

    var recv_progress = RecvFdByteProgress{};
    defer recv_progress.deinit();
    while (true) {
        switch (try recv_progress.recv(control[1])) {
            .blocked => continue,
            .complete => break,
            .eof => return error.UnexpectedEndOfStream,
        }
    }
    try std.testing.expectEqual(@as(u8, 'x'), recv_progress.byte);
    const received_fd = recv_progress.takeFd() orelse return error.MissingFileDescriptor;
    defer _ = c.close(received_fd);

    try blocking.writeAll(received_fd, "raw-bytes");
    var raw_buf: [32]u8 = undefined;
    const n = c.read(raw[1], &raw_buf, raw_buf.len);
    if (n < 0) return error.ReadFailed;
    try std.testing.expectEqualStrings("raw-bytes", raw_buf[0..@intCast(n)]);
}

test "sendFdByte takes ownership after accepted send" {
    const blocking = core_blocking.fromTest();
    var control: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &control) != 0) return error.SocketPairFailed;
    defer _ = c.close(control[0]);
    defer _ = c.close(control[1]);

    var raw: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &raw) != 0) return error.SocketPairFailed;
    defer _ = c.close(raw[1]);

    const sender_fd = raw[0];
    var send_progress = SendFdByteProgress.init('x', sender_fd);
    defer send_progress.deinit();
    while (true) {
        switch (try send_progress.send(control[0])) {
            .blocked => continue,
            .complete => break,
        }
    }
    try std.testing.expectEqual(@as(?c.fd_t, null), send_progress.fd);
    const write_after_close = c.write(sender_fd, "closed", 6);
    try std.testing.expect(write_after_close < 0);
    try std.testing.expectEqual(posix.E.BADF, posix.errno(write_after_close));

    var recv_progress = RecvFdByteProgress{};
    defer recv_progress.deinit();
    while (true) {
        switch (try recv_progress.recv(control[1])) {
            .blocked => continue,
            .complete => break,
            .eof => return error.UnexpectedEndOfStream,
        }
    }
    const received_fd = recv_progress.takeFd() orelse return error.MissingFileDescriptor;
    defer _ = c.close(received_fd);
    try blocking.writeAll(received_fd, "still-open");
}

test "recvFdByte returns fd with the marker byte that carried it" {
    const blocking = core_blocking.fromTest();
    var control: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &control) != 0) return error.SocketPairFailed;
    defer _ = c.close(control[0]);
    defer _ = c.close(control[1]);

    var raw: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &raw) != 0) return error.SocketPairFailed;
    defer _ = c.close(raw[1]);

    var send_progress = SendFdByteProgress.init('a', raw[0]);
    defer send_progress.deinit();
    while (true) {
        switch (try send_progress.send(control[0])) {
            .blocked => continue,
            .complete => break,
        }
    }
    try blocking.writeAll(control[0], "bcd");

    var recv_first = RecvFdByteProgress{};
    defer recv_first.deinit();
    while (true) {
        switch (try recv_first.recv(control[1])) {
            .blocked => continue,
            .complete => break,
            .eof => return error.UnexpectedEndOfStream,
        }
    }
    try std.testing.expectEqual(@as(u8, 'a'), recv_first.byte);
    const received_fd = recv_first.takeFd() orelse return error.MissingFileDescriptor;
    defer _ = c.close(received_fd);

    var rest: [3]u8 = undefined;
    try blocking.readExact(control[1], &rest);
    try std.testing.expectEqualStrings("bcd", &rest);
}
