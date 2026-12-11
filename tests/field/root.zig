const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const parallel = @import("parallel");

test {
    _ = @import("primes.zig");
}

// Independent oracle: std.math.big.int transcriptions of circom_algebra/src/modular_arithmetic.rs at the pinned revision.
const Big = std.math.big.int.Managed;
const p_decimal = "21888242871839275222246405745257275088548364400416034343698204186575808495617";
const p: u256 = api.field_modulus;
const half: u256 = p / 2;
const seed: u64 = 0x0b03_f1e1_d5ee_d001;

const Oracle = struct {
    // Scratch is reset per checked operation; the leak-checked backing allocator owns only the modulus and arena pages.
    arena: std.heap.ArenaAllocator,
    p: Big,
    /// `p` as a native integer.
    modulus: u256 = p,

    fn init(backing: std.mem.Allocator) !Oracle {
        var modulus = try Big.init(backing);
        errdefer modulus.deinit();
        try modulus.setString(10, p_decimal);
        return .{ .arena = .init(backing), .p = modulus };
    }

    /// The oracle modulo another of Circom's primes, from its decimal spelling in program_structure/src/utils/constants.rs.
    fn initPrime(backing: std.mem.Allocator, decimal: []const u8) !Oracle {
        var modulus = try Big.init(backing);
        errdefer modulus.deinit();
        try modulus.setString(10, decimal);
        return .{ .arena = .init(backing), .p = modulus, .modulus = try modulus.toInt(u256) };
    }

    fn deinit(self: *Oracle) void {
        self.arena.deinit();
        self.p.deinit();
    }

    fn reset(self: *Oracle) void {
        _ = self.arena.reset(.retain_capacity);
    }

    fn big(self: *Oracle, value: anytype) !Big {
        return Big.initSet(self.arena.allocator(), value);
    }

    fn native(value: *Big) !u256 {
        defer value.deinit();
        return value.toInt(u256);
    }

    // Upstream `modulus`: ((a % b) + b) % b, i.e. the floor remainder for positive b.
    fn modulo(self: *Oracle, a: *const Big, b: *const Big) !Big {
        var quotient = try Big.init(self.arena.allocator());
        defer quotient.deinit();
        var rest = try Big.init(self.arena.allocator());
        errdefer rest.deinit();
        try quotient.divFloor(&rest, a, b);
        return rest;
    }

    fn reduce(self: *Oracle, value: *Big) !void {
        var rest = try self.modulo(value, &self.p);
        defer rest.deinit();
        try value.copy(rest.toConst());
    }

    fn inverse(self: *Oracle, value: *const Big) !Big {
        var old_r = try value.clone();
        defer old_r.deinit();
        var r = try self.p.clone();
        defer r.deinit();
        var old_s = try self.big(1);
        defer old_s.deinit();
        var s = try self.big(0);
        defer s.deinit();
        var q = try Big.init(self.arena.allocator());
        defer q.deinit();
        var rest = try Big.init(self.arena.allocator());
        defer rest.deinit();
        var product = try Big.init(self.arena.allocator());
        defer product.deinit();
        while (!r.eqlZero()) {
            try q.divFloor(&rest, &old_r, &r);
            old_r.swap(&r);
            r.swap(&rest);
            try product.mul(&q, &s);
            try rest.sub(&old_s, &product);
            old_s.swap(&s);
            s.swap(&rest);
        }
        if (old_r.toInt(u8) catch 0 != 1) return error.DivisionByZero;
        try self.reduce(&old_s);
        return old_s.clone();
    }

    fn modpow(self: *Oracle, base: *const Big, exponent: u256) !Big {
        var result = try self.big(1);
        errdefer result.deinit();
        var bit: u9 = 256;
        while (bit > 0) {
            bit -= 1;
            try result.sqr(&result);
            try self.reduce(&result);
            if ((exponent >> @intCast(bit)) & 1 == 1) {
                try result.mul(&result, base);
                try self.reduce(&result);
            }
        }
        return result;
    }

    fn mask(self: *Oracle) !Big {
        var value = try self.big(1);
        errdefer value.deinit();
        try value.shiftLeft(&value, self.p.bitCountAbs());
        var one = try self.big(1);
        defer one.deinit();
        try value.sub(&value, &one);
        return value;
    }

    fn signed(self: *Oracle, value: *Big) !void {
        var two = try self.big(2);
        defer two.deinit();
        var threshold = try Big.init(self.arena.allocator());
        defer threshold.deinit();
        var rest = try Big.init(self.arena.allocator());
        defer rest.deinit();
        try threshold.divFloor(&rest, &self.p, &two);
        try threshold.addScalar(&threshold, 1);
        if (value.order(threshold) != .lt) try value.sub(value, &self.p);
    }

    fn shift(self: *Oracle, left: bool, a: *const Big, amount: u256) !Big {
        var top = try self.big(self.modulus / 2);
        defer top.deinit();
        var r = try self.big(amount);
        defer r.deinit();
        if (r.order(top) == .gt) return self.shift(!left, a, self.modulus - amount);
        const bits = r.toInt(u64) catch return error.DivisionByZero;
        var out = try self.big(0);
        errdefer out.deinit();
        if (bits > 1024) return out;
        if (left) {
            var m = try self.mask();
            defer m.deinit();
            try out.shiftLeft(a, @intCast(bits));
            try out.bitAnd(&out, &m);
            try self.reduce(&out);
        } else {
            try out.shiftRight(a, @intCast(bits));
        }
        return out;
    }

    fn truth(self: *Oracle, value: *const Big) !u256 {
        var copy = try value.clone();
        defer copy.deinit();
        try self.signed(&copy);
        return @intFromBool(!copy.eqlZero());
    }

    fn unary(self: *Oracle, op: api.Operator, x: u256) !u256 {
        self.reset();
        var a = try self.big(x);
        defer a.deinit();
        var out = try Big.init(self.arena.allocator());
        errdefer out.deinit();
        switch (op) {
            .negate => {
                var minus_one = try self.big(-1);
                defer minus_one.deinit();
                try out.mul(&a, &minus_one);
                try self.reduce(&out);
            },
            .bit_not => {
                var m = try self.mask();
                defer m.deinit();
                try out.bitXor(&a, &m);
                try self.reduce(&out);
            },
            .logical_not => try out.set(1 - try self.truth(&a)),
            else => unreachable,
        }
        return native(&out);
    }

    fn binary(self: *Oracle, op: api.Operator, x: u256, y: u256) !u256 {
        self.reset();
        var a = try self.big(x);
        defer a.deinit();
        var b = try self.big(y);
        defer b.deinit();
        var out = try Big.init(self.arena.allocator());
        errdefer out.deinit();
        switch (op) {
            .add, .sub, .mul, .bit_and, .bit_or, .bit_xor => {
                switch (op) {
                    .add => try out.add(&a, &b),
                    .sub => try out.sub(&a, &b),
                    .mul => try out.mul(&a, &b),
                    .bit_and => try out.bitAnd(&a, &b),
                    .bit_or => try out.bitOr(&a, &b),
                    .bit_xor => try out.bitXor(&a, &b),
                    else => unreachable,
                }
                try self.reduce(&out);
            },
            .field_div => {
                var inv = try self.inverse(&b);
                defer inv.deinit();
                try out.mul(&a, &inv);
                try self.reduce(&out);
            },
            .power => {
                var result = try self.modpow(&a, y);
                defer result.deinit();
                out.swap(&result);
            },
            .integer_div, .remainder => {
                if (b.eqlZero()) return error.DivisionByZero;
                var q = try Big.init(self.arena.allocator());
                defer q.deinit();
                try q.divFloor(&out, &a, &b);
                if (op == .integer_div) out.swap(&q);
            },
            .shift_left, .shift_right => {
                var result = try self.shift(op == .shift_left, &a, y);
                defer result.deinit();
                out.swap(&result);
            },
            .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => {
                try self.signed(&a);
                try self.signed(&b);
                const order = a.order(b);
                try out.set(@intFromBool(switch (op) {
                    .equal => order == .eq,
                    .not_equal => order != .eq,
                    .less => order == .lt,
                    .less_equal => order != .gt,
                    .greater => order == .gt,
                    .greater_equal => order != .lt,
                    else => unreachable,
                }));
            },
            .logical_and => try out.set(try self.truth(&a) * try self.truth(&b)),
            .logical_or => try out.set(try self.truth(&a) | try self.truth(&b)),
            else => unreachable,
        }
        return native(&out);
    }
};

