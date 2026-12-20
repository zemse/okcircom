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

test "the O2 engine without its linear pass gives the foundation cases simplify's rows, wires and log" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (accepted) |case| {
        const loaded = try load(arena, case);
        const expected = loaded.simplified.value;
        const full = (try lane.simplifyFull(arena, loaded.raw.value, .{ .linear = false })).value;
        try testing.expectEqual(expected.result.constraints.len, full.result.constraints.len);
        for (expected.result.constraints, full.result.constraints) |want, got| {
            inline for (.{ "a", "b", "c" }) |factor| try testing.expectEqualSlices(api.Term, @field(want, factor).terms, @field(got, factor).terms);
        }
        try testing.expectEqualSlices(api.SignalId, expected.witness, full.witness);
        try testing.expectEqual(expected.private_inputs_witness, full.private_inputs_witness);
        try testing.expectEqualDeep(expected.log, full.log);
    }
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

// Synthetic circuits. Each expectation is hand-derived from constraint_simplification.rs at the pinned
// revision. Rows are `A*B - C = 0`; a linear row `x = y` is `C = {x: 1, y: -1}`.

const Entry = struct { u32, i64 };

fn coefficient(value: i64) api.FieldElement {
    const magnitude: u256 = @abs(value);
    const canonical = if (value < 0) modulus - magnitude else magnitude;
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, canonical, .little);
    return .{ .little_endian = bytes };
}

fn sig(index: u32) api.SignalId {
    return @fromBackingInt(index);
}

fn lc(arena: std.mem.Allocator, entries: []const Entry) !api.LinearCombination {
    const terms = try arena.alloc(api.Term, entries.len);
    for (entries, terms) |entry, *term| term.* = .{ .signal = sig(entry[0]), .coefficient = coefficient(entry[1]) };
    return .{ .terms = terms };
}

const Spec = struct { a: []const Entry = &.{}, b: []const Entry = &.{}, c: []const Entry = &.{} };

/// Signals are numbered as in the reference DAG main node: outputs, public inputs, private inputs,
/// then internals. Protected signals are constant one, outputs and public inputs.
const Shape = struct { outputs: u32 = 0, public_inputs: u32 = 0, private_inputs: u32 = 0, internals: u32 = 0 };

fn circuit(arena: std.mem.Allocator, shape: Shape, specs: []const Spec) !api.RawCircuit {
    const count = 1 + shape.outputs + shape.public_inputs + shape.private_inputs + shape.internals;
    const signals = try arena.alloc(api.Signal, count);
    for (signals, 0..) |*signal, index| signal.* = .{
        .id = sig(@intCast(index)),
        .label = index,
        .instance = @fromBackingInt(0),
        .name = "",
        .kind = if (index == 0) .constant else if (index <= shape.outputs) .public_output else if (index <= shape.outputs + shape.public_inputs) .public_input else if (index <= shape.outputs + shape.public_inputs + shape.private_inputs) .private_input else .internal,
    };
    const protected = try arena.alloc(api.SignalId, 1 + shape.outputs + shape.public_inputs);
    for (protected, 0..) |*signal, index| signal.* = sig(@intCast(index));
    const rows = try arena.alloc(api.Constraint, specs.len);
    for (specs, rows) |spec, *row| row.* = .{ .a = try lc(arena, spec.a), .b = try lc(arena, spec.b), .c = try lc(arena, spec.c) };
    return .{
        .signals = signals,
        .constraints = rows,
        .protected_signals = protected,
        .public_outputs = shape.outputs,
        .public_inputs = shape.public_inputs,
        .private_inputs = shape.private_inputs,
        .label_count = count,
    };
}

fn run(arena: std.mem.Allocator, shape: Shape, specs: []const Spec) !lane.Detailed {
    const owned = try lane.simplifyDetailed(arena, try circuit(arena, shape, specs));
    return owned.value;
}

fn expectCombination(actual: api.LinearCombination, expected: []const Entry) !void {
    errdefer std.debug.print("expected {any}, got {any}\n", .{ expected, actual.terms });
    try testing.expectEqual(expected.len, actual.terms.len);
    for (expected) |entry| {
        const term = for (actual.terms) |term| {
            if (term.signal.index() == entry[0]) break term;
        } else return error.TestExpectedEqual;
        try testing.expectEqual(residue(coefficient(entry[1])), residue(term.coefficient));
    }
}

