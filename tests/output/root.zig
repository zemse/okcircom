const std = @import("std");
const api = @import("api");
const driver = @import("driver");
const lane = @import("lane");
const artifact_diff = @import("artifact_diff");

const testing = std.testing;
const minus_one: u256 = api.field_modulus - 1;

fn fe(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn signal(index: usize) api.SignalId {
    return @fromBackingInt(@intCast(index));
}

fn wire(index: usize) api.WireId {
    return @fromBackingInt(@intCast(index));
}

fn term(index: usize, value: u256) api.Term {
    return .{ .signal = signal(index), .coefficient = fe(value) };
}

fn lc(terms: []const api.Term) api.LinearCombination {
    return .{ .terms = terms };
}

// Original signals 0..5; signals 3 and 5 are eliminated. Terms are deliberately supplied out of byte-key order.
const base_constraints = [_]api.Constraint{
    .{ .a = lc(&.{term(2, 1)}), .b = lc(&.{term(4, 1)}), .c = lc(&.{term(1, 1)}) },
    .{ .a = lc(&.{ term(2, minus_one), term(0, 5) }), .b = lc(&.{term(0, 1)}), .c = lc(&.{}) },
    .{ .a = lc(&.{term(4, 7)}), .b = lc(&.{term(1, 2)}), .c = lc(&.{ term(2, 1), term(0, 3) }) },
};
const base_signal_to_wire = [_]?api.WireId{ wire(0), wire(1), wire(2), null, wire(3), null };
const base_symbols = [_]api.Symbol{
    .{ .label = 1, .wire = wire(1), .instance = @fromBackingInt(0), .name = "main.out" },
    .{ .label = 2, .wire = wire(2), .instance = @fromBackingInt(0), .name = "main.in" },
    .{ .label = 3, .wire = null, .instance = @fromBackingInt(1), .name = "main.sub.tmp" },
    .{ .label = 4, .wire = wire(3), .instance = @fromBackingInt(0), .name = "main.priv" },
    .{ .label = 5, .wire = null, .instance = @fromBackingInt(1), .name = "main.sub.a,b" },
};
const base: api.ArtifactCircuit = .{
    .constraints = &base_constraints,
    .signal_to_wire = &base_signal_to_wire,
    .wire_to_label = &.{ 0, 1, 2, 4 },
    .symbols = &base_symbols,
    .public_outputs = 1,
    .public_inputs = 1,
    .private_inputs = 1,
    .label_count = 6,
};
const base_symbols_text =
    "1,1,0,main.out\n" ++
    "2,2,0,main.in\n" ++
    "3,-1,1,main.sub.tmp\n" ++
    "4,3,0,main.priv\n" ++
    "5,-1,1,main.sub.a,b\n";

const WireTerm = struct { u32, u256 };
const WireRow = struct { a: []const WireTerm, b: []const WireTerm, c: []const WireTerm };

fn int(list: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try list.appendSlice(testing.allocator, &bytes);
}

/// Hand layout from the iden3 format in Circom's physical order; terms are given already in expected file order.
fn expectedR1cs(rows: []const WireRow, wire_to_label: []const u64, counts: [3]u32, labels: u64) ![]u8 {
    var file: std.ArrayList(u8) = .empty;
    errdefer file.deinit(testing.allocator);
    try file.appendSlice(testing.allocator, "r1cs");
    try int(&file, u32, 1);
    try int(&file, u32, 3);
    var constraints: std.ArrayList(u8) = .empty;
    defer constraints.deinit(testing.allocator);
    for (rows) |row| {
        for ([_][]const WireTerm{ row.a, row.b, row.c }) |terms| {
            try int(&constraints, u32, @intCast(terms.len));
            for (terms) |entry| {
                try int(&constraints, u32, entry[0]);
                try int(&constraints, u256, entry[1]);
            }
        }
    }
    try int(&file, u32, 2);
    try int(&file, u64, constraints.items.len);
    try file.appendSlice(testing.allocator, constraints.items);
    try int(&file, u32, 1);
    try int(&file, u64, 64);
    try int(&file, u32, 32);
    try int(&file, u256, api.field_modulus);
    try int(&file, u32, @intCast(wire_to_label.len));
    for (counts) |count| try int(&file, u32, count);
    try int(&file, u64, labels);
    try int(&file, u32, @intCast(rows.len));
    try int(&file, u32, 3);
    try int(&file, u64, wire_to_label.len * 8);
    for (wire_to_label) |label| try int(&file, u64, label);
    return file.toOwnedSlice(testing.allocator);
}

fn expectSame(kind: api.ArtifactKind, expected: []const u8, actual: []const u8) !void {
    const location = (try artifact_diff.locate(kind, expected, actual)) orelse return;
    var text: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    artifact_diff.explain(&writer, location, expected, actual) catch {};
    std.debug.print("{s}\n", .{writer.buffered()});
    return error.TestExpectedEqual;
}

test "lane support is enabled" {
    try lane.checkSupport();
    try testing.expect(!lane.bootstrap_stub);
}

test "synthetic circuit encodes exact Circom layout and byte-key term order" {
    var bytes = try lane.r1cs(testing.allocator, base);
    defer bytes.deinit();
    const expected = try expectedR1cs(&.{
        .{ .a = &.{.{ 2, 1 }}, .b = &.{.{ 3, 1 }}, .c = &.{.{ 1, 1 }} },
        .{ .a = &.{ .{ 0, 5 }, .{ 2, minus_one } }, .b = &.{.{ 0, 1 }}, .c = &.{} },
        .{ .a = &.{.{ 3, 7 }}, .b = &.{.{ 1, 2 }}, .c = &.{ .{ 0, 3 }, .{ 2, 1 } } },
    }, &.{ 0, 1, 2, 4 }, .{ 1, 1, 1 }, 6);
    defer testing.allocator.free(expected);
    try expectSame(.r1cs, expected, bytes.value);
    // magic, version, count, 3 section records, 64-byte header, 10 terms, 9 term counts, 4 labels.
    try testing.expectEqual(@as(usize, 12 + 36 + 64 + 10 * 36 + 9 * 4 + 4 * 8), bytes.value.len);

    var decoded = try artifact_diff.decode(testing.allocator, bytes.value);
    defer decoded.deinit();
    const value = decoded.value;
    try testing.expectEqualSlices(u32, &lane.section_order, &.{ value.sections[0].kind, value.sections[1].kind, value.sections[2].kind });
    try testing.expectEqual(@as(u64, 24), value.sections[0].offset);
    try testing.expectEqual(api.DecodedHeader{ .field_bytes = 32, .modulus = value.header.modulus, .wires = 4, .public_outputs = 1, .public_inputs = 1, .private_inputs = 1, .labels = 6, .constraints = 3 }, value.header);
    try testing.expectEqual(api.field_modulus, std.mem.readInt(u256, &value.header.modulus, .little));
    try testing.expectEqualSlices(u64, &.{ 0, 1, 2, 4 }, value.wire_to_label);
    try testing.expectEqual(@as(?artifact_diff.OrderViolation, null), artifact_diff.orderViolation(value));

    var text = try lane.symbols(testing.allocator, base);
    defer text.deinit();
    try expectSame(.sym, base_symbols_text, text.value);
    var parsed = try artifact_diff.symbols(testing.allocator, text.value);
    defer parsed.deinit();
    try testing.expectEqual(base_symbols.len, parsed.value.len);
    try testing.expectEqualStrings("main.sub.a,b", parsed.value[4].name);
    try testing.expectEqual(@as(?api.WireId, null), parsed.value[2].wire);
}

test "term keys agree with the independent decoder comparator at byte boundaries" {
    const boundaries = [_]u32{ 0, 1, 2, 127, 128, 254, 255, 256, 257, 511, 512, 65279, 65280, 65534, 65535, 65536, 65537, 16777215, 16777216, 16777217, std.math.maxInt(u32) - 1, std.math.maxInt(u32) };
    for (boundaries) |left| for (boundaries) |right| {
        try testing.expectEqual(artifact_diff.byteKeyLess(left, right), lane.termKey(left) < lane.termKey(right));
    };
    var prng: std.Random.DefaultPrng = .init(0x06);
    const random = prng.random();
    for (0..20000) |_| {
        const shift = random.intRangeAtMost(u5, 0, 31);
        const left = random.int(u32) >> shift;
        const right = random.int(u32) >> random.intRangeAtMost(u5, 0, 31);
        try testing.expectEqual(artifact_diff.byteKeyLess(left, right), lane.termKey(left) < lane.termKey(right));
    }
}

fn identityCircuit(allocator: std.mem.Allocator, wires: usize, constraints: []const api.Constraint) !struct { []?api.WireId, []u64, api.ArtifactCircuit } {
    const signal_to_wire = try allocator.alloc(?api.WireId, wires);
    errdefer allocator.free(signal_to_wire);
    const wire_to_label = try allocator.alloc(u64, wires);
    for (signal_to_wire, wire_to_label, 0..) |*mapped, *label, index| {
        mapped.* = wire(index);
        label.* = index;
    }
    return .{ signal_to_wire, wire_to_label, .{ .constraints = constraints, .signal_to_wire = signal_to_wire, .wire_to_label = wire_to_label, .symbols = &.{}, .public_outputs = 1, .public_inputs = 0, .private_inputs = 0, .label_count = wires } };
}

test "boundary wire IDs 255/256 and 65535/65536 follow little-endian byte keys, not numeric order" {
    const ids = [_]usize{ 0, 1, 255, 256, 257, 65535, 65536 };
    var terms: [ids.len]api.Term = undefined;
    for (&terms, ids) |*entry, id| entry.* = term(id, id + 1);
    const rows = [_]api.Constraint{.{ .a = lc(&terms), .b = lc(&.{}), .c = lc(&.{}) }};
    const signal_to_wire, const wire_to_label, const circuit = try identityCircuit(testing.allocator, 65537, &rows);
    defer testing.allocator.free(signal_to_wire);
    defer testing.allocator.free(wire_to_label);
    var bytes = try lane.r1cs(testing.allocator, circuit);
    defer bytes.deinit();
    var decoded = try artifact_diff.decode(testing.allocator, bytes.value);
    defer decoded.deinit();
    const written = decoded.value.rows[0].a;
    const order = [_]u32{ 0, 65536, 256, 1, 257, 255, 65535 };
    try testing.expectEqual(order.len, written.len);
    for (order, written) |id, entry| {
        try testing.expectEqual(id, entry.wire);
        try testing.expectEqual(@as(u256, id) + 1, std.mem.readInt(u256, &entry.coefficient, .little));
    }
    try testing.expectEqual(@as(?artifact_diff.OrderViolation, null), artifact_diff.orderViolation(decoded.value));
    // Wire IDs are always padded to four bytes after ordering.
    try testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0 }, bytes.value[24 + 4 + 36 ..][0..4]);
}

