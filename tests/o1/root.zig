const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const artifact_diff = @import("artifact_diff");
const algebra = @import("algebra");

const testing = std.testing;
const modulus = api.field_modulus;

test "lane is registered as implemented" {
    try testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
}

// Reference-derived differential check. Each accepted B04 foundation case is captured under --O0 and
// --O1. The O0 rows are the raw DAG tree rows O1 starts from (dag/src/r1cs_porting.rs writes
// `Tree::new` plus `go_to_subtree` rows with wire = DAG signal ID; dag/src/map_to_constraint_list.rs
// classifies the same rows in the same order), so they are decoded into a raw circuit, simplified,
// and compared with the decoded O1 golden: row count and order, every A/B/C entry, the survivor and
// eliminated sets, and the header counts. Rows are never sorted or rescaled; entries within a factor
// compare as a map because the reference writer orders them by byte key, not by any O1 decision.

const accepted = [_][]const u8{
    "alias_graph",            "arith_basic",       "arith_bitwise_shift", "arith_compare",     "arith_compound",
    "cancellation_zero",      "components_nested", "components_simple",   "constants_folding", "io_private_only",
    "io_public_outputs_only", "linear_quadratic",  "numbering_256",       "numbering_65536",   "probe_conflicting_constants",
    "probe_shift_moderate",   "public_private_io", "row_grouping",
};

/// Test runs inherit the `zig build` working directory, which may be below the build root.
fn readCapture(arena: std.mem.Allocator, case: []const u8, mode: []const u8, file: []const u8) ![]const u8 {
    for ([_][]const u8{ "", "../", "../../", "../../../" }) |prefix| {
        const path = try std.fmt.allocPrint(arena, "{s}tests/corpus/foundation/captures/{s}_{s}/out/{s}", .{ prefix, case, mode, file });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 24)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return error.FileNotFound;
}

const Mismatch = struct {
    case: []const u8,
    what: []const u8,
};

fn residue(value: api.FieldElement) u256 {
    return std.mem.readInt(u256, &value.little_endian, .little);
}

fn sameFactor(actual: api.LinearCombination, expected: []const api.DecodedTerm, wire_to_label: []const u64) bool {
    if (actual.terms.len != expected.len) return false;
    for (actual.terms) |term| {
        const found = for (expected) |candidate| {
            if (wire_to_label[candidate.wire] == term.signal.index()) break candidate;
        } else return false;
        if (!std.mem.eql(u8, &found.coefficient, &term.coefficient.little_endian)) return false;
    }
    return true;
}

fn rowDifference(arena: std.mem.Allocator, rows: []const api.Constraint, golden: api.DecodedR1cs) !?[]const u8 {
    for (golden.rows, 0..) |expected, index| {
        if (index >= rows.len) return try std.fmt.allocPrint(arena, "row {d} missing ({d} vs golden {d})", .{ index, rows.len, golden.rows.len });
        inline for (.{ "a", "b", "c" }) |factor| {
            if (!sameFactor(@field(rows[index], factor), @field(expected, factor), golden.wire_to_label))
                return try std.fmt.allocPrint(arena, "row {d} factor {s} differs", .{ index, factor });
        }
    }
    if (rows.len != golden.rows.len) return try std.fmt.allocPrint(arena, "rows {d} vs golden {d}", .{ rows.len, golden.rows.len });
    return null;
}

const Case = struct {
    raw: api.Owned(api.RawCircuit),
    simplified: api.Owned(lane.Detailed),
    golden: api.Owned(api.DecodedR1cs),
    golden_symbols: api.Owned([]const api.Symbol),
};

fn load(arena: std.mem.Allocator, case: []const u8) !Case {
    const o0 = try artifact_diff.decode(arena, try readCapture(arena, case, "o0", "main.r1cs"));
    const o0_symbols = try artifact_diff.symbols(arena, try readCapture(arena, case, "o0", "main.sym"));
    const raw = try lane.fromDecoded(arena, o0.value, o0_symbols.value);
    return .{
        .raw = raw,
        .simplified = try lane.simplifyDetailed(arena, raw.value),
        .golden = try artifact_diff.decode(arena, try readCapture(arena, case, "o1", "main.r1cs")),
        .golden_symbols = try artifact_diff.symbols(arena, try readCapture(arena, case, "o1", "main.sym")),
    };
}

