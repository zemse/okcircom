const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const o1 = @import("o1");
const output = @import("output");
const artifact_diff = @import("artifact_diff");

const testing = std.testing;

test "lane is registered as implemented" {
    try testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
}

// Reference-derived check independent of elaboration. Each accepted B04 case's `--O0` golden decodes into the
// raw circuit O1 starts from (`o1.fromDecoded`). Numbering it by identity must reproduce the O0 golden, and
// numbering its O1 result must reproduce the O1 golden, byte for byte through the B06 writers.

const accepted = [_][]const u8{
    "alias_graph",            "arith_basic",             "arith_bitwise_shift", "arith_compare",      "arith_compound",
    "cancellation_zero",      "components_nested",       "components_simple",   "constants_folding",  "io_private_only",
    "io_public_outputs_only", "linear_quadratic",        "numbering_256",       "numbering_65536",    "probe_conflicting_constants",
    "probe_shift_moderate",   "public_private_io",       "row_grouping",
    // B15 O1 adversarial cases.
           "alias_cancellation", "alias_cross_component",
    "alias_cross_cycle",      "alias_protected_cluster",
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

fn expectArtifacts(arena: std.mem.Allocator, case: []const u8, mode: []const u8, circuit: api.ArtifactCircuit) !void {
    const r1cs = try output.r1cs(arena, circuit);
    const sym = try output.symbols(arena, circuit);
    const golden_r1cs = try readCapture(arena, case, mode, "main.r1cs");
    const golden_sym = try readCapture(arena, case, mode, "main.sym");
    if (try artifact_diff.compare(arena, .r1cs, golden_r1cs, r1cs.value)) |difference| {
        std.debug.print("{s} {s} r1cs differs: {any}\n", .{ case, mode, difference });
        return error.TestUnexpectedResult;
    }
    if (try artifact_diff.compare(arena, .sym, golden_sym, sym.value)) |difference| {
        std.debug.print("{s} {s} sym differs: {any}\n", .{ case, mode, difference });
        return error.TestUnexpectedResult;
    }
}

test "decoded O0 goldens renumber to the O0 and O1 goldens byte for byte" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (accepted) |case| {
        const o0 = try artifact_diff.decode(arena, try readCapture(arena, case, "o0", "main.r1cs"));
        const o0_symbols = try artifact_diff.symbols(arena, try readCapture(arena, case, "o0", "main.sym"));
        const raw = try o1.fromDecoded(arena, o0.value, o0_symbols.value);
        try expectArtifacts(arena, case, "o0", (try lane.identity(arena, raw.value)).value);
        const simplified = try o1.simplifyDetailed(arena, raw.value);
        const kept = try lane.keptSignals(arena, raw.value, simplified.value.result);
        try testing.expectEqualSlices(api.SignalId, simplified.value.witness, kept);
        const numbered = try lane.number(arena, raw.value, simplified.value.result);
        try expectArtifacts(arena, case, "o1", numbered.value);
        const map = try lane.extraction(arena, numbered.value);
        try testing.expectEqualSlices(api.SignalId, kept, map.value);
    }
}

// ------------------------------------------------------------------ synthetic circuits

