//! Circom v2.2.3's `--json` and `--simplification_substitution` files, byte for byte
//! (constraint_writers/src/json_writer.rs, constraint_list/src/json_porting.rs, dag/src/json_porting.rs).
const std = @import("std");
const api = @import("api");

const Entry = struct {
    key: u64,
    value: u256,

    fn less(_: void, left: Entry, right: Entry) bool {
        return left.key < right.key;
    }
};

/// Adds up the bytes a rendering takes, so the file is allocated once at its exact length.
const Count = struct {
    len: usize = 0,

    const writes = false;

    fn bytes(self: *Count, text: []const u8) void {
        self.len += text.len;
    }

    fn decimal(self: *Count, value: u256) void {
        self.len += decimalLength(value);
    }
};

/// Writes a rendering into the buffer `Count` sized.
const Fill = struct {
    buffer: []u8,
    end: usize = 0,

    const writes = true;

    fn bytes(self: *Fill, text: []const u8) void {
        @memcpy(self.buffer[self.end..][0..text.len], text);
        self.end += text.len;
    }

    fn decimal(self: *Fill, value: u256) void {
        const length = decimalLength(value);
        writeDecimal(self.buffer[self.end..][0..length], value);
        self.end += length;
    }
};

/// `hashmap_as_json(..).to_string()`: keys ascending as numbers, each value a decimal string, no spaces.
/// A repeated key has no map form and is rejected.
fn writeObject(sink: anytype, entries: []Entry) api.Failure!void {
    if (@TypeOf(sink.*).writes) {
        std.mem.sort(Entry, entries, {}, Entry.less);
        if (entries.len > 1) for (entries[1..], entries[0 .. entries.len - 1]) |entry, prior| {
            if (entry.key == prior.key) return error.InvalidCircuit;
        };
    }
    sink.bytes("{");
    for (entries, 0..) |entry, index| {
        sink.bytes(if (index > 0) ",\"" else "\"");
        sink.decimal(entry.key);
        sink.bytes("\":\"");
        sink.decimal(entry.value);
        sink.bytes("\"");
    }
    sink.bytes("}");
}

/// 10^19, the largest power of ten in a `u64`. It is above 2^63, so it divides without normalizing.
const limb_base: u64 = 10_000_000_000_000_000_000;
/// floor((2^128 - 1) / `limb_base`) - 2^64, the reciprocal `divideLimb` multiplies by.
const limb_reciprocal: u64 = ((1 << 128) - 1) / 10_000_000_000_000_000_000 - (1 << 64);

/// (`high` 2^64 + `low`) / `limb_base` as quotient and remainder, for `high` < `limb_base`
/// (Möller and Granlund, "Improved division by invariant integers", algorithm 4).
fn divideLimb(high: u64, low: u64) struct { u64, u64 } {
    const product = @as(u128, limb_reciprocal) * high +% ((@as(u128, high) << 64) | low);
    var quotient: u64 = @as(u64, @truncate(product >> 64)) +% 1;
    var remainder = low -% quotient *% limb_base;
    if (remainder > @as(u64, @truncate(product))) {
        quotient -%= 1;
        remainder +%= limb_base;
    }
    if (remainder >= limb_base) {
        quotient += 1;
        remainder -= limb_base;
    }
    return .{ quotient, remainder };
}

/// 10^k for every k a `u256` has room for.
const powers: [78]u256 = blk: {
    var table: [78]u256 = undefined;
    table[0] = 1;
    for (table[1..], table[0 .. table.len - 1]) |*power, prior| power.* = prior * 10;
    break :blk table;
};

/// The `powers` a `u64` holds.
const small_powers: [20]u64 = blk: {
    var table: [20]u64 = undefined;
    for (&table, powers[0..20]) |*power, wide| power.* = wide;
    break :blk table;
};

/// The number of decimal digits `{d}` prints for `value`.
fn decimalLength(value: u256) usize {
    if (value >> 64 == 0) return u64Length(@intCast(value));
    const bits = 256 - @as(usize, @clz(value));
    // bits * log10(2) rounded down is the digit count or one less.
    const guess = bits * 1233 >> 12;
    return guess + @intFromBool(value >= powers[guess]);
}

fn u64Length(value: u64) usize {
    if (value == 0) return 1;
    const bits = 64 - @as(usize, @clz(value));
    const guess = bits * 1233 >> 12;
    return guess + @intFromBool(value >= small_powers[guess]);
}