const unary_ops = [_]api.Operator{ .negate, .bit_not, .logical_not };
const binary_ops = [_]api.Operator{ .add, .sub, .mul, .field_div, .integer_div, .remainder, .power, .shift_left, .shift_right, .bit_and, .bit_or, .bit_xor, .equal, .not_equal, .less, .less_equal, .greater, .greater_equal, .logical_and, .logical_or };

const boundaries = [_]u256{
    0,              1,                    2,                 3,
    half - 1,       half,                 half + 1,          half + 2,
    p - 2,          p - 1,                (1 << 64) - 1,     1 << 64,
    (1 << 64) + 1,  1 << 128,             (1 << 253) - 1,    1 << 253,
    (1 << 253) + 1, p - (1 << 64),        p - (1 << 64) + 1, p - ((1 << 64) - 1),
    253,            254,                  255,               256,
    p - 253,        p - 254,              p - 255,           p - 256,
    (p - 1) / 3,    ((1 << 254) - 1) - p,
};

fn element(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return api.FieldElement.fromCanonical(bytes) catch unreachable;
}

fn residue(value: api.FieldElement) u256 {
    return std.mem.readInt(u256, &value.little_endian, .little);
}

fn sample(random: std.Random) u256 {
    return switch (random.uintLessThan(u8, 8)) {
        0 => random.uintLessThan(u256, 1024),
        1 => p - 1 - random.uintLessThan(u256, 1024),
        2 => half - 512 + random.uintLessThan(u256, 1024),
        3 => boundaries[random.uintLessThan(usize, boundaries.len)],
        4 => random.int(u64),
        5 => p - random.int(u64) - 1,
        else => random.uintLessThan(u256, p),
    };
}

