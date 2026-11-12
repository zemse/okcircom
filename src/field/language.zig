//! Circom v2.2.3 integer semantics on canonical residues (circom_algebra/src/modular_arithmetic.rs).
const std = @import("std");
const bn128 = @import("bn128.zig");

const modulus = bn128.modulus;
/// `p / 2`: residues above it are negative for comparisons, and shift amounts above it shift the other way.
pub const half: u256 = modulus / 2;
/// `2^254 - 1`, one bit per bit of the modulus.
pub const mask: u256 = (1 << 254) - 1;
/// Shift amounts are converted to a host `usize` upstream; at or above 2^64 the reference reports division by zero.
pub const shift_limit: u256 = 1 << 64;

pub const Error = error{DivisionByZero};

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
    if (amount >= 254) return 0;
    const bits: u8 = @intCast(amount);
    return reduce((a & (mask >> bits)) << bits);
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

pub fn truth(a: u256) bool {
    return a != 0;
}

test "signed order and shift direction boundaries" {
    try std.testing.expect(less(half + 1, half));
    try std.testing.expect(less(modulus - 1, 0));
    try std.testing.expect(less(half + 1, modulus - 1));
    try std.testing.expect(!less(half, half + 1));
    try std.testing.expectEqual(@as(u256, 4), try shiftRight(2, modulus - 1));
    try std.testing.expectEqual(@as(u256, 1), try shiftLeft(2, modulus - 1));
    try std.testing.expectEqual(@as(u256, 1 << 253), try shiftLeft(1, 253));
    try std.testing.expectEqual(@as(u256, 0), try shiftLeft(1, 254));
    try std.testing.expectError(error.DivisionByZero, shiftLeft(1, shift_limit));
    try std.testing.expectEqual(@as(u256, 0), try shiftLeft(1, shift_limit - 1));
    try std.testing.expectError(error.DivisionByZero, remainder(1, 0));
}
