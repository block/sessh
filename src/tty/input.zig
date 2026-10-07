// Terminal input decoding is independent of connection state. A persistent
// decoder tracks reports while callers forward, discard, or selectively hold
// their bytes. Each report keeps its initial control policy across UI changes.
const std = @import("std");

pub const ctrl_r: u8 = 0x12;
pub const max_report_bytes = 128;
pub const filter_extra_bytes = max_report_bytes + 1;

pub const KeyReport = struct {
    codepoint: u32,
    modifiers: u32,
    event: enum { press, repeat, release } = .press,
    encoding: enum { legacy, kitty, xterm },

    pub fn isControlShortcut(self: KeyReport, codepoint: u32) bool {
        if (self.codepoint != codepoint or self.event == .release or self.modifiers == 0) return false;
        // Caps/Num Lock do not change a shortcut; Shift/Alt/Super do.
        return ((self.modifiers - 1) & ~@as(u32, 64 | 128)) == 4;
    }
};

pub const MouseReport = struct { button: u32, col: u32, row: u32, suffix: u8 };
pub const Event = union(enum) { key: KeyReport, mouse: MouseReport, focus, other };
pub const Report = struct { end: usize, event: Event };
pub const ParseResult = union(enum) { not_report, incomplete, complete: Report };

// Accumulate numeric CSI parameters rather than retaining the input bytes.
// Keyboard alternates and mouse coordinates need at most three values per
// field; associated text is validated without storing all its codepoints.
const Parameter = struct {
    values: [3]?u32 = .{ null, null, null },
    count: usize = 0,
    current: u32 = 0,
    digits: bool = false,
    empty: bool = false,
    valid: bool = true,

    fn digit(self: *Parameter, byte: u8) void {
        const value: u32 = byte - '0';
        if (self.current > (std.math.maxInt(u32) - value) / 10) {
            self.valid = false;
        } else {
            self.current = self.current * 10 + value;
        }
        self.digits = true;
    }

    fn finishNumber(self: *Parameter) void {
        if (self.count < self.values.len) self.values[self.count] = if (self.digits) self.current else null;
        if (!self.digits) self.empty = true;
        self.count += 1;
        self.current = 0;
        self.digits = false;
    }

    fn scalar(self: Parameter) ?u32 {
        return if (self.valid and self.count == 1) self.values[0] else null;
    }
};

const Parameters = struct {
    fields: [3]Parameter = .{ .{}, .{}, .{} },
    index: usize = 0,
    prefix: u8 = 0,
    started: bool = false,
    valid: bool = true,

    fn feed(self: *Parameters, byte: u8) void {
        if (!self.started and (byte == '<' or byte == '?' or byte == '>' or byte == '=')) {
            self.prefix = byte;
        } else if (self.index >= self.fields.len) {
            self.valid = false;
        } else switch (byte) {
            '0'...'9' => self.fields[self.index].digit(byte),
            ':' => self.fields[self.index].finishNumber(),
            ';' => {
                self.fields[self.index].finishNumber();
                self.index += 1;
            },
            else => self.valid = false,
        }
        self.started = true;
    }

    // Both streaming control observation and report translation use this
    // normalization. Framing and field validation never depend on UI policy.
    fn finish(self: *Parameters, final: u8) Event {
        if (!self.started and (final == 'I' or final == 'O')) return .focus;
        if (!self.valid or self.index >= self.fields.len) return .other;
        self.fields[self.index].finishNumber();
        for (self.fields[0 .. self.index + 1]) |field| if (!field.valid) return .other;
        const first = self.fields[0];
        const mods = self.fields[1];
        const third = self.fields[2];
        if (self.prefix == '<' and self.index == 2 and (final == 'M' or final == 'm')) {
            return .{ .mouse = .{
                .button = first.scalar() orelse return .other,
                .col = mods.scalar() orelse return .other,
                .row = third.scalar() orelse return .other,
                .suffix = final,
            } };
        }
        if (self.prefix != 0) return .other;
        if (final == '~' and self.index == 2 and first.scalar() == 27) {
            return .{ .key = .{
                .codepoint = third.scalar() orelse return .other,
                .modifiers = mods.scalar() orelse return .other,
                .encoding = .xterm,
            } };
        }
        if (final != 'u' or self.index < 1 or first.count > 3 or mods.count > 2 or mods.empty) return .other;
        if (self.index == 2 and third.empty) return .other;
        const event: @FieldType(KeyReport, "event") = if (mods.count == 1) .press else switch (mods.values[1].?) {
            1 => .press,
            2 => .repeat,
            3 => .release,
            else => return .other,
        };
        return .{ .key = .{
            .codepoint = first.values[0] orelse return .other,
            .modifiers = mods.values[0] orelse return .other,
            .encoding = .kitty,
            .event = event,
        } };
    }
};

