const std = @import("std");
const api = @import("api");

pub const modulus: u256 = api.field_modulus;

// Backend: canonical `u256` residues; add/sub inline, mul/pow through std.crypto.ff (portable Zig,
// allocation-free, constant time). ReleaseFast canonical-to-canonical `ff.mul` measured ~0.2 us
// against ~1.6 us for `u512 % p` on aarch64-macos. `ff` has no inverse (Fermat via pow) and returns
// `NullExponent` for zero exponents, adapted below to Circom's `x ** 0 == 1`.
const Ff = std.crypto.ff.Modulus(256);
const ff = blk: {
    @setEvalBranchQuota(100_000);
    break :blk Ff.fromPrimitive(u256, modulus) catch |err| @compileError(@errorName(err));
};

pub const Error = error{ NonCanonical, DivisionByZero };

pub fn add(a: u256, b: u256) u256 {
    const sum = a + b;
    return if (sum >= modulus) sum - modulus else sum;
}

pub fn sub(a: u256, b: u256) u256 {
    return if (a >= b) a - b else a + (modulus - b);
}

pub fn neg(a: u256) u256 {
    return if (a == 0) 0 else modulus - a;
}

/// Returns `a * small mod p` for `a` canonical, by double-and-add.
pub fn scale(a: u256, small: u8) u256 {
    var result: u256 = 0;
    var bit: u8 = 0x80;
    while (bit != 0) : (bit >>= 1) {
        result = add(result, result);
        if (small & bit != 0) result = add(result, a);
    }
    return result;
}

fn toFe(a: u256) error{NonCanonical}!Ff.Fe {
    return Ff.Fe.fromPrimitive(u256, ff, a) catch return error.NonCanonical;
}

fn fromFe(a: Ff.Fe) error{NonCanonical}!u256 {
    return a.toPrimitive(u256) catch return error.NonCanonical;
}

pub fn mul(a: u256, b: u256) error{NonCanonical}!u256 {
    return fromFe(ff.mul(try toFe(a), try toFe(b)));
}

pub fn pow(base: u256, exponent: u256) error{NonCanonical}!u256 {
    if (exponent >= modulus) return error.NonCanonical;
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, exponent, .little);
    const result = ff.powWithEncodedExponent(try toFe(base), &bytes, .little) catch |err| switch (err) {
        error.NullExponent => return 1,
    };
    return fromFe(result);
}

pub fn inverse(a: u256) Error!u256 {
    if (a == 0) return error.DivisionByZero;
    return pow(a, modulus - 2);
}

pub fn div(a: u256, b: u256) Error!u256 {
    return mul(a, try inverse(b));
}

test "field identities at boundaries" {
    const top = modulus - 1;
    try std.testing.expectEqual(@as(u256, 0), add(top, 1));
    try std.testing.expectEqual(top, sub(0, 1));
    try std.testing.expectEqual(@as(u256, 0), neg(0));
    try std.testing.expectEqual(@as(u256, 1), neg(top));
    try std.testing.expectEqual(@as(u256, 1), try mul(top, top));
    try std.testing.expectEqual(@as(u256, 1), try pow(0, 0));
    try std.testing.expectEqual(@as(u256, 0), try pow(0, 1));
    try std.testing.expectEqual(top, try inverse(top));
    try std.testing.expectEqual(@as(u256, 10 * 16 % modulus), scale(10, 16));
    try std.testing.expectEqual(sub(0, 10), scale(top, 10));
    try std.testing.expectError(error.DivisionByZero, div(1, 0));
    try std.testing.expectError(error.NonCanonical, mul(modulus, 1));
    try std.testing.expectError(error.NonCanonical, pow(1, modulus));
}