fn element(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn id(index: u32) api.SignalId {
    return @fromBackingInt(index);
}

fn term(signal: u32, coefficient: u256) api.Term {
    return .{ .signal = id(signal), .coefficient = element(coefficient) };
}

const Kind = @FieldType(api.Signal, "kind");

/// main.o (output), main.a (public input), main.b, main.c (private inputs), main.t (internal).
const signals = blk: {
    const names = [_][]const u8{ "", "main.o", "main.a", "main.b", "main.c", "main.t" };
    const kinds = [_]Kind{ .constant, .public_output, .public_input, .private_input, .private_input, .internal };
    var list: [names.len]api.Signal = undefined;
    for (&list, names, kinds, 0..) |*signal, name, kind, index| signal.* = .{ .id = @fromBackingInt(index), .label = index, .instance = @fromBackingInt(0), .name = name, .kind = kind };
    break :blk list;
};

const circuit_raw: api.RawCircuit = .{
    .signals = &signals,
    .constraints = &.{},
    .protected_signals = &.{ id(0), id(1), id(2) },
    .public_outputs = 1,
    .public_inputs = 1,
    .private_inputs = 2,
    .label_count = 6,
};

// o = b * b; t = c eliminated into c; a unused.
const row: api.Constraint = .{ .a = .{ .terms = &.{term(3, 1)} }, .b = .{ .terms = &.{term(3, 1)} }, .c = .{ .terms = &.{term(1, 1)} } };
const result: api.O1Result = .{
    .constraints = &.{row},
    .substitutions = &.{.{ .signal = id(5), .value = .{ .terms = &.{term(4, 1)} } }},
    .surviving_signals = &.{ id(0), id(1), id(2), id(3), id(4) },
};

test "unused private inputs lose their wire and unused public inputs keep one" {
    var numbered = try lane.number(testing.allocator, circuit_raw, result);
    defer numbered.deinit();
    const circuit = numbered.value;
    try testing.expectEqualSlices(u64, &.{ 0, 1, 2, 3 }, circuit.wire_to_label);
    try testing.expectEqual(@as(usize, signals.len), circuit.signal_to_wire.len);
    try testing.expectEqual(@as(?api.WireId, null), circuit.signal_to_wire[4]);
    try testing.expectEqual(@as(?api.WireId, null), circuit.signal_to_wire[5]);
    try testing.expectEqual(@as(usize, 2), circuit.signal_to_wire[2].?.index());
    // Header counts stay raw: two private inputs although only one keeps a wire.
    try testing.expectEqual(@as(u32, 2), circuit.private_inputs);
    try testing.expectEqual(@as(u64, 6), circuit.label_count);
    try testing.expectEqual(@as(usize, 5), circuit.symbols.len);
    try testing.expectEqualStrings("main.t", circuit.symbols[4].name);
    try testing.expectEqual(@as(?api.WireId, null), circuit.symbols[4].wire);
    var map = try lane.extraction(testing.allocator, circuit);
    defer map.deinit();
    try testing.expectEqualSlices(api.SignalId, &.{ id(0), id(1), id(2), id(3) }, map.value);

    var bytes = try output.symbols(testing.allocator, circuit);
    defer bytes.deinit();
    try testing.expectEqualStrings("1,1,0,main.o\n2,2,0,main.a\n3,3,0,main.b\n4,-1,0,main.c\n5,-1,0,main.t\n", bytes.value);
}

test "the published circuit owns its rows and names" {
    var names: [signals.len][6]u8 = undefined;
    var copies = signals;
    for (&copies, &names) |*signal, *name| {
        @memcpy(name[0..signal.name.len], signal.name);
        signal.name = name[0..signal.name.len];
    }
    var terms = [_]api.Term{term(1, 1)};
    var input = circuit_raw;
    input.signals = &copies;
    var simplified = result;
    simplified.constraints = &.{.{ .a = row.a, .b = row.b, .c = .{ .terms = &terms } }};
    var numbered = try lane.number(testing.allocator, input, simplified);
    defer numbered.deinit();
    for (&names) |*name| @memset(name, 'x');
    terms[0] = term(2, 7);
    try testing.expectEqualStrings("main.o", numbered.value.symbols[0].name);
    try testing.expectEqual(@as(usize, 1), numbered.value.constraints[0].c.terms[0].signal.index());
}

test "identity numbering keeps every signal on its own wire" {
    var numbered = try lane.identity(testing.allocator, circuit_raw);
    defer numbered.deinit();
    try testing.expectEqualSlices(u64, &.{ 0, 1, 2, 3, 4, 5 }, numbered.value.wire_to_label);
    for (numbered.value.signal_to_wire, 0..) |wire, index| try testing.expectEqual(index, wire.?.index());
}

test "inconsistent O1 results are rejected" {
    const cases = [_]api.O1Result{
        // A protected signal eliminated.
        .{ .constraints = result.constraints, .substitutions = &.{}, .surviving_signals = &.{ id(0), id(1), id(3) } },
        // A survivor listed twice.
        .{ .constraints = result.constraints, .substitutions = &.{}, .surviving_signals = &.{ id(0), id(1), id(2), id(3), id(3) } },
        // A survivor also substituted.
        .{ .constraints = result.constraints, .substitutions = &.{.{ .signal = id(3), .value = .{ .terms = &.{} } }}, .surviving_signals = result.surviving_signals },
        // A row on an eliminated signal.
        .{ .constraints = result.constraints, .substitutions = &.{}, .surviving_signals = &.{ id(0), id(1), id(2) } },
        // A survivor out of range.
        .{ .constraints = &.{}, .substitutions = &.{}, .surviving_signals = &.{ id(0), id(1), id(2), id(9) } },
    };
    for (cases) |case| try testing.expectError(error.InvalidCircuit, lane.number(testing.allocator, circuit_raw, case));
    var malformed = circuit_raw;
    malformed.signals = signals[1..];
    try testing.expectError(error.InvalidCircuit, lane.identity(testing.allocator, malformed));
    malformed = circuit_raw;
    malformed.private_inputs = 4;
    try testing.expectError(error.InvalidCircuit, lane.number(testing.allocator, malformed, result));
}

fn numberOnce(allocator: std.mem.Allocator) !void {
    var numbered = try lane.number(allocator, circuit_raw, result);
    defer numbered.deinit();
    var map = try lane.extraction(allocator, numbered.value);
    map.deinit();
}

test "allocation failures propagate" {
    try testing.checkAllAllocationFailures(testing.allocator, numberOnce, .{});
}