fn expectRow(row: api.Constraint, spec: Spec) !void {
    try expectCombination(row.a, spec.a);
    try expectCombination(row.b, spec.b);
    try expectCombination(row.c, spec.c);
}

fn expectSubstitution(result: lane.Detailed, signal: u32, value: []const Entry) !void {
    for (result.result.substitutions) |substitution| {
        if (substitution.signal.index() == signal) return expectCombination(substitution.value, value);
    }
    return error.TestExpectedEqual;
}

fn expectIds(actual: []const api.SignalId, expected: []const u32) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |id, signal| try testing.expectEqual(@as(usize, id), signal.index());
}

fn expectGroups(result: lane.Detailed, expected: []const lane.Group) !void {
    try testing.expectEqual(expected.len, result.origins.len);
    for (expected, result.origins) |group, origin| try testing.expectEqual(group, origin.group);
}

test "chain collapses onto its protected end" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, out 1, public in 2, internals 3..5: s3 = in, s4 = s3, s5 = s4, out = s5 * s5.
    const result = try run(state.allocator(), .{ .outputs = 1, .public_inputs = 1, .internals = 3 }, &.{
        .{ .c = &.{ .{ 3, 1 }, .{ 2, -1 } } },
        .{ .c = &.{ .{ 4, 1 }, .{ 3, -1 } } },
        .{ .c = &.{ .{ 5, 1 }, .{ 4, -1 } } },
        .{ .a = &.{.{ 5, 1 }}, .b = &.{.{ 5, 1 }}, .c = &.{.{ 1, 1 }} },
    });
    try testing.expectEqual(@as(usize, 1), result.result.constraints.len);
    try expectRow(result.result.constraints[0], .{ .a = &.{.{ 2, 1 }}, .b = &.{.{ 2, 1 }}, .c = &.{.{ 1, 1 }} });
    try testing.expectEqual(lane.Origin{ .group = .non_linear, .raw = 3 }, result.origins[0]);
    for ([_]u32{ 3, 4, 5 }) |signal| {
        try testing.expectEqual(lane.Fate.equality, result.fates[signal]);
        try expectSubstitution(result, signal, &.{.{ 2, 1 }});
    }
    try expectIds(result.result.surviving_signals, &.{ 0, 1, 2 });
    try expectIds(result.witness, &.{ 0, 1, 2 });
}

test "diamond joining two outputs keeps one oriented equality and eliminates the private input" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, outputs 1 2, private input 3, internal 4: d = x; o1 = d; o2 = d.
    const result = try run(state.allocator(), .{ .outputs = 2, .private_inputs = 1, .internals = 1 }, &.{
        .{ .c = &.{ .{ 4, 1 }, .{ 3, -1 } } },
        .{ .c = &.{ .{ 1, 1 }, .{ 4, -1 } } },
        .{ .c = &.{ .{ 2, 1 }, .{ 4, -1 } } },
    });
    // Representative is the least protected signal, 1; the other protected signal keeps `-(2 - 1)`.
    try testing.expectEqual(@as(usize, 1), result.result.constraints.len);
    try expectRow(result.result.constraints[0], .{ .c = &.{ .{ 2, -1 }, .{ 1, 1 } } });
    try testing.expectEqual(lane.Origin{ .group = .retained_equality, .raw = null }, result.origins[0]);
    try expectSubstitution(result, 3, &.{.{ 1, 1 }});
    try expectSubstitution(result, 4, &.{.{ 1, 1 }});
    try expectIds(result.witness, &.{ 0, 1, 2 });
    try testing.expectEqual(@as(u32, 0), result.private_inputs_witness);
}

test "cycle without protected signals uses its least signal" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, out 1, internals 2..4: a = b, b = c, c = a, out = c * b.
    const result = try run(state.allocator(), .{ .outputs = 1, .internals = 3 }, &.{
        .{ .c = &.{ .{ 2, 1 }, .{ 3, -1 } } },
        .{ .c = &.{ .{ 3, 1 }, .{ 4, -1 } } },
        .{ .c = &.{ .{ 4, 1 }, .{ 2, -1 } } },
        .{ .a = &.{.{ 4, 1 }}, .b = &.{.{ 3, 1 }}, .c = &.{.{ 1, 1 }} },
    });
    try testing.expectEqual(@as(usize, 1), result.result.constraints.len);
    try expectRow(result.result.constraints[0], .{ .a = &.{.{ 2, 1 }}, .b = &.{.{ 2, 1 }}, .c = &.{.{ 1, 1 }} });
    try expectSubstitution(result, 3, &.{.{ 2, 1 }});
    try expectSubstitution(result, 4, &.{.{ 2, 1 }});
    try expectIds(result.witness, &.{ 0, 1, 2 });
}

