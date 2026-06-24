const std = @import("std");
const c = std.c;

const core_blocking = @import("../core/blocking.zig");
const terminal = @import("../tty/terminal.zig");

/// Shared title-bar status helpers for reconnect UI.
///
/// Terminal-emulator reconnects and proxy-stream reconnects have different
/// places they can draw text, but the title-bar wording and OSC title escaping
/// should stay identical. These helpers write local reconnect status; the
/// caller still decides what title is safe to restore afterward.
pub fn formatDelay(delay_ms: u64, buf: []u8) ![]const u8 {
    const seconds = roundedUpSeconds(delay_ms);
    if (seconds < 60) return std.fmt.bufPrint(buf, "{}sec", .{seconds});
    const minutes = roundedUpMinutes(seconds);
    return std.fmt.bufPrint(buf, "{}min", .{minutes});
}

fn roundedUpSeconds(delay_ms: u64) u64 {
    const seconds = @divTrunc(delay_ms, 1000) + @intFromBool(delay_ms % 1000 != 0);
    return @max(seconds, 1);
}

fn roundedUpMinutes(seconds: u64) u64 {
    return @divTrunc(seconds, 60) + @intFromBool(seconds % 60 != 0);
}

pub const Controls = struct {
    ctrl_r: bool = false,
};

pub fn retryStatus(buf: []u8, delay_ms: u64, controls: Controls) ![]const u8 {
    var delay_buf: [16]u8 = undefined;
    const delay = try formatDelay(delay_ms, &delay_buf);
    if (controls.ctrl_r) {
        return std.fmt.bufPrint(buf, "sessh: disconnected: Retry connecting {s}. CTRL-R now", .{delay});
    }
    return std.fmt.bufPrint(buf, "sessh: disconnected: Retry connecting {s}", .{delay});
}

pub fn reconnectingStatus(controls: Controls) []const u8 {
    if (controls.ctrl_r) return "sessh: disconnected: Reconnecting... CTRL-R now";
    return "sessh: disconnected: Reconnecting...";
}

pub fn writeRetryTitle(blocking: core_blocking.Blocking, fd: c.fd_t, delay_ms: u64) !void {
    var title_buf: [48]u8 = undefined;
    const title = try retryTitle(delay_ms, &title_buf);
    try writeTitle(blocking, fd, title);
}

pub fn writeRetryNowTitle(blocking: core_blocking.Blocking, fd: c.fd_t, delay_ms: u64) !void {
    var title_buf: [48]u8 = undefined;
    const title = try retryNowTitle(delay_ms, &title_buf);
    try writeTitle(blocking, fd, title);
}

pub fn writeReconnectingTitle(blocking: core_blocking.Blocking, fd: c.fd_t) !void {
    try writeTitle(blocking, fd, "reconnecting");
}

pub fn writeReconnectingNowTitle(blocking: core_blocking.Blocking, fd: c.fd_t) !void {
    try writeTitle(blocking, fd, "reconnecting CTRL-R");
}

pub fn writeConnectionReadyTitle(blocking: core_blocking.Blocking, fd: c.fd_t) !void {
    try writeTitle(blocking, fd, "connection ready");
}

pub fn writeSwitchCountdownTitle(blocking: core_blocking.Blocking, fd: c.fd_t, delay_ms: u64) !void {
    var title_buf: [48]u8 = undefined;
    const title = try switchCountdownTitle(delay_ms, &title_buf);
    try writeTitle(blocking, fd, title);
}

fn retryTitle(delay_ms: u64, buf: []u8) ![]const u8 {
    var delay_buf: [16]u8 = undefined;
    const delay = try formatDelay(delay_ms, &delay_buf);
    return std.fmt.bufPrint(buf, "{s} until retry connect", .{delay});
}

fn retryNowTitle(delay_ms: u64, buf: []u8) ![]const u8 {
    var delay_buf: [16]u8 = undefined;
    const delay = try formatDelay(delay_ms, &delay_buf);
    return std.fmt.bufPrint(buf, "{s} retry CTRL-R", .{delay});
}

fn switchCountdownTitle(delay_ms: u64, buf: []u8) ![]const u8 {
    var delay_buf: [16]u8 = undefined;
    const delay = try formatDelay(delay_ms, &delay_buf);
    return std.fmt.bufPrint(buf, "{s} until switch", .{delay});
}

pub fn writeTitle(blocking: core_blocking.Blocking, fd: c.fd_t, title: []const u8) !void {
    try blocking.writeAll(fd, "\x1b]2;");
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    for (title) |byte| {
        buf[len] = terminal.sanitizedOscTextByte(byte);
        len += 1;
        if (len == buf.len) {
            try blocking.writeAll(fd, buf[0..len]);
            len = 0;
        }
    }
    if (len > 0) try blocking.writeAll(fd, buf[0..len]);
    try blocking.writeAll(fd, "\x1b\\");
}

test "retry title uses compact reconnect delay" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("5sec until retry connect", try retryTitle(5_000, &buf));
    try std.testing.expectEqualStrings("1min until retry connect", try retryTitle(60_000, &buf));
    try std.testing.expectEqualStrings("5sec retry CTRL-R", try retryNowTitle(5_000, &buf));
    try std.testing.expectEqualStrings("1min retry CTRL-R", try retryNowTitle(60_000, &buf));

    var large_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("307445734561826min", try formatDelay(std.math.maxInt(u64), &large_buf));
}

test "retry status includes available controls" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "sessh: disconnected: Retry connecting 5sec. CTRL-R now",
        try retryStatus(&buf, 5_000, .{ .ctrl_r = true }),
    );
    try std.testing.expectEqualStrings(
        "sessh: disconnected: Reconnecting... CTRL-R now",
        reconnectingStatus(.{ .ctrl_r = true }),
    );
}

test "writeTitle sanitizes control bytes" {
    const blocking = core_blocking.fromTest();
    const posix = std.posix;
    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    try writeTitle(blocking, fds[1], "a\nb\x7fc");

    var buf: [64]u8 = undefined;
    const n = try posix.read(fds[0], &buf);
    try std.testing.expectEqualStrings("\x1b]2;a b c\x1b\\", buf[0..n]);
}
