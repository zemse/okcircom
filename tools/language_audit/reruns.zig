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
