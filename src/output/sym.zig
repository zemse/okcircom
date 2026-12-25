const std = @import("std");
const api = @import("api");
const decimal = @import("decimal.zig");
const lanes = @import("lanes.zig");

/// Validates every record and returns the exact encoded length without writing.
pub fn check(circuit: api.ArtifactCircuit) api.Failure!u64 {
    // Without names nothing is allocated.
    return checkRange(std.heap.page_allocator, circuit, null, 0, circuit.symbols.len);
}

/// Names for symbols that carry none: symbol `i` is signal `i + 1` of `names`, and its name is the two
/// `Seek.parts` joined by a dot, written from those parts without being built.
pub const Names = struct {
    names: api.SignalNames,
    /// The circuit carries no symbols: symbol `i` is signal `i + 1`, its label its index and its instance its
    /// component instance's node, with its wire from `signal_to_wire`.
    derived: bool = false,
};

/// How many symbols `encode` writes.
fn symbolCount(circuit: api.ArtifactCircuit, names: ?Names) usize {
    const lazy = names orelse return circuit.symbols.len;
    return if (lazy.derived) lazy.names.count -| 1 else circuit.symbols.len;
}

/// Symbol `index`, the circuit's or, `derived`, its signal's; `seek` finds the instances of ascending symbols.
fn symbolAt(circuit: api.ArtifactCircuit, names: ?Names, index: usize, seek: *api.SignalNames.Seek) api.Failure!api.Symbol {
    const lazy = names orelse return circuit.symbols[index];
    if (!lazy.derived) return circuit.symbols[index];
    if (index + 1 >= circuit.signal_to_wire.len or index + 1 >= lazy.names.count) return error.InvalidCircuit;
    const node = lazy.names.instances[seek.find(lazy.names, index + 1)].node;
    return .{ .label = index + 1, .wire = circuit.signal_to_wire[index + 1], .instance = @fromBackingInt(node), .name = "" };
}

/// The pieces of symbol `index`'s name, its path built in `seek` with `scratch`.
fn nameOf(scratch: std.mem.Allocator, names: ?Names, symbol: api.Symbol, index: usize, seek: *api.SignalNames.Seek) api.Failure![3][]const u8 {
    const lazy = names orelse return .{ symbol.name, "", "" };
    if (index + 1 >= lazy.names.count) return error.InvalidCircuit;
    const path, const local = try seek.parts(scratch, lazy.names, index + 1);
    return .{ path, ".", local };
}

fn checkRange(scratch: std.mem.Allocator, circuit: api.ArtifactCircuit, names: ?Names, first: usize, end: usize) api.Failure!u64 {
    var length: u64 = 0;
    // The instance whose path was searched last, which its symbols share.
    var searched: ?u32 = null;
    var seek: api.SignalNames.Seek = .{};
    defer seek.deinit(scratch);
    for (first..end) |index| {
        const symbol = try symbolAt(circuit, names, index, &seek);
        if (symbol.label >= circuit.label_count) return error.InvalidCircuit;
        if (symbol.wire) |wire| if (wire.index() >= circuit.wire_to_label.len) return error.InvalidCircuit;
        const name = try nameOf(scratch, names, symbol, index, &seek);
        const name_length = name[0].len + name[1].len + name[2].len;
        if (name_length == 0) return error.InvalidCircuit;
        if (names == null or seek.built != searched) {
            if (std.mem.indexOfScalar(u8, name[0], '\n') != null) return error.InvalidCircuit;
            searched = seek.built;
        }
        for (name[1..]) |part| if (std.mem.indexOfScalar(u8, part, '\n') != null) return error.InvalidCircuit;
        const wire_length = if (symbol.wire) |wire| decimal.length(wire.index()) else 2;
        const record = decimal.length(symbol.label) + wire_length + decimal.length(symbol.instance.index()) + name_length + 4;
        length = std.math.add(u64, length, record) catch return error.CapacityExceeded;
    }
    return length;
}

/// Symbols per chunk of `encode`.
const symbol_chunk = 16_384;

