//! `--json-bin`: `<stem>_constraints.bin`, the rows `--json` prints, in its order and wire numbering, as the
//! compact binary form of docs/design/constraints-bin-v1.md. `reader.zig`'s `writeJson` prints the `--json` text back.
const std = @import("std");
const api = @import("api");
pub const reader = @import("constraints_bin_reader.zig");

const Writer = std.Io.Writer;

pub const magic = reader.magic;
pub const version = reader.version;

/// One term with its coefficient as a first-use id, before the table is ranked.
const Term = struct {
    wire: u32,
    coefficient: u32,

    fn less(_: void, left: Term, right: Term) bool {
        return left.wire < right.wire;
    }
};

/// The rows' combinations with their terms sorted by wire, and the distinct coefficients in first-use order.
const Collected = struct {
    lengths: std.ArrayList(u32) = .empty,
    terms: std.ArrayList(Term) = .empty,
    values: std.ArrayList(u256) = .empty,
    uses: std.ArrayList(u64) = .empty,
    ids: std.AutoHashMapUnmanaged(u256, u32) = .empty,

    fn deinit(self: *Collected, allocator: std.mem.Allocator) void {
        self.lengths.deinit(allocator);
        self.terms.deinit(allocator);
        self.values.deinit(allocator);
        self.uses.deinit(allocator);
        self.ids.deinit(allocator);
    }

    /// Resolves every term to its wire as `--json` does: an eliminated or unknown signal, or a wire twice in one
    /// combination, is rejected.
    fn collect(self: *Collected, allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!void {
        try self.lengths.ensureTotalCapacity(allocator, circuit.constraints.len * 3);
        for (circuit.constraints) |row| {
            for ([_]api.LinearCombination{ row.a, row.b, row.c }) |combination| {
                const length = std.math.cast(u32, combination.terms.len) orelse return error.CapacityExceeded;
                const start = self.terms.items.len;
                try self.terms.ensureUnusedCapacity(allocator, length);
                for (combination.terms) |term| {
                    if (term.signal.index() >= circuit.signal_to_wire.len) return error.InvalidCircuit;
                    const wire = circuit.signal_to_wire[term.signal.index()] orelse return error.InvalidCircuit;
                    const value = std.mem.readInt(u256, &term.coefficient.little_endian, .little);
                    const found = try self.ids.getOrPut(allocator, value);
                    if (!found.found_existing) {
                        found.value_ptr.* = std.math.cast(u32, self.values.items.len) orelse return error.CapacityExceeded;
                        try self.values.append(allocator, value);
                        try self.uses.append(allocator, 0);
                    }
                    self.uses.items[found.value_ptr.*] += 1;
                    self.terms.appendAssumeCapacity(.{ .wire = @intCast(wire.index()), .coefficient = found.value_ptr.* });
                }
                const sorted = self.terms.items[start..];
                std.mem.sort(Term, sorted, {}, Term.less);
                if (sorted.len > 1) for (sorted[1..], sorted[0 .. sorted.len - 1]) |term, prior| {
                    if (term.wire == prior.wire) return error.InvalidCircuit;
                };
                self.lengths.appendAssumeCapacity(length);
            }
        }
    }
};

/// Ranks coefficients by use, most used first, ties by value, so the common ones get one-byte indexes.
const Ranking = struct {
    values: []const u256,
    uses: []const u64,

    fn less(self: Ranking, left: u32, right: u32) bool {
        if (self.uses[left] != self.uses[right]) return self.uses[left] > self.uses[right];
        return self.values[left] < self.values[right];
    }
};

/// The plain body: the coefficient table, then the rows.
fn emitBody(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, writer: *Writer) (api.Failure || Writer.Error)!void {
    var collected: Collected = .{};
    defer collected.deinit(allocator);
    try collected.collect(allocator, circuit);
    const count = collected.values.items.len;
    const order = try allocator.alloc(u32, count);
    defer allocator.free(order);
    for (order, 0..) |*slot, id| slot.* = @intCast(id);
    std.mem.sort(u32, order, Ranking{ .values = collected.values.items, .uses = collected.uses.items }, Ranking.less);
    const rank = try allocator.alloc(u32, count);
    defer allocator.free(rank);
    for (order, 0..) |id, position| rank[id] = @intCast(position);

    try writer.writeUleb128(count);
    for (order) |id| {
        var bytes: [32]u8 = undefined;
        const value = collected.values.items[id];
        std.mem.writeInt(u256, &bytes, value, .little);
        const length = (256 - @clz(value) + 7) / 8;
        try writer.writeByte(@intCast(length));
        try writer.writeAll(bytes[0..length]);
    }
    try writer.writeUleb128(circuit.constraints.len);
    var cursor: usize = 0;
    for (collected.lengths.items) |length| {
        try writer.writeUleb128(length);
        var next: u64 = 0;
        for (collected.terms.items[cursor..][0..length]) |term| {
            try writer.writeUleb128(term.wire - next);
            try writer.writeUleb128(rank[term.coefficient]);
            next = @as(u64, term.wire) + 1;
        }
        cursor += length;
    }
}

/// How `constraints` stores the body: `smaller` writes zlib unless the plain body is no larger.
pub const Encoding = enum { plain, zlib, smaller };

/// The whole file, its body plain or as one zlib stream (`std.compress.flate`, default level).
pub fn constraints(allocator: std.mem.Allocator, prime: api.Prime, encoding: Encoding, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    var plain: Writer.Allocating = .init(allocator);
    defer plain.deinit();
    emitBody(allocator, circuit, &plain.writer) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    var out: Writer.Allocating = try .initCapacity(owner.arena.allocator(), reader.header_length + plain.written().len / 2 + 64);
    compose(allocator, prime, if (encoding == .plain) .plain else .zlib, plain.written(), &out.writer) catch return error.OutOfMemory;
    if (encoding == .smaller and out.written().len >= reader.header_length + plain.written().len) {
        out.clearRetainingCapacity();
        compose(allocator, prime, .plain, plain.written(), &out.writer) catch return error.OutOfMemory;
    }
    owner.value = out.written();
    return owner;
}

fn compose(allocator: std.mem.Allocator, prime: api.Prime, body: reader.Body, plain: []const u8, writer: *Writer) (Writer.Error || error{OutOfMemory})!void {
    try writer.writeAll(magic);
    try writer.writeAll(&.{ version, @backingInt(prime), @intCast(prime.bytes()), @backingInt(body) });
    switch (body) {
        .plain => try writer.writeAll(plain),
        .zlib => {
            const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
            defer allocator.free(window);
            var compress: std.compress.flate.Compress = try .init(writer, window, .zlib, .default);
            try compress.writer.writeAll(plain);
            try compress.finish();
        },
    }
}

const json = @import("json.zig");

fn element(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn testTerm(signal: u32, value: u256) api.Term {
    return .{ .signal = @fromBackingInt(signal), .coefficient = element(value) };
}

fn testCircuit(rows: []const api.Constraint, wires: []const ?api.WireId) api.ArtifactCircuit {
    return .{ .constraints = rows, .signal_to_wire = wires, .wire_to_label = &.{}, .symbols = &.{}, .public_outputs = 0, .public_inputs = 0, .private_inputs = 0, .label_count = 0 };
}

/// Encodes `circuit`, checks the reader prints `--json`'s text for it and returns the bytes.
fn roundTrip(arena: std.mem.Allocator, prime: api.Prime, circuit: api.ArtifactCircuit) ![]const u8 {
    const bytes = (try constraints(arena, prime, .plain, circuit)).value;
    const zlib = (try constraints(arena, prime, .zlib, circuit)).value;
    const text = (try json.constraints(arena, circuit)).value;
    var out: Writer.Allocating = .init(arena);
    try reader.writeJson(arena, bytes, &out.writer);
    try std.testing.expectEqualStrings(text, out.written());
    var inflated: Writer.Allocating = .init(arena);
    try reader.writeJson(arena, zlib, &inflated.writer);
    try std.testing.expectEqualStrings(text, inflated.written());
    try std.testing.expectEqualSlices(u8, bytes[0 .. reader.header_length - 1], zlib[0 .. reader.header_length - 1]);
    return bytes;
}

test "the table ranks coefficients by use and rows hold wire gaps and table indexes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const minus_one = api.field_modulus - 1;
    const rows = [_]api.Constraint{
        .{ .a = .{ .terms = &.{ testTerm(3, 2), testTerm(0, minus_one) } }, .b = .{ .terms = &.{testTerm(1, 1)} }, .c = .{ .terms = &.{} } },
        .{ .a = .{ .terms = &.{} }, .b = .{ .terms = &.{} }, .c = .{ .terms = &.{ testTerm(2, 1), testTerm(1, 7) } } },
    };
    const wires = [_]?api.WireId{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(10), @fromBackingInt(2) };
    const bytes = try roundTrip(arena, .bn128, testCircuit(&rows, &wires));
    var expected: Writer.Allocating = .init(arena);
    // Header, then 1 (used twice) before 2, 7 and p - 1 (once each, by value).
    try expected.writer.writeAll("ocjb\x01\x00\x20\x00\x04\x01\x01\x01\x02\x01\x07\x20");
    try expected.writer.writeInt(u256, minus_one, .little);
    // Two rows: A = {0: p - 1, 2: 2}, B = {1: 1}, C = {}; then A = {}, B = {}, C = {1: 7, 10: 1}.
    try expected.writer.writeAll("\x02" ++ "\x02\x00\x03\x01\x01" ++ "\x01\x01\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x02\x01\x02\x08\x00");
    try std.testing.expectEqualSlices(u8, expected.written(), bytes);
}

test "an empty circuit, a zero coefficient and a narrow prime read back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualSlices(u8, "ocjb\x01\x00\x20\x00\x00\x00", try roundTrip(arena, .bn128, testCircuit(&.{}, &.{})));
    const rows = [_]api.Constraint{.{ .a = .{ .terms = &.{testTerm(1, 0)} }, .b = .{ .terms = &.{} }, .c = .{ .terms = &.{ testTerm(0, 18446744069414584320), testTerm(1, 300) } } }};
    const wires = [_]?api.WireId{ @fromBackingInt(0), @fromBackingInt(70000) };
    const bytes = try roundTrip(arena, .goldilocks, testCircuit(&rows, &wires));
    try std.testing.expectEqualSlices(u8, "ocjb\x01\x03\x08\x00\x03\x00\x02\x2c\x01\x08", bytes[0..14]);
}

