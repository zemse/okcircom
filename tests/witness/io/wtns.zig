//! `.wtns` encoding against hand-written bytes and the lane's independent decoder.
const std = @import("std");
const api = @import("api");
const lane = @import("lane");

const testing = std.testing;
const gpa = testing.allocator;
const p: u256 = api.field_modulus;

fn number(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

/// The layout written out field by field, as `calculateWTNSBin` fills its u32 buffer.
fn expected(arena: std.mem.Allocator, values: []const u256) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("wtns");
    for ([_]u32{ 2, 2, 1, 40, 0, 32 }) |word| try w.writeInt(u32, word, .little);
    try w.writeInt(u256, p, .little);
    try w.writeInt(u32, @intCast(values.len), .little);
    try w.writeInt(u32, 2, .little);
    try w.writeInt(u32, @intCast(values.len * 32), .little);
    try w.writeInt(u32, 0, .little);
    for (values) |value| try w.writeInt(u256, value, .little);
    return out.written();
}

test "boundary values encode as plain little-endian field elements and decode back" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u256{ &.{}, &.{1}, &.{ 1, 0, 1, p - 1, 1 << 253, 0xFFFF_FFFF } }) |values| {
        const elements = try arena.alloc(api.FieldElement, values.len);
        for (elements, values) |*element, value| element.* = number(value);
        var encoded = try lane.wtns(gpa, elements);
        defer encoded.deinit();
        try testing.expectEqualSlices(u8, try expected(arena, values), encoded.value);
        try testing.expectEqual(try lane.encodedLen(values.len), encoded.value.len);
        var decoded = try lane.decodeWtns(gpa, encoded.value);
        defer decoded.deinit();
        try testing.expectEqualSlices(api.FieldElement, elements, decoded.value);
    }
}

test "the reference's bytes for a three-input circuit" {
    // `c <== a * b[0] + b[1]` on a = 3, b = [4, 5], captured from the pinned `generate_witness.js`.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const bytes = try expected(arena_state.allocator(), &.{ 1, 17, 3, 4, 5 });
    try testing.expectEqual(@as(usize, 0xec), bytes.len);
    const values = [_]api.FieldElement{ number(1), number(17), number(3), number(4), number(5) };
    var encoded = try lane.wtns(gpa, &values);
    defer encoded.deinit();
    try testing.expectEqualSlices(u8, bytes, encoded.value);
}

test "the encoder rejects non-canonical values and the count limit" {
    try testing.expectError(error.NonCanonical, lane.wtns(gpa, &.{number(p)}));
    try testing.expectEqual(@as(usize, lane.headerLen() + 32 * @as(usize, std.math.maxInt(u32))), try lane.encodedLen(std.math.maxInt(u32)));
    try testing.expectError(error.CapacityExceeded, lane.encodedLen(@as(usize, std.math.maxInt(u32)) + 1));
}

test "a witness of 65537 values round-trips" {
    const values = try gpa.alloc(api.FieldElement, 65537);
    defer gpa.free(values);
    for (values, 0..) |*value, index| value.* = number(p - 1 - index);
    var encoded = try lane.wtns(gpa, values);
    defer encoded.deinit();
    try testing.expectEqual(@as(u32, 65537), std.mem.readInt(u32, encoded.value[60..64], .little));
    var decoded = try lane.decodeWtns(gpa, encoded.value);
    defer decoded.deinit();
    try testing.expectEqualSlices(api.FieldElement, values, decoded.value);
}

test "the decoder rejects malformed files" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try expected(arena, &.{ 1, 2 });
    const Mutation = struct { at: usize, byte: u8 };
    // Magic, version, section count, section id, header length, n8, prime, count, body length.
    for ([_]Mutation{ .{ .at = 0, .byte = 'x' }, .{ .at = 4, .byte = 1 }, .{ .at = 8, .byte = 3 }, .{ .at = 12, .byte = 7 }, .{ .at = 16, .byte = 41 }, .{ .at = 24, .byte = 8 }, .{ .at = 28, .byte = 0 }, .{ .at = 60, .byte = 3 }, .{ .at = 68, .byte = 2 }, .{ .at = 72, .byte = 32 } }) |mutation| {
        const bad = try arena.dupe(u8, good);
        bad[mutation.at] = mutation.byte;
        try testing.expect(std.meta.isError(lane.decodeWtns(gpa, bad)));
    }
    try testing.expectError(error.InvalidCircuit, lane.decodeWtns(gpa, good[0 .. good.len - 1]));
    try testing.expectError(error.InvalidCircuit, lane.decodeWtns(gpa, try std.mem.concat(arena, u8, &.{ good, "\x00" })));
    try testing.expectError(error.InvalidCircuit, lane.decodeWtns(gpa, ""));
    // A value of p.
    const high = try arena.dupe(u8, good);
    std.mem.writeInt(u256, high[good.len - 32 ..][0..32], p, .little);
    try testing.expectError(error.NonCanonical, lane.decodeWtns(gpa, high));
    // Sections swapped still decode.
    var swapped: std.Io.Writer.Allocating = .init(arena);
    try swapped.writer.writeAll(good[0..12]);
    try swapped.writer.writeAll(good[64..]);
    try swapped.writer.writeAll(good[12..64]);
    var decoded = try lane.decodeWtns(gpa, swapped.written());
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 2), decoded.value.len);
}