fn checkUnary(oracle: *Oracle, op: api.Operator, x: u256) !void {
    const expected = try oracle.unary(op, x);
    const actual = residue(try lane.unary(op, element(x)));
    if (expected != actual) {
        std.debug.print("{t}({d}): expected {d}, got {d}\n", .{ op, x, expected, actual });
        return error.TestExpectedEqual;
    }
}

fn checkBinary(oracle: *Oracle, op: api.Operator, x: u256, y: u256) !void {
    const expected = oracle.binary(op, x, y) catch |err| switch (err) {
        error.DivisionByZero => {
            std.testing.expectError(error.DivisionByZero, lane.binary(op, element(x), element(y))) catch |failure| {
                std.debug.print("{t}({d}, {d}): expected DivisionByZero\n", .{ op, x, y });
                return failure;
            };
            return;
        },
        else => return err,
    };
    const actual = residue(lane.binary(op, element(x), element(y)) catch |err| {
        std.debug.print("{t}({d}, {d}): expected {d}, got {t}\n", .{ op, x, y, expected, err });
        return err;
    });
    if (expected != actual) {
        std.debug.print("{t}({d}, {d}): expected {d}, got {d}\n", .{ op, x, y, expected, actual });
        return error.TestExpectedEqual;
    }
}

test "lane registration accepts implemented arithmetic" {
    try std.testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
}

test "boundary values agree with the big-integer oracle for every operator" {
    var oracle = try Oracle.init(std.testing.allocator);
    defer oracle.deinit();
    for (boundaries) |x| {
        for (unary_ops) |op| try checkUnary(&oracle, op, x);
        for (boundaries) |y| {
            for (binary_ops) |op| try checkBinary(&oracle, op, x, y);
        }
    }
}