/// `encode` in chunks of symbols: each chunk checked and measured, then each chunk written at its offset.
const Records = struct {
    circuit: api.ArtifactCircuit,
    names: ?Names,
    plan: lanes.Plan,
    lengths: []u64,
    offsets: []u64,
    buffer: []u8 = &.{},

    fn measure(self: *const Records, scratch: std.mem.Allocator, chunk: usize) api.Failure!void {
        self.lengths[chunk] = try checkRange(scratch, self.circuit, self.names, self.plan.begin(chunk), self.plan.end(chunk));
    }

    fn write(self: *const Records, scratch: std.mem.Allocator, chunk: usize) api.Failure!void {
        try self.render(scratch, chunk, self.buffer[self.offsets[chunk]..][0..self.lengths[chunk]]);
    }

    /// Writes the chunk's measured records into `bytes`, its exact length.
    fn render(self: *const Records, scratch: std.mem.Allocator, chunk: usize, bytes: []u8) api.Failure!void {
        var writer: std.Io.Writer = .fixed(bytes);
        var seek: api.SignalNames.Seek = .{};
        defer seek.deinit(scratch);
        for (self.plan.begin(chunk)..self.plan.end(chunk)) |index| {
            const symbol = try symbolAt(self.circuit, self.names, index, &seek);
            emit(&writer, symbol, try nameOf(scratch, self.names, symbol, index, &seek)) catch return error.Io;
        }
        std.debug.assert(writer.end == writer.buffer.len);
    }
};

/// The file `write` produces, checked and written in chunks on the lanes; fails as `check` does. With `names`,
/// every symbol's name comes from them.
pub fn encode(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, names: ?Names) api.Failure!api.Owned([]const u8) {
    const plan: lanes.Plan = .of(symbolCount(circuit, names), symbol_chunk);
    const lengths = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(lengths);
    const offsets = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(offsets);
    var records: Records = .{ .circuit = circuit, .names = names, .plan = plan, .lengths = lengths, .offsets = offsets };
    try lanes.run(allocator, plan, &records, Records.measure);
    const length = std.math.cast(usize, try lanes.place(records.offsets, records.lengths, 0)) orelse return error.CapacityExceeded;
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    records.buffer = try owner.arena.allocator().alloc(u8, length);
    try lanes.run(allocator, plan, &records, Records.write);
    owner.value = records.buffer;
    return owner;
}

/// Where `stream` writes the file's chunks of symbols, and the file's length.
pub const Layout = struct {
    plan: lanes.Plan,
    lengths: []u64,
    offsets: []u64,
    length: u64,
};

/// Checks `circuit` as `encode` does and lays out the file it writes, in `allocator`, without writing it.
pub fn measure(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, names: ?Names) api.Failure!Layout {
    const plan: lanes.Plan = .of(symbolCount(circuit, names), symbol_chunk);
    var records: Records = .{ .circuit = circuit, .names = names, .plan = plan, .lengths = try allocator.alloc(u64, plan.chunks), .offsets = try allocator.alloc(u64, plan.chunks) };
    try lanes.run(allocator, plan, &records, Records.measure);
    const length = try lanes.place(records.offsets, records.lengths, 0);
    return .{ .plan = plan, .lengths = records.lengths, .offsets = records.offsets, .length = length };
}

/// The bytes `encode` produces for a `measure`d circuit and the same `names`, rendered on the lanes and handed to
/// `out.put(offset, bytes)` in pieces of several chunks (`lanes.stream`).
pub fn stream(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, names: ?Names, layout: Layout, out: anytype) api.Failure!void {
    const records: Records = .{ .circuit = circuit, .names = names, .plan = layout.plan, .lengths = layout.lengths, .offsets = layout.offsets };
    try lanes.stream(allocator, layout.plan, layout.lengths, layout.offsets, &records, renderInto, out);
}

/// `Records.render` for `lanes.stream`.
fn renderInto(records: *const Records, scratch: std.mem.Allocator, chunk: usize, bytes: []u8) api.Failure!void {
    try records.render(scratch, chunk, bytes);
}