test "one-row clusters: scaled protected equality kept verbatim, otherwise directed substitutions" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, outputs 1 2, public in 3, private inputs 4 5, internal 6.
    const result = try run(state.allocator(), .{ .outputs = 2, .public_inputs = 1, .private_inputs = 2, .internals = 1 }, &.{
        // 3*o1 = 3*o2: both protected, so the row stays exactly as written.
        .{ .c = &.{ .{ 1, 3 }, .{ 2, -3 } } },
        // x4 = in3: the unprotected side goes.
        .{ .c = &.{ .{ 4, 1 }, .{ 3, -1 } } },
        // -7*s6 + 7*x5 = 0: neither protected, the larger ID goes.
        .{ .c = &.{ .{ 6, -7 }, .{ 5, 7 } } },
        .{ .a = &.{.{ 6, 1 }}, .b = &.{.{ 4, 1 }}, .c = &.{.{ 2, 1 }} },
    });
    try expectGroups(result, &.{ .non_linear, .retained_equality });
    try expectRow(result.result.constraints[0], .{ .a = &.{.{ 5, 1 }}, .b = &.{.{ 3, 1 }}, .c = &.{.{ 2, 1 }} });
    try expectRow(result.result.constraints[1], .{ .c = &.{ .{ 1, 3 }, .{ 2, -3 } } });
    try testing.expectEqual(@as(?u32, 0), result.origins[1].raw);
    try expectSubstitution(result, 4, &.{.{ 3, 1 }});
    try expectSubstitution(result, 6, &.{.{ 5, 1 }});
    try testing.expectEqual(lane.Fate.kept, result.fates[5]);
    try expectIds(result.witness, &.{ 0, 1, 2, 3, 5 });
    try testing.expectEqual(@as(u32, 1), result.private_inputs_witness);
}

test "a protected equality joined by another row is resynthesized, not kept as written" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, outputs 1 2, private input 3: 3*o1 = 3*o2 shares o1 with x3 = o1, giving one two-row cluster.
    const result = try run(state.allocator(), .{ .outputs = 2, .private_inputs = 1 }, &.{
        .{ .c = &.{ .{ 1, 3 }, .{ 2, -3 } } },
        .{ .c = &.{ .{ 3, 1 }, .{ 1, -1 } } },
    });
    try expectGroups(result, &.{.retained_equality});
    try expectRow(result.result.constraints[0], .{ .c = &.{ .{ 2, -1 }, .{ 1, 1 } } });
    try testing.expectEqual(@as(?u32, null), result.origins[0].raw);
    try expectSubstitution(result, 3, &.{.{ 1, 1 }});
}

test "a scaled non-alias is a general linear row" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, out 1, public in 2: out = 2 * in.
    const result = try run(state.allocator(), .{ .outputs = 1, .public_inputs = 1 }, &.{
        .{ .c = &.{ .{ 1, 1 }, .{ 2, -2 } } },
    });
    try expectGroups(result, &.{.linear});
    try expectRow(result.result.constraints[0], .{ .c = &.{ .{ 1, 1 }, .{ 2, -2 } } });
    try testing.expectEqual(@as(usize, 0), result.result.substitutions.len);
}

test "conflicting constants: the last constant wins and the earlier row disappears" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, out 1, public in 2, internal 3: fixed = 1; fixed = 2; out = fixed * a.
    const result = try run(state.allocator(), .{ .outputs = 1, .public_inputs = 1, .internals = 1 }, &.{
        .{ .c = &.{ .{ 3, 1 }, .{ 0, -1 } } },
        .{ .c = &.{ .{ 3, 1 }, .{ 0, -2 } } },
        .{ .a = &.{.{ 3, 1 }}, .b = &.{.{ 2, 1 }}, .c = &.{.{ 1, 1 }} },
    });
    // fix_constraint folds the constant A: C - 2*B.
    try expectGroups(result, &.{.became_linear});
    try expectRow(result.result.constraints[0], .{ .c = &.{ .{ 1, 1 }, .{ 2, -2 } } });
    try expectSubstitution(result, 3, &.{.{ 0, 2 }});
    try testing.expectEqual(lane.Fate.constant, result.fates[3]);
}