/// `value` in decimal into `dest`, which is `decimalLength(value)` bytes long: base 10^19 limbs split off by
/// 64-bit divisions, low limbs zero padded.
fn writeDecimal(dest: []u8, value: u256) void {
    if (value >> 64 == 0) return writeDigits(dest, @intCast(value));
    var words: [4]u64 = undefined;
    for (&words, 0..) |*word, index| word.* = @truncate(value >> @intCast(64 * index));
    var top: usize = 4;
    while (words[top - 1] == 0) top -= 1;
    var end = dest.len;
    while (top > 1 or words[0] >= limb_base) {
        var remainder: u64 = 0;
        var index = top;
        while (index > 0) {
            index -= 1;
            words[index], remainder = divideLimb(remainder, words[index]);
        }
        while (top > 1 and words[top - 1] == 0) top -= 1;
        writeDigits(dest[end - 19 .. end], remainder);
        end -= 19;
    }
    writeDigits(dest[0..end], words[0]);
}

const digit_pairs = blk: {
    var table: [200]u8 = undefined;
    for (0..100) |pair| table[2 * pair ..][0..2].* = .{ '0' + pair / 10, '0' + pair % 10 };
    break :blk table;
};

/// `value` in exactly `dest.len` digits, zero padded; `value` < 10^`dest.len`.
fn writeDigits(dest: []u8, value: u64) void {
    var rest = value;
    var end = dest.len;
    while (end > 8) {
        writeEight(dest[end - 8 ..][0..8], @intCast(rest % 100_000_000));
        rest /= 100_000_000;
        end -= 8;
    }
    var small: u32 = @intCast(rest);
    while (end >= 2) {
        end -= 2;
        dest[end..][0..2].* = digit_pairs[2 * (small % 100) ..][0..2].*;
        small /= 100;
    }
    if (end == 1) dest[0] = '0' + @as(u8, @intCast(small));
}

fn writeEight(dest: *[8]u8, value: u32) void {
    const high = value / 10_000;
    const low = value % 10_000;
    dest[0..2].* = digit_pairs[2 * (high / 100) ..][0..2].*;
    dest[2..4].* = digit_pairs[2 * (high % 100) ..][0..2].*;
    dest[4..6].* = digit_pairs[2 * (low / 100) ..][0..2].*;
    dest[6..8].* = digit_pairs[2 * (low % 100) ..][0..2].*;
}

/// The limb printer `writeDecimal` replaced, as the reference its tests compare against.
fn limbDecimal(buffer: []u8, value: u256) []const u8 {
    const base: u256 = limb_base;
    var limbs: [5]u64 = undefined;
    var count: usize = 0;
    var rest = value;
    while (true) {
        limbs[count] = @intCast(rest % base);
        count += 1;
        rest /= base;
        if (rest == 0) break;
    }
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("{d}", .{limbs[count - 1]}) catch unreachable;
    var index = count - 1;
    while (index > 0) {
        index -= 1;
        writer.print("{d:0>19}", .{limbs[index]}) catch unreachable;
    }
    return writer.buffered();
}

fn expectDecimal(value: u256) !void {
    var expected: [80]u8 = undefined;
    var old: [80]u8 = undefined;
    var buffer: [80]u8 = undefined;
    const text = try std.fmt.bufPrint(&expected, "{d}", .{value});
    try std.testing.expectEqualStrings(text, limbDecimal(&old, value));
    try std.testing.expectEqual(text.len, decimalLength(value));
    writeDecimal(buffer[0..text.len], value);
    try std.testing.expectEqualStrings(text, buffer[0..text.len]);
}

test "decimals print as {d} does" {
    for ([_]u256{
        0,                                1,                                    9,             10,                   99,                    100,
        limb_base - 1,                    limb_base,                            limb_base + 1, std.math.maxInt(u64), 1 << 64,               (1 << 64) + 1,
        @as(u256, limb_base) * limb_base, @as(u256, limb_base) * limb_base - 1, 1 << 253,      (1 << 254) - 1,       1 << 254,              (1 << 255) + 12345,
        std.math.maxInt(u256),            std.math.maxInt(u256) - 1,            powers[77],    powers[77] - 1,       std.math.maxInt(u128), @as(u256, std.math.maxInt(u128)) + 1,
    }) |value| try expectDecimal(value);
    for (powers) |power| {
        try expectDecimal(power);
        try expectDecimal(power - 1);
        if (power > 1) try expectDecimal(power + 1);
    }
    for ([_]api.Prime{ .bn128, .goldilocks, .secq256r1, .bls12381 }) |prime| {
        const modulus = prime.modulus();
        for (1..300) |small| try expectDecimal(modulus - small);
        if (modulus > std.math.maxInt(u64)) try expectDecimal(modulus - std.math.maxInt(u64));
        try expectDecimal(modulus >> 1);
        try expectDecimal(modulus);
    }
}