/// Returns null when the simplified circuit matches the O1 golden exactly, else the first difference.
fn difference(arena: std.mem.Allocator, loaded: Case) !?[]const u8 {
    const raw = loaded.raw.value;
    const result = loaded.simplified.value;
    const golden = loaded.golden.value;
    if (golden.header.labels != raw.label_count)
        return try std.fmt.allocPrint(arena, "labels {d} vs golden {d}", .{ raw.label_count, golden.header.labels });
    if (golden.header.private_inputs != raw.private_inputs or golden.header.public_inputs != raw.public_inputs or golden.header.public_outputs != raw.public_outputs)
        return "header interface counts differ";
    if (golden.wire_to_label.len != result.witness.len)
        return try std.fmt.allocPrint(arena, "wires {d} vs golden {d}", .{ result.witness.len, golden.wire_to_label.len });
    for (golden.wire_to_label, result.witness, 0..) |label, signal, wire| {
        if (label != signal.index()) return try std.fmt.allocPrint(arena, "wire {d}: label {d} vs golden {d}", .{ wire, signal.index(), label });
    }
    for (loaded.golden_symbols.value) |symbol| {
        const kept = result.fates[@intCast(symbol.label)] == .kept;
        if (kept != (symbol.wire != null)) return try std.fmt.allocPrint(arena, "symbol label {d}: kept {} vs golden wire {?d}", .{ symbol.label, kept, if (symbol.wire) |w| w.index() else null });
    }
    return rowDifference(arena, result.result.constraints, golden);
}

test "foundation O0 rows simplify to the O1 goldens exactly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failures: std.ArrayList(Mismatch) = .empty;
    var groups: [std.enums.values(lane.Group).len]usize = @splat(0);
    var fates: [std.enums.values(lane.Fate).len]usize = @splat(0);
    for (accepted) |case| {
        const loaded = try load(arena, case);
        if (try difference(arena, loaded)) |what| try failures.append(arena, .{ .case = case, .what = what });
        for (loaded.simplified.value.origins) |origin| groups[@backingInt(origin.group)] += 1;
        for (loaded.simplified.value.fates) |fate| fates[@backingInt(fate)] += 1;
    }
    for (failures.items) |failure| std.debug.print("O1 mismatch {s}: {s}\n", .{ failure.case, failure.what });
    try testing.expectEqual(@as(usize, 0), failures.items.len);
    // Every row group and every signal fate occurs somewhere in the corpus.
    for (groups) |count| try testing.expect(count != 0);
    for (fates) |count| try testing.expect(count != 0);
}

test "the golden comparison rejects reordered rows and changed survivors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded = try load(arena, "row_grouping");
    try testing.expectEqual(@as(?[]const u8, null), try difference(arena, loaded));
    const rows = try arena.dupe(api.Constraint, loaded.simplified.value.result.constraints);
    std.mem.swap(api.Constraint, &rows[0], &rows[rows.len - 1]);
    try testing.expect(try rowDifference(arena, rows, loaded.golden.value) != null);
    try testing.expect(try rowDifference(arena, rows[1..], loaded.golden.value) != null);
    const fates = try arena.dupe(lane.Fate, loaded.simplified.value.fates);
    fates[loaded.simplified.value.witness[loaded.simplified.value.witness.len - 1].index()] = .unused;
    loaded.simplified.value.fates = fates;
    try testing.expect(try difference(arena, loaded) != null);
}

test "probe_conflicting_constants keeps only the last constant, as the reference does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const loaded = try load(arena, "probe_conflicting_constants");
    const result = loaded.simplified.value;
    try testing.expectEqual(@as(usize, 3), loaded.raw.value.constraints.len);
    try testing.expectEqual(@as(usize, 1), result.result.constraints.len);
    try testing.expectEqual(lane.Group.became_linear, result.origins[0].group);
    try testing.expectEqual(@as(usize, 1), result.result.substitutions.len);
    const value = result.result.substitutions[0].value.terms;
    try testing.expectEqual(@as(usize, 1), value.len);
    try testing.expectEqual(@as(usize, 0), value[0].signal.index());
    try testing.expectEqual(@as(u256, 2), residue(value[0].coefficient));
}