test "term counts at 255/256 and 65535/65536 are written in full" {
    const counts = [_]usize{ 255, 256, 65535, 65536 };
    var storage: [counts.len][]api.Term = undefined;
    for (&storage, counts) |*slot, count| {
        slot.* = try testing.allocator.alloc(api.Term, count);
        for (slot.*, 0..) |*entry, index| entry.* = term(count - 1 - index, 1);
    }
    defer for (storage) |slot| testing.allocator.free(slot);
    const rows = [_]api.Constraint{
        .{ .a = lc(storage[0]), .b = lc(storage[1]), .c = lc(storage[2]) },
        .{ .a = lc(storage[3]), .b = lc(&.{}), .c = lc(storage[0]) },
    };
    const signal_to_wire, const wire_to_label, const circuit = try identityCircuit(testing.allocator, 65536, &rows);
    defer testing.allocator.free(signal_to_wire);
    defer testing.allocator.free(wire_to_label);
    var bytes = try lane.r1cs(testing.allocator, circuit);
    defer bytes.deinit();
    var decoded = try artifact_diff.decode(testing.allocator, bytes.value);
    defer decoded.deinit();
    const value = decoded.value;
    try testing.expectEqual(@as(u64, 4 * 6 + 36 * (255 * 2 + 256 + 65535 + 65536)), value.sections[0].length);
    try testing.expectEqual(@as(usize, 255), value.rows[0].a.len);
    try testing.expectEqual(@as(usize, 256), value.rows[0].b.len);
    try testing.expectEqual(@as(usize, 65535), value.rows[0].c.len);
    try testing.expectEqual(@as(usize, 65536), value.rows[1].a.len);
    try testing.expectEqual(@as(usize, 0), value.rows[1].b.len);
    try testing.expectEqual(@as(?artifact_diff.OrderViolation, null), artifact_diff.orderViolation(value));
    try testing.expectEqual(@as(u32, 65536), std.mem.readInt(u32, bytes.value[@intCast(value.sections[0].offset + 4 * 3 + 36 * (255 + 256 + 65535))..][0..4], .little));
}

