//! BN128 scalar field in Montgomery form on four 64-bit limbs, and Circom v2.2.3's integer
//! operations on canonical residues. `Fe` holds `x * 2^256 mod p`; integer and comparison operations
//! convert out of Montgomery form, compute on the residue and convert back.
const std = @import("std");
const builtin = @import("builtin");

comptime {
    // `Fe` and its limbs share one little-endian layout.
    if (builtin.cpu.arch.endian() != .little) @compileError("little-endian targets only");
}

pub const modulus: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
/// A Montgomery-form residue.
pub const Fe = u256;

const p: [4]u64 = @bitCast(modulus);
/// `-p^-1 mod 2^64`.
const inv: u64 = blk: {
    var x: u64 = 1;
    for (0..6) |_| x = x *% (2 -% p[0] *% x);
    break :blk 0 -% x;
};
const r2: u256 = @intCast((@as(u1024, 1) << 512) % modulus);

pub const zero: Fe = 0;
pub const one: Fe = @intCast((@as(u512, 1) << 256) % modulus);

/// `p / 2`: residues above it are negative for comparisons, and shift amounts above it shift the other way.
pub const half: u256 = modulus / 2;
/// `2^254 - 1`, one bit per bit of the modulus.
pub const mask: u256 = (1 << 254) - 1;
/// At or above 2^64 the reference reports division by zero for a shift amount.
pub const shift_limit: u256 = 1 << 64;

pub const Error = error{DivisionByZero};

pub fn add(a: Fe, b: Fe) Fe {
    const sum = a + b;
    return if (sum >= modulus) sum - modulus else sum;
}

pub fn sub(a: Fe, b: Fe) Fe {
    return if (a >= b) a - b else a + (modulus - b);
}

pub fn neg(a: Fe) Fe {
    return if (a == 0) 0 else modulus - a;
}

/// Montgomery product `a * b / 2^256 mod p`: CIOS with the no-carry variant, valid because the top
/// limb of p is below `2^63 - 1`.
pub fn mul(a: Fe, b: Fe) Fe {
    const x: [4]u64 = @bitCast(a);
    const y: [4]u64 = @bitCast(b);
    var t: [4]u64 = @splat(0);
    inline for (0..4) |i| {
        var s: u128 = @as(u128, x[0]) * y[i] + t[0];
        var carry_x: u64 = @truncate(s >> 64);
        const low: u64 = @truncate(s);
        const m = low *% inv;
        s = @as(u128, m) * p[0] + low;
        var carry_m: u64 = @truncate(s >> 64);
        inline for (1..4) |j| {
            s = @as(u128, x[j]) * y[i] + carry_x + t[j];
            carry_x = @truncate(s >> 64);
            t[j] = @truncate(s);
            s = @as(u128, m) * p[j] + t[j] + carry_m;
            carry_m = @truncate(s >> 64);
            t[j - 1] = @truncate(s);
        }
        t[3] = carry_m + carry_x;
    }
    const result: u256 = @bitCast(t);
    return if (result >= modulus) result - modulus else result;
}

pub fn square(a: Fe) Fe {
    return mul(a, a);
}

/// Canonical residue to Montgomery form.
pub fn toMont(canonical: u256) Fe {
    return mul(canonical, r2);
}

/// Montgomery form to the canonical residue.
pub fn fromMont(a: Fe) u256 {
    return mul(a, 1);
}

/// `base ** exponent` for a canonical exponent; `x ** 0` is one, as in Circom.
pub fn pow(base: Fe, exponent: u256) Fe {
    var result = one;
    var bit: u9 = 256 - @as(u9, @clz(exponent));
    while (bit > 0) {
        bit -= 1;
        result = square(result);
        if ((exponent >> @intCast(bit)) & 1 != 0) result = mul(result, base);
    }
    return result;
}

const r3: u256 = @intCast((@as(u1024, 1) << 768) % modulus);

/// Binary extended Euclid on the Montgomery value `aR`, giving `a^-1 R^-1`; the product with `R^3`
/// is `a^-1 R`. Several times faster than Fermat's `a^(p-2)`.
pub fn inverse(a: Fe) Error!Fe {
    if (a == 0) return error.DivisionByZero;
    var u: u256 = a;
    var v: u256 = modulus;
    var x1: u256 = 1;
    var x2: u256 = 0;
    while (u != 1 and v != 1) {
        while (u & 1 == 0) {
            u >>= 1;
            x1 = if (x1 & 1 == 0) x1 >> 1 else (x1 + modulus) >> 1;
        }
        while (v & 1 == 0) {
            v >>= 1;
            x2 = if (x2 & 1 == 0) x2 >> 1 else (x2 + modulus) >> 1;
        }
        if (u >= v) {
            u -= v;
            x1 = sub(x1, x2);
        } else {
            v -= u;
            x2 = sub(x2, x1);
        }
    }
    return mul(if (u == 1) x1 else x2, r3);
}

