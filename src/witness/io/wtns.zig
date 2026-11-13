//! The iden3 `.wtns` layout `witness_calculator.js` `calculateWTNSBin` writes: magic `wtns`, version 2,
//! two sections. Section 1 holds n8 (32), the BN128 prime and the witness count; section 2 the witness
//! values, each 32 bytes little-endian in standard (not Montgomery) form, in final-wire order. Integers
//! are little-endian; section lengths are u64.
const std = @import("std");
const api = @import("api");

const n8 = 32;
pub const magic = "wtns";
pub const version = 2;
/// Bytes before the first witness value: magic, version, section count, section 1 (id, length, n8,
/// prime, count) and section 2's id and length.
pub const header_len = 4 + 4 + 4 + (4 + 8 + 4 + n8 + 4) + (4 + 8);

/// The encoded size of `count` values. The count field is u32. The reference splits each section
/// length's hex digits into the two u32 halves, which is only correct below 2^32 bytes (2^27 values);
/// this encoder writes the iden3 u64 length for every count.
pub fn encodedLen(count: usize) error{CapacityExceeded}!usize {
    if (count > std.math.maxInt(u32)) return error.CapacityExceeded;
    const values = std.math.mul(usize, count, n8) catch return error.CapacityExceeded;
    return std.math.add(usize, header_len, values) catch return error.CapacityExceeded;
}

/// Encodes final-wire-ordered values, constant one first. Values must be canonical.
pub fn encode(allocator: std.mem.Allocator, values: []const api.FieldElement) api.Failure!api.Owned([]const u8) {
    const len = try encodedLen(values.len);
    for (values) |value| _ = try api.FieldElement.fromCanonical(value.little_endian);
    var owned = try api.Owned([]const u8).init(allocator);
    errdefer owned.deinit();
    const bytes = try owned.arena.allocator().alloc(u8, len);
    var writer: std.Io.Writer = .fixed(bytes);
    writer.writeAll(magic) catch unreachable;
    writer.writeInt(u32, version, .little) catch unreachable;
    writer.writeInt(u32, 2, .little) catch unreachable;
    writer.writeInt(u32, 1, .little) catch unreachable;
    writer.writeInt(u64, 4 + n8 + 4, .little) catch unreachable;
    writer.writeInt(u32, n8, .little) catch unreachable;
    writer.writeInt(u256, api.field_modulus, .little) catch unreachable;
    writer.writeInt(u32, @intCast(values.len), .little) catch unreachable;
    writer.writeInt(u32, 2, .little) catch unreachable;
    writer.writeInt(u64, @as(u64, n8) * values.len, .little) catch unreachable;
    for (values) |value| writer.writeAll(&value.little_endian) catch unreachable;
    std.debug.assert(writer.end == len);
    owned.value = bytes;
    return owned;
}

/// Decodes a BN128 `.wtns` independently of `encode`: sections in any order, each of ids 1 and 2
/// exactly once, n8 32, the BN128 prime, a section 2 length matching the count, canonical values and no
/// trailing bytes. Malformed files fail with `InvalidCircuit`, non-canonical values with `NonCanonical`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned([]const api.FieldElement) {
    var reader: std.Io.Reader = .fixed(bytes);
    const head = reader.takeArray(12) catch return error.InvalidCircuit;
    if (!std.mem.eql(u8, head[0..4], magic)) return error.InvalidCircuit;
    if (std.mem.readInt(u32, head[4..8], .little) != version) return error.InvalidCircuit;
    if (std.mem.readInt(u32, head[8..12], .little) != 2) return error.InvalidCircuit;
    var header: ?[]const u8 = null;
    var body: ?[]const u8 = null;
    for (0..2) |_| {
        const id = reader.takeInt(u32, .little) catch return error.InvalidCircuit;
        const length = reader.takeInt(u64, .little) catch return error.InvalidCircuit;
        if (length > reader.bufferedLen()) return error.InvalidCircuit;
        const section = reader.take(@intCast(length)) catch return error.InvalidCircuit;
        const slot = switch (id) {
            1 => &header,
            2 => &body,
            else => return error.InvalidCircuit,
        };
        if (slot.* != null) return error.InvalidCircuit;
        slot.* = section;
    }
    if (reader.bufferedLen() != 0) return error.InvalidCircuit;
    const fields = header.?;
    if (fields.len != 4 + n8 + 4) return error.InvalidCircuit;
    if (std.mem.readInt(u32, fields[0..4], .little) != n8) return error.InvalidCircuit;
    if (std.mem.readInt(u256, fields[4..36], .little) != api.field_modulus) return error.InvalidCircuit;
    const count = std.mem.readInt(u32, fields[36..40], .little);
    const values = body.?;
    if (values.len != @as(u64, count) * n8) return error.InvalidCircuit;
    var owned = try api.Owned([]const api.FieldElement).init(allocator);
    errdefer owned.deinit();
    const out = try owned.arena.allocator().alloc(api.FieldElement, count);
    for (out, 0..) |*value, index| value.* = try api.FieldElement.fromCanonical(values[index * n8 ..][0..n8].*);
    owned.value = out;
    return owned;
}
