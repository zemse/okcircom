const std = @import("std");
const api = @import("api");
const decimal = @import("decimal.zig");
const lanes = @import("lanes.zig");

/// Validates every record and returns the exact encoded length without writing.
pub fn check(circuit: api.ArtifactCircuit) api.Failure!u64 {
    return checkRange(circuit, null, 0, circuit.symbols);
}

/// Names for symbols that carry none: symbol `i` is signal `i + 1` of `signals`, and its name is the two
/// `names.parts` joined by a dot, written from those parts without being built.
pub const Names = struct {
    names: api.SignalNames,
    signals: []const api.Signal,
};

/// The pieces of symbol `index`'s name.
fn nameOf(names: ?Names, symbol: api.Symbol, index: usize) api.Failure![3][]const u8 {
    const lazy = names orelse return .{ symbol.name, "", "" };
    if (index + 1 >= lazy.signals.len) return error.InvalidCircuit;
    const path, const local = lazy.names.parts(lazy.signals, index + 1);
    return .{ path, ".", local };
}

fn checkRange(circuit: api.ArtifactCircuit, names: ?Names, first: usize, symbols: []const api.Symbol) api.Failure!u64 {
    var length: u64 = 0;
    for (symbols, first..) |symbol, index| {
        if (symbol.label >= circuit.label_count) return error.InvalidCircuit;
        if (symbol.wire) |wire| if (wire.index() >= circuit.wire_to_label.len) return error.InvalidCircuit;
        const name = try nameOf(names, symbol, index);
        const name_length = name[0].len + name[1].len + name[2].len;
        if (name_length == 0) return error.InvalidCircuit;
        for (name) |part| if (std.mem.indexOfScalar(u8, part, '\n') != null) return error.InvalidCircuit;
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

    fn symbols(self: *const Records, chunk: usize) []const api.Symbol {
        return self.circuit.symbols[self.plan.begin(chunk)..self.plan.end(chunk)];
    }

    fn measure(self: *const Records, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        self.lengths[chunk] = try checkRange(self.circuit, self.names, self.plan.begin(chunk), self.symbols(chunk));
    }

    fn write(self: *const Records, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        try self.render(chunk, self.buffer[self.offsets[chunk]..][0..self.lengths[chunk]]);
    }

    /// Writes the chunk's measured records into `bytes`, its exact length.
    fn render(self: *const Records, chunk: usize, bytes: []u8) api.Failure!void {
        var writer: std.Io.Writer = .fixed(bytes);
        for (self.symbols(chunk), self.plan.begin(chunk)..) |symbol, index| emit(&writer, symbol, try nameOf(self.names, symbol, index)) catch return error.Io;
        std.debug.assert(writer.end == writer.buffer.len);
    }
};

/// The file `write` produces, checked and written in chunks on the lanes; fails as `check` does. With `names`,
/// every symbol's name comes from them.
pub fn encode(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, names: ?Names) api.Failure!api.Owned([]const u8) {
    const plan: lanes.Plan = .of(circuit.symbols.len, symbol_chunk);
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
    const plan: lanes.Plan = .of(circuit.symbols.len, symbol_chunk);
    var records: Records = .{ .circuit = circuit, .names = names, .plan = plan, .lengths = try allocator.alloc(u64, plan.chunks), .offsets = try allocator.alloc(u64, plan.chunks) };
    try lanes.run(allocator, plan, &records, Records.measure);
    const length = try lanes.place(records.offsets, records.lengths, 0);
    return .{ .plan = plan, .lengths = records.lengths, .offsets = records.offsets, .length = length };
}

/// The bytes `encode` produces for a `measure`d circuit and the same `names`, rendered chunk by chunk on the
/// lanes and handed to `out.put(offset, bytes)`.
pub fn stream(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit, names: ?Names, layout: Layout, out: anytype) api.Failure!void {
    const Chunks = struct {
        records: Records,
        out: @TypeOf(out),

        fn fill(self: *const @This(), scratch: std.mem.Allocator, chunk: usize) api.Failure!void {
            const bytes = try scratch.alloc(u8, std.math.cast(usize, self.records.lengths[chunk]) orelse return error.CapacityExceeded);
            defer scratch.free(bytes);
            try self.records.render(chunk, bytes);
            self.out.put(self.records.offsets[chunk], bytes);
        }
    };
    const chunks: Chunks = .{ .records = .{ .circuit = circuit, .names = names, .plan = layout.plan, .lengths = layout.lengths, .offsets = layout.offsets }, .out = out };
    try lanes.run(allocator, layout.plan, &chunks, Chunks.fill);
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
    const instances = try arena.alloc(api.SignalNames.Instance, count / 100 + 1);
    for (instances, 0..) |*instance, index| instance.* = .{ .path = try std.fmt.allocPrint(arena, "main.c[{d}]", .{index}), .first = @intCast(1 + 100 * index) };
    const signals = try arena.alloc(api.Signal, count + 1);
    const of = try arena.alloc(u32, count + 1);
    for (signals, of, 0..) |*signal, *instance, index| {
        signal.* = .{ .id = @fromBackingInt(@intCast(index)), .label = index, .instance = @fromBackingInt(0), .name = "", .kind = .internal };
        instance.* = if (index == 0) 0 else @intCast((index - 1) / 100);
    }
    const names: Names = .{ .names = .{ .instances = instances, .of = of, .locals = &.{locals} }, .signals = signals };
    const built = try arena.alloc(api.Symbol, count);
    const bare = try arena.alloc(api.Symbol, count);
    for (built, bare, 1..) |*symbol, *without, index| {
        without.* = .{ .label = index, .wire = null, .instance = @fromBackingInt(@intCast(index % 7)), .name = "" };
        symbol.* = without.*;
        symbol.name = try names.names.name(arena, signals, index);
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
    short.signals = signals[0..count];
    try std.testing.expectError(error.InvalidCircuit, encode(allocator, lazy, short));
    try std.testing.expectError(error.InvalidCircuit, measure(arena, lazy, short));
}

/// A test sink for `stream`: each piece copied into `buffer` at its offset.
const Pieces = struct {
    buffer: []u8,
    pub fn put(self: *const Pieces, offset: u64, bytes: []const u8) void {
        @memcpy(self.buffer[offset..][0..bytes.len], bytes);
    }
};
