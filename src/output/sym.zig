const std = @import("std");
const api = @import("api");

fn digits(value: u64) u64 {
    var count: u64 = 1;
    var rest = value / 10;
    while (rest != 0) : (rest /= 10) count += 1;
    return count;
}

/// Validates every record and returns the exact encoded length without writing.
pub fn check(circuit: api.ArtifactCircuit) api.Failure!u64 {
    var length: u64 = 0;
    for (circuit.symbols) |symbol| {
        if (symbol.label >= circuit.label_count) return error.InvalidCircuit;
        if (symbol.wire) |wire| if (wire.index() >= circuit.wire_to_label.len) return error.InvalidCircuit;
        if (symbol.name.len == 0 or std.mem.indexOfScalar(u8, symbol.name, '\n') != null) return error.InvalidCircuit;
        const wire_length = if (symbol.wire) |wire| digits(wire.index()) else 2;
        const record = digits(symbol.label) + wire_length + digits(symbol.instance.index()) + symbol.name.len + 4;
        length = std.math.add(u64, length, record) catch return error.CapacityExceeded;
    }
    return length;
}

/// Writes `label,wire,component,name\n` per symbol in the supplied order, with `-1` for an eliminated wire.
pub fn write(circuit: api.ArtifactCircuit, writer: *std.Io.Writer) api.Failure!void {
    _ = try check(circuit);
    for (circuit.symbols) |symbol| {
        emit(writer, symbol) catch return error.Io;
    }
}

fn emit(writer: *std.Io.Writer, symbol: api.Symbol) std.Io.Writer.Error!void {
    try writer.print("{d},", .{symbol.label});
    if (symbol.wire) |wire| try writer.print("{d},", .{wire.index()}) else try writer.writeAll("-1,");
    try writer.print("{d},{s}\n", .{ symbol.instance.index(), symbol.name });
}
