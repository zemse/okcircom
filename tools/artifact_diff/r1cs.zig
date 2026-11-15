const std = @import("std");
const api = @import("api");

pub const magic = "r1cs";
pub const header_kind: u32 = 1;
pub const constraints_kind: u32 = 2;
pub const wire_to_label_kind: u32 = 3;
/// BN128's coefficient width; `decode` also takes the narrower goldilocks one (B36).
pub const field_bytes: u32 = 32;
pub const header_length: u64 = 4 + field_bytes + 4 * 4 + 8 + 4;
pub const term_length: u64 = 4 + field_bytes;

pub const Factor = enum { a, b, c };
pub const OrderViolation = struct { row: u64, factor: Factor, term: u64 };

pub fn readInt(comptime T: type, bytes: []const u8, offset: u64) ?T {
    const start = std.math.cast(usize, offset) orelse return null;
    if (start > bytes.len or bytes.len - start < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[start..][0..@sizeOf(T)], .little);
}

fn sectionTable(allocator: std.mem.Allocator, bytes: []const u8) api.Failure![]api.DecodedSection {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], magic)) return error.InvalidSource;
    if (readInt(u32, bytes, 4).? != 1) return error.UnsupportedFeature;
    const count = readInt(u32, bytes, 8).?;
    if (count > (bytes.len - 12) / 12) return error.InvalidSource;
    const sections = try allocator.alloc(api.DecodedSection, count);
    var position: u64 = 12;
    for (sections, 0..) |*section, index| {
        const kind = readInt(u32, bytes, position) orelse return error.InvalidSource;
        const length = readInt(u64, bytes, position + 4) orelse return error.InvalidSource;
        position += 12;
        if (length > bytes.len - position) return error.InvalidSource;
        for (sections[0..index]) |prior| if (prior.kind == kind) return error.InvalidSource;
        switch (kind) {
            // 4 and 5: custom gates used and applied (B42), kept undecoded.
            header_kind, constraints_kind, wire_to_label_kind, 4, 5 => {},
            else => return error.InvalidSource,
        }
        section.* = .{ .kind = kind, .offset = position, .length = length };
        position += length;
    }
    if (position != bytes.len) return error.InvalidSource;
    return sections;
}

fn find(sections: []const api.DecodedSection, kind: u32) api.Failure!api.DecodedSection {
    for (sections) |section| if (section.kind == kind) return section;
    return error.InvalidSource;
}

/// A little-endian value of `width` bytes, zero-extended to 32.
fn wide(bytes: []const u8, at: u64, width: u32) [32]u8 {
    var out: [32]u8 = @splat(0);
    @memcpy(out[0..width], bytes[@intCast(at)..][0..width]);
    return out;
}

/// The header's coefficient width: a Circom prime's whole 64-bit words, read before the section length is checked.
fn widthOf(bytes: []const u8, section: api.DecodedSection) api.Failure!u32 {
    if (section.length < 4) return error.InvalidSource;
    const width = readInt(u32, bytes, section.offset).?;
    for (std.enums.values(api.Prime)) |prime| if (prime.bytes() == width) return width;
    return error.UnsupportedFeature;
}

fn header(bytes: []const u8, section: api.DecodedSection) api.Failure!api.DecodedHeader {
    const width = try widthOf(bytes, section);
    if (section.length != 4 + @as(u64, width) + 4 * 4 + 8 + 4) return error.InvalidSource;
    const at = section.offset;
    const modulus = wide(bytes, at + 4, width);
    const value = std.mem.readInt(u256, &modulus, .little);
    for (std.enums.values(api.Prime)) |prime| {
        if (prime.modulus() == value and prime.bytes() == width) break;
    } else return error.UnsupportedFeature;
    const fields = at + 4 + width;
    const result: api.DecodedHeader = .{
        .field_bytes = width,
        .modulus = modulus,
        .wires = readInt(u32, bytes, fields).?,
        .public_outputs = readInt(u32, bytes, fields + 4).?,
        .public_inputs = readInt(u32, bytes, fields + 8).?,
        .private_inputs = readInt(u32, bytes, fields + 12).?,
        .labels = readInt(u64, bytes, fields + 16).?,
        .constraints = readInt(u32, bytes, fields + 24).?,
    };
    if (@as(u64, result.public_outputs) + result.public_inputs >= result.wires or result.wires > result.labels) return error.InvalidSource;
    return result;
}

