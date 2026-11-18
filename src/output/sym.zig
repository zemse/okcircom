const std = @import("std");
const api = @import("api");
const decimal = @import("decimal.zig");

/// Validates every record and returns the exact encoded length without writing.
pub fn check(circuit: api.ArtifactCircuit) api.Failure!u64 {
    var length: u64 = 0;
    for (circuit.symbols) |symbol| {
        if (symbol.label >= circuit.label_count) return error.InvalidCircuit;
        if (symbol.wire) |wire| if (wire.index() >= circuit.wire_to_label.len) return error.InvalidCircuit;
        if (symbol.name.len == 0 or std.mem.indexOfScalar(u8, symbol.name, '\n') != null) return error.InvalidCircuit;
        const wire_length = if (symbol.wire) |wire| decimal.length(wire.index()) else 2;
        const record = decimal.length(symbol.label) + wire_length + decimal.length(symbol.instance.index()) + symbol.name.len + 4;
        length = std.math.add(u64, length, record) catch return error.CapacityExceeded;
    }
    return length;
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
