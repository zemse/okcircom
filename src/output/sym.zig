const std = @import("std");
const api = @import("api");
const decimal = @import("decimal.zig");
const lanes = @import("lanes.zig");

/// Validates every record and returns the exact encoded length without writing.
pub fn check(circuit: api.ArtifactCircuit) api.Failure!u64 {
    return checkRange(circuit, circuit.symbols);
}

fn checkRange(circuit: api.ArtifactCircuit, symbols: []const api.Symbol) api.Failure!u64 {
    var length: u64 = 0;
    for (symbols) |symbol| {
        if (symbol.label >= circuit.label_count) return error.InvalidCircuit;
        if (symbol.wire) |wire| if (wire.index() >= circuit.wire_to_label.len) return error.InvalidCircuit;
        if (symbol.name.len == 0 or std.mem.indexOfScalar(u8, symbol.name, '\n') != null) return error.InvalidCircuit;
        const wire_length = if (symbol.wire) |wire| decimal.length(wire.index()) else 2;
        const record = decimal.length(symbol.label) + wire_length + decimal.length(symbol.instance.index()) + symbol.name.len + 4;
        length = std.math.add(u64, length, record) catch return error.CapacityExceeded;
    }
    return length;
}

/// Symbols per chunk of `encode`.
const symbol_chunk = 16_384;

/// `encode` in chunks of symbols: each chunk checked and measured, then each chunk written at its offset.
const Records = struct {
    circuit: api.ArtifactCircuit,
    plan: lanes.Plan,
    lengths: []u64,
    offsets: []u64,
    buffer: []u8 = &.{},

    fn symbols(self: *const Records, chunk: usize) []const api.Symbol {
        return self.circuit.symbols[self.plan.begin(chunk)..self.plan.end(chunk)];
    }

    fn measure(self: *const Records, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        self.lengths[chunk] = try checkRange(self.circuit, self.symbols(chunk));
    }

    fn write(self: *const Records, _: std.mem.Allocator, chunk: usize) api.Failure!void {
        var writer: std.Io.Writer = .fixed(self.buffer[self.offsets[chunk]..][0..self.lengths[chunk]]);
        for (self.symbols(chunk)) |symbol| emit(&writer, symbol) catch return error.Io;
        std.debug.assert(writer.end == writer.buffer.len);
    }
};

/// The file `write` produces, checked and written in chunks on the lanes; fails as `check` does.
pub fn encode(allocator: std.mem.Allocator, circuit: api.ArtifactCircuit) api.Failure!api.Owned([]const u8) {
    const plan: lanes.Plan = .of(circuit.symbols.len, symbol_chunk);
    const lengths = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(lengths);
    const offsets = try allocator.alloc(u64, plan.chunks);
    defer allocator.free(offsets);
    var records: Records = .{ .circuit = circuit, .plan = plan, .lengths = lengths, .offsets = offsets };
    try lanes.run(allocator, plan, &records, Records.measure);
    const length = std.math.cast(usize, try lanes.place(records.offsets, records.lengths, 0)) orelse return error.CapacityExceeded;
    var owner = try api.Owned([]const u8).init(allocator);
    errdefer owner.deinit();
    records.buffer = try owner.arena.allocator().alloc(u8, length);
    try lanes.run(allocator, plan, &records, Records.write);
    owner.value = records.buffer;
    return owner;
}

/// Writes `label,wire,component,name\n` per symbol in the supplied order, with `-1` for an eliminated wire.
pub fn write(circuit: api.ArtifactCircuit, writer: *std.Io.Writer) api.Failure!void {
    _ = try check(circuit);
    return writeChecked(circuit, writer);
}

/// `write` for a circuit `check` accepted, without validating it again.
pub fn writeChecked(circuit: api.ArtifactCircuit, writer: *std.Io.Writer) api.Failure!void {
    for (circuit.symbols) |symbol| {
        emit(writer, symbol) catch return error.Io;
    }
}

fn emit(writer: *std.Io.Writer, symbol: api.Symbol) std.Io.Writer.Error!void {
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
    try writer.writeAll(symbol.name);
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
                try emit(&writer, .{ .label = value, .wire = wire, .instance = @fromBackingInt(index), .name = "main.x" });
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