test "constants reach representatives, protected constants are retained, and groups keep storage order" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, outputs 1 2 3, public in 4, private in 5, internals 6 7.
    const result = try run(state.allocator(), .{ .outputs = 3, .public_inputs = 1, .private_inputs = 1, .internals = 2 }, &.{
        // General linear row first in raw order, published last.
        .{ .c = &.{ .{ 3, 1 }, .{ 4, -5 }, .{ 0, -1 } } },
        // Non-linear o1 = s7 * s7, which becomes constant.
        .{ .a = &.{.{ 7, 1 }}, .b = &.{.{ 7, 1 }}, .c = &.{.{ 1, 1 }} },
        // s7 = x5; s7 = 7: the constant lands on the representative x5 after the equality frame.
        .{ .c = &.{ .{ 7, 1 }, .{ 5, -1 } } },
        .{ .c = &.{ .{ 7, 1 }, .{ 0, -7 } } },
        // Protected constant: o2 = 9.
        .{ .c = &.{ .{ 2, 1 }, .{ 0, -9 } } },
        // Non-linear that stays: o2 = in * s6, then an empty root row.
        .{ .a = &.{.{ 4, 1 }}, .b = &.{.{ 6, 1 }}, .c = &.{.{ 2, 1 }} },
        .{},
        // Both protected: o3 = in.
        .{ .c = &.{ .{ 3, 1 }, .{ 4, -1 } } },
    });
    try expectGroups(result, &.{ .non_linear, .became_linear, .retained_equality, .retained_constant, .linear });
    try expectRow(result.result.constraints[0], .{ .a = &.{.{ 4, 1 }}, .b = &.{.{ 6, 1 }}, .c = &.{.{ 2, 1 }} });
    try expectRow(result.result.constraints[1], .{ .c = &.{ .{ 1, 1 }, .{ 0, -49 } } });
    try expectRow(result.result.constraints[2], .{ .c = &.{ .{ 3, 1 }, .{ 4, -1 } } });
    try expectRow(result.result.constraints[3], .{ .c = &.{ .{ 2, 1 }, .{ 0, -9 } } });
    try expectRow(result.result.constraints[4], .{ .c = &.{ .{ 3, 1 }, .{ 4, -5 }, .{ 0, -1 } } });
    const raws = [_]?u32{ 5, 1, 7, 4, 0 };
    for (raws, result.origins) |raw, origin| try testing.expectEqual(raw, origin.raw);
    try testing.expectEqual(lane.Fate.equality, result.fates[7]);
    try testing.expectEqual(lane.Fate.constant, result.fates[5]);
    // Flattened: s7 resolves through x5 to the constant.
    try expectSubstitution(result, 7, &.{.{ 0, 7 }});
    try expectSubstitution(result, 5, &.{.{ 0, 7 }});
    try expectIds(result.witness, &.{ 0, 1, 2, 3, 4, 6 });
    try testing.expectEqual(@as(u32, 0), result.private_inputs_witness);
}

test "unused private inputs lose their wire, unused public inputs keep it" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, out 1, public ins 2 3, private ins 4 5: out = in2 * x4; in3 and x5 unused.
    const result = try run(state.allocator(), .{ .outputs = 1, .public_inputs = 2, .private_inputs = 2 }, &.{
        .{ .a = &.{.{ 2, 1 }}, .b = &.{.{ 4, 1 }}, .c = &.{.{ 1, 1 }} },
    });
    try testing.expectEqual(lane.Fate.kept, result.fates[3]);
    try testing.expectEqual(lane.Fate.unused, result.fates[5]);
    try expectIds(result.result.surviving_signals, &.{ 0, 1, 2, 3, 4, 5 });
    try expectIds(result.witness, &.{ 0, 1, 2, 3, 4 });
    try testing.expectEqual(@as(usize, 0), result.result.substitutions.len);
    try testing.expectEqual(@as(u32, 1), result.private_inputs_witness);
}

test "a substitution can empty a row, which is removed, and leave its signals unused" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    // 0, internals 1 2: s1 = s2 and the linear row 4*s1 - 4*s2 + 0 = 0.
    const result = try run(state.allocator(), .{ .internals = 2 }, &.{
        .{ .c = &.{ .{ 1, 1 }, .{ 2, -1 } } },
        .{ .c = &.{ .{ 1, 4 }, .{ 2, -4 }, .{ 0, 0 } } },
    });
    try testing.expectEqual(@as(usize, 0), result.result.constraints.len);
    try testing.expectEqual(lane.Fate.equality, result.fates[2]);
    try testing.expectEqual(lane.Fate.unused, result.fates[1]);
    try expectIds(result.witness, &.{0});
}

