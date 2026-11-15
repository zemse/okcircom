const std = @import("std");
const api = @import("api");

/// Arithmetic modulo one of Circom's primes on canonical `u256` residues.
// Backend: add/sub inline, mul/pow through std.crypto.ff (portable Zig, allocation-free, constant
// time). ReleaseFast canonical-to-canonical `ff.mul` measured ~0.2 us against ~1.6 us for `u512 % p`
// on aarch64-macos. `ff` has no inverse, so `inverse` is a binary extended Euclid (B36: Fermat through
// `ff.pow` made division-heavy circomlib compiles twice as slow). `ff` returns `NullExponent` for zero
// exponents, adapted below to Circom's `x ** 0 == 1`. A modulus below 2^64 (goldilocks) multiplies in
// `u128` instead.
pub fn Modular(comptime prime: api.Prime) type {
    return struct {
        pub const modulus: u256 = prime.modulus();
        const small = modulus < 1 << 64;

        const Ff = std.crypto.ff.Modulus(256);
        const ff = if (small) {} else blk: {
            @setEvalBranchQuota(100_000);
            break :blk Ff.fromPrimitive(u256, modulus) catch |err| @compileError(@errorName(err));
        };

        pub const Error = error{ NonCanonical, DivisionByZero };

        /// A sum of two residues fits `u256`: the top bit of the modulus is clear.
        const roomy = modulus < 1 << 255;

        /// `a + b mod p`; the sum only carries out of 2^256 for a modulus above 2^255.
        pub fn add(a: u256, b: u256) u256 {
            if (roomy) {
                const sum = a + b;
                return if (sum >= modulus) sum - modulus else sum;
            } else {
                const sum, const carry = @addWithOverflow(a, b);
                return if (carry != 0 or sum >= modulus) sum -% modulus else sum;
            }
        }

        pub fn sub(a: u256, b: u256) u256 {
            return if (a >= b) a - b else a +% (modulus - b);
        }

        pub fn neg(a: u256) u256 {
            return if (a == 0) 0 else modulus - a;
        }

        /// Returns `a * factor mod p` for `a` canonical, by double-and-add.
        pub fn scale(a: u256, factor: u8) u256 {
            var result: u256 = 0;
            var bit: u8 = 0x80;
            while (bit != 0) : (bit >>= 1) {
                result = add(result, result);
                if (factor & bit != 0) result = add(result, a);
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
            if (small) {
                if (a >= modulus or b >= modulus) return error.NonCanonical;
                const x: u128 = @intCast(a);
                const y: u128 = @intCast(b);
                return x * y % @as(u128, @intCast(modulus));
            } else {
                return fromFe(ff.mul(try toFe(a), try toFe(b)));
            }
        }

        pub fn pow(base: u256, exponent: u256) error{NonCanonical}!u256 {
            if (exponent >= modulus) return error.NonCanonical;
            if (small) {
                if (base >= modulus) return error.NonCanonical;
                var result: u256 = 1;
                var bit: u9 = 256 - @as(u9, @clz(exponent));
                while (bit > 0) {
                    bit -= 1;
                    result = try mul(result, result);
                    if ((exponent >> @intCast(bit)) & 1 != 0) result = try mul(result, base);
                }
                return result;
            } else {
                var bytes: [32]u8 = undefined;
                std.mem.writeInt(u256, &bytes, exponent, .little);
                const result = ff.powWithEncodedExponent(try toFe(base), &bytes, .little) catch |err| switch (err) {
                    error.NullExponent => return 1,
                };
                return fromFe(result);
            }
        }

        /// `(x + p) / 2` for an odd `x < p`; the sum needs a 257th bit for a modulus above 2^255.
        fn halve(x: u256) u256 {
            return @intCast((@as(u257, x) + modulus) >> 1);
        }

        /// Binary extended Euclid, several times faster than Fermat's `a^(p-2)` through `ff`.
        pub fn inverse(a: u256) Error!u256 {
            if (a == 0) return error.DivisionByZero;
            if (a >= modulus) return error.NonCanonical;
            var u = a;
            var v: u256 = modulus;
            var x1: u256 = 1;
            var x2: u256 = 0;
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
            return if (u == 1) x1 else x2;
        }

        pub fn div(a: u256, b: u256) Error!u256 {
            return mul(a, try inverse(b));
        }
    };
}

fn expectIdentities(comptime prime: api.Prime) !void {
    const F = Modular(prime);
    const top = F.modulus - 1;
    try std.testing.expectEqual(@as(u256, 0), F.add(top, 1));
    try std.testing.expectEqual(top - 1, F.add(top, top));
    try std.testing.expectEqual(top, F.sub(0, 1));
    try std.testing.expectEqual(@as(u256, 0), F.neg(0));
    try std.testing.expectEqual(@as(u256, 1), F.neg(top));
    try std.testing.expectEqual(@as(u256, 1), try F.mul(top, top));
    try std.testing.expectEqual(@as(u256, 1), try F.pow(0, 0));
    try std.testing.expectEqual(@as(u256, 0), try F.pow(0, 1));
    try std.testing.expectEqual(@as(u256, 1), try F.pow(top, 2));
    try std.testing.expectEqual(top, try F.inverse(top));
    try std.testing.expectEqual(@as(u256, 1), try F.mul(7, try F.inverse(7)));
    try std.testing.expectEqual(@as(u256, 10 * 16 % F.modulus), F.scale(10, 16));
    try std.testing.expectEqual(F.sub(0, 10), F.scale(top, 10));
    try std.testing.expectError(error.DivisionByZero, F.div(1, 0));
    try std.testing.expectError(error.NonCanonical, F.mul(F.modulus, 1));
    try std.testing.expectError(error.NonCanonical, F.pow(1, F.modulus));
}

test "field identities at boundaries for every prime" {
    inline for (comptime std.enums.values(api.Prime)) |prime| try expectIdentities(prime);
}
