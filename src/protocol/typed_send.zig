// Type-focused helpers for building protobuf frame payloads. Common message
// construction lives at the protocol boundary, including nested `oneof`
// envelopes used by many callers.
const std = @import("std");

const frame = @import("frame.zig");

pub const pb = @import("../proto/sessh/protocol/v1.pb.zig");

pub const ClientDaemonPayload = pb.ClientDaemonItem.payload_union;
pub const ClientRemoteEnvelopeMessage = pb.ClientRemoteEnvelope.message_union;
pub const ClientRemotePayload = pb.ClientRemoteItem.item_union;
pub const DaemonTunnelPayload = pb.DaemonTunnelItem.payload_union;
pub const MuxEnvelopeMessage = pb.DaemonTunnelItem.MuxEnvelope.message_union;
pub const TerminalEmulatorPayload = pb.TerminalEmulatorItem.payload_union;
pub const ProxyStreamPayload = pb.ProxyStreamItem.payload_union;
pub const TransportControl = enum {
    ping,
    pong,
};

pub const ErrorInfo = struct {
    code: []const u8,
    message: []const u8,
};

pub fn decodeTransportControlFrame(
    allocator: std.mem.Allocator,
    message_type: frame.MessageType,
    payload: []const u8,
) !?TransportControl {
    if (message_type != .daemon_tunnel) return null;

    var item = try frame.decodePayload(pb.DaemonTunnelItem, allocator, payload);
    defer item.deinit(allocator);

    return switch (item.payload orelse return null) {
        .ping => .ping,
        .pong => .pong,
        else => null,
    };
}

pub fn encodeClientDaemonPayload(
    allocator: std.mem.Allocator,
    payload: ClientDaemonPayload,
) ![]u8 {
    return frame.encodePayload(allocator, pb.ClientDaemonItem{ .payload = payload });
}

pub fn encodeDaemonTunnelPayload(
    allocator: std.mem.Allocator,
    payload: DaemonTunnelPayload,
) ![]u8 {
    return frame.encodePayload(allocator, pb.DaemonTunnelItem{ .payload = payload });
}

pub fn encodeClientRemotePayload(
    allocator: std.mem.Allocator,
    payload: ClientRemotePayload,
) ![]u8 {
    return encodeClientRemoteItemPayload(allocator, clientRemoteItem(payload));
}

pub fn encodeClientRemoteEnvelopePayload(
    allocator: std.mem.Allocator,
    message: pb.ClientRemoteEnvelope,
) ![]u8 {
    return frame.encodePayload(allocator, message);
}

pub fn encodeClientRemoteItemPayload(
    allocator: std.mem.Allocator,
    message: pb.ClientRemoteItem,
) ![]u8 {
    return frame.encodePayload(allocator, message);
}

pub fn encodeClientRemoteItemFrame(
    allocator: std.mem.Allocator,
    item: pb.ClientRemoteItem,
    attached_bytes: []const u8,
) ![]u8 {
    const payload = try encodeClientRemoteItemPayload(allocator, item);
    defer allocator.free(payload);
    return frame.encodeFrameWithAttachment(allocator, .{
        .message_type = .client_remote_item,
        .payload = payload,
        .attachment_kind = .RAW,
        .attached_bytes = attached_bytes,
    });
}

pub fn encodeConnectionEventPayload(
    allocator: std.mem.Allocator,
    event: pb.ConnectionEvent.event_union,
) ![]u8 {
    return encodeClientDaemonPayload(allocator, .{ .connection_event = .{ .event = event } });
}

pub fn encodeMuxEnvelopePayload(
    allocator: std.mem.Allocator,
    message: pb.DaemonTunnelItem.MuxEnvelope,
) ![]u8 {
    return encodeDaemonTunnelPayload(allocator, .{ .mux_envelope = message });
}

pub fn clientRemoteOpenTerminal(open: pb.TerminalEmulatorItem.Open) pb.ClientRemoteOpen {
    return .{ .payload = .{ .terminal_emulator = open } };
}

pub fn clientRemoteOpenProxy(open: pb.ProxyStreamItem.Resume) pb.ClientRemoteOpen {
    return .{ .payload = .{ .proxy = open } };
}