test "seeded random values agree with the big-integer oracle" {
    var oracle = try Oracle.init(std.testing.allocator);
    defer oracle.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    for (0..4000) |_| {
        const x = sample(random);
        const y = sample(random);
        for (unary_ops) |op| try checkUnary(&oracle, op, x);
        for (binary_ops) |op| {
            if (op == .power or op == .field_div) continue;
            try checkBinary(&oracle, op, x, y);
        }
    }
    for (0..400) |_| {
        const x = sample(random);
        const y = sample(random);
        try checkBinary(&oracle, .power, x, y);
        try checkBinary(&oracle, .field_div, x, y);
    }
}

test "seeded random shift amounts agree with the big-integer oracle" {
    var oracle = try Oracle.init(std.testing.allocator);
    defer oracle.deinit();
    var prng = std.Random.DefaultPrng.init(seed ^ 1);
    const random = prng.random();
    for (0..2000) |_| {
        const x = sample(random);
        const small = random.uintLessThan(u256, 300);
        const amount = switch (random.uintLessThan(u8, 4)) {
            0 => small,
            1 => p - 1 - small,
            2 => (1 << 64) - 2 + random.uintLessThan(u256, 4),
            else => p - ((1 << 64) - 2 + random.uintLessThan(u256, 4)),
        };
        try checkBinary(&oracle, .shift_left, x, amount);
        try checkBinary(&oracle, .shift_right, x, amount);
    }
}

test "parse reduces long spellings in every radix like the oracle" {
    var oracle = try Oracle.init(std.testing.allocator);
    defer oracle.deinit();
    var prng = std.Random.DefaultPrng.init(seed ^ 2);
    const random = prng.random();
    var buffer: [300]u8 = undefined;
    for (0..600) |_| {
        const radix: u8 = switch (random.uintLessThan(u8, 3)) {
            0 => 2,
            1 => 10,
            else => 16,
        };
        const spelling = buffer[0 .. 1 + random.uintLessThan(usize, buffer.len)];
        for (spelling) |*byte| {
            const digit = random.uintLessThan(u8, radix);
            byte.* = std.fmt.digitToChar(digit, if (random.boolean()) .lower else .upper);
        }
        var expected = try Big.init(std.testing.allocator);
        defer expected.deinit();
        try expected.setString(radix, spelling);
        try oracle.reduce(&expected);
        const value = try lane.parse(spelling, radix);
        try std.testing.expectEqual(try expected.toInt(u256), residue(value));
        try std.testing.expectEqualSlices(u8, &value.little_endian, &try lane.encode(value));
    }
}

test "parse boundaries at and above the modulus" {
    try std.testing.expectEqual(@as(u256, 0), residue(try lane.parse(p_decimal, 10)));
    try std.testing.expectEqual(p - 1, residue(try lane.parse("21888242871839275222246405745257275088548364400416034343698204186575808495616", 10)));
    try std.testing.expectEqual(@as(u256, 1), residue(try lane.parse("21888242871839275222246405745257275088548364400416034343698204186575808495618", 10)));
    try std.testing.expectEqual(@as(u256, 0), residue(try lane.parse("30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001", 16)));
    try std.testing.expectEqual(@as(u256, 1), residue(try lane.parse("30644E72E131A029B85045B68181585D2833E84879B9709143E1F593F0000002", 16)));
    try std.testing.expectEqual(std.math.maxInt(u256) - 5 * p, residue(try lane.parse("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", 16)));
    try std.testing.expectEqual(@as(u256, 5), residue(try lane.parse("0000000000000000000000000000000000000000000000000000000000000000000000000000000000000101", 2)));
    try std.testing.expectEqual(@as(u256, 0), residue(try lane.parse("0", 10)));
}

test "parse rejects invalid digits, radixes and empty spellings" {
    try std.testing.expectError(error.InvalidSource, lane.parse("", 10));
    try std.testing.expectError(error.InvalidSource, lane.parse("12", 8));
    try std.testing.expectError(error.InvalidSource, lane.parse("12", 0));
    try std.testing.expectError(error.InvalidSource, lane.parse("2", 2));
    try std.testing.expectError(error.InvalidSource, lane.parse("1a", 10));
    try std.testing.expectError(error.InvalidSource, lane.parse("g", 16));
    try std.testing.expectError(error.InvalidSource, lane.parse("0x10", 16));
    try std.testing.expectError(error.InvalidSource, lane.parse("-1", 10));
    try std.testing.expectError(error.InvalidSource, lane.parse("1_000", 10));
    try std.testing.expectError(error.InvalidSource, lane.parse(" 1", 10));
}

