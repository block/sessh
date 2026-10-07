// Adapts decoded input reports to the remote PTY: mouse coordinates follow the
// inner viewport, and xterm keys become Kitty reports when the remote program
// requests that encoding. Partial reports are held until safe to rewrite.
const std = @import("std");

const fixed_buffer = @import("../core/fixed_buffer.zig");
const terminal = @import("../tty/terminal.zig");
const terminal_input = @import("../tty/input.zig");

const TerminalModes = terminal.TerminalModes;
const WindowSize = terminal.WindowSize;

pub const PendingInput = fixed_buffer.FixedBuffer(terminal_input.max_report_bytes);

pub const ModeState = struct {
    origin: ?terminal.Position = null,
    terminal_modes: TerminalModes = .{},
    terminal_modes_initialized: bool = false,
};

pub const TranslateOptions = struct {
    pending: *PendingInput,
    mode: ModeState,
    session_size: WindowSize,
    bytes: []const u8,
    out: *std.ArrayList(u8),
};

// Translate local terminal input from outer-terminal coordinates into the
// remote PTY's coordinate space. Most bytes pass through unchanged; mouse
// reports are held until complete because partial escape sequences cannot be
// safely rewritten or forwarded as text.
pub fn translate(
    allocator: std.mem.Allocator,
    options: TranslateOptions,
) !void {
    const pending = options.pending;
    const mode = options.mode;
    const session_size = options.session_size;
    const bytes = options.bytes;
    const out = options.out;
    if (!localInputParserActive(mode)) {
        if (!pending.isEmpty()) {
            try out.appendSlice(allocator, pending.slice());
            pending.clear();
        }
        try out.appendSlice(allocator, bytes);
        return;
    }

    var input = std.ArrayList(u8).empty;
    defer input.deinit(allocator);
    if (!pending.isEmpty()) {
        try input.appendSlice(allocator, pending.slice());
        pending.clear();
    }
    try input.appendSlice(allocator, bytes);

    var index: usize = 0;
    while (index < input.items.len) {
        if (input.items[index] != 0x1b) {
            try out.append(allocator, input.items[index]);
            index += 1;
            continue;
        }

        switch (terminal_input.parseReport(input.items, index)) {
            .complete => |report| {
                switch (report.event) {
                    .mouse => |mouse| if (sgrMouseActive(mode)) {
                        try appendTranslatedSgrMouseReport(.{
                            .allocator = allocator,
                            .mode = mode,
                            .session_size = session_size,
                            .report = mouse,
                            .out = out,
                        });
                    },
                    .focus => if (focusReportingActive(mode)) {
                        try out.appendSlice(allocator, input.items[index..report.end]);
                    },
                    .key => |key| {
                        if (kittyKeyboardActive(mode) and key.encoding == .xterm) {
                            try appendKittyKeyboardKey(allocator, key, out);
                        } else {
                            try out.appendSlice(allocator, input.items[index..report.end]);
                        }
                    },
                    .other => try out.appendSlice(allocator, input.items[index..report.end]),
                }
                index = report.end;
                continue;
            },
            .incomplete => {
                // A bare Escape remains immediate unless a mouse/focus report
                // could follow. Enhanced keyboard translation starts at CSI.
                const hold = sgrMouseActive(mode) or focusReportingActive(mode) or
                    (kittyKeyboardActive(mode) and input.items.len - index >= 2);
                if (hold) {
                    try savePendingInput(.{
                        .allocator = allocator,
                        .pending_input = pending,
                        .pending_bytes = input.items[index..],
                        .out = out,
                    });
                    return;
                }
            },
            .not_report => {},
        }

        try out.append(allocator, input.items[index]);
        index += 1;
    }
}

const SavePendingInputOptions = struct {
    allocator: std.mem.Allocator,
    pending_input: *PendingInput,
    pending_bytes: []const u8,
    out: *std.ArrayList(u8),
};

fn savePendingInput(options: SavePendingInputOptions) !void {
    const allocator = options.allocator;
    const pending_input = options.pending_input;
    const pending = options.pending_bytes;
    const out = options.out;
    pending_input.set(pending) catch |err| switch (err) {
        error.FixedBufferTooLarge => try out.appendSlice(allocator, pending),
    };
}

fn localInputParserActive(mode: ModeState) bool {
    return mode.terminal_modes_initialized;
}

fn sgrMouseActive(mode: ModeState) bool {
    return mode.terminal_modes_initialized and
        mode.terminal_modes.mouse_tracking != .disabled and
        mode.terminal_modes.mouse_sgr;
}

fn kittyKeyboardActive(mode: ModeState) bool {
    return mode.terminal_modes_initialized and
        mode.terminal_modes.kitty_keyboard_flags != 0;
}

fn focusReportingActive(mode: ModeState) bool {
    return mode.terminal_modes_initialized and
        (mode.terminal_modes.mode_flags & TerminalModes.focus_reporting) != 0;
}

fn appendKittyKeyboardKey(
    allocator: std.mem.Allocator,
    key: terminal_input.KeyReport,
    out: *std.ArrayList(u8),
) !void {
    var buf: [32]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&buf, "\x1b[{};{}u", .{ key.codepoint, key.modifiers });
    try out.appendSlice(allocator, encoded);
}

const TranslatedSgrMouseReportOptions = struct {
    allocator: std.mem.Allocator,
    mode: ModeState,
    session_size: WindowSize,
    report: terminal_input.MouseReport,
    out: *std.ArrayList(u8),
};

