// Type-focused helpers for building protobuf frame payloads. Common message
// construction lives at the protocol boundary, including nested `oneof`
// envelopes used by many callers.
const std = @import("std");

const frame = @import("frame.zig");

pub const pb = @import("../proto/sessh/protocol/v1.pb.zig");

pub const ClientDaemonPayload = pb.ClientDaemonItem.payload_union;
pub const ClientRemotePayload = pb.ClientRemoteItem.payload_union;
pub const ClientRemoteStreamMessage = pb.ClientRemoteStreamFrame.message_union;
pub const DaemonTunnelPayload = pb.DaemonTunnelItem.payload_union;
pub const MuxStreamMessage = pb.ClientRemoteStreamFrame.message_union;
pub const MuxStreamPayloadItem = pb.ClientRemoteItem.payload_union;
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
    return encodeClientRemoteStreamFramePayload(
        allocator,
        clientRemoteStreamPayloadFrame(0, .{ .payload = payload }),
    );
}

pub fn encodeClientRemoteStreamFramePayload(
    allocator: std.mem.Allocator,
    message: pb.ClientRemoteStreamFrame,
) ![]u8 {
    return frame.encodePayload(allocator, message);
}

pub fn encodeConnectionEventPayload(
    allocator: std.mem.Allocator,
    event: pb.ConnectionEvent.event_union,
) ![]u8 {
    return encodeClientDaemonPayload(allocator, .{ .connection_event = .{ .event = event } });
}

pub fn encodeMuxStreamFramePayload(
    allocator: std.mem.Allocator,
    message: pb.DaemonTunnelItem.MuxStreamFrame,
) ![]u8 {
    return encodeDaemonTunnelPayload(allocator, .{ .mux_stream = message });
}

pub fn terminalEmulatorItem(payload: TerminalEmulatorPayload) pb.TerminalEmulatorItem {
    return .{ .payload = payload };
}

pub fn proxyStreamItem(payload: ProxyStreamPayload) pb.ProxyStreamItem {
    return .{ .payload = payload };
}

pub fn muxStreamOpenFrame(
    client_stream_id: u64,
    recv_next_index: u64,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamOpenMessageFrame(client_stream_id, .{ .recv_next_index = recv_next_index });
}

pub fn muxStreamOpenMessageFrame(
    client_stream_id: u64,
    open: pb.ClientRemoteStreamFrame.Open,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamFrame(client_stream_id, clientRemoteStreamFrame(.{ .open = open }));
}

pub fn muxStreamOpenOkFrame(
    client_stream_id: u64,
    recv_next_index: u64,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamFrame(client_stream_id, clientRemoteStreamOpenOkFrame(recv_next_index));
}

pub fn muxStreamAckFrame(
    client_stream_id: u64,
    recv_next_index: u64,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamFrame(client_stream_id, clientRemoteStreamAckFrame(recv_next_index));
}

pub fn muxStreamEofFrame(
    client_stream_id: u64,
    final_index: u64,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamFrame(client_stream_id, clientRemoteStreamEofFrame(final_index));
}

pub fn muxStreamPayloadFrame(
    client_stream_id: u64,
    index: u64,
    item: MuxStreamPayloadItem,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamFrame(client_stream_id, clientRemoteStreamPayloadFrame(index, .{ .payload = item }));
}

pub fn clientRemoteStreamFrame(message: ClientRemoteStreamMessage) pb.ClientRemoteStreamFrame {
    return .{ .message = message };
}

pub fn clientRemoteStreamOpenFrame(recv_next_index: u64) pb.ClientRemoteStreamFrame {
    return clientRemoteStreamFrame(.{ .open = .{ .recv_next_index = recv_next_index } });
}

pub fn clientRemoteStreamOpenOkFrame(recv_next_index: u64) pb.ClientRemoteStreamFrame {
    return clientRemoteStreamFrame(.{ .open_ok = .{ .recv_next_index = recv_next_index } });
}

pub fn clientRemoteStreamAckFrame(recv_next_index: u64) pb.ClientRemoteStreamFrame {
    return clientRemoteStreamFrame(.{ .ack = .{ .recv_next_index = recv_next_index } });
}

pub fn clientRemoteStreamEofFrame(final_index: u64) pb.ClientRemoteStreamFrame {
    return clientRemoteStreamFrame(.{ .eof = .{ .final_index = final_index } });
}

pub fn clientRemoteStreamPayloadFrame(
    index: u64,
    item: pb.ClientRemoteItem,
) pb.ClientRemoteStreamFrame {
    return clientRemoteStreamFrame(.{ .payload = .{
        .index = index,
        .item = item,
    } });
}

pub fn clientRemoteStreamResetFrame(
    code: []const u8,
    message: []const u8,
) pb.ClientRemoteStreamFrame {
    return clientRemoteStreamFrame(.{ .reset = .{
        .code = code,
        .message = message,
    } });
}

pub fn muxStreamFrame(
    client_stream_id: u64,
    stream_frame: pb.ClientRemoteStreamFrame,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return .{
        .client_stream_id = client_stream_id,
        .frame = stream_frame,
    };
}

