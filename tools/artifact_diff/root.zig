const std = @import("std");
const api = @import("api");
const r1cs = @import("r1cs.zig");
const sym = @import("sym.zig");

pub const bootstrap_stub = false;

pub const Factor = r1cs.Factor;
pub const OrderViolation = r1cs.OrderViolation;
pub const byteKeyLess = r1cs.byteKeyLess;
pub const termOrderViolation = r1cs.termOrderViolation;
pub const orderViolation = r1cs.orderViolation;

pub const Field = enum {
    magic,
    version,
    section_count,
    section_kind,
    section_length,
    field_bytes,
    modulus,
    wires,
    public_outputs,
    public_inputs,
    private_inputs,
    labels,
    constraints,
    term_count,
    wire,
    coefficient,
    label,
    unparsed,
    trailing,
    symbol_label,
    symbol_wire,
    symbol_component,
    symbol_name,
};

/// First mismatch, located by walking the byte prefix both files share.
pub const Location = struct {
    kind: api.ArtifactKind,
    difference: api.Difference,
    field: Field,
    field_offset: u64,
    field_length: u64,
    section_kind: ?u32 = null,
    factor: ?Factor = null,
    factor_term: ?u64 = null,
};

pub fn checkSupport() api.Failure!void {}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned(api.DecodedR1cs) {
    return r1cs.decode(allocator, bytes);
}

pub fn symbols(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned([]const api.Symbol) {
    return sym.symbols(allocator, bytes);
}

/// Equal bytes are the only passing result; decoding never turns unequal bytes into null.
pub fn compare(allocator: std.mem.Allocator, kind: api.ArtifactKind, expected: []const u8, actual: []const u8) api.Failure!?api.Difference {
    _ = allocator;
    const location = try locate(kind, expected, actual) orelse return null;
    return location.difference;
}

pub fn locate(kind: api.ArtifactKind, expected: []const u8, actual: []const u8) api.Failure!?Location {
    if (kind != .r1cs and kind != .sym) return error.UnsupportedFeature;
    const offset = std.mem.indexOfDiff(u8, expected, actual) orelse return null;
    const bytes = if (offset < expected.len) expected else actual;
    return switch (kind) {
        .r1cs => locateR1cs(bytes, offset),
        .sym => locateSym(bytes, offset),
        .wtns, .json_constraints, .json_substitutions, .constraints_bin, .okcircomsub => unreachable,
    };
}

fn fieldAt(kind: api.ArtifactKind, difference: api.Difference, field: Field, offset: u64, length: u64) Location {
    return .{ .kind = kind, .difference = difference, .field = field, .field_offset = offset, .field_length = length };
}

fn locateR1cs(bytes: []const u8, offset: u64) Location {
    var difference: api.Difference = .{ .byte_offset = offset };
    if (offset < 12) {
        const fields = [_]Field{ .magic, .version, .section_count };
        return fieldAt(.r1cs, difference, fields[offset / 4], offset / 4 * 4, 4);
    }
    const count = r1cs.readInt(u32, bytes, 8).?;
    var position: u64 = 12;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        difference.section = index;
        if (offset < position + 4) return fieldAt(.r1cs, difference, .section_kind, position, 4);
        if (offset < position + 12) return fieldAt(.r1cs, difference, .section_length, position + 4, 8);
        const kind = r1cs.readInt(u32, bytes, position).?;
        const length = r1cs.readInt(u64, bytes, position + 4).?;
        position += 12;
        if (length > std.math.maxInt(u64) - position or offset < position + length) {
            var location = switch (kind) {
                r1cs.header_kind => locateHeader(difference, position, offset),
                r1cs.constraints_kind => if (fieldBytes(bytes) == r1cs.field_bytes) locateRow(difference, bytes, position, offset) else fieldAt(.r1cs, difference, .unparsed, position, length),
                r1cs.wire_to_label_kind => wireLabel(difference, position, offset),
                else => fieldAt(.r1cs, difference, .unparsed, position, length),
            };
            location.section_kind = kind;
            return location;
        }
        position += length;
    }
    return fieldAt(.r1cs, .{ .byte_offset = offset }, .trailing, position, 0);
}

fn fieldBytes(bytes: []const u8) ?u32 {
    const count = r1cs.readInt(u32, bytes, 8) orelse return null;
    var position: u64 = 12;
    for (0..count) |_| {
        const kind = r1cs.readInt(u32, bytes, position) orelse return null;
        const length = r1cs.readInt(u64, bytes, position + 4) orelse return null;
        if (kind == r1cs.header_kind) return r1cs.readInt(u32, bytes, position + 12);
        if (length > std.math.maxInt(u64) - position - 12) return null;
        position += 12 + length;
    }
    return null;
}

fn locateHeader(difference: api.Difference, start: u64, offset: u64) Location {
    const layout = [_]struct { Field, u64 }{ .{ .field_bytes, 4 }, .{ .modulus, r1cs.field_bytes }, .{ .wires, 4 }, .{ .public_outputs, 4 }, .{ .public_inputs, 4 }, .{ .private_inputs, 4 }, .{ .labels, 8 }, .{ .constraints, 4 } };
    var position = start;
    for (layout) |entry| {
        if (offset < position + entry[1]) return fieldAt(.r1cs, difference, entry[0], position, entry[1]);
        position += entry[1];
    }
    return fieldAt(.r1cs, difference, .unparsed, position, offset + 1 - position);
}