/// Writes `label,wire,component,name\n` per symbol in the supplied order, with `-1` for an eliminated wire.
pub fn write(circuit: api.ArtifactCircuit, writer: *std.Io.Writer) api.Failure!void {
    _ = try check(circuit);
    return writeChecked(circuit, writer);
}

/// `write` for a circuit `check` accepted, without validating it again.
pub fn writeChecked(circuit: api.ArtifactCircuit, writer: *std.Io.Writer) api.Failure!void {
    for (circuit.symbols) |symbol| {
        emit(writer, symbol, .{ symbol.name, "", "" }) catch return error.Io;
    }
}

fn emit(writer: *std.Io.Writer, symbol: api.Symbol, name: [3][]const u8) std.Io.Writer.Error!void {
    var prefix: [3 * 21]u8 = undefined;
    var end = number(&prefix, 0, symbol.label);
    if (symbol.wire) |wire| {
        end = number(&prefix, end, wire.index());
    } else {
        prefix[end..][0..3].* = "-1,".*;
        end += 3;
    }
    end = number(&prefix, end, symbol.instance.index());
    try writer.writeAll(prefix[0..end]);
    for (name) |part| try writer.writeAll(part);
    try writer.writeByte('\n');
}

/// `value` in decimal and a comma at `prefix[start..]`; returns the end.
fn number(prefix: []u8, start: usize, value: u64) usize {
    const length = decimal.length(value);
    decimal.write(prefix[start..][0..length], value);
    prefix[start + length] = ',';
    return start + length + 1;
}

test "lines print their numbers as {d} does at every width" {
    var line: [128]u8 = undefined;
    var expected: [128]u8 = undefined;
    var power: u64 = 1;
    while (true) : (power *= 10) {
        for ([_]u64{ power - 1, power, std.math.maxInt(u64) }) |value| {
            const index: u32 = @truncate(value);
            for ([_]?api.WireId{ @fromBackingInt(index), null }) |wire| {
                var writer: std.Io.Writer = .fixed(&line);
                const symbol: api.Symbol = .{ .label = value, .wire = wire, .instance = @fromBackingInt(index), .name = "main.x" };
                try emit(&writer, symbol, .{ symbol.name, "", "" });
                const want = if (wire != null)
                    try std.fmt.bufPrint(&expected, "{d},{d},{d},main.x\n", .{ value, index, index })
                else
                    try std.fmt.bufPrint(&expected, "{d},-1,{d},main.x\n", .{ value, index });
                try std.testing.expectEqualStrings(want, writer.buffered());
            }
        }
        if (power > std.math.maxInt(u64) / 10) break;
    }
}

