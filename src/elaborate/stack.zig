//! A bump allocator that frees back to a mark: the cells of values a statement computes and consumes.
const std = @import("std");
const builtin = @import("builtin");

const Alignment = std.mem.Alignment;

pub const Stack = struct {
    child: std.mem.Allocator,
    /// Chunks in allocation order; those past `chunk` are kept for reuse.
    chunks: std.ArrayList([]u8) = .empty,
    chunk: usize = 0,
    used: usize = 0,

    pub const Mark = struct { chunk: usize, used: usize };

    const first_size = 64 * 1024;

    pub fn deinit(self: *Stack) void {
        for (self.chunks.items) |chunk| self.child.free(chunk);
        self.chunks.deinit(self.child);
        self.* = undefined;
    }

    pub fn mark(self: *const Stack) Mark {
        return .{ .chunk = self.chunk, .used = self.used };
    }

    /// Frees everything allocated since `to`.
    pub fn restore(self: *Stack, to: Mark) void {
        // Debug builds overwrite what is freed, so a value kept past its mark reads garbage.
        if (builtin.mode == .debug) {
            var chunk = to.chunk;
            while (chunk <= self.chunk and chunk < self.chunks.items.len) : (chunk += 1) {
                const bytes = self.chunks.items[chunk];
                const start = if (chunk == to.chunk) to.used else 0;
                const end = if (chunk == self.chunk) self.used else bytes.len;
                if (start < end) @memset(bytes[start..end], undefined);
            }
        }
        self.chunk = to.chunk;
        self.used = to.used;
    }

    pub fn allocator(self: *Stack) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const self: *Stack = @ptrCast(@alignCast(context));
        while (true) {
            if (self.chunk < self.chunks.items.len) {
                const chunk = self.chunks.items[self.chunk];
                const base = @intFromPtr(chunk.ptr);
                const start = alignment.forward(base + self.used) - base;
                if (start + len <= chunk.len) {
                    self.used = start + len;
                    return chunk.ptr + start;
                }
                if (self.chunk + 1 < self.chunks.items.len) {
                    self.chunk += 1;
                    self.used = 0;
                    continue;
                }
            }
            const previous = if (self.chunks.items.len == 0) first_size / 2 else self.chunks.items[self.chunks.items.len - 1].len;
            const size = @max(previous * 2, len + alignment.toByteUnits());
            self.chunks.ensureUnusedCapacity(self.child, 1) catch return null;
            const chunk = self.child.alloc(u8, size) catch return null;
            self.chunks.appendAssumeCapacity(chunk);
            self.chunk = self.chunks.items.len - 1;
            self.used = 0;
        }
    }

    fn resize(context: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const self: *Stack = @ptrCast(@alignCast(context));
        if (!self.isLast(memory)) return new_len <= memory.len;
        const chunk = self.chunks.items[self.chunk];
        const start = @intFromPtr(memory.ptr) - @intFromPtr(chunk.ptr);
        if (start + new_len > chunk.len) return false;
        self.used = start + new_len;
        return true;
    }

    fn free(context: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const self: *Stack = @ptrCast(@alignCast(context));
        if (self.isLast(memory)) self.used -= memory.len;
    }

    fn isLast(self: *const Stack, memory: []u8) bool {
        if (self.chunk >= self.chunks.items.len) return false;
        const chunk = self.chunks.items[self.chunk];
        return @intFromPtr(memory.ptr) + memory.len == @intFromPtr(chunk.ptr) + self.used;
    }
};

test "a mark frees later allocations for reuse" {
    var stack: Stack = .{ .child = std.testing.allocator };
    defer stack.deinit();
    const gpa = stack.allocator();
    const kept = try gpa.alloc(u64, 4);
    kept[0] = 7;
    const at = stack.mark();
    const first = try gpa.alloc(u256, 3);
    stack.restore(at);
    const second = try gpa.alloc(u256, 3);
    try std.testing.expectEqual(first.ptr, second.ptr);
    try std.testing.expectEqual(@as(u64, 7), kept[0]);
    // Larger than a chunk: a fresh chunk, freed back to the same mark.
    const large = try gpa.alloc(u8, 1 << 20);
    stack.restore(at);
    try std.testing.expect(@intFromPtr(large.ptr) != @intFromPtr(second.ptr));
    try std.testing.expectEqual(second.ptr, (try gpa.alloc(u256, 3)).ptr);
}
