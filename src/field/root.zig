const std = @import("std");
const api = @import("api");
pub const bn128 = @import("bn128.zig");
pub const language = @import("language.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

fn residue(value: api.FieldElement) error{NonCanonical}!u256 {
    return std.mem.readInt(u256, &(try api.FieldElement.fromCanonical(value.little_endian)).little_endian, .little);
}

fn element(value: u256) api.FieldElement {
    std.debug.assert(value < bn128.modulus);
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn boolean(value: bool) api.FieldElement {
    return element(@intFromBool(value));
}

/// Reduces a nonnegative unprefixed radix-2, -10 or -16 spelling of any length modulo the field.
pub fn parse(bytes: []const u8, radix: u8) api.ParseError!api.FieldElement {
    if (bytes.len == 0 or (radix != 2 and radix != 10 and radix != 16)) return error.InvalidSource;
    var value: u256 = 0;
    for (bytes) |byte| {
        const digit = std.fmt.charToDigit(byte, radix) catch return error.InvalidSource;
        value = bn128.add(bn128.scale(value, radix), digit);
    }
    return element(value);
}

/// Canonical little-endian residue, as written in R1CS coefficients.
pub fn encode(value: api.FieldElement) api.Failure![32]u8 {
    return (try api.FieldElement.fromCanonical(value.little_endian)).little_endian;
}

pub fn unary(op: api.Operator, value: api.FieldElement) api.Failure!api.FieldElement {
    const x = try residue(value);
    return switch (op) {
        .negate => element(bn128.neg(x)),
        .bit_not => element(language.complement(x)),
        .logical_not => boolean(!language.truth(x)),
        else => error.UnsupportedFeature,
    };
}

pub fn binary(op: api.Operator, left: api.FieldElement, right: api.FieldElement) api.Failure!api.FieldElement {
    const a = try residue(left);
    const b = try residue(right);
    return switch (op) {
        .add => element(bn128.add(a, b)),
        .sub => element(bn128.sub(a, b)),
        .mul => element(try bn128.mul(a, b)),
        .field_div => element(try bn128.div(a, b)),
        .power => element(try bn128.pow(a, b)),
        .integer_div => element(try language.integerDiv(a, b)),
        .remainder => element(try language.remainder(a, b)),
        .shift_left => element(try language.shiftLeft(a, b)),
        .shift_right => element(try language.shiftRight(a, b)),
        .bit_and => element(language.bitAnd(a, b)),
        .bit_or => element(language.bitOr(a, b)),
        .bit_xor => element(language.bitXor(a, b)),
        .equal => boolean(a == b),
        .not_equal => boolean(a != b),
        .less => boolean(language.less(a, b)),
        .less_equal => boolean(!language.less(b, a)),
        .greater => boolean(language.less(b, a)),
        .greater_equal => boolean(!language.less(a, b)),
        .logical_and => boolean(language.truth(a) and language.truth(b)),
        .logical_or => boolean(language.truth(a) or language.truth(b)),
        .bit_not, .logical_not, .negate => error.UnsupportedFeature,
    };
}

test "field root dispatch" {
    try checkSupport();
    const one = try parse("1", 10);
    try std.testing.expectEqual(@as(u8, 1), (try encode(one))[0]);
    try std.testing.expectError(error.UnsupportedFeature, unary(.add, one));
    try std.testing.expectError(error.UnsupportedFeature, binary(.negate, one, one));
    std.testing.refAllDecls(@This());
}