/// Incremental report framing, including legacy Ctrl-R. No raw-byte buffer is
/// needed to observe input. A restart leaves the current byte unconsumed so a
/// malformed report cannot hide a following Escape or legacy control key.
pub const Decoder = struct {
    state: enum { plain, escape, csi } = .plain,
    length: usize = 0,
    parameters: Parameters = .{},

    pub const Step = union(enum) { plain, pending, complete: Event, restart };

    pub fn inReport(self: *const Decoder) bool {
        return self.state != .plain;
    }

    pub fn feed(self: *Decoder, byte: u8) Step {
        switch (self.state) {
            .plain => {
                if (byte == 0x1b) {
                    self.state = .escape;
                    self.length = 1;
                    return .pending;
                }
                if (byte == ctrl_r) return .{ .complete = .{ .key = .{ .codepoint = 'r', .modifiers = 5, .encoding = .legacy } } };
                return .plain;
            },
            .escape => {
                if (byte != '[') return self.restart();
                self.state = .csi;
                self.parameters = .{};
                self.length += 1;
                return .pending;
            },
            .csi => {
                if (byte >= 0x40 and byte <= 0x7e) {
                    const event = self.parameters.finish(byte);
                    self.state = .plain;
                    self.length = 0;
                    return .{ .complete = event };
                }
                if (byte < 0x20 or byte > 0x3f or self.length + 1 >= max_report_bytes) return self.restart();
                self.parameters.feed(byte);
                self.length += 1;
                return .pending;
            },
        }
    }

    fn restart(self: *Decoder) Step {
        self.state = .plain;
        self.length = 0;
        return .restart;
    }
};

/// Decode a buffered report for consumers that must rewrite its bytes. This is
/// the same decoder used by immediate passthrough and control-only observation.
pub fn parseReport(input: []const u8, start: usize) ParseResult {
    if (input[start] != 0x1b) return .not_report;
    var decoder = Decoder{};
    for (input[start..], start..) |byte, index| switch (decoder.feed(byte)) {
        .pending => {},
        .complete => |event| return .{ .complete = .{ .end = index + 1, .event = event } },
        .plain, .restart => return .not_report,
    };
    return .incomplete;
}

pub const FilterEnd = enum { disconnect, help, repaint };
pub const FilterResult = struct {
    bytes: []const u8,
    end: ?FilterEnd = null,
    reconnect_requested: bool = false,
    discarded_input: bool = false,
};
pub const FilterOptions = struct {
    escapes: bool = true,
    reconnect: bool = false,
    disposition: enum { forward, discard } = .forward,
};

