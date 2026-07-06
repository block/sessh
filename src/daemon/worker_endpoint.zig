const std = @import("std");
const c = std.c;

const dispatcher = @import("../core/dispatcher.zig");
const protocol = @import("../protocol/mod.zig");
const frame_sink_writer = @import("../protocol/frame_sink_writer.zig");
const dispatch_io = @import("../core/dispatch_io.zig");

pub const Endpoint = struct {
    fd: c.fd_t = -1,
    source: dispatcher.FrameSource = dispatcher.FrameSource.uninitialized(),
    sink: dispatcher.FrameSink = dispatcher.FrameSink.uninitialized(),

    pub fn active(self: *const Endpoint) bool {
        return self.fd >= 0;
    }

    pub fn close(self: *Endpoint) void {
        self.source.deinit();
        self.sink.deinit();
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
        }
    }

    pub fn takeFd(self: *Endpoint) c.fd_t {
        self.source.deinit();
        self.sink.deinit();
        const fd = self.fd;
        self.fd = -1;
        return fd;
    }

    pub fn closeRead(self: *Endpoint) void {
        self.source.deinit();
    }

    pub fn initIo(
        self: *Endpoint,
        daemon_dispatcher: *dispatcher.Dispatcher,
        allocator: std.mem.Allocator,
    ) !void {
        if (self.source.isInitialized() or self.sink.isInitialized()) return;
        self.source = try daemon_dispatcher.frameSource(self.fd);
        self.sink = try daemon_dispatcher.frameSink(.{ .allocator = allocator, .fd = self.fd });
    }

    pub fn drainWrites(self: *Endpoint) !dispatch_io.SinkWriteStatus {
        if (!self.sink.isInitialized()) return .drained;
        return self.sink.writeReady();
    }

    pub fn readFrame(self: *Endpoint) !protocol.OwnedFrame {
        if (!self.source.isInitialized()) return error.WorkerEndpointReaderMissing;
        return self.source.readFrame();
    }

    pub fn eof(self: *Endpoint) bool {
        return self.source.eof();
    }

    pub fn writeFrame(self: *Endpoint, message_type: protocol.MessageType, payload: []const u8) !void {
        if (!self.sink.isInitialized()) return error.WorkerEndpointWriterMissing;
        try self.sink.writeFrame(message_type, payload);
    }

    pub fn writeMuxEnvelope(self: *Endpoint, message: protocol.pb.DaemonTunnelItem.MuxEnvelope) !void {
        if (!self.sink.isInitialized()) return error.WorkerEndpointWriterMissing;
        try frame_sink_writer.writeMuxEnvelope(self.sink, message);
    }

    pub fn writeClientRemoteItem(self: *Endpoint, stream: protocol.pb.ClientRemoteItem) !void {
        if (!self.sink.isInitialized()) return error.WorkerEndpointWriterMissing;
        try frame_sink_writer.writeClientRemoteItem(self.sink, stream);
    }

    pub fn writeClientRemoteItemWithRawBytes(
        self: *Endpoint,
        stream: protocol.pb.ClientRemoteItem,
        attached_bytes: []const u8,
    ) !void {
        if (!self.sink.isInitialized()) return error.WorkerEndpointWriterMissing;
        try frame_sink_writer.writeClientRemoteItemWithRawBytes(self.sink, stream, attached_bytes);
    }

    pub fn writeEncodedFrameBytes(self: *Endpoint, encoded_frame: []const u8) !void {
        if (!self.sink.isInitialized()) return error.WorkerEndpointWriterMissing;
        try self.sink.writeEncodedFrameBytes(encoded_frame);
    }

    pub fn writeClientRemoteEnvelope(self: *Endpoint, message: protocol.pb.ClientRemoteEnvelope) !void {
        if (!self.sink.isInitialized()) return error.WorkerEndpointWriterMissing;
        try frame_sink_writer.writeClientRemoteEnvelope(self.sink, message);
    }

    pub fn writeDaemonTunnelPayload(self: *Endpoint, payload: protocol.DaemonTunnelPayload) !void {
        if (!self.sink.isInitialized()) return error.WorkerEndpointWriterMissing;
        try frame_sink_writer.writeDaemonTunnelPayload(self.sink, payload);
    }
};