pub fn clientRemoteEnvelopeOpen(request: pb.ClientRemoteOpen) pb.ClientRemoteEnvelope {
    return .{ .message = .{ .open = .{ .request = request } } };
}

pub fn clientRemoteEnvelopeOpenWithTransport(
    transport: pb.ClientDaemonItem.SshTransportAcquire,
    request: pb.ClientRemoteOpen,
) pb.ClientRemoteEnvelope {
    return .{ .message = .{ .open = .{
        .transport = transport,
        .request = request,
    } } };
}

pub fn clientRemoteEnvelopeOpenOk() pb.ClientRemoteEnvelope {
    return .{ .message = .{ .open_ok = .{} } };
}

pub fn clientRemoteEnvelopeContent() pb.ClientRemoteEnvelope {
    return .{ .message = .{ .content = .{} } };
}

pub fn clientRemoteEnvelopeEof() pb.ClientRemoteEnvelope {
    return .{ .message = .{ .eof = .{} } };
}

pub fn clientRemoteEnvelopeReset(code: []const u8, message: []const u8) pb.ClientRemoteEnvelope {
    return .{ .message = .{ .reset = .{
        .code = code,
        .message = message,
    } } };
}

pub fn terminalEmulatorItem(payload: TerminalEmulatorPayload) pb.TerminalEmulatorItem {
    return .{ .payload = payload };
}

pub fn proxyStreamItem(payload: ProxyStreamPayload) pb.ProxyStreamItem {
    return .{ .payload = payload };
}

pub fn proxyStreamDataItem(offset: u64) pb.ProxyStreamItem {
    return proxyStreamItem(.{ .data = .{
        .offset = offset,
    } });
}

pub fn proxyStreamAckItem(recv_next_byte: u64) pb.ProxyStreamItem {
    return proxyStreamItem(.{ .ack = .{
        .recv_next_byte = recv_next_byte,
    } });
}

pub fn muxEnvelopeOpen(
    client_stream_id: u64,
    request: pb.ClientRemoteOpen,
) pb.DaemonTunnelItem.MuxEnvelope {
    return muxEnvelope(client_stream_id, .{ .open = .{ .request = request } });
}

pub fn muxEnvelopeOpenOk(
    client_stream_id: u64,
) pb.DaemonTunnelItem.MuxEnvelope {
    return muxEnvelope(client_stream_id, .{ .open_ok = .{} });
}

pub fn muxEnvelopeContent(
    client_stream_id: u64,
) pb.DaemonTunnelItem.MuxEnvelope {
    return muxEnvelope(client_stream_id, .{ .content = .{} });
}

pub fn muxEnvelopeEof(
    client_stream_id: u64,
) pb.DaemonTunnelItem.MuxEnvelope {
    return muxEnvelope(client_stream_id, .{ .eof = .{} });
}

pub fn muxEnvelopeCapacity(
    client_stream_id: u64,
    available_bytes: u64,
) pb.DaemonTunnelItem.MuxEnvelope {
    return muxEnvelope(client_stream_id, .{ .capacity = .{ .available_bytes = available_bytes } });
}

pub fn clientRemoteItem(item: ClientRemotePayload) pb.ClientRemoteItem {
    return .{ .item = item };
}

pub fn muxEnvelope(
    client_stream_id: u64,
    message: MuxEnvelopeMessage,
) pb.DaemonTunnelItem.MuxEnvelope {
    return .{
        .client_stream_id = client_stream_id,
        .message = message,
    };
}

pub fn muxEnvelopeReset(
    client_stream_id: u64,
    code: []const u8,
    message: []const u8,
) pb.DaemonTunnelItem.MuxEnvelope {
    return muxEnvelope(client_stream_id, .{ .reset = .{
        .code = code,
        .message = message,
    } });
}