test "explicit zero coefficients and empty rows are emitted, never filtered" {
    const rows = [_]api.Constraint{
        .{ .a = lc(&.{ term(4, 0), term(0, 0) }), .b = lc(&.{}), .c = lc(&.{term(1, 0)}) },
        .{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{}) },
    };
    var circuit = base;
    circuit.constraints = &rows;
    var bytes = try lane.r1cs(testing.allocator, circuit);
    defer bytes.deinit();
    const expected = try expectedR1cs(&.{
        .{ .a = &.{ .{ 0, 0 }, .{ 3, 0 } }, .b = &.{}, .c = &.{.{ 1, 0 }} },
        .{ .a = &.{}, .b = &.{}, .c = &.{} },
    }, &.{ 0, 1, 2, 4 }, .{ 1, 1, 1 }, 6);
    defer testing.allocator.free(expected);
    try expectSame(.r1cs, expected, bytes.value);
    var decoded = try artifact_diff.decode(testing.allocator, bytes.value);
    defer decoded.deinit();
    try testing.expectEqual(@as(u32, 2), decoded.value.header.constraints);
    try testing.expectEqual(@as(usize, 2), decoded.value.rows[0].a.len);
}

test "invalid final circuits are rejected before any bytes are produced" {
    const Case = struct { api.Failure, api.ArtifactCircuit };
    var cases: std.ArrayList(Case) = .empty;
    defer cases.deinit(testing.allocator);
    const rows = struct {
        const unmapped = [_]api.Constraint{.{ .a = lc(&.{term(3, 1)}), .b = lc(&.{}), .c = lc(&.{}) }};
        const outside = [_]api.Constraint{.{ .a = lc(&.{term(6, 1)}), .b = lc(&.{}), .c = lc(&.{}) }};
        const duplicate = [_]api.Constraint{.{ .a = lc(&.{}), .b = lc(&.{ term(1, 1), term(1, 2) }), .c = lc(&.{}) }};
        const noncanonical = [_]api.Constraint{.{ .a = lc(&.{}), .b = lc(&.{}), .c = lc(&.{term(1, api.field_modulus)}) }};
        const reused = [_]api.Constraint{.{ .a = lc(&.{term(1, 1)}), .b = lc(&.{term(1, 1)}), .c = lc(&.{term(1, 1)}) }};
        const colliding_map = [_]?api.WireId{ wire(0), wire(1), wire(2), wire(1), wire(3), null };
        const colliding = [_]api.Constraint{.{ .a = lc(&.{ term(1, 1), term(3, 1) }), .b = lc(&.{}), .c = lc(&.{}) }};
        const wide_map = [_]?api.WireId{ wire(0), wire(4) };
    };
    for ([_]struct { api.Failure, []const api.Constraint }{
        .{ error.InvalidCircuit, &rows.unmapped },
        .{ error.InvalidCircuit, &rows.outside },
        .{ error.InvalidCircuit, &rows.duplicate },
        .{ error.NonCanonical, &rows.noncanonical },
    }) |entry| {
        var circuit = base;
        circuit.constraints = entry[1];
        try cases.append(testing.allocator, .{ entry[0], circuit });
    }
    var colliding = base;
    colliding.signal_to_wire = &rows.colliding_map;
    colliding.constraints = &rows.colliding;
    try cases.append(testing.allocator, .{ error.InvalidCircuit, colliding });
    var wide = base;
    wide.signal_to_wire = &rows.wide_map;
    try cases.append(testing.allocator, .{ error.InvalidCircuit, wide });
    var empty = base;
    empty.wire_to_label = &.{};
    try cases.append(testing.allocator, .{ error.InvalidCircuit, empty });
    var no_constant = base;
    no_constant.wire_to_label = &.{ 1, 0, 2, 4 };
    try cases.append(testing.allocator, .{ error.InvalidCircuit, no_constant });
    var label = base;
    label.wire_to_label = &.{ 0, 1, 2, 6 };
    try cases.append(testing.allocator, .{ error.InvalidCircuit, label });
    var labels = base;
    labels.label_count = 3;
    labels.symbols = &.{};
    try cases.append(testing.allocator, .{ error.InvalidCircuit, labels });
    var public = base;
    public.public_outputs = 2;
    public.public_inputs = 2;
    try cases.append(testing.allocator, .{ error.InvalidCircuit, public });
    for (cases.items) |case| try testing.expectError(case[0], lane.r1cs(testing.allocator, case[1]));

    // The same signal may appear once in each factor of a row.
    var reused = base;
    reused.constraints = &rows.reused;
    var accepted = try lane.r1cs(testing.allocator, reused);
    accepted.deinit();
}

