//! Circom v2.2.3's `--json` and `--simplification_substitution` files, byte for byte
//! (constraint_writers/src/json_writer.rs, constraint_list/src/json_porting.rs, dag/src/json_porting.rs).
const std = @import("std");
const api = @import("api");
const decimal = @import("decimal.zig");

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

    fn number(self: *Count, value: u256) void {
        self.len += decimal.length(value);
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

    fn number(self: *Fill, value: u256) void {
        const length = decimal.length(value);
        decimal.write(self.buffer[self.end..][0..length], value);
        self.end += length;
    }
};

/// `hashmap_as_json(..).to_string()`: keys ascending as numbers, each value a decimal string, no spaces.
/// A repeated key has no map form and is rejected.
fn writeObject(sink: anytype, entries: []Entry) api.Failure!void {
    if (@TypeOf(sink.*).writes) {
        std.mem.sortUnstable(Entry, entries, {}, Entry.less);
        if (entries.len > 1) for (entries[1..], entries[0 .. entries.len - 1]) |entry, prior| {
            if (entry.key == prior.key) return error.InvalidCircuit;
        };
    }
    sink.bytes("{");
    for (entries, 0..) |entry, index| {
        sink.bytes(if (index > 0) ",\"" else "\"");
        sink.number(entry.key);
        sink.bytes("\":\"");
        sink.number(entry.value);
        sink.bytes("\"");
    }
    sink.bytes("}");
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
        sink.number(substitution.signal.index());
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