test "random decimals print as the limb printer did" {
    var prng = std.Random.DefaultPrng.init(0x6f6a_6a73_6f6e);
    const random = prng.random();
    for ([_]api.Prime{ .bn128, .goldilocks, .secq256r1 }) |prime| {
        const modulus = prime.modulus();
        for (0..20_000) |_| {
            const bits = random.uintAtMost(u16, 256);
            const value = if (bits == 256) random.int(u256) else random.int(u256) & ((@as(u256, 1) << @intCast(bits)) - 1);
            try expectDecimal(value % modulus);
            try expectDecimal(modulus - 1 - value % modulus);
        }
    }
}

test "the limb division matches u128 division" {
    var prng = std.Random.DefaultPrng.init(19);
    const random = prng.random();
    for (0..100_000) |round| {
        const high = if (round % 3 == 0) limb_base - 1 - random.uintAtMost(u64, 1000) else random.uintLessThan(u64, limb_base);
        const low = if (round % 5 == 0) std.math.maxInt(u64) - random.uintAtMost(u64, 1000) else random.int(u64);
        const quotient, const remainder = divideLimb(high, low);
        const whole = (@as(u128, high) << 64) | low;
        try std.testing.expectEqual(whole / limb_base, quotient);
        try std.testing.expectEqual(whole % limb_base, remainder);
    }
}

fn residue(coefficient: api.FieldElement) u256 {
    return std.mem.readInt(u256, &coefficient.little_endian, .little);
}

fn fill(entries: *std.ArrayList(Entry), allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, value: api.LinearCombination) api.Failure!void {
    entries.clearRetainingCapacity();
    try entries.ensureTotalCapacity(allocator, value.terms.len);
    for (value.terms) |term| {
        if (term.signal.index() >= circuit.signal_to_wire.len) return error.InvalidCircuit;
        const wire = circuit.signal_to_wire[term.signal.index()] orelse return error.InvalidCircuit;
        entries.appendAssumeCapacity(.{ .key = wire.index(), .value = residue(term.coefficient) });
    }
}

/// `<stem>_constraints.json`: the rows `.r1cs` holds, in its order and wire numbering, as
/// `[{A},{B},{C}]` lines between `{\n"constraints": [` and `\n]\n}`.
fn emitConstraints(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, sink: anytype, entries: *std.ArrayList(Entry)) api.Failure!void {
    sink.bytes("{\n\"constraints\": [");
    for (circuit.constraints, 0..) |row, index| {
        sink.bytes(if (index == 0) "\n[" else ",\n[");
        for ([_]api.LinearCombination{ row.a, row.b, row.c }, 0..) |combination, factor| {
            if (factor > 0) sink.bytes(",");
            try fill(entries, allocator, circuit, combination);
            try writeObject(sink, entries.items);
        }
        sink.bytes("]");
    }
    sink.bytes("\n]\n}");
}

/// `<stem>_substitutions.json`: one `"signal" : {value}` line per logged substitution, in `log` order, between
/// `{` and `\n}`. Signals are the original (pre-compaction) IDs; the constant is signal 0.
fn emitSubstitutions(allocator: std.mem.Allocator, log: []const api.Substitution, sink: anytype, entries: *std.ArrayList(Entry)) api.Failure!void {
    sink.bytes("{");
    for (log, 0..) |substitution, index| {
        sink.bytes(if (index == 0) "\n\"" else ",\n\"");
        sink.decimal(substitution.signal.index());
        sink.bytes("\" : ");
        entries.clearRetainingCapacity();
        try entries.ensureTotalCapacity(allocator, substitution.value.terms.len);
        for (substitution.value.terms) |term| {
            entries.appendAssumeCapacity(.{ .key = term.signal.index(), .value = residue(term.coefficient) });
        }
        try writeObject(sink, entries.items);
    }
    sink.bytes("\n}");
}

/// Renders with `emit` twice: once to count the bytes, once into one buffer of exactly that length.
fn render(allocator: std.mem.Allocator, context: anytype, comptime emit: anytype) api.Failure!api.Owned([]const u8) {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    var count: Count = .{};
    try emit(allocator, context, &count, &entries);
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    var out: Fill = .{ .buffer = try owner.arena.allocator().alloc(u8, count.len) };
    try emit(allocator, context, &out, &entries);
    std.debug.assert(out.end == out.buffer.len);
    owner.value = out.buffer;
    return owner;
}

