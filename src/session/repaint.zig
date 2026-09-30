const std = @import("std");
const builtin = @import("builtin");

const non_suspending_timer = @import("../core/non_suspending_timer.zig");

pub const resize_timeout_ms: u64 = 1_000;

var next_request_seq: u64 = 1;

pub const Pending = struct {
    const Kind = enum {
        none,
        generic,
        resize,
    };

    repaint_request_seq: u64 = 0,
    kind: Kind = .none,
    started_at_ms: u64 = 0,
    resize_timeout_reported: bool = false,

    pub fn active(self: Pending) bool {
        return self.repaint_request_seq != 0;
    }

    pub fn start(self: *Pending) u64 {
        return self.startInner(.generic, nowMs());
    }

    pub fn startResize(self: *Pending) u64 {
        return self.startInner(.resize, nowMs());
    }

    pub fn startResizeAt(self: *Pending, now_ms: u64) u64 {
        return self.startInner(.resize, now_ms);
    }

    fn startInner(self: *Pending, kind: Kind, now_ms: u64) u64 {
        self.repaint_request_seq = allocateRequestSeq();
        self.kind = kind;
        self.started_at_ms = now_ms;
        self.resize_timeout_reported = false;
        return self.repaint_request_seq;
    }

    pub fn matches(self: Pending, repaint_request_seq: u64) bool {
        return self.repaint_request_seq == repaint_request_seq;
    }

    pub fn takeResizeTimeout(self: *Pending) bool {
        return self.takeResizeTimeoutAt(nowMs());
    }

    // A slow repaint invalidates the old screen geometry, not the connection.
    // Clear that screen once while retaining the request so a delayed reply can
    // restore it, including when the deadline elapsed during laptop sleep.
    pub fn takeResizeTimeoutAt(self: *Pending, now_ms: u64) bool {
        if (!self.active() or self.kind != .resize or self.resize_timeout_reported) return false;
        if (now_ms -| self.started_at_ms < resize_timeout_ms) return false;
        self.resize_timeout_reported = true;
        return true;
    }

    pub fn requiresRepaintForRecovery(self: Pending) bool {
        return self.active() and self.kind == .resize;
    }

    pub fn clear(self: *Pending) void {
        self.repaint_request_seq = 0;
        self.kind = .none;
        self.started_at_ms = 0;
        self.resize_timeout_reported = false;
    }
};

pub fn allocateRequestSeq() u64 {
    const seq = next_request_seq;
    next_request_seq +%= 1;
    if (next_request_seq == 0) next_request_seq = 1;
    return seq;
}

fn nowMs() u64 {
    return non_suspending_timer.nowMs() catch {
        const ms = std.time.milliTimestamp();
        if (ms < 0) return 0;
        return @intCast(ms);
    };
}

pub const testing = if (builtin.is_test) struct {
    pub fn setNextRequestSeq(seq: u64) void {
        next_request_seq = if (seq == 0) 1 else seq;
    }
} else struct {};

test "resize timeout is reported once and preserves delayed repaint recovery" {
    var pending = Pending{};
    const seq = pending.startResizeAt(1_000);

    try std.testing.expect(pending.requiresRepaintForRecovery());
    try std.testing.expect(!pending.takeResizeTimeoutAt(1_999));
    try std.testing.expect(pending.takeResizeTimeoutAt(2_000));
    try std.testing.expect(!pending.takeResizeTimeoutAt(3_000));
    try std.testing.expect(pending.matches(seq));
    try std.testing.expect(pending.requiresRepaintForRecovery());

    const next_seq = pending.startResizeAt(4_000);
    try std.testing.expect(!pending.matches(seq));
    try std.testing.expect(pending.takeResizeTimeoutAt(5_000));
    try std.testing.expect(pending.matches(next_seq));

    pending.clear();
    try std.testing.expect(!pending.requiresRepaintForRecovery());
    try std.testing.expect(!pending.takeResizeTimeoutAt(6_000));
}
