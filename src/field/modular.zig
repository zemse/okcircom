const std = @import("std");
const api = @import("api");

/// Arithmetic modulo one of Circom's primes on canonical `u256` residues.
// Backend: add/sub inline; mul/pow by a 4x64 CIOS Montgomery product on the canonical values, two
// products per `mul` (`a*b/R`, then by `R^2`): ReleaseFast 49 ns against 206 ns through std.crypto.ff and
// its four conversions on aarch64-macos, and 18 ns per `mulPrepared` against a prepared factor. `inverse`
// is a binary extended Euclid (B36: Fermat through `pow` made division-heavy circomlib compiles twice as
// slow). A modulus below 2^64 (goldilocks) multiplies in `u128` instead.
pub fn Modular(comptime prime: api.Prime) type {
    return struct {
        pub const modulus: u256 = prime.modulus();
        const small = modulus < 1 << 64;

        const p: [4]u64 = @bitCast(modulus);
        /// `-p^-1 mod 2^64`.
        const inv: u64 = blk: {
            var x: u64 = 1;
            for (0..6) |_| x = x *% (2 -% p[0] *% x);
            break :blk 0 -% x;
        };
        /// `R^2 mod p` and `R mod p` for `R = 2^256`.
        const r2: u256 = @intCast((@as(u1024, 1) << 512) % modulus);
        const r1: u256 = @intCast((@as(u1024, 1) << 256) % modulus);
        /// The CIOS no-carry variant applies: the top limb of p is below `2^63 - 1`.
        const no_carry = p[3] < (1 << 63) - 1;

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

        /// Montgomery product `a * b / R mod p` for `a, b < p`, by CIOS (the no-carry variant where the modulus allows it).
        fn montMul(a: u256, b: u256) u256 {
            const x: [4]u64 = @bitCast(a);
            const y: [4]u64 = @bitCast(b);
            if (no_carry) {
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
            } else {
                var t: [6]u64 = @splat(0);
                inline for (0..4) |i| {
                    var carry: u64 = 0;
                    inline for (0..4) |j| {
                        const s: u128 = @as(u128, x[j]) * y[i] + t[j] + carry;
                        t[j] = @truncate(s);
                        carry = @truncate(s >> 64);
                    }
                    var s: u128 = @as(u128, t[4]) + carry;
                    t[4] = @truncate(s);
                    t[5] = @truncate(s >> 64);
                    const m = t[0] *% inv;
                    s = @as(u128, m) * p[0] + t[0];
                    carry = @truncate(s >> 64);
                    inline for (1..4) |j| {
                        s = @as(u128, m) * p[j] + t[j] + carry;
                        t[j - 1] = @truncate(s);
                        carry = @truncate(s >> 64);
                    }
                    s = @as(u128, t[4]) + carry;
                    t[3] = @truncate(s);
                    t[4] = t[5] + @as(u64, @truncate(s >> 64));
                }
                const result: u256 = @bitCast(t[0..4].*);
                return if (t[4] != 0 or result >= modulus) result -% modulus else result;
            }
        }

        pub fn mul(a: u256, b: u256) error{NonCanonical}!u256 {
            if (a >= modulus or b >= modulus) return error.NonCanonical;
            // Circom scales by -1 for every subtraction and constraint; negation is the same residue.
            if (b == modulus - 1) return neg(a);
            if (a == modulus - 1) return neg(b);
            if (small) {
                const x: u128 = @intCast(a);
                const y: u128 = @intCast(b);
                return x * y % @as(u128, @intCast(modulus));
            } else {
                return montMul(montMul(a, b), r2);
            }
        }

        /// `b` ready for `mulPrepared`: `b * R mod p`, so each product by it is one Montgomery product.
        pub fn prepare(b: u256) error{NonCanonical}!u256 {
            if (b >= modulus) return error.NonCanonical;
            return if (small) b else montMul(b, r2);
        }

        const one_prepared = if (small) 1 else r1;
        const minus_one_prepared = if (small) modulus - 1 else modulus - r1;

        /// `mul(a, b)` for `prepared = prepare(b)`. A factor of 1 or -1 on either side skips the product: `b` is
        /// one Montgomery reduction of `prepared`.
        pub fn mulPrepared(a: u256, prepared: u256) error{NonCanonical}!u256 {
            if (a >= modulus) return error.NonCanonical;
            if (prepared == one_prepared) return a;
            if (prepared == minus_one_prepared) return neg(a);
            if (a == 1) return if (small) prepared else reduce(prepared);
            if (a == modulus - 1) return neg(if (small) prepared else reduce(prepared));
            if (small) {
                const x: u128 = @intCast(a);
                const y: u128 = @intCast(prepared);
                return x * y % @as(u128, @intCast(modulus));
            } else {
                return montMul(a, prepared);
            }
        }

        /// `t / R mod p` for `t < p`: `montMul(t, 1)` without the products by the zero limbs of 1.
        fn reduce(t_in: u256) u256 {
            var t: [5]u64 = @as([4]u64, @bitCast(t_in)) ++ [1]u64{0};
            inline for (0..4) |_| {
                const m = t[0] *% inv;
                var s: u128 = @as(u128, m) * p[0] + t[0];
                var carry: u64 = @truncate(s >> 64);
                inline for (1..4) |j| {
                    s = @as(u128, m) * p[j] + t[j] + carry;
                    t[j - 1] = @truncate(s);
                    carry = @truncate(s >> 64);
                }
                s = @as(u128, t[4]) + carry;
                t[3] = @truncate(s);
                t[4] = @truncate(s >> 64);
            }
            const result: u256 = @bitCast(t[0..4].*);
            return if (t[4] != 0 or result >= modulus) result -% modulus else result;
        }

        /// Square and multiply in Montgomery form, converting in and out once; `x ** 0 == 1` as in Circom.
        pub fn pow(base: u256, exponent: u256) error{NonCanonical}!u256 {
            if (exponent >= modulus or base >= modulus) return error.NonCanonical;
            var bit: u9 = 256 - @as(u9, @clz(exponent));
            if (small) {
                var result: u256 = 1;
                while (bit > 0) {
                    bit -= 1;
                    result = try mul(result, result);
                    if ((exponent >> @intCast(bit)) & 1 != 0) result = try mul(result, base);
                }
                return result;
            } else {
                const base_r = montMul(base, r2);
                var result = r1;
                while (bit > 0) {
                    bit -= 1;
                    result = montMul(result, result);
                    if ((exponent >> @intCast(bit)) & 1 != 0) result = montMul(result, base_r);
                }
                return montMul(result, 1);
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

/// The pre-CIOS backend, kept as the oracle: `std.crypto.ff` with conversions in and out of Montgomery form.
fn Oracle(comptime prime: api.Prime) type {
    return struct {
        const modulus = prime.modulus();
        const Ff = std.crypto.ff.Modulus(256);

        fn ff() Ff {
            return Ff.fromPrimitive(u256, modulus) catch unreachable;
        }

        fn toFe(m: Ff, a: u256) error{NonCanonical}!Ff.Fe {
            return Ff.Fe.fromPrimitive(u256, m, a) catch return error.NonCanonical;
        }

        fn mul(a: u256, b: u256) error{NonCanonical}!u256 {
            if (a >= modulus or b >= modulus) return error.NonCanonical;
            const m = ff();
            return (m.mul(try toFe(m, a), try toFe(m, b))).toPrimitive(u256) catch unreachable;
        }

        fn pow(base: u256, exponent: u256) error{NonCanonical}!u256 {
            if (exponent >= modulus) return error.NonCanonical;
            const m = ff();
            var bytes: [32]u8 = undefined;
            std.mem.writeInt(u256, &bytes, exponent, .little);
            const result = m.powWithEncodedExponent(try toFe(m, base), &bytes, .little) catch |err| switch (err) {
                error.NullExponent => return 1,
            };
            return result.toPrimitive(u256) catch unreachable;
        }
    };
}

/// Edge operands: small values, values around p, 2^64, 2^128, 2^254, 2^255 and 2^256, valid or not.
fn edges(comptime modulus: u256) [24]u256 {
    const max = std.math.maxInt(u256);
    return .{
        0,              1,              2,                    3,
        modulus - 1,    modulus - 2,    modulus / 2,          modulus / 2 + 1,
        modulus,        modulus + 1,    max,                  max - 1,
        1 << 64,        (1 << 64) - 1,  1 << 128,             (1 << 128) - 1,
        1 << 254,       (1 << 254) - 1, (1 << 254) + 1,       1 << 255,
        (1 << 255) - 1, (1 << 255) + 1, modulus -% (1 << 64), max - modulus,
    };
}

/// A random operand: uniform below the next power of two above p, so some exceed p, plus occasional edges.
fn operand(comptime modulus: u256, random: std.Random) u256 {
    const width = 256 - @as(u9, @clz(modulus));
    const value = random.int(u256);
    return if (width == 256) value else value & ((@as(u256, 1) << @intCast(width)) - 1);
}

fn expectSame(expected: anyerror!u256, actual: anyerror!u256) !void {
    if (expected) |value| {
        try std.testing.expectEqual(value, try actual);
    } else |err| {
        try std.testing.expectError(err, actual);
    }
}

fn expectAgainstOracle(comptime prime: api.Prime) !void {
    const F = Modular(prime);
    const O = Oracle(prime);
    const modulus = F.modulus;
    const edge = edges(modulus);
    for (edge) |a| for (edge) |b| {
        try expectSame(O.mul(a, b), F.mul(a, b));
        try expectSame(if (a < modulus and b < modulus) @as(u256, @intCast(@as(u512, a) * b % modulus)) else error.NonCanonical, F.mul(a, b));
        try expectSame(O.pow(a, b), F.pow(a, b));
    };
    var prng: std.Random.DefaultPrng = .init(@backingInt(prime));
    const random = prng.random();
    for (0..2000) |_| {
        const a = operand(modulus, random);
        const b = operand(modulus, random);
        try expectSame(O.mul(a, b), F.mul(a, b));
        try expectSame(if (a < modulus and b < modulus) @as(u256, @intCast(@as(u512, a) * b % modulus)) else error.NonCanonical, F.mul(a, b));
    }
    for (0..40) |_| {
        const a = operand(modulus, random);
        const b = operand(modulus, random);
        try expectSame(O.pow(a, b), F.pow(a, b));
    }
    for (edge) |b| {
        const prepared = F.prepare(b) catch |err| {
            try std.testing.expect(b >= modulus);
            try std.testing.expectEqual(error.NonCanonical, err);
            continue;
        };
        for (edge) |a| try expectSame(O.mul(a, b), F.mulPrepared(a, prepared));
        for (0..50) |_| {
            const a = operand(modulus, random);
            try expectSame(O.mul(a, b), F.mulPrepared(a, prepared));
        }
    }
    for (0..200) |_| {
        const b = operand(modulus, random);
        const prepared = F.prepare(b) catch continue;
        for ([_]u256{ 0, 1, modulus - 1 }) |a| try expectSame(O.mul(a, b), F.mulPrepared(a, prepared));
    }
    for (edge) |a| {
        const expected: anyerror!u256 = if (a == 0) error.DivisionByZero else if (a >= modulus) error.NonCanonical else O.pow(a, modulus - 2);
        try expectSame(expected, F.inverse(a));
    }
    for (0..200) |_| {
        const a = operand(modulus, random);
        const expected: anyerror!u256 = if (a == 0) error.DivisionByZero else if (a >= modulus) error.NonCanonical else O.pow(a, modulus - 2);
        try expectSame(expected, F.inverse(a));
        if (a != 0 and a < modulus) try std.testing.expectEqual(@as(u256, 1), try F.mul(a, try F.inverse(a)));
    }
}

test "mul, pow and inverse match the std.crypto.ff backend for every prime" {
    inline for (comptime std.enums.values(api.Prime)) |prime| try expectAgainstOracle(prime);
}
