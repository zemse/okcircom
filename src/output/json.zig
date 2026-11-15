//! Circom v2.2.3's `--json` and `--simplification_substitution` files, byte for byte
//! (constraint_writers/src/json_writer.rs, constraint_list/src/json_porting.rs, dag/src/json_porting.rs).
const std = @import("std");
const api = @import("api");

const Writer = std.Io.Writer;

const Entry = struct {
    key: u64,
    value: u256,

    fn less(_: void, left: Entry, right: Entry) bool {
        return left.key < right.key;
    }
};

/// `hashmap_as_json(..).to_string()`: keys ascending as numbers, each value a decimal string, no spaces.
/// A repeated key has no map form and is rejected.
fn writeObject(writer: *Writer, entries: []Entry) (api.Failure || Writer.Error)!void {
    std.mem.sort(Entry, entries, {}, Entry.less);
    if (entries.len > 1) for (entries[1..], entries[0 .. entries.len - 1]) |entry, prior| {
        if (entry.key == prior.key) return error.InvalidCircuit;
    };
    try writer.writeByte('{');
    for (entries, 0..) |entry, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("\"{d}\":\"", .{entry.key});
        try writeDecimal(writer, entry.value);
        try writer.writeByte('"');
    }
    try writer.writeByte('}');
}

/// `value` in decimal, as `{d}` prints it, from at most four `u256` divisions: base 10^19 limbs printed as `u64`.
fn writeDecimal(writer: *Writer, value: u256) Writer.Error!void {
    const base: u256 = 10_000_000_000_000_000_000;
    var limbs: [5]u64 = undefined;
    var count: usize = 0;
    var rest = value;
    while (true) {
        limbs[count] = @intCast(rest % base);
        count += 1;
        rest /= base;
        if (rest == 0) break;
    }
    try writer.print("{d}", .{limbs[count - 1]});
    var index = count - 1;
    while (index > 0) {
        index -= 1;
        try writer.print("{d:0>19}", .{limbs[index]});
    }
}

test "decimal limbs print as {d} does" {
    var buffer: [128]u8 = undefined;
    for ([_]u256{ 0, 1, 9, 10, 10_000_000_000_000_000_000, 10_000_000_000_000_000_001, 9_999_999_999_999_999_999, api.field_modulus - 1, std.math.maxInt(u256) }) |value| {
        var writer: Writer = .fixed(&buffer);
        try writeDecimal(&writer, value);
        var expected: [128]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}", .{value}), writer.buffered());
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
pub fn writeConstraints(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, writer: *Writer) api.Failure!void {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    emitConstraints(allocator, circuit, writer, &entries) catch |err| return switch (err) {
        error.WriteFailed => error.Io,
        else => |other| other,
    };
}

fn emitConstraints(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, writer: *Writer, entries: *std.ArrayList(Entry)) (api.Failure || Writer.Error)!void {
    try writer.writeAll("{\n\"constraints\": [");
    for (circuit.constraints, 0..) |row, index| {
        try writer.writeAll(if (index == 0) "\n[" else ",\n[");
        for ([_]api.LinearCombination{ row.a, row.b, row.c }, 0..) |combination, factor| {
            if (factor > 0) try writer.writeByte(',');
            try fill(entries, allocator, circuit, combination);
            try writeObject(writer, entries.items);
        }
        try writer.writeByte(']');
    }
    try writer.writeAll("\n]\n}");
}

/// `<stem>_substitutions.json`: one `"signal" : {value}` line per logged substitution, in `log` order, between
/// `{` and `\n}`. Signals are the original (pre-compaction) IDs; the constant is signal 0.
pub fn writeSubstitutions(allocator: std.mem.Allocator, log: []const api.Substitution, writer: *Writer) api.Failure!void {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    emitSubstitutions(allocator, log, writer, &entries) catch |err| return switch (err) {
        error.WriteFailed => error.Io,
        else => |other| other,
    };
}

fn emitSubstitutions(allocator: std.mem.Allocator, log: []const api.Substitution, writer: *Writer, entries: *std.ArrayList(Entry)) (api.Failure || Writer.Error)!void {
    try writer.writeByte('{');
    for (log, 0..) |substitution, index| {
        try writer.writeAll(if (index == 0) "\n" else ",\n");
        try writer.print("\"{d}\" : ", .{substitution.signal.index()});
        entries.clearRetainingCapacity();
        try entries.ensureTotalCapacity(allocator, substitution.value.terms.len);
        for (substitution.value.terms) |term| {
            entries.appendAssumeCapacity(.{ .key = term.signal.index(), .value = residue(term.coefficient) });
        }
        try writeObject(writer, entries.items);
    }
    try writer.writeAll("\n}");
}

/// Renders with `emit` into an owned buffer; the allocating writer fails only when out of memory.
fn render(allocator: std.mem.Allocator, context: anytype, comptime emit: anytype) api.Failure!api.Owned([]const u8) {
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    var out: Writer.Allocating = .init(owner.arena.allocator());
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    emit(allocator, context, &out.writer, &entries) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    owner.value = out.written();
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

test "a failing writer reports Io" {
    var buffer: [4]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try std.testing.expectError(error.Io, writeSubstitutions(std.testing.allocator, &.{.{ .signal = @fromBackingInt(1), .value = .{ .terms = &.{} } }}, &writer));
}