test "noncanonical elements and unsupported arities fail explicitly" {
    const valid = element(7);
    const invalid: api.FieldElement = .{ .little_endian = @bitCast(std.mem.nativeToLittle(u256, p)) };
    const saturated: api.FieldElement = .{ .little_endian = @splat(0xff) };
    try std.testing.expectError(error.NonCanonical, lane.encode(invalid));
    try std.testing.expectError(error.NonCanonical, lane.encode(saturated));
    try std.testing.expectError(error.NonCanonical, lane.unary(.negate, invalid));
    try std.testing.expectError(error.NonCanonical, lane.binary(.add, valid, invalid));
    try std.testing.expectError(error.NonCanonical, lane.binary(.add, saturated, valid));
    for (binary_ops) |op| try std.testing.expectError(error.UnsupportedFeature, lane.unary(op, valid));
    for (unary_ops) |op| try std.testing.expectError(error.UnsupportedFeature, lane.binary(op, valid, valid));
}

test "zero divisors and oversized shifts follow the pinned reference" {
    const zero = element(0);
    const one = element(1);
    // modular_arithmetic::div: no inverse for zero, including 0 / 0.
    try std.testing.expectError(error.DivisionByZero, lane.binary(.field_div, one, zero));
    try std.testing.expectError(error.DivisionByZero, lane.binary(.field_div, zero, zero));
    try std.testing.expectError(error.DivisionByZero, lane.binary(.integer_div, one, zero));
    // modular_arithmetic::mod_op does not check the divisor; the reference panics instead of reporting.
    try std.testing.expectError(error.DivisionByZero, lane.binary(.remainder, one, zero));
    // shift_l/shift_r report DivisionByZero when the amount does not fit a 64-bit usize (BitOverFlowInShift is unused).
    try std.testing.expectError(error.DivisionByZero, lane.binary(.shift_left, one, element(1 << 64)));
    try std.testing.expectError(error.DivisionByZero, lane.binary(.shift_right, one, element(half)));
    try std.testing.expectError(error.DivisionByZero, lane.binary(.shift_left, one, element(half + 1)));
    try std.testing.expectError(error.DivisionByZero, lane.binary(.shift_right, one, element(p - (1 << 64))));
    // Amounts below 2^64 are defined: the reference would allocate 2^amount, this returns the defined zero.
    try std.testing.expectEqual(@as(u256, 0), residue(try lane.binary(.shift_left, one, element((1 << 64) - 1))));
    try std.testing.expectEqual(@as(u256, 0), residue(try lane.binary(.shift_right, one, element(p - ((1 << 64) - 1)))));
}

test "documented language examples" {
    const minus_one = try lane.unary(.negate, element(1));
    try std.testing.expectEqual(p - 1, residue(minus_one));
    // val(z) = z - p for p/2 + 1 <= z < p, so -1 < 0 and half + 1 is the most negative value.
    try std.testing.expectEqual(@as(u256, 1), residue(try lane.binary(.less, minus_one, element(0))));
    try std.testing.expectEqual(@as(u256, 1), residue(try lane.binary(.less, element(half + 1), element(half))));
    try std.testing.expectEqual(@as(u256, 0), residue(try lane.binary(.less, element(half), element(half + 1))));
    // x ** 0 == 1, including 0 ** 0 (num-bigint modpow); std.crypto.ff rejects this exponent itself.
    try std.testing.expectEqual(@as(u256, 1), residue(try lane.binary(.power, element(0), element(0))));
    try std.testing.expectEqual(@as(u256, 1), residue(try lane.binary(.power, element(p - 1), element(p - 1))));
    // A shift by p - k is a shift by k the other way.
    try std.testing.expectEqual(@as(u256, 4), residue(try lane.binary(.shift_left, element(16), element(p - 2))));
    try std.testing.expectEqual(@as(u256, 64), residue(try lane.binary(.shift_right, element(16), element(p - 2))));
    // Left shifts mask to 254 bits before reducing; complement flips 254 bits.
    try std.testing.expectEqual(@as(u256, 1 << 253), residue(try lane.binary(.shift_left, element(3), element(253))));
    try std.testing.expectEqual(((1 << 254) - 1) - p, residue(try lane.unary(.bit_not, element(0))));
    try std.testing.expectEqual(@as(u256, 7), residue(try lane.binary(.integer_div, element(15), element(2))));
    try std.testing.expectEqual(@as(u256, 1), residue(try lane.binary(.remainder, element(15), element(2))));
    try std.testing.expectEqual(@as(u256, 2), residue(try lane.binary(.field_div, element(4), element(2))));
    try std.testing.expectEqual(half + 1, residue(try lane.binary(.field_div, element(1), element(2))));
}