fn reversed(arena: std.mem.Allocator, raw: api.RawCircuit) !api.RawCircuit {
    var copy = raw;
    const rows = try arena.alloc(api.Constraint, raw.constraints.len);
    for (raw.constraints, rows) |source, *row| {
        row.* = source;
        inline for (.{ "a", "b", "c" }) |factor| {
            const terms = try arena.dupe(api.Term, @field(source, factor).terms);
            std.mem.reverse(api.Term, terms);
            @field(row, factor) = .{ .terms = terms };
        }
    }
    copy.constraints = rows;
    return copy;
}

test "results do not depend on map entry order, as with the reference's hashed maps" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{ "alias_graph", "components_nested", "row_grouping", "constants_folding" }) |case| {
        const loaded = try load(arena, case);
        const flipped = (try lane.simplifyDetailed(arena, try reversed(arena, loaded.raw.value))).value;
        try testing.expectEqual(@as(?[]const u8, null), try rowDifference(arena, flipped.result.constraints, loaded.golden.value));
        try testing.expectEqualSlices(lane.Fate, loaded.simplified.value.fates, flipped.fates);
        try testing.expectEqualSlices(lane.Origin, loaded.simplified.value.origins, flipped.origins);
    }
}

fn mulmod(a: u256, b: u256) u256 {
    return @intCast((@as(u512, a) * b) % modulus);
}

fn evaluate(terms: api.LinearCombination, witness: []const u256) u256 {
    var sum: u256 = 0;
    for (terms.terms) |term| sum = @intCast((@as(u257, sum) + mulmod(residue(term.coefficient), witness[term.signal.index()])) % modulus);
    return sum;
}

test "flattened substitutions reproduce eliminated values on a satisfying witness" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // 0, out 1, public in 2, private in 3, internals 4..7:
    // s4 = in; s5 = s4; x3 = s6; s6 = 11; s7 = 3*x3 + in; out = s5 * s7.
    const raw = try circuit(arena, .{ .outputs = 1, .public_inputs = 1, .private_inputs = 1, .internals = 4 }, &.{
        .{ .c = &.{ .{ 4, 1 }, .{ 2, -1 } } },
        .{ .c = &.{ .{ 5, 1 }, .{ 4, -1 } } },
        .{ .c = &.{ .{ 3, 1 }, .{ 6, -1 } } },
        .{ .c = &.{ .{ 6, 1 }, .{ 0, -11 } } },
        .{ .c = &.{ .{ 7, 1 }, .{ 3, -3 }, .{ 2, -1 } } },
        .{ .a = &.{.{ 5, 1 }}, .b = &.{.{ 7, 1 }}, .c = &.{.{ 1, 1 }} },
    });
    const in: u256 = 5;
    const witness = [_]u256{ 1, in * (33 + in), in, 11, in, in, 11, 33 + in };
    for (raw.constraints) |row| try testing.expectEqual(mulmod(evaluate(row.a, &witness), evaluate(row.b, &witness)), evaluate(row.c, &witness));
    const result = (try lane.simplifyDetailed(arena, raw)).value;
    for (result.result.constraints) |row| try testing.expectEqual(mulmod(evaluate(row.a, &witness), evaluate(row.b, &witness)), evaluate(row.c, &witness));
    try testing.expectEqual(@as(usize, 4), result.result.substitutions.len);
    for (result.result.substitutions) |substitution| {
        try testing.expectEqual(witness[substitution.signal.index()], evaluate(substitution.value, &witness));
        for (substitution.value.terms) |term| try testing.expect(result.fates[term.signal.index()] == .kept);
    }
}

test "malformed circuits are rejected" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.InvalidCircuit, lane.simplify(arena, try circuit(arena, .{ .internals = 1 }, &.{.{ .c = &.{ .{ 2, 1 }, .{ 1, -1 } } }})));
    // The reference asserts a nonzero coefficient when clearing a constant equality.
    try testing.expectError(error.InvalidCircuit, lane.simplify(arena, try circuit(arena, .{ .internals = 1 }, &.{.{ .c = &.{ .{ 1, 0 }, .{ 0, 3 } } }})));
    var duplicate = try circuit(arena, .{ .internals = 1 }, &.{.{ .c = &.{ .{ 1, 1 }, .{ 1, 2 } } }});
    try testing.expectError(error.InvalidCircuit, lane.simplify(arena, duplicate));
    duplicate.constraints = &.{};
    duplicate.signals = &.{};
    try testing.expectError(error.InvalidCircuit, lane.simplify(arena, duplicate));
}