test "invalid symbol records are rejected" {
    const invalid = [_]api.Symbol{
        .{ .label = 6, .wire = null, .instance = @fromBackingInt(0), .name = "main.x" },
        .{ .label = 1, .wire = wire(4), .instance = @fromBackingInt(0), .name = "main.x" },
        .{ .label = 1, .wire = wire(1), .instance = @fromBackingInt(0), .name = "" },
        .{ .label = 1, .wire = wire(1), .instance = @fromBackingInt(0), .name = "main.x\nmain.y" },
    };
    for (invalid) |symbol| {
        var circuit = base;
        circuit.symbols = &.{symbol};
        try testing.expectError(error.InvalidCircuit, lane.symbols(testing.allocator, circuit));
    }
    var empty = base;
    empty.symbols = &.{};
    var text = try lane.symbols(testing.allocator, empty);
    defer text.deinit();
    try testing.expectEqual(@as(usize, 0), text.value.len);
}

test "writer failures surface as Io at every truncation point" {
    var encoder: lane.Encoder = .init(testing.allocator);
    defer encoder.deinit();
    const length: usize = @intCast(try encoder.check(base));
    const buffer = try testing.allocator.alloc(u8, length);
    defer testing.allocator.free(buffer);
    for (0..length) |limit| {
        var writer: std.Io.Writer = .fixed(buffer[0..limit]);
        try testing.expectError(error.Io, encoder.write(base, &writer));
    }
    var failing: std.Io.Writer = .failing;
    try testing.expectError(error.Io, encoder.write(base, &failing));
    var writer: std.Io.Writer = .fixed(buffer);
    try encoder.write(base, &writer);
    var fresh = try lane.r1cs(testing.allocator, base);
    defer fresh.deinit();
    try testing.expectEqualSlices(u8, fresh.value, buffer);

    const symbols_length: usize = @intCast(try lane.symbolsLength(base));
    try testing.expectEqual(base_symbols_text.len, symbols_length);
    var text: [base_symbols_text.len]u8 = undefined;
    for (0..symbols_length) |limit| {
        var truncated: std.Io.Writer = .fixed(text[0..limit]);
        try testing.expectError(error.Io, lane.writeSymbols(base, &truncated));
    }
}

