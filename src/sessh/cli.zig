// Parser for the public `sessh` command-line shape. It accepts ssh-like argv,
// extracts sessh-owned options before the destination, and leaves the remaining
// ssh options in their original form for the transport layer.
const std = @import("std");

const client_config = @import("../session/client_config.zig");
const client_log = @import("../core/client_log.zig");
const config = @import("../core/config.zig");
const ssh_opts = @import("../transport/ssh_options.zig");

const SshOptionClassification = ssh_opts.SshOptionClassification;
const SshTtyRequest = ssh_opts.SshTtyRequest;

pub const Invocation = struct {
    host: []const u8,
    ssh_options: []const []const u8 = &.{},
    command_args: []const []const u8 = &.{},
    tty_request: SshTtyRequest = .none,
    proxy_required: bool = false,
    common: CommonSessionOptions = .{},
};

pub const CommonSessionOptions = struct {
    scrollback_row_count: u32 = config.default_scrollback_row_count,
    scrollback_row_count_set: bool = false,
    client_log_level: client_log.Level = .warn,
    client_log_level_set: bool = false,
    bootstrap: bool = true,
    bootstrap_set: bool = false,
    filter_level: config.FilterLevel = config.default_filter_level,
    filter_level_set: bool = false,
    diagnostics_level: config.DiagnosticsLevel = config.default_diagnostics_level,
    diagnostics_level_set: bool = false,
    isolation_mode: config.IsolationMode = config.default_isolation_mode,
    isolation_mode_set: bool = false,
    diagnostics_file: ?[]const u8 = null,
    capture_tty_transcript: ?[]const u8 = null,
};

pub const Scratch = struct {
    allocator: std.mem.Allocator,
    owned_ssh_words: std.ArrayList([]u8) = .empty,
    owned_ssh_options: ?[][]const u8 = null,

    pub fn deinit(self: *Scratch) void {
        if (self.owned_ssh_options) |options| self.allocator.free(options);
        for (self.owned_ssh_words.items) |word| self.allocator.free(word);
        self.owned_ssh_words.deinit(self.allocator);
    }

    fn ownSshOptions(self: *Scratch, options: *std.ArrayList([]const u8)) ![]const []const u8 {
        if (options.items.len == 0) return &.{};
        std.debug.assert(self.owned_ssh_options == null);
        const owned = try options.toOwnedSlice(self.allocator);
        self.owned_ssh_options = owned;
        return owned;
    }
};

/// Parse ssh-shaped argv without losing the original SSH option spelling. sessh
/// consumes only its own options before the destination host; everything else is
/// classified for routing but preserved for OpenSSH.
pub fn parse(scratch: *Scratch, args: []const []const u8) !Invocation {
    if (args.len < 2) return error.MissingHost;

    var common = CommonSessionOptions{};
    var ssh_options: std.ArrayList([]const u8) = .empty;
    defer ssh_options.deinit(scratch.allocator);
    var ssh_classification = SshOptionClassification{};

    var i: usize = 1;
    while (i < args.len) {
        const arg = args[i];
        if (arg.len == 0) return error.MissingHost;

        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            if (i >= args.len) return error.MissingHost;
            return finish(scratch, &ssh_options, .{
                .common = common,
                .host = args[i],
                .command_args = args[i + 1 ..],
                .ssh_classification = ssh_classification,
            });
        }

        if (!std.mem.startsWith(u8, arg, "-") or std.mem.eql(u8, arg, "-")) {
            return finish(scratch, &ssh_options, .{
                .common = common,
                .host = arg,
                .command_args = args[i + 1 ..],
                .ssh_classification = ssh_classification,
            });
        }

        if (isSesshLongOption(arg)) {
            try (SesshOptionParser{
                .args = args,
                .index = &i,
                .common = &common,
            }).parseBeforeHost();
            continue;
        }

        const ssh_option_start = i;
        try ssh_opts.consumeSshOption(.{
            .args = args,
            .index = &i,
            .classification = &ssh_classification,
        });
        try ssh_options.appendSlice(scratch.allocator, args[ssh_option_start..i]);
    }

    return error.MissingHost;
}

const FinishOptions = struct {
    common: CommonSessionOptions,
    host: []const u8,
    command_args: []const []const u8,
    ssh_classification: SshOptionClassification,
};

fn finish(
    scratch: *Scratch,
    ssh_options: *std.ArrayList([]const u8),
    options: FinishOptions,
) !Invocation {
    return .{
        .host = options.host,
        .ssh_options = try scratch.ownSshOptions(ssh_options),
        .command_args = options.command_args,
        .tty_request = options.ssh_classification.tty_request,
        .proxy_required = options.ssh_classification.proxy_required,
        .common = options.common,
    };
}

