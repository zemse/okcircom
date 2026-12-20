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
    return api.laneCount(max_lanes);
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

/// Bytes `stream` renders before one write: macOS defers smaller writes scattered by many threads and flushes them
/// at half the rate of larger ones.
const piece_length = 8 << 20;

/// Renders every chunk laid out at `offsets` with `lengths` by `render(context, scratch, chunk, bytes)`, which fills
/// `bytes`, the chunk's exact length, and hands them to `out.put(offset, bytes)`: on the lanes, consecutive chunks of
/// `piece_length` bytes or more in all (less for a small file) rendered into one buffer and put at once. Fails as
/// `run` over the chunks.
pub fn stream(gpa: std.mem.Allocator, plan: Plan, lengths: []const u64, offsets: []const u64, context: anytype, comptime render: fn (@TypeOf(context), std.mem.Allocator, usize, []u8) api.Failure!void, out: anytype) api.Failure!void {
    const Context = @TypeOf(context);
    const Pieces = struct {
        context: Context,
        out: @TypeOf(out),
        lengths: []const u64,
        offsets: []const u64,
        /// Piece `p` is chunks `starts[p]..starts[p + 1]`.
        starts: []const usize,

        fn fill(self: *const @This(), scratch: std.mem.Allocator, piece: usize) api.Failure!void {
            const first, const end = .{ self.starts[piece], self.starts[piece + 1] };
            if (first == end) return;
            const length = self.offsets[end - 1] + self.lengths[end - 1] - self.offsets[first];
            const bytes = try scratch.alloc(u8, std.math.cast(usize, length) orelse return error.CapacityExceeded);
            defer scratch.free(bytes);
            for (first..end) |chunk| {
                const at: usize = @intCast(self.offsets[chunk] - self.offsets[first]);
                try render(self.context, scratch, chunk, bytes[at..][0..@intCast(self.lengths[chunk])]);
            }
            self.out.put(self.offsets[first], bytes);
        }
    };
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(gpa);
    try starts.append(gpa, 0);
    if (plan.chunks > 1) {
        // A small file still splits across the lanes.
        const total = offsets[lengths.len - 1] + lengths[lengths.len - 1] - offsets[0];
        const least = @min(piece_length, total / lanes());
        var length: u64 = 0;
        for (lengths[0 .. lengths.len - 1], 1..) |chunk, end| {
            length += chunk;
            if (length < least) continue;
            try starts.append(gpa, end);
            length = 0;
        }
    }
    try starts.append(gpa, lengths.len);
    const pieces: Pieces = .{ .context = context, .out = out, .lengths = lengths, .offsets = offsets, .starts = starts.items };
    const count = starts.items.len - 1;
    try run(gpa, .{ .count = count, .size = 1, .chunks = count }, &pieces, Pieces.fill);
}

/// A writer that hands its bytes to `out.put(offset, bytes)` at consecutive offsets from `offset`, a buffer at
/// a time; `flush` sends the rest. It must not move once written to.
pub fn Placed(comptime Out: type) type {
    return struct {
        out: Out,
        /// Where the next byte sent goes.
        offset: u64,
        writer: std.Io.Writer,

        pub fn init(out: Out, offset: u64, buffer: []u8) @This() {
            return .{ .out = out, .offset = offset, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
        }

        fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("writer", writer));
            self.send(writer.buffered());
            writer.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                self.send(bytes);
                written += bytes.len;
            }
            for (0..splat) |_| {
                self.send(data[data.len - 1]);
                written += data[data.len - 1].len;
            }
            return written;
        }

        fn send(self: *@This(), bytes: []const u8) void {
            if (bytes.len == 0) return;
            self.out.put(self.offset, bytes);
            self.offset += bytes.len;
        }
    };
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

test "stream puts every chunk's bytes at its offset once" {
    const Chunks = struct {
        fn render(_: void, _: std.mem.Allocator, chunk: usize, bytes: []u8) api.Failure!void {
            @memset(bytes, @intCast(chunk));
        }
    };
    const Sink = struct {
        bytes: [1000]u8 = @splat(0xff),
        puts: std.atomic.Value(u32) = .init(0),
        pub fn put(self: *@This(), offset: u64, bytes: []const u8) void {
            _ = self.puts.fetchAdd(1, .monotonic);
            @memcpy(self.bytes[offset..][0..bytes.len], bytes);
        }
    };
    var lengths: [40]u64 = undefined;
    for (&lengths, 0..) |*length, chunk| length.* = chunk % 7;
    var offsets: [40]u64 = undefined;
    const end = try place(&offsets, &lengths, 5);
    var sink: Sink = .{};
    try stream(std.testing.allocator, .{ .count = 40_000, .size = 1000, .chunks = 40 }, &lengths, &offsets, {}, Chunks.render, &sink);
    try std.testing.expect(sink.puts.load(.monotonic) <= 40);
    for (sink.bytes[0..5]) |byte| try std.testing.expectEqual(@as(u8, 0xff), byte);
    for (lengths, offsets, 0..) |length, offset, chunk| for (sink.bytes[offset..][0..length]) |byte| try std.testing.expectEqual(@as(u8, @intCast(chunk)), byte);
    try std.testing.expectEqual(@as(u8, 0xff), sink.bytes[end]);
}

test "a placed writer sends every byte at its offset" {
    const Sink = struct {
        bytes: [64]u8 = @splat(0),
        pub fn put(self: *@This(), offset: u64, bytes: []const u8) void {
            @memcpy(self.bytes[offset..][0..bytes.len], bytes);
        }
    };
    var sink: Sink = .{};
    var buffer: [4]u8 = undefined;
    var placed: Placed(*Sink) = .init(&sink, 3, &buffer);
    try placed.writer.writeAll("ab");
    try placed.writer.writeInt(u32, 0x64636261, .little);
    try placed.writer.splatByteAll('z', 6);
    try placed.writer.writeAll("0123456789");
    try placed.writer.flush();
    try std.testing.expectEqual(@as(u64, 3 + 22), placed.offset);
    try std.testing.expectEqualStrings("\x00\x00\x00ababcdzzzzzz0123456789", sink.bytes[0..25]);
}