test "a reused encoder matches fresh encodings across circuits" {
    var encoder: lane.Encoder = .init(testing.allocator);
    defer encoder.deinit();
    const rows = [_]api.Constraint{.{ .a = lc(&.{ term(4, 3), term(1, 1) }), .b = lc(&.{term(0, 1)}), .c = lc(&.{term(2, 9)}) }};
    var other = base;
    other.constraints = &rows;
    for ([_]api.ArtifactCircuit{ base, other, base, other }) |circuit| {
        var reused = try lane.encodeR1cs(&encoder, testing.allocator, circuit);
        defer reused.deinit();
        var fresh = try lane.r1cs(testing.allocator, circuit);
        defer fresh.deinit();
        try testing.expectEqualSlices(u8, fresh.value, reused.value);
    }
    var invalid = base;
    invalid.constraints = &.{.{ .a = lc(&.{ term(1, 1), term(1, 1) }), .b = lc(&.{}), .c = lc(&.{}) }};
    try testing.expectError(error.InvalidCircuit, lane.encodeR1cs(&encoder, testing.allocator, invalid));
    var after = try lane.encodeR1cs(&encoder, testing.allocator, base);
    after.deinit();
}

fn encodeBoth(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) !void {
    var bytes = try lane.r1cs(allocator, circuit);
    defer bytes.deinit();
    var text = try lane.symbols(allocator, circuit);
    defer text.deinit();
    try testing.expectEqual(@as(usize, 540), bytes.value.len);
    try testing.expectEqualStrings(base_symbols_text, text.value);
}