const SesshOptionParser = struct {
    args: []const []const u8,
    index: *usize,
    common: *CommonSessionOptions,

    fn parseBeforeHost(self: SesshOptionParser) !void {
        // Only sessh-owned options are accepted before the host. Unknown tokens
        // at this point become the SSH destination, which keeps normal ssh
        // option parsing from stealing remote command arguments.
        const arg = self.args[self.index.*];
        if (isConfigOnlyDirectSesshOption(arg)) return error.UnsupportedSesshOption;

        if (std.mem.eql(u8, arg, "--log-level")) {
            self.common.client_log_level = try client_log.parseLevel(try self.requiredValue(error.MissingClientLogLevel));
            self.common.client_log_level_set = true;
        } else if (std.mem.eql(u8, arg, "--filter-level")) {
            self.common.filter_level = try config.parseFilterLevel(try self.requiredValue(error.MissingFilterLevel));
            self.common.filter_level_set = true;
        } else if (std.mem.eql(u8, arg, "--diagnostics-level")) {
            self.common.diagnostics_level = try config.parseDiagnosticsLevel(try self.requiredValue(error.MissingDiagnosticsLevel));
            self.common.diagnostics_level_set = true;
        } else if (std.mem.eql(u8, arg, "--isolation-mode")) {
            self.common.isolation_mode = try config.parseIsolationMode(try self.requiredValue(error.MissingIsolationMode));
            self.common.isolation_mode_set = true;
        } else if (std.mem.eql(u8, arg, "--diagnostics-file")) {
            self.common.diagnostics_file = try self.requiredNonEmptyValue(error.MissingDiagnosticsFile);
        } else if (std.mem.eql(u8, arg, "--capture-tty-transcript")) {
            self.common.capture_tty_transcript = try self.requiredNonEmptyValue(error.MissingTtyTranscriptPath);
        } else {
            return error.MissingHost;
        }
    }

    fn advance(self: SesshOptionParser) void {
        self.index.* += 1;
    }

    fn requiredValue(self: SesshOptionParser, missing_error: anyerror) ![]const u8 {
        self.advance();
        if (self.index.* >= self.args.len or std.mem.startsWith(u8, self.args[self.index.*], "--")) return missing_error;
        const value = self.args[self.index.*];
        self.advance();
        return value;
    }

    fn requiredNonEmptyValue(self: SesshOptionParser, missing_error: anyerror) ![]const u8 {
        const value = try self.requiredValue(missing_error);
        if (value.len == 0) return missing_error;
        return value;
    }
};

fn isSesshLongOption(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--scrollback-limit") or
        std.mem.eql(u8, arg, "--log-level") or
        std.mem.eql(u8, arg, "--bootstrap") or
        std.mem.eql(u8, arg, "--no-bootstrap") or
        std.mem.eql(u8, arg, "--filter-level") or
        std.mem.eql(u8, arg, "--diagnostics-level") or
        std.mem.eql(u8, arg, "--isolation-mode") or
        std.mem.eql(u8, arg, "--diagnostics-file") or
        std.mem.eql(u8, arg, "--ssh-options") or
        std.mem.eql(u8, arg, "--capture-tty-transcript");
}

fn isConfigOnlyDirectSesshOption(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--scrollback-limit") or
        std.mem.eql(u8, arg, "--bootstrap") or
        std.mem.eql(u8, arg, "--no-bootstrap") or
        std.mem.eql(u8, arg, "--ssh-options");
}

fn expectArgvEqual(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_arg, actual_arg| {
        try std.testing.expectEqualStrings(expected_arg, actual_arg);
    }
}

test "parse passes through ssh options before host" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "-F",
        "ssh_config",
        "-p2222",
        "-o",
        "BatchMode=yes",
        "-vvC",
        "example.com",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try expectArgvEqual(&.{ "-F", "ssh_config", "-p2222", "-o", "BatchMode=yes", "-vvC" }, parsed.ssh_options);
}

test "parse accepts public sessh options before ssh options and host" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "--log-level",
        "debug",
        "-F",
        "ssh_config",
        "example.com",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqual(client_log.Level.debug, parsed.common.client_log_level);
    try expectArgvEqual(&.{ "-F", "ssh_config" }, parsed.ssh_options);
}

test "parse accepts interleaved ssh and sessh options before host" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "-t",
        "--filter-level",
        "hygienic",
        "-p",
        "2222",
        "--log-level",
        "debug",
        "example.com",
        "exit",
        "3",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqual(client_log.Level.debug, parsed.common.client_log_level);
    try std.testing.expectEqual(config.FilterLevel.hygienic, parsed.common.filter_level);
    try std.testing.expect(parsed.common.filter_level_set);
    try std.testing.expectEqual(SshTtyRequest.requested, parsed.tty_request);
    try expectArgvEqual(&.{ "-t", "-p", "2222" }, parsed.ssh_options);
    try expectArgvEqual(&.{ "exit", "3" }, parsed.command_args);
}

test "parse treats every direct post-host token as remote command" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "example.com",
        "rsync",
        "--version",
        "--remote-flag",
        "--remote-name",
        "work",
        "-t",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try expectArgvEqual(&.{ "rsync", "--version", "--remote-flag", "--remote-name", "work", "-t" }, parsed.command_args);
}