fn wireLabel(base: api.Difference, start: u64, offset: u64) Location {
    var difference = base;
    difference.label = (offset - start) / 8;
    return fieldAt(.r1cs, difference, .label, start + difference.label.? * 8, 8);
}

fn locateRow(base: api.Difference, bytes: []const u8, start: u64, offset: u64) Location {
    var difference = base;
    var position = start;
    var row: u64 = 0;
    while (true) : (row += 1) {
        difference.row = row;
        var row_term: u64 = 0;
        for ([_]Factor{ .a, .b, .c }) |factor| {
            if (offset < position + 4) {
                var location = fieldAt(.r1cs, difference, .term_count, position, 4);
                location.factor = factor;
                return location;
            }
            const count = r1cs.readInt(u32, bytes, position).?;
            position += 4;
            if (offset < position + count * r1cs.term_length) {
                const term = (offset - position) / r1cs.term_length;
                const term_start = position + term * r1cs.term_length;
                difference.term = row_term + term;
                var location = if (offset < term_start + 4) fieldAt(.r1cs, difference, .wire, term_start, 4) else fieldAt(.r1cs, difference, .coefficient, term_start + 4, r1cs.field_bytes);
                location.factor = factor;
                location.factor_term = term;
                return location;
            }
            position += count * r1cs.term_length;
            row_term += count;
        }
    }
}

fn locateSym(bytes: []const u8, offset: u64) Location {
    const before = bytes[0..@intCast(offset)];
    const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |index| index + 1 else 0;
    var field_start = line_start;
    var column: usize = 0;
    for (before[line_start..], line_start..) |byte, index| {
        if (byte == ',' and column < 3) {
            column += 1;
            field_start = index + 1;
        }
    }
    const fields = [_]Field{ .symbol_label, .symbol_wire, .symbol_component, .symbol_name };
    const difference: api.Difference = .{ .byte_offset = offset, .symbol = std.mem.countScalar(u8, before, '\n') };
    return fieldAt(.sym, difference, fields[column], field_start, offset + 1 - field_start);
}

fn fieldText(bytes: []const u8, location: Location) []const u8 {
    const start = std.math.cast(usize, location.field_offset) orelse return "";
    if (start >= bytes.len) return "";
    const end = if (location.field == .symbol_name)
        std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len
    else
        std.mem.indexOfAnyPos(u8, bytes, start, ",\n") orelse bytes.len;
    return bytes[start..end];
}

fn writeValue(writer: *std.Io.Writer, bytes: []const u8, location: Location) std.Io.Writer.Error!void {
    if (location.kind == .sym) return writer.print("\"{s}\"", .{fieldText(bytes, location)});
    const start = std.math.cast(usize, location.field_offset) orelse return writer.writeAll("missing");
    const length = std.math.cast(usize, location.field_length) orelse return writer.writeAll("missing");
    if (start >= bytes.len) return writer.writeAll("missing");
    if (bytes.len - start < length) return writer.print("truncated after {d} bytes", .{bytes.len - start});
    const value = bytes[start..][0..length];
    switch (length) {
        4 => if (location.field != .magic) return writer.print("{d}", .{std.mem.readInt(u32, value[0..4], .little)}),
        8 => return writer.print("{d}", .{std.mem.readInt(u64, value[0..8], .little)}),
        32 => return writer.print("{d}", .{std.mem.readInt(u256, value[0..32], .little)}),
        else => {},
    }
    try writer.writeAll("0x");
    for (value[0..@min(value.len, 64)]) |byte| try writer.print("{x:0>2}", .{byte});
    if (value.len > 64) try writer.writeAll("...");
}

/// Writes a one-line explanation, e.g. `r1cs differs at byte 140: section 0 (kind 2), row 2, factor b, term 0 (row term 3), wire: expected 3, actual 4`.
pub fn explain(writer: *std.Io.Writer, location: Location, expected: []const u8, actual: []const u8) std.Io.Writer.Error!void {
    const difference = location.difference;
    try writer.print("{t} differs at byte {d} (lengths {d}/{d})", .{ location.kind, difference.byte_offset, expected.len, actual.len });
    if (difference.section) |section| try writer.print(": section {d}", .{section});
    if (location.section_kind) |kind| try writer.print(" (kind {d})", .{kind});
    if (difference.row) |row| try writer.print(", row {d}", .{row});
    if (location.factor) |factor| try writer.print(", factor {t}", .{factor});
    if (location.factor_term) |term| try writer.print(", term {d} (row term {d})", .{ term, difference.term.? });
    if (difference.label) |label| try writer.print(", wire {d} label", .{label});
    if (difference.symbol) |symbol| try writer.print(": symbol {d}", .{symbol});
    try writer.print(", {t}: expected ", .{location.field});
    try writeValue(writer, expected, location);
    try writer.writeAll(", actual ");
    try writeValue(writer, actual, location);
}

test {
    _ = r1cs;
    _ = sym;
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