test "writers propagate allocation failures without leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, encodeBoth, .{base});
}

test "circuits past the lane threshold encode as the single-thread writers and fail at the first bad row" {
    const allocator = testing.allocator;
    const count = 30_000;
    const rows = try allocator.alloc(api.Constraint, count);
    defer allocator.free(rows);
    const terms = try allocator.alloc(api.Term, 4 * count);
    defer allocator.free(terms);
    const symbols = try allocator.alloc(api.Symbol, count);
    defer allocator.free(symbols);
    for (rows, symbols, 0..) |*row, *symbol, index| {
        const own = terms[4 * index ..][0..4];
        own.* = .{ term(1 + index % 300, index + 1), term(0, index), term(301 + index * 7 % 300, 2), term(650, minus_one - index) };
        row.* = .{ .a = lc(own[0..2]), .b = lc(own[2..3]), .c = lc(own[3..4]) };
        symbol.* = .{ .label = index % 700, .wire = if (index % 3 == 0) null else wire(index % 700), .instance = @fromBackingInt(@intCast(index)), .name = "main.x[2].y" };
    }
    const signal_to_wire, const wire_to_label, var circuit = try identityCircuit(allocator, 700, rows);
    defer allocator.free(signal_to_wire);
    defer allocator.free(wire_to_label);
    circuit.symbols = symbols;

    var encoder: lane.Encoder = .init(allocator);
    defer encoder.deinit();
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    try encoder.write(circuit, &expected.writer);
    var bytes = try lane.r1cs(allocator, circuit);
    defer bytes.deinit();
    try testing.expectEqualSlices(u8, expected.written(), bytes.value);
    expected.clearRetainingCapacity();
    try lane.writeSymbols(circuit, &expected.writer);
    var text = try lane.symbols(allocator, circuit);
    defer text.deinit();
    try testing.expectEqualStrings(expected.written(), text.value);

    // A repeated wire and a non-canonical coefficient in rows of different chunks: the earlier row's failure wins.
    const repeated = [_]api.Term{ term(5, 1), term(5, 2) };
    const noncanonical = [_]api.Term{term(6, api.field_modulus)};
    for ([_][2]usize{ .{ 20_000, 25_000 }, .{ 25_000, 20_000 } }) |at| {
        const kept = .{ rows[at[0]].a, rows[at[1]].b };
        rows[at[0]].a = lc(&repeated);
        rows[at[1]].b = lc(&noncanonical);
        const failure = if (at[0] < at[1]) error.InvalidCircuit else error.NonCanonical;
        try testing.expectError(failure, lane.r1cs(allocator, circuit));
        rows[at[0]].a, rows[at[1]].b = kept;
    }
    symbols[29_000].name = "";
    try testing.expectError(error.InvalidCircuit, lane.symbols(allocator, circuit));
}