pub fn terminalMuxPayloadFrame(
    stream_id: u64,
    index: u64,
    item: pb.TerminalEmulatorItem,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamPayloadFrame(stream_id, index, .{ .terminal_emulator = item });
}

pub fn terminalMuxPayloadFromPayloadFrame(
    stream_id: u64,
    index: u64,
    payload: TerminalEmulatorPayload,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return terminalMuxPayloadFrame(stream_id, index, terminalEmulatorItem(payload));
}

pub fn proxyMuxPayloadFrame(
    stream_id: u64,
    index: u64,
    item: pb.ProxyStreamItem,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamPayloadFrame(stream_id, index, .{ .proxy = item });
}

pub fn proxyMuxPayloadFromPayloadFrame(
    stream_id: u64,
    index: u64,
    payload: ProxyStreamPayload,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return proxyMuxPayloadFrame(stream_id, index, proxyStreamItem(payload));
}

pub fn muxStreamResetFrame(
    client_stream_id: u64,
    code: []const u8,
    message: []const u8,
) pb.DaemonTunnelItem.MuxStreamFrame {
    return muxStreamFrame(client_stream_id, clientRemoteStreamResetFrame(code, message));
}

test "mux stream builders keep envelope and typed payload fields in one place" {
    const open = muxStreamOpenFrame(7, 11);
    try std.testing.expectEqual(@as(u64, 7), open.client_stream_id);
    try std.testing.expectEqual(@as(u64, 11), open.frame.?.message.?.open.recv_next_index);

    const ack = muxStreamAckFrame(7, 19);
    try std.testing.expectEqual(@as(u64, 19), ack.frame.?.message.?.ack.recv_next_index);

    const eof = muxStreamEofFrame(7, 23);
    try std.testing.expectEqual(@as(u64, 23), eof.frame.?.message.?.eof.final_index);

    const terminal_payload = terminalMuxPayloadFromPayloadFrame(7, 29, .{ .session_hangup_request = .{} });
    const payload = terminal_payload.frame.?.message.?.payload;
    try std.testing.expectEqual(@as(u64, 29), payload.index);
    try std.testing.expect(payload.item.?.payload.? == .terminal_emulator);
    try std.testing.expect(payload.item.?.payload.?.terminal_emulator.payload.? == .session_hangup_request);

    const proxy_payload = proxyMuxPayloadFromPayloadFrame(8, 31, .{ .data = "hello" });
    const proxy = proxy_payload.frame.?.message.?.payload;
    try std.testing.expectEqual(@as(u64, 31), proxy.index);
    try std.testing.expect(proxy.item.?.payload.? == .proxy);
    try std.testing.expectEqualStrings("hello", proxy.item.?.payload.?.proxy.payload.?.data);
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
    var stream_frame = try decodeClientRemoteStreamFrame(allocator, payload);
    switch (stream_frame.message orelse {
        stream_frame.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .payload => |stream_payload| {
            const item = stream_payload.item orelse {
                stream_frame.deinit(allocator);
                return error.UnexpectedFrame;
            };
            switch (item.payload orelse {
                stream_frame.deinit(allocator);
                return error.UnexpectedFrame;
            }) {
                .terminal_emulator => |terminal_emulator| {
                    stream_frame.message.?.payload.item.?.payload = null;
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
    var stream_frame = try decodeClientRemoteStreamFrame(allocator, payload);
    switch (stream_frame.message orelse {
        stream_frame.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .payload => |stream_payload| {
            const item = stream_payload.item orelse {
                stream_frame.deinit(allocator);
                return error.UnexpectedFrame;
            };
            switch (item.payload orelse {
                stream_frame.deinit(allocator);
                return error.UnexpectedFrame;
            }) {
                .proxy => |proxy| {
                    stream_frame.message.?.payload.item.?.payload = null;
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

pub fn decodeClientRemoteStreamFrame(allocator: std.mem.Allocator, payload: []const u8) !pb.ClientRemoteStreamFrame {
    return frame.decodePayload(pb.ClientRemoteStreamFrame, allocator, payload);
}

pub fn decodeDaemonMuxStreamFrame(allocator: std.mem.Allocator, payload: []const u8) !pb.DaemonTunnelItem.MuxStreamFrame {
    var item = try frame.decodePayload(pb.DaemonTunnelItem, allocator, payload);
    switch (item.payload orelse {
        item.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .mux_stream => |mux| {
            item.payload = null;
            return mux;
        },
        else => {
            item.deinit(allocator);
            return error.UnexpectedFrame;
        },
    }
}

pub fn decodeClientDaemonSshTransportAcquire(allocator: std.mem.Allocator, payload: []const u8) !pb.ClientDaemonItem.SshTransportAcquire {
    var item = try frame.decodePayload(pb.ClientDaemonItem, allocator, payload);
    switch (item.payload orelse {
        item.deinit(allocator);
        return error.UnexpectedFrame;
    }) {
        .ssh_transport_acquire => |open| {
            item.payload = null;
            return open;
        },
        else => {
            item.deinit(allocator);
            return error.UnexpectedFrame;
        },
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