test "boundary is allocation-free" {
    inline for (.{ lane.parse, lane.encode, lane.unary, lane.binary }) |function| {
        inline for (@typeInfo(@TypeOf(function)).@"fn".param_types) |param| {
            try std.testing.expect(param.? != std.mem.Allocator);
        }
    }
}

/// Every other prime's decimal spelling, as the reference's constants.rs writes it.
const other_primes = [_]struct { api.Prime, []const u8 }{
    .{ .bls12377, "8444461749428370424248824938781546531375899335154063827935233455917409239041" },
    .{ .bls12381, "52435875175126190479447740508185965837690552500527637822603658699938581184513" },
    .{ .goldilocks, "18446744069414584321" },
    .{ .grumpkin, "21888242871839275222246405745257275088696311157297823662689037894645226208583" },
    .{ .pallas, "28948022309329048855892746252171976963363056481941560715954676764349967630337" },
    .{ .secq256r1, "115792089210356248762697446949407573530086143415290314195533631308867097853951" },
    .{ .vesta, "28948022309329048855892746252171976963363056481941647379679742748393362948097" },
};

test "every other prime agrees with the big-integer oracle" {
    const previous = api.prime;
    defer api.prime = previous;
    var prng = std.Random.DefaultPrng.init(seed ^ 3);
    const random = prng.random();
    var untraced: parallel.Untraced = .init();
    const gpa = untraced.allocator();
    for (other_primes) |entry| {
        const prime, const decimal = entry;
        api.prime = prime;
        var oracle = try Oracle.initPrime(gpa, decimal);
        defer oracle.deinit();
        const q = oracle.modulus;
        try std.testing.expectEqual(prime.modulus(), q);
        const bits = prime.bits();
        const mask = @as(u256, std.math.maxInt(u256)) >> @as(u8, @intCast(256 - bits));
        const wide = [_]u256{ 0, 1, 2, 3, q / 2 - 1, q / 2, q / 2 + 1, q - 2, q - 1, (1 << 64) - 1, 1 << 64, (1 << 128) + 1, 1 << 253, bits - 1, bits, bits + 1, 255, 256, q - bits, q - bits - 1, q - 256, q -% ((1 << 64) - 1), (q - 1) / 3, mask - q, mask >> 1 };
        var values: [wide.len + 8]u256 = undefined;
        for (values[0..wide.len], wide) |*value, edge| value.* = edge % q;
        for (values[wide.len..]) |*value| value.* = random.uintLessThan(u256, q);
        for (values) |x| {
            for (unary_ops) |op| try checkUnary(&oracle, op, x);
            for (values) |y| {
                for (binary_ops) |op| try checkBinary(&oracle, op, x, y);
            }
        }
        var buffer: [120]u8 = undefined;
        for (0..100) |_| {
            const spelling = buffer[0 .. 1 + random.uintLessThan(usize, buffer.len)];
            for (spelling) |*byte| byte.* = std.fmt.digitToChar(random.uintLessThan(u8, 16), .lower);
            var expected = try Big.init(gpa);
            defer expected.deinit();
            try expected.setString(16, spelling);
            try oracle.reduce(&expected);
            try std.testing.expectEqual(try expected.toInt(u256), residue(try lane.parse(spelling, 16)));
        }
    }
    try untraced.deinit();
}