const FakePublication = struct {
    staged: bool = false,
    written: usize = 0,
    committed: bool = false,
    aborted: bool = false,
    fail_write: ?usize = null,
    r1cs: [1024]u8 = undefined,
    r1cs_length: usize = 0,

    fn publication(self: *FakePublication) driver.Publication {
        return .{ .context = self, .stageFn = stage, .writeFn = write, .commitFn = commit, .abortFn = abort };
    }

    fn from(raw: *anyopaque) *FakePublication {
        return @ptrCast(@alignCast(raw));
    }

    fn stage(raw: *anyopaque) api.Failure!void {
        from(raw).staged = true;
    }

    fn write(raw: *anyopaque, metadata: api.ArtifactMetadata, bytes: []const u8) api.Failure!void {
        const self = from(raw);
        if (self.fail_write == self.written) return error.Io;
        self.written += 1;
        if (metadata.kind == .r1cs) {
            @memcpy(self.r1cs[0..bytes.len], bytes);
            self.r1cs_length = bytes.len;
        }
    }

    fn commit(raw: *anyopaque) api.Failure!void {
        from(raw).committed = true;
    }

    fn abort(raw: *anyopaque) void {
        from(raw).aborted = true;
    }
};

fn artifactMetadata(kind: api.ArtifactKind, path: []const u8, bytes: []const u8) api.ArtifactMetadata {
    return .{ .kind = kind, .path = path, .byte_length = bytes.len };
}

/// Encodes the complete artifact set before touching publication, as the B00 contract requires.
fn compileAndPublish(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, publication: driver.Publication) api.Failure!void {
    var bytes = try lane.r1cs(allocator, circuit);
    defer bytes.deinit();
    var text = try lane.symbols(allocator, circuit);
    defer text.deinit();
    try driver.publish(publication, &.{
        .{ .metadata = artifactMetadata(.r1cs, "main.r1cs", bytes.value), .bytes = bytes.value },
        .{ .metadata = artifactMetadata(.sym, "main.sym", text.value), .bytes = text.value },
    });
}

test "encoding failures publish nothing and write failures abort" {
    var invalid = base;
    invalid.wire_to_label = &.{};
    var untouched: FakePublication = .{};
    try testing.expectError(error.InvalidCircuit, compileAndPublish(testing.allocator, invalid, untouched.publication()));
    try testing.expectEqual(FakePublication{ .r1cs = untouched.r1cs }, untouched);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        var fake: FakePublication = .{};
        compileAndPublish(failing.allocator(), base, fake.publication()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(!fake.staged and fake.written == 0 and !fake.committed and !fake.aborted);
            continue;
        };
        try testing.expect(fake.committed and !fake.aborted and fake.written == 2);
        break;
    }

    for (0..2) |fail_write| {
        var fake: FakePublication = .{ .fail_write = fail_write };
        try testing.expectError(error.Io, compileAndPublish(testing.allocator, base, fake.publication()));
        try testing.expect(fake.staged and fake.aborted and !fake.committed and fake.written == fail_write);
    }

    var fake: FakePublication = .{};
    try compileAndPublish(testing.allocator, base, fake.publication());
    var bytes = try lane.r1cs(testing.allocator, base);
    defer bytes.deinit();
    try testing.expectEqualSlices(u8, bytes.value, fake.r1cs[0..fake.r1cs_length]);
}

