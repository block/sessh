// Shared mux helpers for daemon-to-daemon tunnels. One SSH connection carries
// many independent client-originated streams, each identified by
// `MuxEnvelope.client_stream_id`; daemon/tunnel.zig owns the per-stream
// handler state.
const std = @import("std");

const protocol = @import("../protocol/mod.zig");

const pb = protocol.pb;

pub const first_stream_id: u64 = 1;

/// Allocates stream ids for one side of a mux tunnel.
///
/// Zero is skipped because protobuf defaults make it too easy to confuse with
/// "not set" in logs and validation.
pub const StreamIdAllocator = struct {
    next: u64 = first_stream_id,

    pub fn take(self: *StreamIdAllocator) u64 {
        const id = self.next;
        self.next +%= 1;
        if (self.next == 0) self.next = first_stream_id;
        return id;
    }
};

pub fn encodeDaemonTunnelPayload(
    allocator: std.mem.Allocator,
    payload: protocol.DaemonTunnelPayload,
) ![]u8 {
    return protocol.encodeDaemonTunnelPayload(allocator, payload);
}

pub fn encodeMuxEnvelopeFrameBytes(
    allocator: std.mem.Allocator,
    mux_frame: pb.DaemonTunnelItem.MuxEnvelope,
) ![]u8 {
    const payload = try protocol.encodeMuxEnvelopePayload(allocator, mux_frame);
    defer allocator.free(payload);
    return protocol.encodeFrame(allocator, .daemon_tunnel, payload);
}

pub fn encodeMuxEnvelopePayload(
    allocator: std.mem.Allocator,
    mux_frame: pb.DaemonTunnelItem.MuxEnvelope,
) ![]u8 {
    return encodeDaemonTunnelPayload(allocator, .{ .mux_envelope = mux_frame });
}

pub fn encodeMuxEnvelopeContentFrameBytes(
    allocator: std.mem.Allocator,
    stream_id: u64,
    stream: pb.ClientRemoteStream,
) ![]u8 {
    const envelope_payload = try protocol.encodeMuxEnvelopePayload(allocator, protocol.muxEnvelopeContent(stream_id));
    defer allocator.free(envelope_payload);
    const attached = try protocol.encodeClientRemoteStreamFramePayload(allocator, stream);
    defer allocator.free(attached);
    return protocol.encodeFrameWithAttachedKindAndBytes(allocator, .{
        .message_type = .daemon_tunnel,
        .payload = envelope_payload,
        .attached_bytes = attached,
    });
}

// Encodes a mux-layer open carrying the terminal/proxy typed open request.
pub fn encodeMuxEnvelopeOpenFrameBytes(
    allocator: std.mem.Allocator,
    stream_id: u64,
    request: pb.ClientRemoteOpen,
) ![]u8 {
    return encodeMuxEnvelopeFrameBytes(allocator, protocol.muxEnvelopeOpen(stream_id, request));
}

pub fn encodeAckFrameBytes(
    allocator: std.mem.Allocator,
    stream_id: u64,
    recv_next_index: u64,
) ![]u8 {
    return encodeMuxEnvelopeContentFrameBytes(allocator, stream_id, protocol.clientRemoteStreamAckFrame(recv_next_index));
}

pub fn encodeOpenOkPayload(
    allocator: std.mem.Allocator,
    stream_id: u64,
) ![]u8 {
    return encodeMuxEnvelopePayload(allocator, protocol.muxEnvelopeOpenOk(stream_id));
}

test "stream id allocator starts at one and advances" {
    var allocator = StreamIdAllocator{};
    try std.testing.expectEqual(@as(u64, 1), allocator.take());
    try std.testing.expectEqual(@as(u64, 2), allocator.take());
}
