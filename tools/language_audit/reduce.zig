//! Line-based delta reduction (ddmin, then single-line removal to a fixpoint) of a source whose
//! interesting property is decided by a caller predicate, typically "the mismatch still reproduces".
const std = @import("std");

pub const Limits = struct {
    /// Predicate evaluations before the reducer returns the smallest source found so far.
    max_tests: u32 = 400,
};

pub const Stats = struct { tests: u32 = 0, lines_before: usize = 0, lines_after: usize = 0 };

/// Reduces `source`, for which `still(context, source)` must hold, to a smaller source for which it
/// still holds. Lines keep their order and bytes. The caller owns the result.
pub fn reduce(
    allocator: std.mem.Allocator,
    source: []const u8,
    context: anytype,
    comptime still: fn (@TypeOf(context), []const u8) anyerror!bool,
    limits: Limits,
    stats: *Stats,
) ![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var iterator = std.mem.splitScalar(u8, source, '\n');
    while (iterator.next()) |line| try lines.append(allocator, line);
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
    stats.* = .{ .lines_before = lines.items.len };

    var candidate: std.ArrayList([]const u8) = .empty;
    defer candidate.deinit(allocator);
    var chunks: usize = 2;
    while (lines.items.len >= 2 and stats.tests < limits.max_tests) {
        const size = std.math.divCeil(usize, lines.items.len, chunks) catch unreachable;
        var removed = false;
        var start: usize = 0;
        while (start < lines.items.len and stats.tests < limits.max_tests) : (start += size) {
            const end = @min(start + size, lines.items.len);
            candidate.clearRetainingCapacity();
            try candidate.appendSlice(allocator, lines.items[0..start]);
            try candidate.appendSlice(allocator, lines.items[end..]);
            if (try check(allocator, candidate.items, context, still, stats)) {
                std.mem.swap(std.ArrayList([]const u8), &lines, &candidate);
                chunks = @max(chunks - 1, 2);
                removed = true;
                break;
            }
        }
        if (removed) continue;
        if (chunks >= lines.items.len) break;
        chunks = @min(chunks * 2, lines.items.len);
    }

    var changed = true;
    while (changed and stats.tests < limits.max_tests) {
        changed = false;
        var index: usize = lines.items.len;
        while (index > 0 and stats.tests < limits.max_tests) {
            index -= 1;
            candidate.clearRetainingCapacity();
            try candidate.appendSlice(allocator, lines.items[0..index]);
            try candidate.appendSlice(allocator, lines.items[index + 1 ..]);
            if (try check(allocator, candidate.items, context, still, stats)) {
                std.mem.swap(std.ArrayList([]const u8), &lines, &candidate);
                changed = true;
            }
        }
    }
    stats.lines_after = lines.items.len;
    return join(allocator, lines.items);
}

fn check(
    allocator: std.mem.Allocator,
    lines: []const []const u8,
    context: anytype,
    comptime still: fn (@TypeOf(context), []const u8) anyerror!bool,
    stats: *Stats,
) !bool {
    stats.tests += 1;
    const text = try join(allocator, lines);
    defer allocator.free(text);
    return still(context, text);
}

fn join(allocator: std.mem.Allocator, lines: []const []const u8) ![]u8 {
    var length: usize = 0;
    for (lines) |line| length += line.len + 1;
    const text = try allocator.alloc(u8, length);
    var at: usize = 0;
    for (lines) |line| {
        @memcpy(text[at..][0..line.len], line);
        text[at + line.len] = '\n';
        at += line.len + 1;
    }
    return text;
}

test "reduces to the lines the predicate needs, in order" {
    const Needs = struct {
        fn still(needles: []const []const u8, text: []const u8) anyerror!bool {
            var from: usize = 0;
            for (needles) |needle| {
                from = (std.mem.indexOfPos(u8, text, from, needle) orelse return false) + needle.len;
            }
            return true;
        }
    };
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    for (0..40) |index| try source.writer.print("line {d}\n", .{index});
    var stats: Stats = .{};
    const needles = [_][]const u8{ "line 3\n", "line 17\n", "line 39\n" };
    const reduced = try reduce(std.testing.allocator, source.written(), @as([]const []const u8, &needles), Needs.still, .{}, &stats);
    defer std.testing.allocator.free(reduced);
    try std.testing.expectEqualStrings("line 3\nline 17\nline 39\n", reduced);
    try std.testing.expectEqual(@as(usize, 40), stats.lines_before);
    try std.testing.expectEqual(@as(usize, 3), stats.lines_after);
    try std.testing.expect(stats.tests < 200);
}

test "the evaluation budget bounds the work and keeps a reproducing source" {
    const Always = struct {
        fn still(_: void, text: []const u8) anyerror!bool {
            return std.mem.indexOf(u8, text, "keep") != null;
        }
    };
    var stats: Stats = .{};
    const reduced = try reduce(std.testing.allocator, "a\nb\nkeep\nc\nd\n", {}, Always.still, .{ .max_tests = 1 }, &stats);
    defer std.testing.allocator.free(reduced);
    try std.testing.expectEqual(@as(u32, 1), stats.tests);
    try std.testing.expect(std.mem.indexOf(u8, reduced, "keep") != null);
}