fn combination(allocator: std.mem.Allocator, bytes: []const u8, position: *u64, end: u64, field: api.DecodedHeader, seen: []u64, stamp: u64) api.Failure![]api.DecodedTerm {
    if (end - position.* < 4) return error.InvalidSource;
    const count = readInt(u32, bytes, position.*).?;
    position.* += 4;
    const width = field.field_bytes;
    if (count > (end - position.*) / (4 + width)) return error.InvalidSource;
    const terms = try allocator.alloc(api.DecodedTerm, count);
    const modulus = std.mem.readInt(u256, &field.modulus, .little);
    for (terms) |*term| {
        term.wire = readInt(u32, bytes, position.*).?;
        term.coefficient = wide(bytes, position.* + 4, width);
        position.* += 4 + width;
        if (term.wire >= field.wires or seen[term.wire] == stamp) return error.InvalidSource;
        seen[term.wire] = stamp;
        if (std.mem.readInt(u256, &term.coefficient, .little) >= modulus) return error.NonCanonical;
    }
    return terms;
}

/// Section offsets locate content after each 12-byte type/length record, in physical file order.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned(api.DecodedR1cs) {
    var owner = try api.Owned(api.DecodedR1cs).init(allocator);
    errdefer owner.deinit();
    const arena = owner.arena.allocator();
    const sections = try sectionTable(arena, bytes);
    const decoded_header = try header(bytes, try find(sections, header_kind));
    const labels_section = try find(sections, wire_to_label_kind);
    if (labels_section.length != @as(u64, decoded_header.wires) * 8) return error.InvalidSource;
    const wire_to_label = try arena.alloc(u64, decoded_header.wires);
    for (wire_to_label, 0..) |*label, index| {
        label.* = readInt(u64, bytes, labels_section.offset + index * 8).?;
        if (label.* >= decoded_header.labels) return error.InvalidSource;
    }
    const constraints_section = try find(sections, constraints_kind);
    if (decoded_header.constraints > constraints_section.length / 12) return error.InvalidSource;
    const rows = try arena.alloc(api.DecodedRow, decoded_header.constraints);
    const seen = try allocator.alloc(u64, decoded_header.wires);
    defer allocator.free(seen);
    @memset(seen, 0);
    var position = constraints_section.offset;
    const end = constraints_section.offset + constraints_section.length;
    var stamp: u64 = 0;
    for (rows) |*row| {
        stamp += 1;
        row.a = try combination(arena, bytes, &position, end, decoded_header, seen, stamp);
        stamp += 1;
        row.b = try combination(arena, bytes, &position, end, decoded_header, seen, stamp);
        stamp += 1;
        row.c = try combination(arena, bytes, &position, end, decoded_header, seen, stamp);
    }
    if (position != end) return error.InvalidSource;
    owner.value = .{ .header = decoded_header, .sections = sections, .rows = rows, .wire_to_label = wire_to_label };
    return owner;
}

/// Circom orders map keys by minimal little-endian wire bytes (zero is one byte), not numerically.
pub fn byteKeyLess(left: u32, right: u32) bool {
    var left_bytes: [4]u8 = undefined;
    var right_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &left_bytes, left, .little);
    std.mem.writeInt(u32, &right_bytes, right, .little);
    return std.mem.order(u8, left_bytes[0..minimalLength(left)], right_bytes[0..minimalLength(right)]) == .lt;
}

fn minimalLength(value: u32) usize {
    return @max(1, (32 - @clz(value) + 7) / 8);
}

pub fn termOrderViolation(terms: []const api.DecodedTerm) ?usize {
    if (terms.len < 2) return null;
    for (terms[1..], 1..) |term, index| if (!byteKeyLess(terms[index - 1].wire, term.wire)) return index;
    return null;
}

pub fn orderViolation(decoded: api.DecodedR1cs) ?OrderViolation {
    for (decoded.rows, 0..) |row, index| {
        for ([_][]const api.DecodedTerm{ row.a, row.b, row.c }, [_]Factor{ .a, .b, .c }) |terms, factor| {
            if (termOrderViolation(terms)) |term| return .{ .row = index, .factor = factor, .term = term };
        }
    }
    return null;
}

test "byte keys order differently from numeric wire IDs" {
    try std.testing.expect(byteKeyLess(0, 1));
    try std.testing.expect(byteKeyLess(256, 1));
    try std.testing.expect(byteKeyLess(0, 256));
    try std.testing.expect(!byteKeyLess(1, 256));
    try std.testing.expect(byteKeyLess(255, 65536 + 255));
    try std.testing.expect(!byteKeyLess(7, 7));
}