fn appendTranslatedSgrMouseReport(options: TranslatedSgrMouseReportOptions) !void {
    // Mouse reports outside the inner viewport are dropped. Reports inside the
    // viewport are rewritten from outer-terminal coordinates to inner PTY
    // coordinates before being sent to the remote application.
    const allocator = options.allocator;
    const mode = options.mode;
    const session_size = options.session_size;
    const report = options.report;
    const out = options.out;
    const origin = mode.origin orelse return;
    if (report.row <= origin.row or report.col <= origin.col) return;

    const inner_row = report.row - origin.row;
    const inner_col = report.col - origin.col;
    if (inner_row == 0 or inner_col == 0) return;
    if (inner_row > session_size.rows or inner_col > session_size.cols) return;

    var buf: [64]u8 = undefined;
    const encoded = try std.fmt.bufPrint(
        &buf,
        "\x1b[<{};{};{}{c}",
        .{ report.button, inner_col, inner_row, report.suffix },
    );
    try out.appendSlice(allocator, encoded);
}

test "SGR mouse input is translated from outer to inner coordinates" {
    var pending = PendingInput{};
    const mode = ModeState{
        .origin = terminal.top_left_position.withRow(4),
        .terminal_modes = .{ .mouse_tracking = .normal, .mouse_sgr = true },
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[<0;12;5M",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b[<0;12;1M", out.items);

    out.clearRetainingCapacity();
    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[<0;12;3M",
        .out = &out,
    });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "SGR mouse input is dropped when mouse reporting is inactive" {
    var pending = PendingInput{};
    const mode = ModeState{
        .origin = terminal.top_left_position.withRow(4),
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[<0;12;5M",
        .out = &out,
    });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "focus reports are forwarded only while focus reporting is active" {
    var pending = PendingInput{};
    var mode = ModeState{ .terminal_modes_initialized = true };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[I",
        .out = &out,
    });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    mode.terminal_modes.mode_flags = TerminalModes.focus_reporting;
    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[O",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b[O", out.items);
}

test "xterm modified key input is translated to kitty when kitty keyboard is active" {
    var pending = PendingInput{};
    const mode = ModeState{
        .terminal_modes = .{ .kitty_keyboard_flags = 7 },
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[27;2;13~",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b[13;2u", out.items);
}

test "split xterm modified key input is held and translated after completion" {
    var pending = PendingInput{};
    const mode = ModeState{
        .terminal_modes = .{ .kitty_keyboard_flags = 7 },
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[27;2;",
        .out = &out,
    });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try std.testing.expect(!pending.isEmpty());

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "13~",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b[13;2u", out.items);
}

test "xterm modified key input split at CSI prefix is held for kitty translation" {
    var pending = PendingInput{};
    const mode = ModeState{
        .terminal_modes = .{ .kitty_keyboard_flags = 7 },
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[",
        .out = &out,
    });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try std.testing.expect(!pending.isEmpty());

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "27;2;13~",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b[13;2u", out.items);
    try std.testing.expect(pending.isEmpty());
}

test "xterm modified key input passes through when kitty keyboard is inactive" {
    var pending = PendingInput{};
    const mode = ModeState{};
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[27;2;13~",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b[27;2;13~", out.items);
}

test "non-xterm CSI input passes through when kitty keyboard is active" {
    var pending = PendingInput{};
    const mode = ModeState{
        .terminal_modes = .{ .kitty_keyboard_flags = 7 },
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b[A",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b[A", out.items);
}

test "plain enter input is not synthesized as kitty when kitty keyboard is active" {
    var pending = PendingInput{};
    const mode = ModeState{
        .terminal_modes = .{ .kitty_keyboard_flags = 7 },
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\r",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\r", out.items);
}

test "bare escape is not held by kitty keyboard translation" {
    var pending = PendingInput{};
    const mode = ModeState{
        .terminal_modes = .{ .kitty_keyboard_flags = 7 },
        .terminal_modes_initialized = true,
    };
    const session = WindowSize{ .rows = 24, .cols = 80 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);

    try translate(std.testing.allocator, .{
        .pending = &pending,
        .mode = mode,
        .session_size = session,
        .bytes = "\x1b",
        .out = &out,
    });
    try std.testing.expectEqualStrings("\x1b", out.items);
    try std.testing.expect(pending.isEmpty());
}

test "shared input reports translate consistently across read boundaries" {
    const cases = [_]struct { input: []const u8, output: []const u8 }{
        .{ .input = "\x1b[<0;12;5M", .output = "\x1b[<0;12;1M" },
        .{ .input = "\x1b[I", .output = "\x1b[I" },
        .{ .input = "\x1b[27;5;114~", .output = "\x1b[114;5u" },
        .{ .input = "\x1b[114;5:3u", .output = "\x1b[114;5:3u" },
        .{ .input = "\x1b[A", .output = "\x1b[A" },
    };
    const mode = ModeState{
        .origin = terminal.top_left_position.withRow(4),
        .terminal_modes = .{
            .mouse_tracking = .normal,
            .mouse_sgr = true,
            .kitty_keyboard_flags = 7,
            .mode_flags = TerminalModes.focus_reporting,
        },
        .terminal_modes_initialized = true,
    };
    for (cases) |case| {
        for (1..case.input.len) |split| {
            var pending = PendingInput{};
            var out = std.ArrayList(u8).empty;
            defer out.deinit(std.testing.allocator);
            for ([_][]const u8{ case.input[0..split], case.input[split..] }) |bytes| {
                try translate(std.testing.allocator, .{
                    .pending = &pending,
                    .mode = mode,
                    .session_size = .{ .rows = 24, .cols = 80 },
                    .bytes = bytes,
                    .out = &out,
                });
            }
            try std.testing.expectEqualStrings(case.output, out.items);
            try std.testing.expect(pending.isEmpty());
        }
    }
}
