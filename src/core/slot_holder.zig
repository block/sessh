const std = @import("std");

/// Reusable slot storage with stale-handle detection.
///
/// Dispatcher sources/sinks need stable handles because tasks store references
/// while the owning fd can be cancelled and a later fd may reuse the same slot.
/// Each slot carries a generation counter; releasing a handle increments that
/// generation, so old handles become harmlessly stale instead of accidentally
/// mutating a newly-created source or sink. Slots can be reused for different
/// variants of the same tagged storage union. Handles are typed by the union tag
/// they were created for, so e.g. a byte-source wrapper cannot hold a frame-source
/// handle without a compile-time type mismatch.
pub fn SlotHolder(comptime T: type) type {
    return struct {
        const Self = @This();
        const Kind = std.meta.Tag(T);

        pub fn Handle(comptime kind: Kind) type {
            return struct {
                holder: *Self,
                index: usize,
                generation: u64,

                pub fn get(self: @This()) ?*std.meta.TagPayload(T, kind) {
                    const slot = self.holder.slotForHandle(self.index, self.generation) orelse return null;
                    if (std.meta.activeTag(slot.value) != kind) @panic("slot handle kind mismatch");
                    return &@field(slot.value, @tagName(kind));
                }

                pub fn release(self: @This()) void {
                    self.holder.release(self.index, self.generation);
                }

                pub fn eql(self: @This(), other: @This()) bool {
                    return self.holder == other.holder and
                        self.index == other.index and
                        self.generation == other.generation;
                }
            };
        }

        const Slot = struct {
            generation: u64 = 0,
            active: bool = false,
            value: T = undefined,
        };

        allocator: std.mem.Allocator,
        slots: std.ArrayList(Slot) = .empty,
        free: std.ArrayList(usize) = .empty,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.free.deinit(self.allocator);
            self.slots.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn add(
            self: *Self,
            comptime kind: Kind,
            value: std.meta.TagPayload(T, kind),
        ) !Handle(kind) {
            const reused = self.free.items.len != 0;
            const index = if (reused) self.free.items[self.free.items.len - 1] else self.slots.items.len;
            if (!reused) {
                try self.free.ensureTotalCapacity(self.allocator, index + 1);
            }
            if (reused) {
                _ = self.free.pop();
            } else {
                try self.slots.append(self.allocator, .{});
            }
            self.slots.items[index] = .{
                .generation = self.slots.items[index].generation,
                .active = true,
                .value = @unionInit(T, @tagName(kind), value),
            };
            return .{
                .holder = self,
                .index = index,
                .generation = self.slots.items[index].generation,
            };
        }

        fn release(self: *Self, index: usize, generation: u64) void {
            const slot = self.slotForHandle(index, generation) orelse return;
            slot.active = false;
            slot.generation +%= 1;
            self.free.appendAssumeCapacity(index);
        }

        pub fn len(self: *const Self) usize {
            return self.slots.items.len;
        }

        pub fn valueAt(self: *Self, index: usize) ?*T {
            if (index >= self.slots.items.len) return null;
            const slot = &self.slots.items[index];
            if (!slot.active) return null;
            return &slot.value;
        }

        pub fn handleAt(self: *Self, comptime kind: Kind, index: usize) ?Handle(kind) {
            if (index >= self.slots.items.len) return null;
            const slot = &self.slots.items[index];
            if (!slot.active) return null;
            if (std.meta.activeTag(slot.value) != kind) return null;
            return .{
                .holder = self,
                .index = index,
                .generation = slot.generation,
            };
        }

        fn slotForHandle(self: *Self, index: usize, generation: u64) ?*Slot {
            if (index >= self.slots.items.len) return null;
            const slot = &self.slots.items[index];
            if (!slot.active) return null;
            if (slot.generation != generation) return null;
            return slot;
        }
    };
}

test "slot holder rejects stale handles after cross-kind reuse" {
    const Kind = enum { byte, frame };
    const Storage = union(Kind) {
        byte: u8,
        frame: u16,
    };

    var holder = SlotHolder(Storage).init(std.testing.allocator);
    defer holder.deinit();

    const old = try holder.add(.byte, 1);
    old.release();
    const new = try holder.add(.frame, 7);

    try std.testing.expectEqual(old.index, new.index);
    try std.testing.expect(old.generation != new.generation);
    try std.testing.expect(old.get() == null);
    try std.testing.expectEqual(@as(u16, 7), new.get().?.*);

    new.release();
    try std.testing.expect(new.get() == null);
}