/// Decode every report, even during normal connected operation. Only selective
/// interception retains raw bytes: immediate forwarding and discarded reconnect
/// input use decoder state alone. Output needs input.len + filter_extra_bytes.
/// Once any portion of a report is discarded, its tail stays discarded through
/// recovery; an event cannot acquire local Ctrl-R meaning halfway through it.
pub const Filter = struct {
    decoder: Decoder = .{},
    frame_policy: FilterOptions = .{},
    frame_discarded: bool = false,
    held: [max_report_bytes]u8 = undefined,
    held_len: usize = 0,
    at_line_start: bool = true,
    pending_tilde: bool = false,
    tilde_policy: FilterOptions = .{},

    pub fn observe(self: *Filter, input: []const u8, options: FilterOptions) FilterResult {
        var discard = options;
        discard.disposition = .discard;
        return self.filter(input, &.{}, discard);
    }

    pub fn filter(self: *Filter, input: []const u8, out: []u8, options: FilterOptions) FilterResult {
        var result = FilterResult{ .bytes = out[0..0] };
        for (input) |byte| {
            // Malformed reports restart on the same byte under its current
            // policy; valid reports keep the policy captured at Escape.
            while (true) {
                if (self.decoder.inReport()) {
                    if (options.disposition == .discard) self.frame_discarded = true;
                    switch (self.decoder.feed(byte)) {
                        .restart => {
                            self.finishFrame(out, &result);
                            if (result.end != null) return result;
                            continue;
                        },
                        .pending => self.routeFrameByte(byte, out, &result),
                        .complete => |event| {
                            const reconnect_key = switch (event) {
                                .key => |key| key.isControlShortcut('r'),
                                else => false,
                            };
                            if (self.frame_policy.reconnect and reconnect_key) {
                                if (options.reconnect) result.reconnect_requested = true;
                                self.held_len = 0;
                            } else {
                                self.routeFrameByte(byte, out, &result);
                                self.finishFrame(out, &result);
                            }
                        },
                        .plain => unreachable,
                    }
                } else switch (self.decoder.feed(byte)) {
                    .pending => {
                        self.frame_policy = options;
                        self.frame_discarded = options.disposition == .discard;
                        self.held_len = 0;
                        self.routeFrameByte(byte, out, &result);
                    },
                    .complete => |event| {
                        if (options.reconnect and event.key.isControlShortcut('r')) {
                            result.reconnect_requested = true;
                        } else self.emit(&.{byte}, out, options, &result);
                    },
                    .plain => self.emit(&.{byte}, out, options, &result),
                    .restart => unreachable,
                }
                break;
            }
            if (result.end != null) return result;
        }
        return result;
    }

    fn routeFrameByte(self: *Filter, byte: u8, out: []u8, result: *FilterResult) void {
        if (self.frame_discarded) return;
        if (self.frame_policy.reconnect) {
            self.held[self.held_len] = byte;
            self.held_len += 1;
        } else self.emit(&.{byte}, out, self.frame_policy, result);
    }

    fn finishFrame(self: *Filter, out: []u8, result: *FilterResult) void {
        if (self.frame_discarded) {
            result.discarded_input = true;
            self.at_line_start = false;
        } else if (self.held_len > 0) self.emit(self.held[0..self.held_len], out, self.frame_policy, result);
        self.held_len = 0;
    }

    // SSH-style tilde escapes are local in both connected and reconnect UI.
    // Unknown escapes retain their initial forwarding/discard disposition.
    fn emit(self: *Filter, bytes: []const u8, out: []u8, options: FilterOptions, result: *FilterResult) void {
        for (bytes) |byte| {
            var policy = options;
            if (self.pending_tilde) {
                self.pending_tilde = false;
                if (self.tilde_policy.disposition == .discard) policy.disposition = .discard;
                if (options.escapes) {
                    const end: ?FilterEnd = switch (byte) {
                        '.' => .disconnect,
                        'p' => .repaint,
                        '?' => .help,
                        else => null,
                    };
                    if (end) |action| {
                        result.end = action;
                        return;
                    }
                }
                self.append('~', out, policy, result);
                self.at_line_start = false;
                if (options.escapes and byte == '~') continue;
            }
            if (options.escapes and self.at_line_start and byte == '~') {
                self.pending_tilde = true;
                self.tilde_policy = options;
                continue;
            }
            self.append(byte, out, policy, result);
            self.at_line_start = byte == '\n' or byte == '\r';
        }
    }

    fn append(_: *Filter, byte: u8, out: []u8, options: FilterOptions, result: *FilterResult) void {
        if (options.disposition == .discard) {
            result.discarded_input = true;
            return;
        }
        const written = result.bytes.len;
        out[written] = byte;
        result.bytes = out[0 .. written + 1];
    }
};