test "names written from their parts match built names past the lane threshold" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count = 30_000;
    const locals = try arena.alloc([]const u8, 100);
    for (locals, 0..) |*local, index| local.* = try std.fmt.allocPrint(arena, "x[{d}]", .{index});
    // Main owns no signal of its own: `c[i]`, its child, owns 100 from `1 + 100 * i`.
    const instances = try arena.alloc(api.SignalNames.Instance, count / 100 + 2);
    instances[0] = .{ .first = 1, .label = "main" };
    for (instances[1..], 0..) |*instance, index| instance.* = .{ .first = @intCast(1 + 100 * index), .label = try std.fmt.allocPrint(arena, "c[{d}]", .{index}) };
    const names: Names = .{ .names = .{ .instances = instances, .count = count + 1, .locals = &.{locals} } };
    const built = try arena.alloc(api.Symbol, count);
    const bare = try arena.alloc(api.Symbol, count);
    for (built, bare, 1..) |*symbol, *without, index| {
        without.* = .{ .label = index, .wire = null, .instance = @fromBackingInt(@intCast(index % 7)), .name = "" };
        symbol.* = without.*;
        symbol.name = try names.names.name(arena, index);
    }
    const circuit: api.ArtifactCircuit = .{ .constraints = &.{}, .signal_to_wire = &.{}, .wire_to_label = &.{}, .symbols = built, .public_outputs = 0, .public_inputs = 0, .private_inputs = 0, .label_count = count + 1 };
    var expected = try encode(allocator, circuit, null);
    defer expected.deinit();
    var lazy = circuit;
    lazy.symbols = bare;
    var written = try encode(allocator, lazy, names);
    defer written.deinit();
    try std.testing.expectEqualStrings(expected.value, written.value);
    try std.testing.expect(std.mem.startsWith(u8, written.value, "1,-1,1,main.c[0].x[0]\n"));
    // Streamed in chunks, from built names and from their parts, the bytes are the same.
    for ([_]api.ArtifactCircuit{ circuit, lazy }, [_]?Names{ null, names }) |source, from| {
        const layout = try measure(arena, source, from);
        try std.testing.expectEqual(@as(u64, expected.value.len), layout.length);
        const streamed = try arena.alloc(u8, expected.value.len);
        @memset(streamed, 0);
        try stream(allocator, source, from, layout, &Pieces{ .buffer = streamed });
        try std.testing.expectEqualStrings(expected.value, streamed);
    }
    // A symbol past the signals has no name.
    var short = names;
    short.names.count = count;
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, lazy, short));
    try std.testing.expectError(error.InvalidCircuit, measure(arena, lazy, short));
    // Derived from the names and `signal_to_wire`, the circuit carrying no symbols.
    const signal_to_wire = try arena.alloc(?api.WireId, count + 1);
    for (signal_to_wire, 0..) |*wire, index| wire.* = if (index % 3 == 0) @fromBackingInt(@intCast(index / 3)) else null;
    for (built, 1..) |*symbol, index| symbol.* = .{ .label = index, .wire = signal_to_wire[index], .instance = @fromBackingInt(0), .name = symbol.name };
    var wired = circuit;
    wired.signal_to_wire = signal_to_wire;
    wired.wire_to_label = try arena.alloc(u64, count / 3 + 1);
    var expected_wired = try encode(allocator, wired, null);
    defer expected_wired.deinit();
    var derived = wired;
    derived.symbols = &.{};
    var from_signals = names;
    from_signals.derived = true;
    var written_derived = try encode(allocator, derived, from_signals);
    defer written_derived.deinit();
    try std.testing.expectEqualStrings(expected_wired.value, written_derived.value);
    try std.testing.expect(std.mem.startsWith(u8, written_derived.value, "1,-1,0,main.c[0].x[0]\n2,-1,0,main.c[0].x[1]\n3,1,0,"));
    const layout = try measure(arena, derived, from_signals);
    try std.testing.expectEqual(@as(u64, expected_wired.value.len), layout.length);
    const streamed = try arena.alloc(u8, expected_wired.value.len);
    try stream(allocator, derived, from_signals, layout, &Pieces{ .buffer = streamed });
    try std.testing.expectEqualStrings(expected_wired.value, streamed);
    // A newline in an instance's path, searched once for its symbols in a chunk, or in a local name.
    const label = instances[251].label;
    instances[251].label = "c\n";
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, derived, from_signals));
    try std.testing.expectError(error.InvalidCircuit, measure(arena, derived, from_signals));
    instances[251].label = label;
    const local = locals[57];
    locals[57] = "x\n";
    try std.testing.expectError(error.InvalidCircuit, measure(arena, derived, from_signals));
    locals[57] = local;
    _ = try measure(arena, derived, from_signals);
    // A signal past `signal_to_wire` has no wire.
    derived.signal_to_wire = signal_to_wire[0..count];
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, derived, from_signals));
    try std.testing.expectError(error.InvalidCircuit, measure(arena, derived, from_signals));
}

/// A test sink for `stream`: each piece copied into `buffer` at its offset.
const Pieces = struct {
    buffer: []u8,
    pub fn put(self: *const Pieces, offset: u64, bytes: []const u8) void {
        @memcpy(self.buffer[offset..][0..bytes.len], bytes);
    }
};
