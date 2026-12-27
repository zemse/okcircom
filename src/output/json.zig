//! Circom v2.2.3's `--json` and `--simplification_substitution` files, byte for byte
//! (constraint_writers/src/json_writer.rs, constraint_list/src/json_porting.rs, dag/src/json_porting.rs).
const std = @import("std");
const api = @import("api");
const decimal = @import("decimal.zig");
const lanes = @import("lanes.zig");
const okcircomsub = @import("okcircomsub.zig");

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
    return api.readLittle(&coefficient.little_endian);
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

fn emitSubstitution(allocator: std.mem.Allocator, substitution: api.Substitution, first: bool, sink: anytype, entries: *std.ArrayList(Entry)) api.Failure!void {
    sink.bytes(if (first) "\n\"" else ",\n\"");
    sink.number(substitution.signal.index());
    sink.bytes("\" : ");
    entries.clearRetainingCapacity();
    try entries.ensureTotalCapacity(allocator, substitution.value.terms.len);
    for (substitution.value.terms) |term| {
        entries.appendAssumeCapacity(.{ .key = term.signal.index(), .value = residue(term.coefficient) });
    }
    try writeObject(sink, entries.items);
}

/// Log entries per chunk of the substitutions file.
const substitution_chunk = 4096;

/// `substitutions` in chunks of the log: each chunk's length, then each chunk at its offset.
const Substitutions = struct {
    log: []const api.Substitution,
    /// The position of `log[0]` in the whole log: only the whole log's first line has no comma.
    base: usize = 0,
    plan: lanes.Plan,
    lengths: []u64,
    offsets: []u64,
    buffer: []u8 = &.{},

    fn emit(self: *const Substitutions, allocator: std.mem.Allocator, chunk: usize, sink: anytype) api.Failure!void {
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(allocator);
        const begin = self.plan.begin(chunk);
        for (self.log[begin..self.plan.end(chunk)], self.base + begin..) |substitution, index| try emitSubstitution(allocator, substitution, index == 0, sink, &entries);
    }

    fn count(self: *const Substitutions, allocator: std.mem.Allocator, chunk: usize) api.Failure!void {
        var sink: Count = .{};
        try self.emit(allocator, chunk, &sink);
        self.lengths[chunk] = sink.len;
    }

    fn fill(self: *const Substitutions, allocator: std.mem.Allocator, chunk: usize) api.Failure!void {
        try self.renderInto(allocator, chunk, self.buffer[self.offsets[chunk]..][0..self.lengths[chunk]]);
    }

    /// Writes the chunk into `bytes`, its exact length.
    fn renderInto(self: *const Substitutions, allocator: std.mem.Allocator, chunk: usize, bytes: []u8) api.Failure!void {
        var sink: Fill = .{ .buffer = bytes };
        try self.emit(allocator, chunk, &sink);
        std.debug.assert(sink.end == bytes.len);
    }

    /// Counts every chunk and places it from `start`; returns where the last one ends.
    fn measure(self: *Substitutions, allocator: std.mem.Allocator, start: u64) api.Failure!u64 {
        try lanes.run(allocator, self.plan, self, count);
        return lanes.place(self.offsets, self.lengths, start);
    }
};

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

/// `<stem>_substitutions.json`: one `"signal" : {value}` line per logged substitution, in `log` order, between
/// `{` and `\n}`, rendered on the lanes. Signals are the original (pre-compaction) IDs; the constant is signal 0.
pub fn substitutions(allocator: std.mem.Allocator, log: []const api.Substitution) api.Failure!api.Owned([]const u8) {
    const plan: lanes.Plan = .of(log.len, substitution_chunk);
    const lengths = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(lengths);
    const offsets = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(offsets);
    var chunked: Substitutions = .{ .log = log, .plan = plan, .lengths = lengths, .offsets = offsets };
    const length = std.math.cast(usize, try chunked.measure(allocator, 1) + 2) orelse return error.CapacityExceeded;
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    chunked.buffer = try owner.arena.allocator().alloc(u8, length);
    chunked.buffer[0] = '{';
    chunked.buffer[length - 2 ..][0..2].* = "\n}".*;
    try lanes.run(allocator, plan, &chunked, Substitutions.fill);
    owner.value = chunked.buffer;
    return owner;
}

/// `substitutions` without the whole file in memory: each piece goes to `out.put(offset, bytes)` as it is
/// rendered, from any lane and in any order, the opening brace first and the closing line last. Returns the
/// file's length; fails as `substitutions` does, possibly after some pieces were put.
pub fn streamSubstitutions(allocator: std.mem.Allocator, log: []const api.Substitution, out: anytype) api.Failure!usize {
    out.put(0, "{");
    const end = try streamSubstitutionLines(allocator, log, 0, 1, out);
    out.put(end, "\n}");
    return std.math.cast(usize, end + 2) orelse error.CapacityExceeded;
}

/// The lines of `streamSubstitutions` for `entries`, the log's from position `base`, from `offset`, where the lines
/// before them end: a file can be streamed a run of the log at a time. Returns where they end.
pub fn streamSubstitutionLines(allocator: std.mem.Allocator, entries: []const api.Substitution, base: usize, offset: u64, out: anytype) api.Failure!u64 {
    const plan: lanes.Plan = .of(entries.len, substitution_chunk);
    const lengths = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(lengths);
    const offsets = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(offsets);
    var chunked: Substitutions = .{ .log = entries, .base = base, .plan = plan, .lengths = lengths, .offsets = offsets };
    const end = try chunked.measure(allocator, offset);
    if (end > offset) try lanes.stream(allocator, plan, chunked.lengths, chunked.offsets, &chunked, Substitutions.renderInto, out);
    return end;
}

