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
// BN128 takes an inlined fast path; the other primes dispatch out of line, so the BN128 code stays as
// small as a single-prime build.

/// Calls `function(prime, args)` for a non-BN128 active prime.
fn other(comptime function: anytype, args: anytype) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
    return switch (api.prime) {
        .bn128 => unreachable,
        inline else => |prime| @call(.auto, function, .{prime} ++ args),
    };
}

pub inline fn add(a: u256, b: u256) u256 {
    if (api.prime == .bn128) return Modular(.bn128).add(a, b);
    return addOther(a, b);
}

noinline fn addOther(a: u256, b: u256) u256 {
    return other(addIn, .{ a, b });
}

fn addIn(comptime prime: api.Prime, a: u256, b: u256) u256 {
    return Modular(prime).add(a, b);
}

pub inline fn sub(a: u256, b: u256) u256 {
    if (api.prime == .bn128) return Modular(.bn128).sub(a, b);
    return subOther(a, b);
}

noinline fn subOther(a: u256, b: u256) u256 {
    return other(subIn, .{ a, b });
}

fn subIn(comptime prime: api.Prime, a: u256, b: u256) u256 {
    return Modular(prime).sub(a, b);
}

pub inline fn neg(a: u256) u256 {
    if (api.prime == .bn128) return Modular(.bn128).neg(a);
    return negOther(a);
}

noinline fn negOther(a: u256) u256 {
    return other(negIn, .{a});
}

fn negIn(comptime prime: api.Prime, a: u256) u256 {
    return Modular(prime).neg(a);
}

pub inline fn mul(a: u256, b: u256) error{NonCanonical}!u256 {
    if (api.prime == .bn128) return Modular(.bn128).mul(a, b);
    return mulOther(a, b);
}

noinline fn mulOther(a: u256, b: u256) error{NonCanonical}!u256 {
    return other(mulIn, .{ a, b });
}

fn mulIn(comptime prime: api.Prime, a: u256, b: u256) error{NonCanonical}!u256 {
    return Modular(prime).mul(a, b);
}

/// `b` for `mulPrepared`, which multiplies by it more cheaply than `mul` when one factor repeats.
pub inline fn prepare(b: u256) error{NonCanonical}!u256 {
    if (api.prime == .bn128) return Modular(.bn128).prepare(b);
    return prepareOther(b);
}

noinline fn prepareOther(b: u256) error{NonCanonical}!u256 {
    return other(prepareIn, .{b});
}

fn prepareIn(comptime prime: api.Prime, b: u256) error{NonCanonical}!u256 {
    return Modular(prime).prepare(b);
}

pub inline fn mulPrepared(a: u256, prepared: u256) error{NonCanonical}!u256 {
    if (api.prime == .bn128) return Modular(.bn128).mulPrepared(a, prepared);
    return mulPreparedOther(a, prepared);
}

noinline fn mulPreparedOther(a: u256, prepared: u256) error{NonCanonical}!u256 {
    return other(mulPreparedIn, .{ a, prepared });
}

fn mulPreparedIn(comptime prime: api.Prime, a: u256, prepared: u256) error{NonCanonical}!u256 {
    return Modular(prime).mulPrepared(a, prepared);
}

pub inline fn div(a: u256, b: u256) Error!u256 {
    if (api.prime == .bn128) return Modular(.bn128).div(a, b);
    return divOther(a, b);
}

noinline fn divOther(a: u256, b: u256) Error!u256 {
    return other(divIn, .{ a, b });
}

fn divIn(comptime prime: api.Prime, a: u256, b: u256) Error!u256 {
    return Modular(prime).div(a, b);
}

pub inline fn pow(a: u256, b: u256) error{NonCanonical}!u256 {
    if (api.prime == .bn128) return Modular(.bn128).pow(a, b);
    return powOther(a, b);
}

noinline fn powOther(a: u256, b: u256) error{NonCanonical}!u256 {
    return other(powIn, .{ a, b });
}

fn powIn(comptime prime: api.Prime, a: u256, b: u256) error{NonCanonical}!u256 {
    return Modular(prime).pow(a, b);
}

