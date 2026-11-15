//! A prime field in Montgomery form, and Circom v2.2.3's integer operations on canonical residues;
//! `Active` is the one of `prime.zig`. A modulus below 2^64 (goldilocks) takes one 64-bit limb, every other four.
//! `Fe` holds `x * R mod p` for `R = 2^(64 * limbs)`; integer and comparison operations convert out of
//! Montgomery form, compute on the residue and convert back.
const std = @import("std");
const builtin = @import("builtin");
const prime = @import("prime.zig");

comptime {
    // `Fe` and its limbs share one little-endian layout.
    if (builtin.cpu.arch.endian() != .little) @compileError("little-endian targets only");
}

/// The field modulo `modulus_value`, which must be odd and below 2^256.
pub fn Field(comptime modulus_value: u256) type {
    return struct {
        pub const limbs = if (modulus_value < 1 << 64) 1 else 4;
        const width = 64 * limbs;
        /// A Montgomery-form residue.
        pub const Fe = @Int(.unsigned, width);
        const Wide = @Int(.unsigned, width + 1);

        pub const modulus: Fe = @intCast(modulus_value);
        /// Bit length of the modulus, the width of `~` and of left-shift truncation.
        pub const bits: u16 = 256 - @as(u16, @clz(modulus_value));

        const p: [limbs]u64 = @bitCast(modulus);
        /// `-p^-1 mod 2^64`.
        const inv: u64 = blk: {
            var x: u64 = 1;
            for (0..6) |_| x = x *% (2 -% p[0] *% x);
            break :blk 0 -% x;
        };
        const r2: Fe = @intCast((@as(u1024, 1) << 2 * width) % modulus_value);
        const r3: Fe = @intCast((@as(u1024, 1) << 3 * width) % modulus_value);
        /// A sum of two residues fits `Fe`: the top bit of the modulus is clear.
        const roomy = modulus_value < 1 << (width - 1);
        /// The CIOS no-carry variant applies: the top limb of p is below `2^63 - 1`.
        const no_carry = p[limbs - 1] < (1 << 63) - 1;

        pub const zero: Fe = 0;
        pub const one: Fe = @intCast((@as(u1024, 1) << width) % modulus_value);

        /// `p / 2`: residues above it are negative for comparisons, and shift amounts above it shift the other way.
        pub const half: Fe = modulus / 2;
        /// `2^bits - 1`, one bit per bit of the modulus.
        pub const mask: Fe = std.math.maxInt(Fe) >> (width - bits);
        /// At or above 2^64 the reference reports division by zero for a shift amount.
        pub const shift_limit: u65 = 1 << 64;

        pub const Error = error{DivisionByZero};

        pub fn add(a: Fe, b: Fe) Fe {
            if (roomy) {
                const sum = a + b;
                return if (sum >= modulus) sum - modulus else sum;
            } else {
                const sum, const carry = @addWithOverflow(a, b);
                return if (carry != 0 or sum >= modulus) sum -% modulus else sum;
            }
        }

        pub fn sub(a: Fe, b: Fe) Fe {
            return if (a >= b) a - b else a + (modulus - b);
        }

        pub fn neg(a: Fe) Fe {
            return if (a == 0) 0 else modulus - a;
        }

        /// Montgomery product `a * b / R mod p` by CIOS, with the no-carry variant where the modulus allows it.
        pub fn mul(a: Fe, b: Fe) Fe {
            const x: [limbs]u64 = @bitCast(a);
            const y: [limbs]u64 = @bitCast(b);
            if (no_carry) {
                var t: [limbs]u64 = @splat(0);
                inline for (0..limbs) |i| {
                    var s: u128 = @as(u128, x[0]) * y[i] + t[0];
                    var carry_x: u64 = @truncate(s >> 64);
                    const low: u64 = @truncate(s);
                    const m = low *% inv;
                    s = @as(u128, m) * p[0] + low;
                    var carry_m: u64 = @truncate(s >> 64);
                    inline for (1..limbs) |j| {
                        s = @as(u128, x[j]) * y[i] + carry_x + t[j];
                        carry_x = @truncate(s >> 64);
                        t[j] = @truncate(s);
                        s = @as(u128, m) * p[j] + t[j] + carry_m;
                        carry_m = @truncate(s >> 64);
                        t[j - 1] = @truncate(s);
                    }
                    t[limbs - 1] = carry_m + carry_x;
                }
                const result: Fe = @bitCast(t);
                return if (result >= modulus) result - modulus else result;
            } else {
                var t: [limbs + 2]u64 = @splat(0);
                inline for (0..limbs) |i| {
                    var carry: u64 = 0;
                    inline for (0..limbs) |j| {
                        const s: u128 = @as(u128, x[j]) * y[i] + t[j] + carry;
                        t[j] = @truncate(s);
                        carry = @truncate(s >> 64);
                    }
                    var s: u128 = @as(u128, t[limbs]) + carry;
                    t[limbs] = @truncate(s);
                    t[limbs + 1] = @truncate(s >> 64);
                    const m = t[0] *% inv;
                    s = @as(u128, m) * p[0] + t[0];
                    carry = @truncate(s >> 64);
                    inline for (1..limbs) |j| {
                        s = @as(u128, m) * p[j] + t[j] + carry;
                        t[j - 1] = @truncate(s);
                        carry = @truncate(s >> 64);
                    }
                    s = @as(u128, t[limbs]) + carry;
                    t[limbs - 1] = @truncate(s);
                    t[limbs] = t[limbs + 1] + @as(u64, @truncate(s >> 64));
                }
                const result: Fe = @bitCast(t[0..limbs].*);
                return if (t[limbs] != 0 or result >= modulus) result -% modulus else result;
            }
        }

        pub fn square(a: Fe) Fe {
            return mul(a, a);
        }

        /// Canonical residue to Montgomery form.
        pub fn toMont(canonical: u256) Fe {
            return mul(@intCast(canonical), r2);
        }

        /// Montgomery form to the canonical residue.
        pub fn fromMont(a: Fe) Fe {
            return mul(a, 1);
        }

        /// `base ** exponent` for a canonical exponent; `x ** 0` is one, as in Circom.
        pub fn pow(base: Fe, exponent: Fe) Fe {
            var result = one;
            var bit: u16 = width - @as(u16, @clz(exponent));
            while (bit > 0) {
                bit -= 1;
                result = square(result);
                if ((exponent >> @intCast(bit)) & 1 != 0) result = mul(result, base);
            }
            return result;
        }

        /// `(x + p) / 2` for an odd `x < p`.
        fn halve(x: Fe) Fe {
            if (roomy) return (x + modulus) >> 1;
            return @intCast((@as(Wide, x) + modulus) >> 1);
        }

        /// Binary extended Euclid on the Montgomery value `aR`, giving `a^-1 R^-1`; the product with `R^3`
        /// is `a^-1 R`. Several times faster than Fermat's `a^(p-2)`.
        pub fn inverse(a: Fe) Error!Fe {
            if (a == 0) return error.DivisionByZero;
            var u: Fe = a;
            var v: Fe = modulus;
            var x1: Fe = 1;
            var x2: Fe = 0;
            while (u != 1 and v != 1) {
                while (u & 1 == 0) {
                    u >>= 1;
                    x1 = if (x1 & 1 == 0) x1 >> 1 else halve(x1);
                }
                while (v & 1 == 0) {
                    v >>= 1;
                    x2 = if (x2 & 1 == 0) x2 >> 1 else halve(x2);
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

        /// One subtraction suffices: every value here is below `2^bits < 2p`.
        fn reduce(a: Fe) Fe {
            return if (a >= modulus) a - modulus else a;
        }

        fn negative(a: Fe) bool {
            return a > half;
        }

        /// Signed order on canonical residues.
        pub fn lessCanonical(a: Fe, b: Fe) bool {
            if (negative(a) != negative(b)) return negative(a);
            return a < b;
        }

        pub fn shiftLeftCanonical(a: Fe, amount: Fe) Error!Fe {
            if (amount > half) return shiftRightCanonical(a, modulus - amount);
            if (@as(u256, amount) >= shift_limit) return error.DivisionByZero;
            if (amount >= bits) return 0;
            const shift: std.math.Log2Int(Fe) = @intCast(amount);
            return reduce((a & (mask >> shift)) << shift);
        }

        pub fn shiftRightCanonical(a: Fe, amount: Fe) Error!Fe {
            if (amount > half) return shiftLeftCanonical(a, modulus - amount);
            if (@as(u256, amount) >= shift_limit) return error.DivisionByZero;
            if (amount >= width) return 0;
            return a >> @as(std.math.Log2Int(Fe), @intCast(amount));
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
    };
}

/// The field of `prime.zig`, the one the generated code computes in.
pub const Active = Field(prime.modulus);

fn expectIdentities(comptime modulus_value: u256) !void {
    const G = Field(modulus_value);
    const top = G.modulus - 1;
    try std.testing.expectEqual(@as(G.Fe, 1), G.fromMont(G.one));
    try std.testing.expectEqual(top, G.fromMont(G.toMont(top)));
    try std.testing.expectEqual(@as(G.Fe, 1), G.fromMont(G.mul(G.toMont(top), G.toMont(top))));
    try std.testing.expectEqual(top - 1, G.fromMont(G.add(G.toMont(top), G.toMont(top))));
    try std.testing.expectEqual(G.one, G.power(G.zero, G.zero));
    try std.testing.expectEqual(G.toMont(top), try G.inverse(G.toMont(top)));
    try std.testing.expectEqual(G.one, G.mul(G.toMont(12345), try G.inverse(G.toMont(12345))));
    try std.testing.expectEqual(G.zero, try G.div(G.one, G.zero));
    try std.testing.expectEqual(@as(G.Fe, 0), try G.shiftLeftCanonical(1, G.bits));
    try std.testing.expectEqual(@as(G.Fe, 1) << @intCast(G.bits - 1), try G.shiftLeftCanonical(1, G.bits - 1));
}

test "montgomery round trip and identities" {
    try expectIdentities(prime.modulus);
    // bls12381 (four limbs, no-carry CIOS), goldilocks (one limb) and secq256r1 (all 256 bits): the last two take the carrying CIOS.
    try expectIdentities(52435875175126190479447740508185965837690552500527637822603658699938581184513);
    try expectIdentities(18446744069414584321);
    try expectIdentities(115792089210356248762697446949407573530086143415290314195533631308867097853951);
}