/// `--okcircomsub`: the `.okcircomsub` form of the file `substitutions` writes for `log`, packed from `log` without
/// rendering that file, and failing as it does.
pub fn substitutionsPacked(allocator: std.mem.Allocator, log: []const api.Substitution) api.Failure!api.Owned([]const u8) {
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    var out: std.Io.Writer.Allocating = .init(owner.arena.allocator());
    okcircomsub.packEntries(allocator, PackedLog{ .log = log }, &out.writer) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    owner.value = out.written();
    return owner;
}

/// `log` as `okcircomsub.packEntries` reads it: each object's terms in the order `writeObject` prints them.
const PackedLog = struct {
    log: []const api.Substitution,

    pub fn len(self: PackedLog) usize {
        return self.log.len;
    }

    pub fn key(self: PackedLog, index: usize) u64 {
        return self.log[index].signal.index();
    }

    pub fn terms(self: PackedLog, index: usize, allocator: std.mem.Allocator, list: *std.ArrayList(okcircomsub.Term)) api.Failure!void {
        const value = self.log[index].value.terms;
        list.clearRetainingCapacity();
        try list.ensureTotalCapacity(allocator, value.len);
        for (value) |term| list.appendAssumeCapacity(.{ .signal = term.signal.index(), .coefficient = residue(term.coefficient) });
        std.mem.sortUnstable(okcircomsub.Term, list.items, {}, lessTerm);
        if (list.items.len > 1) for (list.items[1..], list.items[0 .. list.items.len - 1]) |term, prior| {
            if (term.signal == prior.signal) return error.InvalidCircuit;
        };
    }

    fn lessTerm(_: void, left: okcircomsub.Term, right: okcircomsub.Term) bool {
        return left.signal < right.signal;
    }
};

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

test "the packed log is the packed substitutions file" {
    const log = [_]api.Substitution{
        .{ .signal = @fromBackingInt(10), .value = .{ .terms = &.{testTerm(2, 1)} } },
        .{ .signal = @fromBackingInt(4), .value = .{ .terms = &.{ testTerm(12, 3), testTerm(0, api.field_modulus - 1) } } },
        .{ .signal = @fromBackingInt(7), .value = .{ .terms = &.{} } },
        .{ .signal = @fromBackingInt(4), .value = .{ .terms = &.{testTerm(1, 3)} } },
    };
    for ([_][]const api.Substitution{ &.{}, &log }) |entries| {
        var text = try substitutions(std.testing.allocator, entries);
        defer text.deinit();
        var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer expected.deinit();
        var diagnostic: okcircomsub.Diagnostic = .{};
        try okcircomsub.pack(std.testing.allocator, text.value, &expected.writer, &diagnostic);
        var packed_log = try substitutionsPacked(std.testing.allocator, entries);
        defer packed_log.deinit();
        try std.testing.expectEqualSlices(u8, expected.written(), packed_log.value);
    }
    const repeated = [_]api.Substitution{.{ .signal = @fromBackingInt(3), .value = .{ .terms = &.{ testTerm(1, 1), testTerm(1, 2) } } }};
    try std.testing.expectError(error.InvalidCircuit, substitutions(std.testing.allocator, &repeated));
    try std.testing.expectError(error.InvalidCircuit, substitutionsPacked(std.testing.allocator, &repeated));
}

test "a log past the lane threshold renders as one pass in log order" {
    const allocator = std.testing.allocator;
    const log = try allocator.alloc(api.Substitution, 25_000);
    defer allocator.free(log);
    const terms = try allocator.alloc(api.Term, 2 * log.len);
    defer allocator.free(terms);
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    try expected.writer.writeAll("{");
    for (log, 0..) |*substitution, index| {
        const signal: u32 = @intCast(index * 7919 % 100_003);
        terms[2 * index] = testTerm(@intCast(index + 1), api.field_modulus - index - 1);
        terms[2 * index + 1] = testTerm(0, index);
        substitution.* = .{ .signal = @fromBackingInt(signal), .value = .{ .terms = terms[2 * index ..][0..2] } };
        try expected.writer.print("{s}\"{d}\" : {{\"0\":\"{d}\",\"{d}\":\"{d}\"}}", .{ if (index == 0) "\n" else ",\n", signal, index, index + 1, api.field_modulus - index - 1 });
    }
    try expected.writer.writeAll("\n}");
    var owned = try substitutions(allocator, log);
    defer owned.deinit();
    try std.testing.expectEqualStrings(expected.written(), owned.value);
    const Pieces = struct {
        buffer: []u8,
        pub fn put(self: *const @This(), offset: u64, bytes: []const u8) void {
            @memcpy(self.buffer[offset..][0..bytes.len], bytes);
        }
    };
    const streamed = try allocator.alloc(u8, owned.value.len);
    defer allocator.free(streamed);
    @memset(streamed, 0);
    try std.testing.expectEqual(owned.value.len, try streamSubstitutions(allocator, log, &Pieces{ .buffer = streamed }));
    try std.testing.expectEqualStrings(owned.value, streamed);
    // A run at a time, as O2 hands them over.
    @memset(streamed, 0);
    const pieces: Pieces = .{ .buffer = streamed };
    pieces.put(0, "{");
    var end: u64 = 1;
    var begin: usize = 0;
    for ([_]usize{ 0, 3, 12_000, 12_001, 24_999, log.len }) |prefix| {
        end = try streamSubstitutionLines(allocator, log[begin..prefix], begin, end, &pieces);
        begin = prefix;
    }
    pieces.put(end, "\n}");
    try std.testing.expectEqual(owned.value.len, end + 2);
    try std.testing.expectEqualStrings(owned.value, streamed);
}