test "the O2 engine without its linear pass rejects what simplify rejects, the first failing row first" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var cases: std.ArrayList(api.RawCircuit) = .empty;
    try cases.append(arena, try circuit(arena, .{ .internals = 1 }, &.{.{ .c = &.{ .{ 2, 1 }, .{ 1, -1 } } }}));
    try cases.append(arena, try circuit(arena, .{ .internals = 1 }, &.{.{ .c = &.{ .{ 1, 0 }, .{ 0, 3 } } }}));
    try cases.append(arena, try circuit(arena, .{ .internals = 1 }, &.{.{ .c = &.{ .{ 1, 1 }, .{ 1, 2 } } }}));
    var empty = try circuit(arena, .{ .internals = 1 }, &.{});
    empty.signals = &.{};
    try cases.append(arena, empty);
    // Rows far apart, so the lanes read them in different chunks: a non-canonical coefficient, then a signal out
    // of range, in both orders.
    for ([_]bool{ false, true }) |swapped| {
        const specs = try arena.alloc(Spec, 40_000);
        for (specs, 0..) |*spec, index| spec.* = if (index % 2 == 0) .{ .c = &.{ .{ 1, 1 }, .{ 2, -1 } } } else .{ .a = &.{.{ 1, 1 }}, .b = &.{.{ 2, 1 }}, .c = &.{.{ 3, 1 }} };
        var raw = try circuit(arena, .{ .outputs = 1, .internals = 2 }, specs);
        const rows = @constCast(raw.constraints);
        const out_of_range = try lc(arena, &.{.{ 9, 1 }});
        const non_canonical = try arena.dupe(api.Term, rows[1].c.terms);
        non_canonical[0].coefficient = .{ .little_endian = @splat(0xff) };
        rows[if (swapped) 30_001 else 12_001].c = .{ .terms = non_canonical };
        rows[if (swapped) 12_001 else 30_001].c = out_of_range;
        raw.constraints = rows;
        try cases.append(arena, raw);
    }
    for (cases.items) |raw| {
        const expected = if (lane.simplify(arena, raw)) |_| error.TestUnexpectedResult else |err| err;
        try testing.expect(expected != error.TestUnexpectedResult);
        try testing.expectError(expected, lane.simplifyFull(arena, raw, .{ .linear = false }));
    }
}

test "simplify publishes a standalone owned result" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    const raw = try circuit(state.allocator(), .{ .outputs = 1, .public_inputs = 1, .internals = 1 }, &.{
        .{ .c = &.{ .{ 3, 1 }, .{ 2, -1 } } },
        .{ .a = &.{.{ 3, 1 }}, .b = &.{.{ 3, 1 }}, .c = &.{.{ 1, 1 }} },
    });
    var owned = try lane.simplify(testing.allocator, raw);
    defer owned.deinit();
    state.deinit();
    try testing.expectEqual(@as(usize, 1), owned.value.constraints.len);
    try expectRow(owned.value.constraints[0], .{ .a = &.{.{ 2, 1 }}, .b = &.{.{ 2, 1 }}, .c = &.{.{ 1, 1 }} });
    try expectIds(owned.value.surviving_signals, &.{ 0, 1, 2 });
    try testing.expectEqual(@as(usize, 1), owned.value.substitutions.len);
}

test "allocation failures propagate" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const raw = try circuit(state.allocator(), .{ .outputs = 1, .public_inputs = 1, .internals = 2 }, &.{
        .{ .c = &.{ .{ 3, 1 }, .{ 2, -1 } } },
        .{ .c = &.{ .{ 4, 1 }, .{ 0, -3 } } },
        .{ .a = &.{.{ 3, 1 }}, .b = &.{.{ 4, 1 }}, .c = &.{.{ 1, 1 }} },
    });
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn attempt(allocator: std.mem.Allocator, circuit_value: api.RawCircuit) !void {
            var owned = try lane.simplifyDetailed(allocator, circuit_value);
            owned.deinit();
        }
    }.attempt, .{raw});
}