test "eliminated signals and repeated wires are rejected as --json rejects them" {
    const wires = [_]?api.WireId{ @fromBackingInt(0), null, @fromBackingInt(0) };
    for ([_]api.LinearCombination{ .{ .terms = &.{testTerm(1, 1)} }, .{ .terms = &.{ testTerm(0, 1), testTerm(2, 1) } }, .{ .terms = &.{testTerm(5, 1)} } }) |combination| {
        const rows = [_]api.Constraint{.{ .a = .{ .terms = &.{} }, .b = .{ .terms = &.{} }, .c = combination }};
        try std.testing.expectError(error.InvalidCircuit, constraints(std.testing.allocator, .bn128, .zlib, testCircuit(&rows, &wires)));
    }
}

test "malformed files are rejected" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_]api.Constraint{.{ .a = .{ .terms = &.{testTerm(0, 5)} }, .b = .{ .terms = &.{testTerm(1, 1)} }, .c = .{ .terms = &.{testTerm(1, 5)} } }};
    const wires = [_]?api.WireId{ @fromBackingInt(0), @fromBackingInt(1) };
    const good = try roundTrip(arena, .bn128, testCircuit(&rows, &wires));
    var out: Writer.Allocating = .init(arena);
    try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, "ocjc\x01\x00\x20\x00\x00\x00", &out.writer));
    try std.testing.expectError(error.UnsupportedVersion, reader.writeJson(arena, "ocjb\x02\x00\x20\x00\x00\x00", &out.writer));
    try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, "ocjb\x01\x08\x20\x00\x00\x00", &out.writer));
    for (0..good.len) |length| try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, good[0..length], &out.writer));
    try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, try std.mem.concat(arena, u8, &.{ good, "\x00" }), &out.writer));
    // A coefficient index past the table, and a coefficient wider than the field.
    var index = try arena.dupe(u8, good);
    index[index.len - 1] = 2;
    try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, index, &out.writer));
    try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, "ocjb\x01\x03\x08\x00\x01\x09\x01\x02\x03\x04\x05\x06\x07\x08\x09\x00", &out.writer));
    // A cut or extended zlib body, and an unknown body byte.
    const compressed = (try constraints(arena, .bn128, .zlib, testCircuit(&rows, &wires))).value;
    for (reader.header_length..compressed.len) |length| try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, compressed[0..length], &out.writer));
    try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, try std.mem.concat(arena, u8, &.{ compressed, "\x00" }), &out.writer));
    var unknown = try arena.dupe(u8, good);
    unknown[reader.header_length - 1] = 2;
    try std.testing.expectError(error.InvalidFormat, reader.writeJson(arena, unknown, &out.writer));
}