test "Filter handles ssh line-start escapes" {
    var filter = Filter{};
    var out: [16]u8 = undefined;

    var result = filter.filter("~.", &out, .{});
    try std.testing.expectEqualStrings("", result.bytes);
    try std.testing.expectEqual(FilterEnd.disconnect, result.end.?);

    filter = .{};
    result = filter.filter("~p", &out, .{});
    try std.testing.expectEqualStrings("", result.bytes);
    try std.testing.expectEqual(FilterEnd.repaint, result.end.?);

    filter = .{};
    result = filter.filter("~?", &out, .{});
    try std.testing.expectEqualStrings("", result.bytes);
    try std.testing.expectEqual(FilterEnd.help, result.end.?);

    filter = .{};
    result = filter.filter("\r~?", &out, .{});
    try std.testing.expectEqualStrings("\r", result.bytes);
    try std.testing.expectEqual(FilterEnd.help, result.end.?);

    filter = .{};
    result = filter.filter("~~hello", &out, .{});
    try std.testing.expectEqualStrings("~hello", result.bytes);
    try std.testing.expectEqual(@as(?FilterEnd, null), result.end);

    filter = .{};
    result = filter.filter("x~?", &out, .{});
    try std.testing.expectEqualStrings("x~?", result.bytes);
    try std.testing.expectEqual(@as(?FilterEnd, null), result.end);

    filter = .{};
    result = filter.filter("~r", &out, .{});
    try std.testing.expectEqualStrings("~r", result.bytes);
    try std.testing.expectEqual(@as(?FilterEnd, null), result.end);

    filter = .{ .at_line_start = false };
    result = filter.filter("~.\n", &out, .{});
    try std.testing.expectEqualStrings("~.\n", result.bytes);
    try std.testing.expectEqual(@as(?FilterEnd, null), result.end);

    filter = .{};
    result = filter.filter("echo ", &out, .{});
    try std.testing.expectEqualStrings("echo ", result.bytes);
    result = filter.filter("~.\n", &out, .{});
    try std.testing.expectEqualStrings("~.\n", result.bytes);
    try std.testing.expectEqual(@as(?FilterEnd, null), result.end);
}

test "local reconnect controls preserve ordinary and released keys" {
    var filter = Filter{};
    var out: [512]u8 = undefined;
    const options = FilterOptions{ .reconnect = true };
    const keys = [_][]const u8{ "\x1b[114;5:3u", "\x1b[114;1u", "\x1b[114;6u", "\x1b[115;5u", "\x1b[27;5;114;1~", "\x1b[114;0u", "\x1b[114;999999999999999999u", "\x1b[114;5:4u", "\x1b[114;5;1;2u", "\x1b[114:x;5u" };
    for (keys) |key| {
        const result = filter.filter(key, &out, options);
        try std.testing.expectEqualStrings(key, result.bytes);
        try std.testing.expect(!result.reconnect_requested);
    }
    const oversized = "\x1b[" ++ "1" ** 160;
    try std.testing.expectEqualStrings(oversized, filter.filter(oversized, &out, options).bytes);
    try std.testing.expect(filter.filter("\x1b[114;5u", &out, options).reconnect_requested);
}

test "local controls keep stream order when reconnect and disconnect share a read" {
    var filter = Filter{};
    var out: [256]u8 = undefined;
    const result = filter.filter("\x1b[114;5u~.", &out, .{ .reconnect = true });
    try std.testing.expect(result.reconnect_requested);
    try std.testing.expectEqual(FilterEnd.disconnect, result.end.?);
    try std.testing.expectEqualStrings("", result.bytes);
}