test "mux envelope builders keep opaque content separate from stream payloads" {
    const open = muxEnvelopeOpen(7, clientRemoteOpenProxy(.{
        .proxy_guid = "proxy",
        .proxy_host = "127.0.0.1",
        .proxy_port = 22,
    }));
    try std.testing.expectEqual(@as(u64, 7), open.client_stream_id);
    try std.testing.expect(open.message.? == .open);

    const content = muxEnvelopeContent(7);
    try std.testing.expect(content.message.? == .content);

    const eof = muxEnvelopeEof(7);
    try std.testing.expect(eof.message.? == .eof);

    const terminal_payload = clientRemoteItem(.{
        .terminal_emulator = terminalEmulatorItem(.{ .session_hangup_request = .{} }),
    });
    try std.testing.expect(terminal_payload.item.? == .terminal_emulator);
    try std.testing.expect(terminal_payload.item.?.terminal_emulator.payload.? == .session_hangup_request);

    const proxy_payload = clientRemoteItem(.{
        .proxy = proxyStreamDataItem(37),
    });
    try std.testing.expect(proxy_payload.item.? == .proxy);
    try std.testing.expectEqual(@as(u64, 37), proxy_payload.item.?.proxy.payload.?.data.offset);
}

pub fn encodeErrorPayload(allocator: std.mem.Allocator, info: ErrorInfo) ![]u8 {
    return frame.encodePayload(allocator, frame.hpb.Error{
        .code = info.code,
        .message = info.message,
    });
}

pub fn encodeTerminalEmulatorItemPayload(
    allocator: std.mem.Allocator,
    item: pb.TerminalEmulatorItem,
) ![]u8 {
    return encodeClientRemotePayload(allocator, .{ .terminal_emulator = item });
}

pub fn encodeProxyStreamItemPayload(
    allocator: std.mem.Allocator,
    item: pb.ProxyStreamItem,
) ![]u8 {
    return encodeClientRemotePayload(allocator, .{ .proxy = item });
}

pub fn decodeClientRemoteTerminalEmulatorItem(allocator: std.mem.Allocator, payload: []const u8) !pb.TerminalEmulatorItem {
    var stream_frame = try decodeClientRemoteItem(allocator, payload);
    return takeTerminalEmulatorItemFromClientRemoteItem(allocator, &stream_frame);
}