const captured_cases = [_][]const u8{ "alias_chain", "linear_constant", "multiplier", "nested_component", "public_mix" };

/// Test runs inherit the `zig build` working directory, which may be below the build root.
fn readCapture(arena: std.mem.Allocator, case: []const u8, file: []const u8) ![]const u8 {
    for ([_][]const u8{ "", "../", "../../", "../../../" }) |prefix| {
        const path = try std.fmt.allocPrint(arena, "{s}tests/reference/captures/{s}/out/{s}", .{ prefix, case, file });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return error.FileNotFound;
}

/// Rebuilds a final circuit from decoded reference bytes, with original signal IDs equal to labels and terms reversed.
fn reconstruct(arena: std.mem.Allocator, decoded: api.DecodedR1cs, parsed: []const api.Symbol) !api.ArtifactCircuit {
    const signal_to_wire = try arena.alloc(?api.WireId, @intCast(decoded.header.labels));
    @memset(signal_to_wire, null);
    for (decoded.wire_to_label, 0..) |label, index| signal_to_wire[@intCast(label)] = wire(index);
    const constraints = try arena.alloc(api.Constraint, decoded.rows.len);
    for (constraints, decoded.rows) |*constraint, row| {
        var factors: [3]api.LinearCombination = undefined;
        for (&factors, [_][]const api.DecodedTerm{ row.a, row.b, row.c }) |*factor, terms| {
            const converted = try arena.alloc(api.Term, terms.len);
            for (converted, 0..) |*entry, index| {
                const source = terms[terms.len - 1 - index];
                entry.* = .{ .signal = signal(@intCast(decoded.wire_to_label[source.wire])), .coefficient = try api.FieldElement.fromCanonical(source.coefficient) };
            }
            factor.* = lc(converted);
        }
        constraint.* = .{ .a = factors[0], .b = factors[1], .c = factors[2] };
    }
    return .{
        .constraints = constraints,
        .signal_to_wire = signal_to_wire,
        .wire_to_label = decoded.wire_to_label,
        .symbols = parsed,
        .public_outputs = decoded.header.public_outputs,
        .public_inputs = decoded.header.public_inputs,
        .private_inputs = decoded.header.private_inputs,
        .label_count = decoded.header.labels,
    };
}

test "real Circom v2.2.3 captures round-trip byte-identically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (captured_cases) |case| {
        const r1cs_bytes = try readCapture(arena, case, "main.r1cs");
        const sym_bytes = try readCapture(arena, case, "main.sym");
        var decoded = try artifact_diff.decode(testing.allocator, r1cs_bytes);
        defer decoded.deinit();
        var parsed = try artifact_diff.symbols(testing.allocator, sym_bytes);
        defer parsed.deinit();
        for (parsed.value) |record| if (record.wire) |id| try testing.expectEqual(record.label, decoded.value.wire_to_label[id.index()]);
        const circuit = try reconstruct(arena, decoded.value, parsed.value);
        var bytes = try lane.r1cs(testing.allocator, circuit);
        defer bytes.deinit();
        var text = try lane.symbols(testing.allocator, circuit);
        defer text.deinit();
        errdefer std.debug.print("capture {s}\n", .{case});
        try expectSame(.r1cs, r1cs_bytes, bytes.value);
        try expectSame(.sym, sym_bytes, text.value);
        try testing.expectEqual(@as(?api.Difference, null), try artifact_diff.compare(testing.allocator, .r1cs, r1cs_bytes, bytes.value));
        try testing.expectEqual(@as(?api.Difference, null), try artifact_diff.compare(testing.allocator, .sym, sym_bytes, text.value));
    }
}
