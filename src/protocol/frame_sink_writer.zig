// Helpers for writing typed sessh protocol messages to dispatcher FrameSink
// handles. The dispatcher sink itself only knows how to queue generic frames;
// role code opts into these helpers when it wants protocol-specific encoding.
const dispatcher = @import("../core/dispatcher.zig");
const protocol = @import("mod.zig");

pub fn writeDaemonTunnelPayload(
    sink: dispatcher.FrameSink,
    payload: protocol.DaemonTunnelPayload,
) !void {
    const allocator = sink.allocator();
    const encoded = try protocol.encodeDaemonTunnelPayload(allocator, payload);
    defer allocator.free(encoded);
    try sink.writeFrame(.daemon_tunnel, encoded);
}

pub fn writeClientRemotePayload(
    sink: dispatcher.FrameSink,
    payload: protocol.ClientRemotePayload,
) !void {
    try writeClientRemoteItem(sink, protocol.clientRemoteItem(payload));
}

pub fn writeClientRemoteItem(
    sink: dispatcher.FrameSink,
    item: protocol.pb.ClientRemoteItem,
) !void {
    try writeClientRemoteItemWithRawBytes(sink, item, &.{});
}

pub fn writeClientRemoteItemWithRawBytes(
    sink: dispatcher.FrameSink,
    item: protocol.pb.ClientRemoteItem,
    attached_bytes: []const u8,
) !void {
    const allocator = sink.allocator();
    const payload = try protocol.encodeClientRemoteItemPayload(allocator, item);
    defer allocator.free(payload);
    if (attached_bytes.len == 0) {
        try sink.writeFrame(.client_remote_item, payload);
    } else {
        try sink.writeFrameWithAttachment(.client_remote_item, payload, .RAW, attached_bytes);
    }
}

pub fn writeClientRemoteProxyData(
    sink: dispatcher.FrameSink,
    offset: u64,
    bytes: []const u8,
) !void {
    try writeClientRemoteItemWithRawBytes(
        sink,
        protocol.clientRemoteItem(.{ .proxy = protocol.proxyStreamDataItem(offset) }),
        bytes,
    );
}

pub fn writeClientRemoteEnvelope(
    sink: dispatcher.FrameSink,
    message: protocol.pb.ClientRemoteEnvelope,
) !void {
    const allocator = sink.allocator();
    const payload = try protocol.encodeClientRemoteEnvelopePayload(allocator, message);
    defer allocator.free(payload);
    try sink.writeFrame(.client_remote, payload);
}

pub fn writeTerminalEmulatorPayload(
    sink: dispatcher.FrameSink,
    payload: protocol.TerminalEmulatorPayload,
) !void {
    try writeClientRemotePayload(sink, .{ .terminal_emulator = .{ .payload = payload } });
}

pub fn writeProtocolError(sink: dispatcher.FrameSink, message: []const u8) !void {
    const allocator = sink.allocator();
    const payload = try protocol.encodeErrorPayload(allocator, .{
        .code = "PROTOCOL_ERROR",
        .message = message,
    });
    defer allocator.free(payload);
    try sink.writeFrame(.error_message, payload);
}

pub fn writeMuxEnvelope(
    sink: dispatcher.FrameSink,
    message: protocol.pb.DaemonTunnelItem.MuxEnvelope,
) !void {
    try writeDaemonTunnelPayload(sink, .{ .mux_envelope = message });
}

pub fn writeMuxEnvelopeContentFrame(
    sink: dispatcher.FrameSink,
    client_stream_id: u64,
    content_frame: []const u8,
) !void {
    const allocator = sink.allocator();
    const envelope = protocol.muxEnvelopeContent(client_stream_id);
    const payload = try protocol.encodeMuxEnvelopePayload(allocator, envelope);
    defer allocator.free(payload);
    try sink.writeFrameWithAttachment(.daemon_tunnel, payload, .FRAME, content_frame);
}
