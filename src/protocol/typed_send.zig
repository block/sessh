// Type-focused helpers for building protobuf frame payloads. Common message
// construction lives at the protocol boundary, including nested `oneof`
// envelopes used by many callers.
const std = @import("std");

const frame = @import("frame.zig");

pub const pb = @import("../proto/sessh/protocol/v1.pb.zig");

pub const ClientDaemonPayload = pb.ClientDaemonItem.payload_union;
pub const ClientRemoteEnvelopeMessage = pb.ClientRemoteEnvelope.message_union;
pub const ClientRemotePayload = pb.ClientRemoteItem.Payload.item_union;
pub const ClientRemoteItemMessage = pb.ClientRemoteItem.message_union;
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
    hint: []const u8 = "",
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
    return encodeClientRemoteItemPayload(allocator, clientRemoteItemPayload(0, payload));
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

pub fn clientRemoteOpenProxy(open: pb.ProxyStreamItem.Open) pb.ClientRemoteOpen {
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

pub fn proxyStreamDataItem(offset: u64, chunk: []const u8) pb.ProxyStreamItem {
    return proxyStreamItem(.{ .data = .{
        .offset = offset,
        .chunk = chunk,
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

pub fn muxEnvelopeWindowUpdate(
    client_stream_id: u64,
    credit_bytes: u64,
) pb.DaemonTunnelItem.MuxEnvelope {
    return muxEnvelope(client_stream_id, .{ .window_update = .{ .credit_bytes = credit_bytes } });
}

pub fn clientRemoteItem(message: ClientRemoteItemMessage) pb.ClientRemoteItem {
    return .{ .message = message };
}

pub fn clientRemoteItemResume(recv_next_index: u64) pb.ClientRemoteItem {
    return clientRemoteItem(.{ .@"resume" = .{ .recv_next_index = recv_next_index } });
}

pub fn clientRemoteItemResumeOk(recv_next_index: u64) pb.ClientRemoteItem {
    return clientRemoteItem(.{ .resume_ok = .{ .recv_next_index = recv_next_index } });
}

pub fn clientRemoteItemAck(recv_next_index: u64) pb.ClientRemoteItem {
    return clientRemoteItem(.{ .ack = .{ .recv_next_index = recv_next_index } });
}

pub fn clientRemoteItemPayload(
    index: u64,
    item: ClientRemotePayload,
) pb.ClientRemoteItem {
    return clientRemoteItem(.{ .payload = .{
        .index = index,
        .item = item,
    } });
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

pub fn terminalMuxPayloadItem(
    stream_id: u64,
    index: u64,
    item: pb.TerminalEmulatorItem,
) pb.ClientRemoteItem {
    _ = stream_id;
    return clientRemoteItemPayload(index, .{ .terminal_emulator = item });
}

pub fn terminalMuxPayloadFromPayload(
    stream_id: u64,
    index: u64,
    payload: TerminalEmulatorPayload,
) pb.ClientRemoteItem {
    return terminalMuxPayloadItem(stream_id, index, terminalEmulatorItem(payload));
}

pub fn proxyMuxPayloadItem(
    stream_id: u64,
    index: u64,
    item: pb.ProxyStreamItem,
) pb.ClientRemoteItem {
    _ = stream_id;
    return clientRemoteItemPayload(index, .{ .proxy = item });
}

pub fn proxyMuxPayloadFromPayload(
    stream_id: u64,
    index: u64,
    payload: ProxyStreamPayload,
) pb.ClientRemoteItem {
    return proxyMuxPayloadItem(stream_id, index, proxyStreamItem(payload));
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

    const ack = clientRemoteItemAck(19);
    try std.testing.expectEqual(@as(u64, 19), ack.message.?.ack.recv_next_index);

    const eof = muxEnvelopeEof(7);
    try std.testing.expect(eof.message.? == .eof);

    const terminal_payload = terminalMuxPayloadFromPayload(7, 29, .{ .session_hangup_request = .{} });
    const payload = terminal_payload.message.?.payload;
    try std.testing.expectEqual(@as(u64, 29), payload.index);
    try std.testing.expect(payload.item.? == .terminal_emulator);
    try std.testing.expect(payload.item.?.terminal_emulator.payload.? == .session_hangup_request);

    const proxy_payload = proxyMuxPayloadItem(8, 31, proxyStreamDataItem(37, "hello"));
    const proxy = proxy_payload.message.?.payload;
    try std.testing.expectEqual(@as(u64, 31), proxy.index);
    try std.testing.expect(proxy.item.? == .proxy);
    try std.testing.expectEqual(@as(u64, 37), proxy.item.?.proxy.payload.?.data.offset);
    try std.testing.expectEqualStrings("hello", proxy.item.?.proxy.payload.?.data.chunk);
}

pub fn encodeErrorPayload(allocator: std.mem.Allocator, info: ErrorInfo) ![]u8 {
    return frame.encodePayload(allocator, frame.hpb.Error{
        .code = info.code,
        .message = info.message,
        .hint = info.hint,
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
    switch (stream_frame.message orelse {
        stream_frame.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .payload => |stream_payload| {
            switch (stream_payload.item orelse {
                stream_frame.deinit(allocator);
                return error.UnexpectedFrame;
            }) {
                .terminal_emulator => |terminal_emulator| {
                    stream_frame.message.?.payload.item = null;
                    return terminal_emulator;
                },
                else => {
                    stream_frame.deinit(allocator);
                    return error.UnexpectedFrame;
                },
            }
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
    switch (stream_frame.message orelse {
        stream_frame.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .payload => |stream_payload| {
            switch (stream_payload.item orelse {
                stream_frame.deinit(allocator);
                return error.UnexpectedFrame;
            }) {
                .proxy => |proxy| {
                    stream_frame.message.?.payload.item = null;
                    return proxy;
                },
                else => {
                    stream_frame.deinit(allocator);
                    return error.UnexpectedFrame;
                },
            }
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

pub fn decodeClientRemoteContentItem(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !pb.ClientRemoteItem {
    if (owned_frame.message_type != .client_remote) return error.UnexpectedFrame;
    var envelope = try decodeClientRemoteEnvelope(allocator, owned_frame.payload);
    defer envelope.deinit(allocator);
    switch (envelope.message orelse return error.UnexpectedFrame) {
        .content => return decodeClientRemoteItem(allocator, owned_frame.attached_bytes),
        else => return error.UnexpectedFrame,
    }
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

pub fn decodeMuxEnvelopeContentItem(
    allocator: std.mem.Allocator,
    owned_frame: *const frame.OwnedFrame,
) !pb.ClientRemoteItem {
    if (owned_frame.message_type != .daemon_tunnel) return error.UnexpectedFrame;
    var mux = try decodeDaemonMuxEnvelope(allocator, owned_frame.payload);
    defer mux.deinit(allocator);
    switch (mux.message orelse return error.UnexpectedFrame) {
        .content => return decodeClientRemoteItem(allocator, owned_frame.attached_bytes),
        else => return error.UnexpectedFrame,
    }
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