/// The reference runtime (`Fr_div`) yields zero for a zero divisor; only `\` and `%` fault.
pub fn div(a: Fe, b: Fe) Error!Fe {
    if (b == 0) return 0;
    return mul(a, try inverse(b));
}

/// `**` with a Montgomery exponent.
pub fn power(a: Fe, b: Fe) Fe {
    return pow(a, fromMont(b));
}

pub fn boolean(value: bool) Fe {
    return if (value) one else zero;
}

pub fn truth(a: Fe) bool {
    return a != 0;
}

fn reduce(a: u256) u256 {
    return if (a >= modulus) a - modulus else a;
}

fn negative(a: u256) bool {
    return a > half;
}

/// Signed order on canonical residues.
pub fn lessCanonical(a: u256, b: u256) bool {
    if (negative(a) != negative(b)) return negative(a);
    return a < b;
}

pub fn shiftLeftCanonical(a: u256, amount: u256) Error!u256 {
    if (amount > half) return shiftRightCanonical(a, modulus - amount);
    if (amount >= shift_limit) return error.DivisionByZero;
    if (amount >= 254) return 0;
    const bits: u8 = @intCast(amount);
    return reduce((a & (mask >> bits)) << bits);
}

pub fn shiftRightCanonical(a: u256, amount: u256) Error!u256 {
    if (amount > half) return shiftLeftCanonical(a, modulus - amount);
    if (amount >= shift_limit) return error.DivisionByZero;
    if (amount >= 256) return 0;
    return a >> @as(u8, @intCast(amount));
}

pub fn intDiv(a: Fe, b: Fe) Error!Fe {
    const y = fromMont(b);
    if (y == 0) return error.DivisionByZero;
    return toMont(fromMont(a) / y);
}

pub fn mod(a: Fe, b: Fe) Error!Fe {
    const y = fromMont(b);
    if (y == 0) return error.DivisionByZero;
    return toMont(fromMont(a) % y);
}

/// The reference runtime (`Fr_shl`/`Fr_shr`) yields zero where the shift amount converts to no host integer.
pub fn shl(a: Fe, b: Fe) Fe {
    return toMont(shiftLeftCanonical(fromMont(a), fromMont(b)) catch 0);
}

pub fn shr(a: Fe, b: Fe) Fe {
    return toMont(shiftRightCanonical(fromMont(a), fromMont(b)) catch 0);
}

pub fn bitAnd(a: Fe, b: Fe) Fe {
    return toMont(fromMont(a) & fromMont(b));
}

pub fn bitOr(a: Fe, b: Fe) Fe {
    return toMont(reduce(fromMont(a) | fromMont(b)));
}

pub fn bitXor(a: Fe, b: Fe) Fe {
    return toMont(reduce(fromMont(a) ^ fromMont(b)));
}

pub fn complement(a: Fe) Fe {
    return toMont(reduce(mask - fromMont(a)));
}

pub fn eq(a: Fe, b: Fe) Fe {
    return boolean(a == b);
}

pub fn ne(a: Fe, b: Fe) Fe {
    return boolean(a != b);
}

pub fn lt(a: Fe, b: Fe) Fe {
    return boolean(lessCanonical(fromMont(a), fromMont(b)));
}

pub fn le(a: Fe, b: Fe) Fe {
    return boolean(!lessCanonical(fromMont(b), fromMont(a)));
}

pub fn gt(a: Fe, b: Fe) Fe {
    return boolean(lessCanonical(fromMont(b), fromMont(a)));
}

pub fn ge(a: Fe, b: Fe) Fe {
    return boolean(!lessCanonical(fromMont(a), fromMont(b)));
}

pub fn boolAnd(a: Fe, b: Fe) Fe {
    return boolean(a != 0 and b != 0);
}

pub fn boolOr(a: Fe, b: Fe) Fe {
    return boolean(a != 0 or b != 0);
}

pub fn boolNot(a: Fe) Fe {
    return boolean(a == 0);
}

/// A host index from a residue, or null at or above `extent`.
pub fn index(a: Fe, extent: u32) ?u32 {
    const value = fromMont(a);
    return if (value < extent) @intCast(value) else null;
}

test "montgomery round trip and identities" {
    const top = modulus - 1;
    try std.testing.expectEqual(@as(u256, 1), fromMont(one));
    try std.testing.expectEqual(top, fromMont(toMont(top)));
    try std.testing.expectEqual(@as(u256, 1), fromMont(mul(toMont(top), toMont(top))));
    try std.testing.expectEqual(one, power(zero, zero));
    try std.testing.expectEqual(toMont(top), try inverse(toMont(top)));
    try std.testing.expectError(error.DivisionByZero, div(one, zero));
}
