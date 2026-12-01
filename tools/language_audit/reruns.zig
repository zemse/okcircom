//! How long the differential runner keeps rerunning the reference where circom's output varies by run (hash map
//! order of reports, O2 row order). A plain check takes `runs` reference runs; while okcircom's output is a
//! plausible variant (the same reports or rows in another order) and the runs have not yet settled the question,
//! it goes on, up to four times as many: two equally likely orders show one side in all 8 runs about once in 128.
const std = @import("std");

/// The longest a plausible variant is rechecked, as a multiple of `runs`.
pub const plausible_factor = 4;

/// Whether to take reference run `index` (the first run, index 0, is already taken), given `runs` for a plain check,
/// whether okcircom's output is a plausible variant, and whether the runs so far settle it.
pub fn more(index: usize, runs: u32, plausible: bool, settled: bool) bool {
    if (index < runs) return true;
    return plausible and !settled and index < @as(usize, runs) * plausible_factor;
}

test "a plain check takes its runs and a plausible variant goes on until settled or four times as many" {
    var taken: usize = 0;
    var index: usize = 1;
    while (more(index, 8, false, false)) : (index += 1) taken += 1;
    try std.testing.expectEqual(@as(usize, 7), taken);
    taken = 0;
    index = 1;
    while (more(index, 8, true, false)) : (index += 1) taken += 1;
    try std.testing.expectEqual(@as(usize, 31), taken);
    try std.testing.expect(more(7, 8, true, true));
    try std.testing.expect(!more(8, 8, true, true));
    try std.testing.expect(more(8, 8, true, false));
    try std.testing.expect(!more(1, 1, false, false));
    try std.testing.expect(more(1, 1, true, false));
    try std.testing.expect(!more(4, 1, true, false));
}

/// How many distinct reference stderrs, equal but for the names on their `Missing input` lines, let okcircom's name
/// pass without a run printing it. Circom names the first entry of a `std::collections::HashMap` (or, with tags,
/// `HashSet`) of unassigned inputs, keyed by a `RandomState` drawn per process, so the name is not deterministic and
/// cannot be matched. The runs (8 * `plausible_factor` by default) go on until one prints okcircom's name; with k
/// unassigned inputs all 32 miss a real one `((k - 1) / k)^32` of the time, 1e-4 at k = 4, so with fewer variants
/// than this okcircom's name must be printed.
pub const missing_variants = 4;

const missing_markers = [_][]const u8{ "Missing input: ", "Missing input (with tags): " };

/// Whether `a` and `b` are the same text except for the input named on their `Missing input` lines (at least one).
pub fn sameBesidesMissing(a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '\n');
    var right = std.mem.splitScalar(u8, b, '\n');
    var named = false;
    while (true) {
        const x = left.next();
        const y = right.next();
        if (x == null or y == null) return x == null and y == null and named;
        if (std.mem.eql(u8, x.?, y.?)) continue;
        if (!sameLineBesidesMissing(x.?, y.?)) return false;
        named = true;
    }
}

fn sameLineBesidesMissing(x: []const u8, y: []const u8) bool {
    for (missing_markers) |marker| {
        const i = std.mem.indexOf(u8, x, marker) orelse continue;
        const j = std.mem.indexOf(u8, y, marker) orelse continue;
        if (!std.mem.eql(u8, x[0..i], y[0..j])) return false;
        const p = i + marker.len;
        const q = j + marker.len;
        const m = p + identifier(x[p..]);
        const n = q + identifier(y[q..]);
        return m != p and n != q and std.mem.eql(u8, x[m..], y[n..]);
    }
    return false;
}

fn identifier(text: []const u8) usize {
    for (text, 0..) |c, i| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) return i;
    return text.len;
}

test "sameBesidesMissing ignores only the name of the missing input" {
    const reset = "\x1b[0m";
    try std.testing.expect(sameBesidesMissing("e\n Missing input: x" ++ reset ++ "\nz\n", "e\n Missing input: y" ++ reset ++ "\nz\n"));
    try std.testing.expect(sameBesidesMissing("e\n Missing input (with tags): in" ++ reset ++ "\n", "e\n Missing input (with tags): b_2" ++ reset ++ "\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\nz\n", "e\n Missing input: x\nz\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\nz\n", "e\n Missing input: y\nw\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x" ++ reset ++ "\n", "e\n Missing input: y\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "e\n Missing input (with tags): x\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "f\n Missing input: y\n"));
    try std.testing.expect(!sameBesidesMissing("a Missing input: x\n", "b Missing input: y\n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "e\n Missing input: \n"));
    try std.testing.expect(!sameBesidesMissing("e\n Missing input: x\n", "e\n Missing input: y\nmore\n"));
    try std.testing.expect(!sameBesidesMissing("e\nz\n", "f\nz\n"));
}
