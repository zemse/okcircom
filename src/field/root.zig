const std = @import("std");
const api = @import("api");
pub const modular = @import("modular.zig");
pub const language = @import("language.zig");

pub const Modular = modular.Modular;
pub const Language = language.Language;
pub const bn128 = Modular(.bn128);

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub const Error = error{ NonCanonical, DivisionByZero };

// Residue operations in the active prime (`api.prime`), each specialised per prime at compile time.

pub fn add(a: u256, b: u256) u256 {
    return switch (api.prime) {
        inline else => |prime| Modular(prime).add(a, b),
    };
}

pub fn sub(a: u256, b: u256) u256 {
    return switch (api.prime) {
        inline else => |prime| Modular(prime).sub(a, b),
    };
}

pub fn neg(a: u256) u256 {
    return switch (api.prime) {
        inline else => |prime| Modular(prime).neg(a),
    };
}

pub fn mul(a: u256, b: u256) error{NonCanonical}!u256 {
    return switch (api.prime) {
        inline else => |prime| Modular(prime).mul(a, b),
    };
}

pub fn div(a: u256, b: u256) Error!u256 {
    return switch (api.prime) {
        inline else => |prime| Modular(prime).div(a, b),
    };
}

pub fn pow(a: u256, b: u256) error{NonCanonical}!u256 {
    return switch (api.prime) {
        inline else => |prime| Modular(prime).pow(a, b),
    };
}

fn residue(value: api.FieldElement) error{NonCanonical}!u256 {
    return std.mem.readInt(u256, &(try api.FieldElement.fromCanonical(value.little_endian)).little_endian, .little);
}

fn element(value: u256) api.FieldElement {
    std.debug.assert(value < api.modulus());
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn boolean(value: bool) api.FieldElement {
    return element(@intFromBool(value));
}

/// Reduces a nonnegative unprefixed radix-2, -10 or -16 spelling of any length modulo the field.
pub fn parse(bytes: []const u8, radix: u8) api.ParseError!api.FieldElement {
    return switch (api.prime) {
        inline else => |prime| parseIn(prime, bytes, radix),
    };
}

fn parseIn(comptime prime: api.Prime, bytes: []const u8, radix: u8) api.ParseError!api.FieldElement {
    const F = Modular(prime);
    if (bytes.len == 0 or (radix != 2 and radix != 10 and radix != 16)) return error.InvalidSource;
    var value: u256 = 0;
    for (bytes) |byte| {
        const digit = std.fmt.charToDigit(byte, radix) catch return error.InvalidSource;
        value = F.add(F.scale(value, radix), digit);
    }
    return element(value);
}

/// Canonical little-endian residue, as written in R1CS coefficients.
pub fn encode(value: api.FieldElement) api.Failure![32]u8 {
    return (try api.FieldElement.fromCanonical(value.little_endian)).little_endian;
}

pub fn unary(op: api.Operator, value: api.FieldElement) api.Failure!api.FieldElement {
    const x = try residue(value);
    return switch (api.prime) {
        inline else => |prime| {
            const L = Language(prime);
            return switch (op) {
                .negate => element(Modular(prime).neg(x)),
                .bit_not => element(L.complement(x)),
                .logical_not => boolean(!language.truth(x)),
                else => error.UnsupportedFeature,
            };
        },
    };
}

pub fn binary(op: api.Operator, left: api.FieldElement, right: api.FieldElement) api.Failure!api.FieldElement {
    const a = try residue(left);
    const b = try residue(right);
    return switch (api.prime) {
        inline else => |prime| binaryIn(prime, op, a, b),
    };
}

fn binaryIn(comptime prime: api.Prime, op: api.Operator, a: u256, b: u256) api.Failure!api.FieldElement {
    const F = Modular(prime);
    const L = Language(prime);
    return switch (op) {
        .add => element(F.add(a, b)),
        .sub => element(F.sub(a, b)),
        .mul => element(try F.mul(a, b)),
        .field_div => element(try F.div(a, b)),
        .power => element(try F.pow(a, b)),
        .integer_div => element(try L.integerDiv(a, b)),
        .remainder => element(try L.remainder(a, b)),
        .shift_left => element(try L.shiftLeft(a, b)),
        .shift_right => element(try L.shiftRight(a, b)),
        .bit_and => element(L.bitAnd(a, b)),
        .bit_or => element(L.bitOr(a, b)),
        .bit_xor => element(L.bitXor(a, b)),
        .equal => boolean(a == b),
        .not_equal => boolean(a != b),
        .less => boolean(L.less(a, b)),
        .less_equal => boolean(!L.less(b, a)),
        .greater => boolean(L.less(b, a)),
        .greater_equal => boolean(!L.less(a, b)),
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

test "the active prime selects the modulus" {
    const previous = api.prime;
    defer api.prime = previous;
    api.prime = .goldilocks;
    const reduced = try parse("18446744069414584322", 10);
    try std.testing.expectEqual(@as(u8, 1), reduced.little_endian[0]);
    try std.testing.expectEqual(@as(u256, 0), add(api.Prime.goldilocks.modulus() - 1, 1));
    api.prime = .secq256r1;
    const top = api.Prime.secq256r1.modulus() - 1;
    try std.testing.expectEqual(top - 1, add(top, top));
    const parsed = try parse("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", 16);
    try std.testing.expectEqual(std.math.maxInt(u256) - api.Prime.secq256r1.modulus(), std.mem.readInt(u256, &parsed.little_endian, .little));
}
