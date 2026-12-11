//! Runs the independent cases of a golden test on one thread per core, so the okcircom processes they wait on
//! overlap. Callers keep each case's result at its index and report in corpus order, so the output does not
//! depend on scheduling.
const std = @import("std");

/// Calls `work(context, index)` once for every `index < count`, on at most one thread per core (the calling
/// thread included), and returns when all have returned. A thread that cannot be spawned leaves its share to
/// the others.
pub fn forEach(count: usize, context: anytype, comptime work: fn (@TypeOf(context), usize) void) void {
    const Context = @TypeOf(context);
    const Shared = struct {
        next: std.atomic.Value(usize) = .init(0),
        count: usize,
        context: Context,

        fn loop(shared: *@This()) void {
            while (true) {
                const index = shared.next.fetchAdd(1, .monotonic);
                if (index >= shared.count) return;
                work(shared.context, index);
            }
        }
    };
    var shared: Shared = .{ .count = count, .context = context };
    var threads: [max_threads]std.Thread = undefined;
    const wanted = @min(count, max_threads, std.Thread.getCpuCount() catch 1);
    var spawned: usize = 0;
    while (spawned + 1 < wanted) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, Shared.loop, .{&shared}) catch break;
    }
    shared.loop();
    for (threads[0..spawned]) |thread| thread.join();
}

const max_threads = 64;

/// A leak-checked allocator that records no stack traces. In Debug `std.testing.allocator` unwinds one on every
/// allocation, taking a process-wide lock for each frame (`std.debug.SelfInfo`), so in-process compiles spend most
/// of their time there and threads sharing it run no faster than a loop.
pub const Untraced = struct {
    safe: std.heap.SafeAllocator,

    pub fn init() Untraced {
        return .{ .safe = .init(std.heap.smp_allocator, .{ .stack_trace_frames = 0 }) };
    }

    pub fn allocator(untraced: *Untraced) std.mem.Allocator {
        return untraced.safe.allocator();
    }

    /// Frees and logs what leaked, failing when anything did.
    pub fn deinit(untraced: *Untraced) error{MemoryLeak}!void {
        if (untraced.safe.deinit() != 0) return error.MemoryLeak;
    }
};

/// Calls `check(context, index)` for every `index < count` as `forEach` does, then returns the error of the
/// first index that failed, if any.
pub fn checkAll(gpa: std.mem.Allocator, count: usize, context: anytype, comptime check: fn (@TypeOf(context), usize) anyerror!void) !void {
    const Checks = struct {
        context: @TypeOf(context),
        results: []anyerror!void,

        fn one(checks: *const @This(), index: usize) void {
            checks.results[index] = check(checks.context, index);
        }
    };
    const checks: Checks = .{ .context = context, .results = try gpa.alloc(anyerror!void, count) };
    defer gpa.free(checks.results);
    forEach(count, &checks, Checks.one);
    for (checks.results) |result| try result;
}

test forEach {
    var seen: [100]std.atomic.Value(u32) = @splat(.init(0));
    forEach(seen.len, &seen, struct {
        fn mark(all: *[100]std.atomic.Value(u32), index: usize) void {
            _ = all[index].fetchAdd(1, .monotonic);
        }
    }.mark);
    for (&seen) |*count| try std.testing.expectEqual(@as(u32, 1), count.load(.monotonic));
    try std.testing.expectError(error.Odd, checkAll(std.testing.allocator, 10, {}, struct {
        fn even(_: void, index: usize) anyerror!void {
            if (index % 2 == 1) return error.Odd;
        }
    }.even));
    forEach(0, &seen, struct {
        fn never(_: *[100]std.atomic.Value(u32), _: usize) void {
            unreachable;
        }
    }.never);
}
