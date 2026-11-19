//! Chunked loops on worker threads for the encoders, as O2's first linear pass runs its rows (o1/full.zig
//! `forRows`): an atomic chunk cursor, one scratch arena per lane, and the failure of the lowest failing chunk.
const std = @import("std");
const api = @import("api");

/// At most this many threads run one loop.
const max_lanes = 12;

/// A loop over fewer items runs as one chunk on the calling thread.
const parallel_items = 10_000;

/// How a loop over `count` items splits: `chunks` ranges of `size` items, the last one shorter.
pub const Plan = struct {
    count: usize,
    size: usize,
    chunks: usize,

    pub fn of(count: usize, size: usize) Plan {
        if (count < @max(parallel_items, 1) or lanes() < 2) return .{ .count = count, .size = @max(count, 1), .chunks = 1 };
        return .{ .count = count, .size = size, .chunks = (count + size - 1) / size };
    }

    pub fn begin(self: Plan, chunk: usize) usize {
        return @min(chunk * self.size, self.count);
    }

    pub fn end(self: Plan, chunk: usize) usize {
        return @min(chunk * self.size + self.size, self.count);
    }
};

fn lanes() usize {
    return @min(max_lanes, std.Thread.getCpuCount() catch 1);
}

/// Runs `body(context, scratch, chunk)` for every chunk of `plan`: on this thread with `gpa` for one chunk, else on
/// the lanes, each with its own arena over the page allocator. A chunk stops at its first failure; the failure of
/// the lowest failing chunk is returned, as one loop in item order would stop at it.
pub fn run(gpa: std.mem.Allocator, plan: Plan, context: anytype, comptime body: fn (@TypeOf(context), std.mem.Allocator, usize) api.Failure!void) api.Failure!void {
    if (plan.chunks == 1) return body(context, gpa, 0);
    const Context = @TypeOf(context);
    const Chunks = struct {
        context: Context,
        failures: []?api.Failure,
        next: std.atomic.Value(usize) = .init(0),

        fn work(self: *@This()) void {
            var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer scratch.deinit();
            while (true) {
                const chunk = self.next.fetchAdd(1, .monotonic);
                if (chunk >= self.failures.len) return;
                body(self.context, scratch.allocator(), chunk) catch |err| {
                    self.failures[chunk] = err;
                };
                _ = scratch.reset(.retain_capacity);
            }
        }
    };
    const failures = try gpa.alloc(?api.Failure, plan.chunks);
    defer gpa.free(failures);
    @memset(failures, null);
    var chunks: Chunks = .{ .context = context, .failures = failures };
    const threads = try gpa.alloc(std.Thread, @min(lanes(), plan.chunks) - 1);
    defer gpa.free(threads);
    var started: usize = 0;
    for (threads) |*thread| {
        thread.* = std.Thread.spawn(.{}, Chunks.work, .{&chunks}) catch break;
        started += 1;
    }
    chunks.work();
    for (threads[0..started]) |thread| thread.join();
    for (failures) |failure| if (failure) |err| return err;
}

/// Byte offsets of chunks of `lengths` laid end to end after `start`, in `offsets`; returns the end.
pub fn place(offsets: []u64, lengths: []const u64, start: u64) api.Failure!u64 {
    var end = start;
    for (offsets, lengths) |*offset, length| {
        offset.* = end;
        end = std.math.add(u64, end, length) catch return error.CapacityExceeded;
    }
    return end;
}

test "every chunk runs once and the lowest failing chunk wins" {
    const Seen = struct {
        hits: []std.atomic.Value(u32),
        fn visit(self: *const @This(), _: std.mem.Allocator, chunk: usize) api.Failure!void {
            _ = self.hits[chunk].fetchAdd(1, .monotonic);
            if (chunk == 7) return error.CapacityExceeded;
            if (chunk == 3) return error.InvalidCircuit;
        }
    };
    const plan: Plan = .{ .count = 40_000, .size = 1000, .chunks = 40 };
    var hits: [40]std.atomic.Value(u32) = @splat(.init(0));
    const seen: Seen = .{ .hits = &hits };
    try std.testing.expectError(error.InvalidCircuit, run(std.testing.allocator, plan, &seen, Seen.visit));
    for (hits) |hit| try std.testing.expectEqual(@as(u32, 1), hit.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 39_000), plan.begin(39));
    try std.testing.expectEqual(@as(usize, 40_000), plan.end(39));
}