test "a local reconnect report stays consumed when interception ends" {
    var filter = Filter{};
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", filter.filter("\x1b[114;", &out, .{ .reconnect = true }).bytes);
    const result = filter.filter("5u", &out, .{ .escapes = false });
    try std.testing.expectEqualStrings("", result.bytes);
    try std.testing.expect(!result.reconnect_requested);
}

test "a report keeps its control ownership when reconnect interception changes" {
    const key = "\x1b[114;5u";
    for (1..key.len) |split| {
        var filter = Filter{};
        var out: [256]u8 = undefined;
        const first = filter.filter(key[0..split], &out, .{ .escapes = false });
        try std.testing.expectEqualStrings(key[0..split], first.bytes);
        const last = filter.filter(key[split..], &out, .{ .escapes = false, .reconnect = true });
        try std.testing.expectEqualStrings(key[split..], last.bytes);
        try std.testing.expect(!last.reconnect_requested);
    }
}

test "bare Escape is forwarded immediately while decoder state is retained" {
    var filter = Filter{};
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b", filter.filter("\x1b", &out, .{}).bytes);
    const rest = filter.filter("[114;5u", &out, .{ .reconnect = true });
    try std.testing.expectEqualStrings("[114;5u", rest.bytes);
    try std.testing.expect(!rest.reconnect_requested);
}

test "reports straddling connection loss and recovery never leak a discarded tail" {
    for ([_][]const u8{ "\x1b[114;5u", "\x1b[115;5u", "\x1b[114;5:3u", "\x1b[27;5;114~" }) |key| {
        for (1..key.len) |split| {
            var out: [256]u8 = undefined;
            var filter = Filter{};
            try std.testing.expectEqualStrings(key[0..split], filter.filter(key[0..split], &out, .{}).bytes);
            const lost = filter.observe(key[split..], .{ .reconnect = true });
            try std.testing.expect(!lost.reconnect_requested);
            try std.testing.expectEqualStrings("next", filter.filter("next", &out, .{}).bytes);

            filter = .{};
            const prefix = filter.observe(key[0..split], .{ .reconnect = true });
            try std.testing.expect(!prefix.discarded_input and !prefix.reconnect_requested);
            const recovered = filter.filter(key[split..], &out, .{});
            try std.testing.expectEqualStrings("", recovered.bytes);
            try std.testing.expect(!recovered.reconnect_requested);
            try std.testing.expectEqualStrings("next", filter.filter("next", &out, .{}).bytes);
        }
    }
}

test "reconnect input observation recognizes keys without retaining their bytes" {
    var filter = Filter{};
    const prefix = filter.observe("\x1b[114;", .{ .reconnect = true });
    try std.testing.expect(!prefix.reconnect_requested and !prefix.discarded_input);
    const key = filter.observe("5u", .{ .reconnect = true });
    try std.testing.expect(key.reconnect_requested and !key.discarded_input);
    try std.testing.expectEqualStrings("", key.bytes);
    const text = filter.observe("ordinary", .{ .reconnect = true });
    try std.testing.expect(text.discarded_input);
}

test "local controls forward unknown reports across every input split" {
    const bytes = "\x1b[115;5u\x1b[A\x1b[<0;12;5M";
    for (1..bytes.len) |split| {
        var filter = Filter{};
        var first: [256]u8 = undefined;
        var second: [256]u8 = undefined;
        const a = filter.filter(bytes[0..split], &first, .{ .reconnect = true });
        const b = filter.filter(bytes[split..], &second, .{ .reconnect = true });
        try std.testing.expectEqualStrings(bytes[0..a.bytes.len], a.bytes);
        try std.testing.expectEqualStrings(bytes[a.bytes.len..], b.bytes);
        try std.testing.expect(!a.reconnect_requested and !b.reconnect_requested);
    }
}

test "shared decoder recognizes keyboard mouse and focus reports" {
    const key = parseReport("\x1b[27;5;114~", 0).complete.event.key;
    try std.testing.expect(key.isControlShortcut('r'));
    try std.testing.expectEqual(.xterm, key.encoding);
    const mouse = parseReport("\x1b[<0;12;5M", 0).complete.event.mouse;
    try std.testing.expectEqual(@as(u32, 12), mouse.col);
    try std.testing.expectEqual(@as(u32, 5), mouse.row);
    try std.testing.expectEqual(.focus, std.meta.activeTag(parseReport("\x1b[I", 0).complete.event));
}

test "local controls retain enough output capacity for a pending report and tilde" {
    var filter = Filter{};
    var out: [1 + filter_extra_bytes]u8 = undefined;
    _ = filter.filter("~", &out, .{ .reconnect = true });
    // Hold the longest incomplete report, then release it on a non-CSI byte.
    for ("\x1b[" ++ "1" ** (max_report_bytes - 3)) |byte| {
        try std.testing.expectEqualStrings("", filter.filter(&.{byte}, &out, .{ .reconnect = true }).bytes);
    }
    const result = filter.filter("\n", &out, .{ .reconnect = true });
    try std.testing.expectEqualStrings("~\x1b[" ++ "1" ** (max_report_bytes - 3) ++ "\n", result.bytes);
}