fn residue(value: api.FieldElement) error{NonCanonical}!u256 {
    return api.readLittle(&(try api.FieldElement.fromCanonical(value.little_endian)).little_endian);
}

fn element(value: u256) api.FieldElement {
    std.debug.assert(value < api.modulus());
    var bytes: [32]u8 = undefined;
    api.writeLittle(&bytes, value);
    return .{ .little_endian = bytes };
}

fn boolean(value: bool) api.FieldElement {
    return element(@intFromBool(value));
}

/// Reduces a nonnegative unprefixed radix-2, -10 or -16 spelling of any length modulo the field.
pub fn parse(bytes: []const u8, radix: u8) api.ParseError!api.FieldElement {
    if (api.prime == .bn128) return parseIn(.bn128, bytes, radix);
    return parseOther(bytes, radix);
}

noinline fn parseOther(bytes: []const u8, radix: u8) api.ParseError!api.FieldElement {
    return other(parseIn, .{ bytes, radix });
}

fn parseIn(comptime prime: api.Prime, bytes: []const u8, radix: u8) api.ParseError!api.FieldElement {
    const F = Modular(prime);
    if (bytes.len == 0 or (radix != 2 and radix != 10 and radix != 16)) return error.InvalidSource;
    // Below `small`, `value * radix + digit` stays below the modulus and needs no reduction.
    const small = (F.modulus - 16) / 16;
    var value: u256 = 0;
    for (bytes) |byte| {
        const digit = std.fmt.charToDigit(byte, radix) catch return error.InvalidSource;
        value = if (value <= small) value * radix + digit else F.add(F.scale(value, radix), digit);
    }
    return element(value);
}

/// Canonical little-endian residue, as written in R1CS coefficients.
pub fn encode(value: api.FieldElement) api.Failure![32]u8 {
    return (try api.FieldElement.fromCanonical(value.little_endian)).little_endian;
}

pub fn unary(op: api.Operator, value: api.FieldElement) api.Failure!api.FieldElement {
    const x = try residue(value);
    if (api.prime == .bn128) return unaryIn(.bn128, op, x);
    return unaryOther(op, x);
}

noinline fn unaryOther(op: api.Operator, x: u256) api.Failure!api.FieldElement {
    return other(unaryIn, .{ op, x });
}

fn unaryIn(comptime prime: api.Prime, op: api.Operator, x: u256) api.Failure!api.FieldElement {
    return switch (op) {
        .negate => element(Modular(prime).neg(x)),
        .bit_not => element(Language(prime).complement(x)),
        .logical_not => boolean(!language.truth(x)),
        else => error.UnsupportedFeature,
    };
}

pub fn binary(op: api.Operator, left: api.FieldElement, right: api.FieldElement) api.Failure!api.FieldElement {
    const a = try residue(left);
    const b = try residue(right);
    if (api.prime == .bn128) return binaryIn(.bn128, op, a, b);
    return binaryOther(op, a, b);
}

noinline fn binaryOther(op: api.Operator, a: u256, b: u256) api.Failure!api.FieldElement {
    return other(binaryIn, .{ op, a, b });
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

test "parse agrees with a wide reduction across the threshold where digits start to reduce" {
    const previous = api.prime;
    defer api.prime = previous;
    var prng = std.Random.DefaultPrng.init(17);
    const random = prng.random();
    for ([_]api.Prime{ .bn128, .goldilocks, .secq256r1 }) |prime| {
        api.prime = prime;
        for ([_]u8{ 2, 10, 16 }) |radix| for (0..200) |_| {
            var spelling: [90]u8 = undefined;
            const len = random.intRangeAtMost(usize, 1, spelling.len);
            var expected: u512 = 0;
            for (spelling[0..len]) |*c| {
                const digit = random.uintLessThan(u8, radix);
                c.* = std.fmt.digitToChar(digit, .lower);
                expected = (expected * radix + digit) % prime.modulus();
            }
            const parsed = try parse(spelling[0..len], radix);
            try std.testing.expectEqual(@as(u256, @intCast(expected)), api.readLittle(&parsed.little_endian));
        };
    }
}