pub fn constraints(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    return render(allocator, circuit, emitConstraints);
}

pub fn substitutions(allocator: std.mem.Allocator, log: []const api.Substitution) api.Failure!api.Owned([]const u8) {
    return render(allocator, log, emitSubstitutions);
}

fn element(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn testTerm(signal: u32, value: u256) api.Term {
    return .{ .signal = @fromBackingInt(signal), .coefficient = element(value) };
}

test "constraints follow wire order numerically and print decimal residues" {
    const minus_one = api.field_modulus - 1;
    const rows = [_]api.Constraint{
        .{ .a = .{ .terms = &.{ testTerm(3, 2), testTerm(0, minus_one) } }, .b = .{ .terms = &.{testTerm(1, 1)} }, .c = .{ .terms = &.{} } },
        .{ .a = .{ .terms = &.{} }, .b = .{ .terms = &.{} }, .c = .{ .terms = &.{ testTerm(2, 1), testTerm(1, 7) } } },
    };
    // Signal 2 is wire 10, signal 3 is wire 2: numeric order puts 2 before 10, unlike text order.
    const wires = [_]?api.WireId{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(10), @fromBackingInt(2) };
    const circuit: api.ArtifactCircuit = .{ .constraints = &rows, .signal_to_wire = &wires, .wire_to_label = &.{}, .symbols = &.{}, .public_outputs = 0, .public_inputs = 0, .private_inputs = 0, .label_count = 0 };
    var owned = try constraints(std.testing.allocator, circuit);
    defer owned.deinit();
    try std.testing.expectEqualStrings("{\n\"constraints\": [\n" ++
        "[{\"0\":\"21888242871839275222246405745257275088548364400416034343698204186575808495616\",\"2\":\"2\"},{\"1\":\"1\"},{}],\n" ++
        "[{},{},{\"1\":\"7\",\"10\":\"1\"}]\n]\n}", owned.value);
}

test "a circuit without constraints keeps the empty list's layout" {
    const circuit: api.ArtifactCircuit = .{ .constraints = &.{}, .signal_to_wire = &.{}, .wire_to_label = &.{}, .symbols = &.{}, .public_outputs = 0, .public_inputs = 0, .private_inputs = 0, .label_count = 0 };
    var owned = try constraints(std.testing.allocator, circuit);
    defer owned.deinit();
    try std.testing.expectEqualStrings("{\n\"constraints\": [\n]\n}", owned.value);
}

test "eliminated signals and repeated wires are rejected" {
    const wires = [_]?api.WireId{ @fromBackingInt(0), null, @fromBackingInt(0) };
    for ([_]api.LinearCombination{ .{ .terms = &.{testTerm(1, 1)} }, .{ .terms = &.{ testTerm(0, 1), testTerm(2, 1) } }, .{ .terms = &.{testTerm(5, 1)} } }) |combination| {
        const rows = [_]api.Constraint{.{ .a = .{ .terms = &.{} }, .b = .{ .terms = &.{} }, .c = combination }};
        const circuit: api.ArtifactCircuit = .{ .constraints = &rows, .signal_to_wire = &wires, .wire_to_label = &.{}, .symbols = &.{}, .public_outputs = 0, .public_inputs = 0, .private_inputs = 0, .label_count = 0 };
        try std.testing.expectError(error.InvalidCircuit, constraints(std.testing.allocator, circuit));
    }
}

test "substitutions print one spaced line each in log order" {
    const log = [_]api.Substitution{
        .{ .signal = @fromBackingInt(10), .value = .{ .terms = &.{testTerm(2, 1)} } },
        .{ .signal = @fromBackingInt(4), .value = .{ .terms = &.{ testTerm(12, 3), testTerm(0, 5) } } },
        .{ .signal = @fromBackingInt(7), .value = .{ .terms = &.{} } },
    };
    var owned = try substitutions(std.testing.allocator, &log);
    defer owned.deinit();
    try std.testing.expectEqualStrings("{\n\"10\" : {\"2\":\"1\"},\n\"4\" : {\"0\":\"5\",\"12\":\"3\"},\n\"7\" : {}\n}", owned.value);
    var empty = try substitutions(std.testing.allocator, &.{});
    defer empty.deinit();
    try std.testing.expectEqualStrings("{\n}", empty.value);
}
