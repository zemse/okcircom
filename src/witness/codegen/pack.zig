//! Packs the large per-signal and per-site tables a generated project carries (fault sites, cell and
//! signal maps, wires) into periodic segments, since an unrolled plan makes them long but regular.
//! Segment `k` covers rows from `starts[k]` up to the next start (or `rows`); row `j` counted from its
//! start is template row `j % periods[k]` plus `j / periods[k]` times the segment's step, word by word
//! in wrapping u32 arithmetic. A segment's templates (`periods[k]` rows of `width` words) and then its
//! step (`width` words) start at `data[offsets[k]]`. The runtimes decode it (`rt.Packed`).
const std = @import("std");
const ir = @import("ir.zig");

pub const Packed = struct {
    width: u32,
    rows: u32,
    starts: []const u32,
    periods: []const u32,
    offsets: []const u32,
    data: []const u32,

    /// Word `word` of row `row`, as the runtimes decode it.
    pub fn get(self: Packed, row: u32, word: u32) u32 {
        var low: usize = 0;
        var high: usize = self.starts.len;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (self.starts[middle] <= row) low = middle else high = middle;
        }
        const j = row - self.starts[low];
        const period = self.periods[low];
        const base = self.offsets[low];
        const template = self.data[base + (j % period) * self.width + word];
        const step = self.data[base + period * self.width + word];
        return template +% (j / period) *% step;
    }
};

/// The fault sites as six words each: function, block, instruction, span source, start and end, with
/// maxInt(u32) for an absent function or span.
pub fn siteWords(arena: std.mem.Allocator, sites: []const ir.Site) error{OutOfMemory}![]const u32 {
    const absent = std.math.maxInt(u32);
    const words = try arena.alloc(u32, 6 * sites.len);
    for (sites, 0..) |site, index| {
        const span = site.span;
        words[6 * index ..][0..6].* = .{
            site.function orelse absent,
            site.block,
            site.instruction,
            if (span) |x| @intCast(x.source.index()) else absent,
            if (span) |x| x.start else absent,
            if (span) |x| x.end else absent,
        };
    }
    return words;
}

/// Longest period tried.
const max_period = 64;
/// Words a segment costs beyond its templates and step.
const segment_words = 3;

/// `table`, rows of `width` words, packed greedily: at each row the period saving the most words wins,
/// and rows no period saves anything on join one literal segment.
pub fn pack(arena: std.mem.Allocator, width: u32, table: []const u32) error{OutOfMemory}!Packed {
    std.debug.assert(width > 0 and table.len % width == 0);
    const rows: u32 = @intCast(table.len / width);
    var starts: std.ArrayList(u32) = .empty;
    var periods: std.ArrayList(u32) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    var data: std.ArrayList(u32) = .empty;
    const step = try arena.alloc(u32, width);
    const best_step = try arena.alloc(u32, width);
    var literal: ?u32 = null;
    var row: u32 = 0;
    while (row < rows) {
        var best_period: u32 = 0;
        var best_count: u32 = 0;
        var best_saving: i64 = 0;
        var period: u32 = 1;
        while (period <= max_period and row + period < rows) : (period += 1) {
            for (step, 0..) |*word, w| word.* = table[(row + period) * width + w] -% table[row * width + w];
            var end = row + period;
            while (end < rows) : (end += 1) {
                const same = for (0..width) |w| {
                    if (table[end * width + w] != table[(end - period) * width + w] +% step[w]) break false;
                } else true;
                if (!same) break;
            }
            const count = end - row;
            const saving = @as(i64, count) * width - (segment_words + (@as(i64, period) + 1) * width);
            if (saving > best_saving) {
                best_saving = saving;
                best_period = period;
                best_count = count;
                @memcpy(best_step, step);
            }
        }
        if (best_period == 0) {
            if (literal == null) literal = row;
            row += 1;
            continue;
        }
        if (literal) |first| try segment(arena, &starts, &periods, &offsets, &data, table, width, first, row - first, null);
        literal = null;
        try segment(arena, &starts, &periods, &offsets, &data, table, width, row, best_period, best_step);
        row += best_count;
    }
    if (literal) |first| try segment(arena, &starts, &periods, &offsets, &data, table, width, first, rows - first, null);
    if (starts.items.len == 0) try segment(arena, &starts, &periods, &offsets, &data, table, width, 0, 1, null);
    return .{ .width = width, .rows = rows, .starts = starts.items, .periods = periods.items, .offsets = offsets.items, .data = data.items };
}

/// Appends a segment from `start` whose templates are its first `period` rows; a null step is zero.
fn segment(arena: std.mem.Allocator, starts: *std.ArrayList(u32), periods: *std.ArrayList(u32), offsets: *std.ArrayList(u32), data: *std.ArrayList(u32), table: []const u32, width: u32, start: u32, period: u32, step: ?[]const u32) error{OutOfMemory}!void {
    try starts.append(arena, start);
    try periods.append(arena, period);
    try offsets.append(arena, @intCast(data.items.len));
    // An empty table still gets a segment, with a zero template.
    if (table.len == 0) {
        try data.appendNTimes(arena, 0, 2 * width);
        return;
    }
    try data.appendSlice(arena, table[start * width ..][0 .. period * width]);
    if (step) |words| try data.appendSlice(arena, words) else try data.appendNTimes(arena, 0, width);
}

test "packed tables decode to the rows they pack" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for ([_]u32{ 1, 2, 6 }) |width| {
        var table: std.ArrayList(u32) = .empty;
        // Identity, a periodic run with a step, random literals, a constant run, a decreasing run.
        for (0..300) |k| for (0..width) |w| try table.append(arena, @intCast(k + w));
        for (0..500) |k| for (0..width) |w| try table.append(arena, @intCast(1000 + (k % 3) * 7 + (k / 3) * (5 + w)));
        for (0..40) |_| for (0..width) |_| try table.append(arena, random.int(u32));
        for (0..90) |_| for (0..width) |w| try table.append(arena, std.math.maxInt(u32) - @as(u32, @intCast(w)));
        for (0..70) |k| for (0..width) |_| try table.append(arena, @intCast(9000 - k));
        const packed_table = try pack(arena, width, table.items);
        try testing.expect(packed_table.data.len < table.items.len / 4);
        for (0..table.items.len / width) |row| for (0..width) |w| {
            try testing.expectEqual(table.items[row * width + w], packed_table.get(@intCast(row), @intCast(w)));
        };
    }
    const empty = try pack(arena, 1, &.{});
    try testing.expectEqual(@as(u32, 0), empty.rows);
}