fn takeTerminalEmulatorItemFromClientRemoteItem(
    allocator: std.mem.Allocator,
    stream_frame: *pb.ClientRemoteItem,
) !pb.TerminalEmulatorItem {
    switch (stream_frame.item orelse {
        stream_frame.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .terminal_emulator => |terminal_emulator| {
            stream_frame.item = null;
            return terminal_emulator;
        },
        else => {
            stream_frame.deinit(allocator);
            return error.UnexpectedFrame;
        },
    }
}

pub fn decodeClientRemoteProxyStreamItem(allocator: std.mem.Allocator, payload: []const u8) !pb.ProxyStreamItem {
    var stream_frame = try decodeClientRemoteItem(allocator, payload);
    return takeProxyStreamItemFromClientRemoteItem(allocator, &stream_frame);
}

fn takeProxyStreamItemFromClientRemoteItem(
    allocator: std.mem.Allocator,
    stream_frame: *pb.ClientRemoteItem,
) !pb.ProxyStreamItem {
    switch (stream_frame.item orelse {
        stream_frame.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .proxy => |proxy| {
            stream_frame.item = null;
            return proxy;
        },
        else => {
            stream_frame.deinit(allocator);
            return error.UnexpectedFrame;
        },
    }
}

pub fn decodeClientRemoteItem(allocator: std.mem.Allocator, payload: []const u8) !pb.ClientRemoteItem {
    return frame.decodePayload(pb.ClientRemoteItem, allocator, payload);
}

pub fn decodeClientRemoteEnvelope(allocator: std.mem.Allocator, payload: []const u8) !pb.ClientRemoteEnvelope {
    return frame.decodePayload(pb.ClientRemoteEnvelope, allocator, payload);
}

pub const ClientRemoteContent = struct {
    item: pb.ClientRemoteItem,
    attached_bytes: []const u8 = &.{},
    owned_attached_bytes: ?[]u8 = null,

    pub fn deinit(self: *ClientRemoteContent, allocator: std.mem.Allocator) void {
        self.item.deinit(allocator);
        if (self.owned_attached_bytes) |bytes| allocator.free(bytes);
        self.* = undefined;
    }
};

fn decodeClientRemoteContentAttachment(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !frame.OwnedFrame {
    if (owned_frame.attachment_kind != .FRAME) return error.UnexpectedFrame;
    if (owned_frame.attached_bytes.len == 0) return error.UnexpectedFrame;
    var nested = try frame.decodeFrameBytesAlloc(allocator, owned_frame.attached_bytes);
    errdefer nested.deinit(allocator);
    if (nested.message_type != .client_remote_item) return error.UnexpectedFrame;
    if (nested.attachment_kind != .RAW) return error.UnexpectedFrame;
    if (nested.fd != null) return error.UnexpectedFrame;
    return nested;
}

pub fn decodeClientRemoteContent(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !ClientRemoteContent {
    switch (owned_frame.message_type) {
        .client_remote_item => {
            if (owned_frame.attachment_kind != .RAW) return error.UnexpectedFrame;
            if (owned_frame.fd != null) return error.UnexpectedFrame;
            return .{
                .item = try decodeClientRemoteItem(allocator, owned_frame.payload),
                .attached_bytes = owned_frame.attached_bytes,
            };
        },
        .client_remote => {
            var envelope = try decodeClientRemoteEnvelope(allocator, owned_frame.payload);
            defer envelope.deinit(allocator);
            switch (envelope.message orelse return error.UnexpectedFrame) {
                .content => {},
                else => return error.UnexpectedFrame,
            }

            var nested = try decodeClientRemoteContentAttachment(allocator, owned_frame);
            defer nested.deinit(allocator);
            var item = try decodeClientRemoteItem(allocator, nested.payload);
            errdefer item.deinit(allocator);
            const attached_bytes = nested.attached_bytes;
            nested.attached_bytes = &.{};
            return .{
                .item = item,
                .attached_bytes = attached_bytes,
                .owned_attached_bytes = attached_bytes,
            };
        },
        else => return error.UnexpectedFrame,
    }
}

pub fn encodeClientRemoteContentFrame(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) ![]u8 {
    switch (owned_frame.message_type) {
        .client_remote_item => {
            if (owned_frame.attachment_kind != .RAW) return error.UnexpectedFrame;
            if (owned_frame.fd != null) return error.UnexpectedFrame;
            return frame.encodeFrameWithAttachment(allocator, .{
                .message_type = .client_remote_item,
                .payload = owned_frame.payload,
                .attachment_kind = .RAW,
                .attached_bytes = owned_frame.attached_bytes,
            });
        },
        .client_remote => {
            var envelope = try decodeClientRemoteEnvelope(allocator, owned_frame.payload);
            defer envelope.deinit(allocator);
            switch (envelope.message orelse return error.UnexpectedFrame) {
                .content => {},
                else => return error.UnexpectedFrame,
            }
            if (owned_frame.attachment_kind != .FRAME) return error.UnexpectedFrame;
            if (owned_frame.attached_bytes.len == 0) return error.UnexpectedFrame;
            if (owned_frame.fd != null) return error.UnexpectedFrame;
            return allocator.dupe(u8, owned_frame.attached_bytes);
        },
        else => return error.UnexpectedFrame,
    }
}

pub fn decodeClientRemoteContentItem(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !pb.ClientRemoteItem {
    var content = try decodeClientRemoteContent(allocator, owned_frame);
    if (content.owned_attached_bytes) |bytes| allocator.free(bytes);
    content.owned_attached_bytes = null;
    content.attached_bytes = &.{};
    return content.item;
}

pub fn decodeClientRemoteTerminalEmulatorItemFrame(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !pb.TerminalEmulatorItem {
    var stream_frame = try decodeClientRemoteContentItem(allocator, owned_frame);
    return takeTerminalEmulatorItemFromClientRemoteItem(allocator, &stream_frame);
}

pub fn decodeClientRemoteProxyStreamItemFrame(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !pb.ProxyStreamItem {
    var stream_frame = try decodeClientRemoteContentItem(allocator, owned_frame);
    return takeProxyStreamItemFromClientRemoteItem(allocator, &stream_frame);
}

pub fn decodeDaemonMuxEnvelope(allocator: std.mem.Allocator, payload: []const u8) !pb.DaemonTunnelItem.MuxEnvelope {
    var item = try frame.decodePayload(pb.DaemonTunnelItem, allocator, payload);
    switch (item.payload orelse {
        item.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .mux_envelope => |mux| {
            item.payload = null;
            return mux;
        },
        else => {
            item.deinit(allocator);
            return error.UnexpectedFrame;
        },
    }
}

pub fn decodeMuxEnvelopeContent(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !ClientRemoteContent {
    if (owned_frame.message_type != .daemon_tunnel) return error.UnexpectedFrame;
    var mux = try decodeDaemonMuxEnvelope(allocator, owned_frame.payload);
    defer mux.deinit(allocator);
    switch (mux.message orelse return error.UnexpectedFrame) {
        .content => {},
        else => return error.UnexpectedFrame,
    }

    var nested = try decodeClientRemoteContentAttachment(allocator, owned_frame);
    defer nested.deinit(allocator);
    var item = try decodeClientRemoteItem(allocator, nested.payload);
    errdefer item.deinit(allocator);
    const attached_bytes = nested.attached_bytes;
    nested.attached_bytes = &.{};
    return .{
        .item = item,
        .attached_bytes = attached_bytes,
        .owned_attached_bytes = attached_bytes,
    };
}

pub fn decodeMuxEnvelopeContentItem(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !pb.ClientRemoteItem {
    var content = try decodeMuxEnvelopeContent(allocator, owned_frame);
    if (content.owned_attached_bytes) |bytes| allocator.free(bytes);
    content.owned_attached_bytes = null;
    content.attached_bytes = &.{};
    return content.item;
}

pub fn decodeClientDaemonLogEntry(allocator: std.mem.Allocator, payload: []const u8) !pb.ClientDaemonItem.DaemonLogEntry {
    var item = try frame.decodePayload(pb.ClientDaemonItem, allocator, payload);
    switch (item.payload orelse {
        item.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .log_entry => |entry| {
            item.payload = null;
            return entry;
        },
        else => {
            item.deinit(allocator);
            return error.UnexpectedFrame;
        },
    }
}

test "remote process started preserves stream id and cleanup identity" {
    const payload = try frame.encodePayload(std.testing.allocator, pb.DaemonTunnelItem{
        .payload = .{ .remote_process_started = .{
            .stream_id = 9,
            .process = .{
                .pid = 1234,
                .start_time = "opaque-start",
                .daemon_socket_path = "/tmp/sessh/sesshd.sock",
                .guid = "s-550e8400-e29b-41d4-a716-446655440000",
            },
        } },
    });
    defer std.testing.allocator.free(payload);

    var item = try frame.decodePayload(pb.DaemonTunnelItem, std.testing.allocator, payload);
    defer item.deinit(std.testing.allocator);
    const item_payload = item.payload orelse return error.MissingDaemonTunnelPayload;
    switch (item_payload) {
        .remote_process_started => |started| {
            try std.testing.expectEqual(@as(u64, 9), started.stream_id);
            const process = started.process orelse return error.MissingRemoteProcessIdentity;
            try std.testing.expectEqual(@as(u64, 1234), process.pid);
            try std.testing.expectEqualStrings("opaque-start", process.start_time);
            try std.testing.expectEqualStrings("/tmp/sessh/sesshd.sock", process.daemon_socket_path);
            try std.testing.expectEqualStrings("s-550e8400-e29b-41d4-a716-446655440000", process.guid);
        },
        else => return error.UnexpectedDaemonTunnelPayload,
    }
}

test "session ended exit status is optional" {
    const payload = try frame.encodePayload(std.testing.allocator, pb.TerminalEmulatorItem.SessionEnded{
        .reason = .REASON_KILLED_BY_REQUEST,
        .ended_at_unix_ms = 42,
    });
    defer std.testing.allocator.free(payload);

    var decoded = try frame.decodePayload(pb.TerminalEmulatorItem.SessionEnded, std.testing.allocator, payload);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(pb.TerminalEmulatorItem.SessionEnded.Reason.REASON_KILLED_BY_REQUEST, decoded.reason);
    try std.testing.expectEqual(@as(?pb.TerminalEmulatorItem.SessionEnded.ExitStatus, null), decoded.exit_status);
    try std.testing.expectEqual(@as(?u64, 42), decoded.ended_at_unix_ms);
}
