//! Circom v2.2.3 integer semantics on canonical residues (circom_algebra/src/modular_arithmetic.rs).
const std = @import("std");
const api = @import("api");

pub const Error = error{DivisionByZero};

/// Shift amounts are converted to a host `usize` upstream; at or above 2^64 the reference reports division by zero.
pub const shift_limit: u256 = 1 << 64;

pub fn truth(a: u256) bool {
    return a != 0;
}

pub fn Language(comptime prime: api.Prime) type {
    return struct {
        const modulus = prime.modulus();
        /// Bit length of the modulus, the width of `~` and of left-shift truncation.
        pub const bits: u16 = prime.bits();
        /// `p / 2`: residues above it are negative for comparisons, and shift amounts above it shift the other way.
        pub const half: u256 = modulus / 2;
        /// `2^bits - 1`, one bit per bit of the modulus.
        pub const mask: u256 = std.math.maxInt(u256) >> (256 - bits);

        /// One subtraction suffices: every value here is below `2^bits < 2p`.
        fn reduce(a: u256) u256 {
            return if (a >= modulus) a - modulus else a;
        }

        pub fn integerDiv(a: u256, b: u256) Error!u256 {
            if (b == 0) return error.DivisionByZero;
            return a / b;
        }

        /// The reference panics on `x % 0` (unchecked big-integer remainder); this boundary reports it instead.
        pub fn remainder(a: u256, b: u256) Error!u256 {
            if (b == 0) return error.DivisionByZero;
            return a % b;
        }

        pub fn shiftLeft(a: u256, amount: u256) Error!u256 {
            if (amount > half) return shiftRight(a, modulus - amount);
            if (amount >= shift_limit) return error.DivisionByZero;
            if (amount >= bits) return 0;
            const shift: u8 = @intCast(amount);
            return reduce((a & (mask >> shift)) << shift);
        }

        pub fn shiftRight(a: u256, amount: u256) Error!u256 {
            if (amount > half) return shiftLeft(a, modulus - amount);
            if (amount >= shift_limit) return error.DivisionByZero;
            if (amount >= 256) return 0;
            return a >> @as(u8, @intCast(amount));
        }

        pub fn bitAnd(a: u256, b: u256) u256 {
            return a & b;
        }

        pub fn bitOr(a: u256, b: u256) u256 {
            return reduce(a | b);
        }

        pub fn bitXor(a: u256, b: u256) u256 {
            return reduce(a ^ b);
        }

        pub fn complement(a: u256) u256 {
            return reduce(mask - a);
        }

        fn negative(a: u256) bool {
            return a > half;
        }

        pub fn less(a: u256, b: u256) bool {
            if (negative(a) != negative(b)) return negative(a);
            return a < b;
        }
    };
}

test "signed order and shift direction boundaries" {
    const L = Language(.bn128);
    const modulus = api.Prime.bn128.modulus();
    try std.testing.expect(L.less(L.half + 1, L.half));
    try std.testing.expect(L.less(modulus - 1, 0));
    try std.testing.expect(L.less(L.half + 1, modulus - 1));
    try std.testing.expect(!L.less(L.half, L.half + 1));
    try std.testing.expectEqual(@as(u256, 4), try L.shiftRight(2, modulus - 1));
    try std.testing.expectEqual(@as(u256, 1), try L.shiftLeft(2, modulus - 1));
    try std.testing.expectEqual(@as(u256, 1 << 253), try L.shiftLeft(1, 253));
    try std.testing.expectEqual(@as(u256, 0), try L.shiftLeft(1, 254));
    try std.testing.expectError(error.DivisionByZero, L.shiftLeft(1, shift_limit));
    try std.testing.expectEqual(@as(u256, 0), try L.shiftLeft(1, shift_limit - 1));
    try std.testing.expectError(error.DivisionByZero, L.remainder(1, 0));
    try std.testing.expectEqual(@as(u256, (1 << 254) - 1), L.mask);
}

test "masks and shift widths follow each modulus" {
    const G = Language(.goldilocks);
    const goldilocks = api.Prime.goldilocks.modulus();
    try std.testing.expectEqual(@as(u256, std.math.maxInt(u64)), G.mask);
    try std.testing.expectEqual(@as(u256, 1 << 63), try G.shiftLeft(1, 63));
    try std.testing.expectEqual(@as(u256, 0), try G.shiftLeft(1, 64));
    // `2^64 - 1` is `2^32 - 2` modulo goldilocks.
    try std.testing.expectEqual(@as(u256, (1 << 32) - 2), G.complement(0));
    try std.testing.expectEqual(@as(u256, (1 << 32) - 7), G.complement(5));
    try std.testing.expect(G.less(goldilocks - 1, 0));
    const S = Language(.secq256r1);
    try std.testing.expectEqual(@as(u256, std.math.maxInt(u256)), S.mask);
    try std.testing.expectEqual(@as(u256, 1 << 255), try S.shiftLeft(1, 255));
    try std.testing.expectEqual(@as(u256, 0), try S.shiftLeft(1, 256));
    try std.testing.expect(S.less(api.Prime.secq256r1.modulus() - 1, 1));
}