test "parse rejects config-only sessh options on direct ssh transport" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    try std.testing.expectError(error.UnsupportedSesshOption, parse(&scratch, &.{
        "sessh",
        "--scrollback-limit",
        "100",
        "example.com",
    }));
    try std.testing.expectError(error.UnsupportedSesshOption, parse(&scratch, &.{
        "sessh",
        "--bootstrap",
        "example.com",
    }));
    try std.testing.expectError(error.UnsupportedSesshOption, parse(&scratch, &.{
        "sessh",
        "--no-bootstrap",
        "example.com",
    }));
    try std.testing.expectError(error.UnsupportedSesshOption, parse(&scratch, &.{
        "sessh",
        "--ssh-options",
        "-F cfg",
        "example.com",
    }));
}

test "parse rejects missing public sessh option values before host" {
    const Case = struct {
        args: []const []const u8,
        expected_error: anyerror,
    };
    const cases = [_]Case{
        .{
            .args = &.{ "sessh", "--log-level" },
            .expected_error = error.MissingClientLogLevel,
        },
        .{
            .args = &.{ "sessh", "--filter-level", "--diagnostics-level", "status", "example.com" },
            .expected_error = error.MissingFilterLevel,
        },
        .{
            .args = &.{ "sessh", "--diagnostics-level" },
            .expected_error = error.MissingDiagnosticsLevel,
        },
        .{
            .args = &.{ "sessh", "--isolation-mode" },
            .expected_error = error.MissingIsolationMode,
        },
        .{
            .args = &.{ "sessh", "--diagnostics-file", "", "example.com" },
            .expected_error = error.MissingDiagnosticsFile,
        },
        .{
            .args = &.{ "sessh", "--capture-tty-transcript", "--log-level", "debug", "example.com" },
            .expected_error = error.MissingTtyTranscriptPath,
        },
        .{
            .args = &.{ "sessh", "--capture-tty-transcript", "", "example.com" },
            .expected_error = error.MissingTtyTranscriptPath,
        },
    };

    for (cases) |case| {
        var scratch = Scratch{ .allocator = std.testing.allocator };
        defer scratch.deinit();
        try std.testing.expectError(case.expected_error, parse(&scratch, case.args));
    }
}

test "parse rejects protocol-breaking ssh options" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    try std.testing.expectError(error.UnsafeSshOption, parse(&scratch, &.{
        "sessh",
        "-G",
        "example.com",
    }));
    try std.testing.expectError(error.UnsafeSshOption, parse(&scratch, &.{
        "sessh",
        "-Q",
        "cipher",
        "example.com",
    }));
}

test "parse uses ssh tty request to preserve shell-evaluated command args" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "-t",
        "example.com",
        "echo",
        "$SESSH_TEST_HOST",
    });
    try expectArgvEqual(&.{"-t"}, parsed.ssh_options);
    try expectArgvEqual(&.{ "echo", "$SESSH_TEST_HOST" }, parsed.command_args);
    try std.testing.expectEqual(SshTtyRequest.requested, parsed.tty_request);
}

test "parse permits explicit safe config overrides" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "-oRequestTTY=no",
        "-o",
        "SessionType=default",
        "example.com",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try expectArgvEqual(&.{ "-oRequestTTY=no", "-o", "SessionType=default" }, parsed.ssh_options);
}

test "parse treats post-host words as remote command" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "example.com",
        "remote-tool",
        "s12",
        "--no-bootstrap",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expect(parsed.common.bootstrap);
    try std.testing.expect(!parsed.common.bootstrap_set);
    try expectArgvEqual(&.{ "remote-tool", "s12", "--no-bootstrap" }, parsed.command_args);
}

test "parse preserves lower filter levels" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "--filter-level",
        "unhygienic",
        "-L",
        "8080:localhost:80",
        "example.com",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqual(config.FilterLevel.unhygienic, parsed.common.filter_level);
    try std.testing.expect(parsed.common.filter_level_set);
    try std.testing.expect(parsed.proxy_required);
}

test "parse preserves isolation mode" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "--isolation-mode",
        "full",
        "example.com",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqual(config.IsolationMode.full, parsed.common.isolation_mode);
    try std.testing.expect(parsed.common.isolation_mode_set);
}

test "parse preserves diagnostics level" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "--diagnostics-level",
        "status",
        "example.com",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqual(config.DiagnosticsLevel.status, parsed.common.diagnostics_level);
    try std.testing.expect(parsed.common.diagnostics_level_set);
}

test "parse preserves diagnostics file" {
    var scratch = Scratch{ .allocator = std.testing.allocator };
    defer scratch.deinit();

    const parsed = try parse(&scratch, &.{
        "sessh",
        "--diagnostics-file",
        "/tmp/sessh-diagnostics.log",
        "example.com",
    });

    try std.testing.expectEqualStrings("example.com", parsed.host);
    try std.testing.expectEqualStrings("/tmp/sessh-diagnostics.log", parsed.common.diagnostics_file.?);
}
