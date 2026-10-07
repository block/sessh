// Local control policy for proxy streams. Stream input and a dedicated terminal
// diagnostics input have separate decoders: neither can complete the other's
// reports, and diagnostics availability never makes raw SSH bytes into keys.
const std = @import("std");

const terminal_input = @import("../tty/input.zig");

pub const filter_extra_bytes = terminal_input.filter_extra_bytes;

pub const StreamControlAction = enum {
    none,
    reconnect,
    disconnect,
    help,
    interrupt,
};

pub const StreamInputControl = struct {
    enabled: bool,
    control_enabled: bool = false,
    escape_enabled: bool = false,
    status_visible: bool = false,
    reconnect_requested: bool = false,
    disconnect_requested: bool = false,
    help_requested: bool = false,
    input_filter: terminal_input.Filter = .{},
    control_filter: terminal_input.Filter = .{},

    pub fn filter(self: *StreamInputControl, bytes: []const u8, out: []u8) []const u8 {
        if (!self.enabled and !self.escape_enabled) {
            @memcpy(out[0..bytes.len], bytes);
            return out[0..bytes.len];
        }
        // The shared parser owns control recognition; this layer only selects
        // when reconnect controls are local and records the resulting actions.
        const result = self.input_filter.filter(bytes, out, .{
            .escapes = self.escape_enabled,
            .reconnect = self.enabled and self.status_visible,
        });
        self.recordActions(result);
        return result.bytes;
    }

    pub fn observeControlOnly(self: *StreamInputControl, bytes: []const u8) void {
        self.recordActions(self.control_filter.observe(bytes, .{
            .escapes = self.escape_enabled,
            .reconnect = (self.enabled or self.control_enabled) and self.status_visible,
        }));
    }

    fn recordActions(self: *StreamInputControl, result: terminal_input.FilterResult) void {
        if (result.reconnect_requested) self.reconnect_requested = true;
        if (result.end) |end| switch (end) {
            .disconnect => self.disconnect_requested = true,
            .help => self.help_requested = true,
            .repaint => {},
        };
    }

    pub fn consumeAction(self: *StreamInputControl) StreamControlAction {
        if (self.disconnect_requested) {
            self.disconnect_requested = false;
            self.reconnect_requested = false;
            self.help_requested = false;
            return .disconnect;
        }
        if (self.help_requested) {
            self.help_requested = false;
            return .help;
        }
        const requested = self.reconnect_requested;
        self.reconnect_requested = false;
        return if (requested) .reconnect else .none;
    }
};

test "stream input control intercepts only reconnect UI controls" {
    var control = StreamInputControl{
        .enabled = true,
        .status_visible = true,
    };
    var out: [16]u8 = undefined;

    try std.testing.expectEqualStrings("ab", control.filter("a\x12b", &out));
    try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());

    try std.testing.expectEqualStrings("\x03", control.filter("\x03", &out));
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());

    control.status_visible = false;
    try std.testing.expectEqualStrings("\x12", control.filter("\x12", &out));
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
}

test "stream controls consume enhanced reconnect keys across every split" {
    for ([_][]const u8{ "\x1b[114;5u", "\x1b[114;5:1u", "\x1b[114;5:2u", "\x1b[114:82:114;69u", "\x1b[27;5;114~" }) |key| {
        for (1..key.len) |split| {
            var control = StreamInputControl{ .enabled = true, .status_visible = true };
            var out: [256]u8 = undefined;
            try std.testing.expectEqualStrings("", control.filter(key[0..split], &out));
            try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
            try std.testing.expectEqualStrings("", control.filter(key[split..], &out));
            try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());
        }
    }
}

test "stream controls preserve enhanced keys outside reconnect UI" {
    var control = StreamInputControl{ .enabled = true };
    var out: [256]u8 = undefined;
    const key = "\x1b[114;5u";
    try std.testing.expectEqualStrings(key, control.filter(key, &out));
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
}

test "stream control-only input recognizes split enhanced keys" {
    var control = StreamInputControl{ .enabled = true, .status_visible = true };
    control.observeControlOnly("\x1b[114;");
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
    control.observeControlOnly("5u");
    try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());
}

test "stream data cannot complete a partial diagnostics key" {
    var control = StreamInputControl{ .enabled = true, .status_visible = true };
    var out: [256]u8 = undefined;
    control.observeControlOnly("\x1b[114;");
    try std.testing.expectEqualStrings("5u", control.filter("5u", &out));
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
    control.observeControlOnly("5u");
    try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());
}

test "diagnostics controls never filter raw SSH traffic" {
    var control = StreamInputControl{ .enabled = false, .control_enabled = true, .status_visible = true };
    var out: [256]u8 = undefined;
    const raw = "\x00\x12\x1b[114;5u\xff~.";
    control.observeControlOnly("\x1b[114;");
    try std.testing.expectEqualStrings(raw, control.filter(raw, &out));
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
    control.observeControlOnly("5u");
    try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());
    try std.testing.expectEqualStrings(raw, control.filter(raw, &out));
}

test "stream control-only input never forwards bytes" {
    var control = StreamInputControl{
        .enabled = true,
        .status_visible = true,
    };

    control.observeControlOnly("a\x12b");
    try std.testing.expectEqual(StreamControlAction.reconnect, control.consumeAction());

    control.observeControlOnly("abc");
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());

    control.status_visible = false;
    control.observeControlOnly("\x12");
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
}

test "stream input control uses ssh disconnect escape for proxy streams" {
    var control = StreamInputControl{
        .enabled = true,
        .escape_enabled = true,
        .status_visible = true,
    };
    var out: [16]u8 = undefined;

    try std.testing.expectEqualStrings("", control.filter("~.", &out));
    try std.testing.expectEqual(StreamControlAction.disconnect, control.consumeAction());

    try std.testing.expectEqualStrings("~k", control.filter("~k", &out));
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
}

test "stream input control supports ssh help and doubled tilde escapes" {
    var control = StreamInputControl{
        .enabled = true,
        .escape_enabled = true,
        .status_visible = true,
    };
    var out: [16]u8 = undefined;

    try std.testing.expectEqualStrings("", control.filter("~?", &out));
    try std.testing.expectEqual(StreamControlAction.help, control.consumeAction());

    try std.testing.expectEqualStrings("~hello", control.filter("~~hello", &out));
    try std.testing.expectEqual(StreamControlAction.none, control.consumeAction());
}