test "the smaller encoding keeps a tiny body plain and compresses a repetitive one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tiny = [_]api.Constraint{.{ .a = .{ .terms = &.{testTerm(0, 5)} }, .b = .{ .terms = &.{} }, .c = .{ .terms = &.{} } }};
    const wires = [_]?api.WireId{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(2) };
    const plain = (try constraints(arena, .bn128, .smaller, testCircuit(&tiny, &wires))).value;
    try std.testing.expectEqual(@backingInt(reader.Body.plain), plain[reader.header_length - 1]);
    const row: api.Constraint = .{ .a = .{ .terms = &.{ testTerm(1, 1), testTerm(2, api.field_modulus - 1) } }, .b = .{ .terms = &.{testTerm(2, 1)} }, .c = .{ .terms = &.{testTerm(0, 3)} } };
    const rows = try arena.alloc(api.Constraint, 500);
    @memset(rows, row);
    const circuit = testCircuit(rows, &wires);
    const packed_bytes = (try constraints(arena, .bn128, .smaller, circuit)).value;
    try std.testing.expectEqual(@backingInt(reader.Body.zlib), packed_bytes[reader.header_length - 1]);
    try std.testing.expect(packed_bytes.len * 10 < (try roundTrip(arena, .bn128, circuit)).len);
}
