//! `u256` in decimal, as `{d}` prints it, without `u256` division: base 10^19 limbs split off by 64-bit
//! reciprocal division, then two digits per table lookup.
const std = @import("std");
const api = @import("api");

/// 10^19, the largest power of ten in a `u64`. It is above 2^63, so it divides without normalizing.
const limb_base: u64 = 10_000_000_000_000_000_000;
/// floor((2^128 - 1) / `limb_base`) - 2^64, the reciprocal `divideLimb` multiplies by.
const limb_reciprocal: u64 = ((1 << 128) - 1) / 10_000_000_000_000_000_000 - (1 << 64);

/// (`high` 2^64 + `low`) / `limb_base` as quotient and remainder, for `high` < `limb_base`
/// (Möller and Granlund, "Improved division by invariant integers", algorithm 4).
fn divideLimb(high: u64, low: u64) struct { u64, u64 } {
    const product = @as(u128, limb_reciprocal) * high +% ((@as(u128, high) << 64) | low);
    var quotient: u64 = @as(u64, @truncate(product >> 64)) +% 1;
    var remainder = low -% quotient *% limb_base;
    if (remainder > @as(u64, @truncate(product))) {
        quotient -%= 1;
        remainder +%= limb_base;
    }
    if (remainder >= limb_base) {
        quotient += 1;
        remainder -= limb_base;
    }
    return .{ quotient, remainder };
}

/// 10^k for every k a `u256` has room for.
const powers: [78]u256 = blk: {
    var table: [78]u256 = undefined;
    table[0] = 1;
    for (table[1..], table[0 .. table.len - 1]) |*power, prior| power.* = prior * 10;
    break :blk table;
};

/// The `powers` a `u64` holds.
const small_powers: [20]u64 = blk: {
    var table: [20]u64 = undefined;
    for (&table, powers[0..20]) |*power, wide| power.* = wide;
    break :blk table;
};

/// The number of decimal digits `{d}` prints for `value`.
pub fn length(value: u256) usize {
    if (value >> 64 == 0) return u64Length(@intCast(value));
    const bits = 256 - @as(usize, @clz(value));
    // bits * log10(2) rounded down is the digit count or one less.
    const guess = bits * 1233 >> 12;
    return guess + @intFromBool(value >= powers[guess]);
}

fn u64Length(value: u64) usize {
    if (value == 0) return 1;
    const bits = 64 - @as(usize, @clz(value));
    const guess = bits * 1233 >> 12;
    return guess + @intFromBool(value >= small_powers[guess]);
}

/// `value` in decimal into `dest`, which is `length(value)` bytes long: base 10^19 limbs split off by
/// 64-bit divisions, low limbs zero padded.
pub fn write(dest: []u8, value: u256) void {
    if (value >> 64 == 0) return writeDigits(dest, @intCast(value));
    var words: [4]u64 = undefined;
    for (&words, 0..) |*word, index| word.* = @truncate(value >> @intCast(64 * index));
    var top: usize = 4;
    while (words[top - 1] == 0) top -= 1;
    var end = dest.len;
    while (top > 1 or words[0] >= limb_base) {
        var remainder: u64 = 0;
        var index = top;
        while (index > 0) {
            index -= 1;
            words[index], remainder = divideLimb(remainder, words[index]);
        }
        while (top > 1 and words[top - 1] == 0) top -= 1;
        writeDigits(dest[end - 19 .. end], remainder);
        end -= 19;
    }
    writeDigits(dest[0..end], words[0]);
}

/// The longest `u256` in decimal.
pub const max_length = 78;

/// `value` in decimal, as `{d}` prints it, at the start of `buffer`.
pub fn print(buffer: *[max_length]u8, value: u256) []const u8 {
    const text = buffer[0..length(value)];
    write(text, value);
    return text;
}

const digit_pairs = blk: {
    var table: [200]u8 = undefined;
    for (0..100) |pair| table[2 * pair ..][0..2].* = .{ '0' + pair / 10, '0' + pair % 10 };
    break :blk table;
};

/// `value` in exactly `dest.len` digits, zero padded; `value` < 10^`dest.len`.
fn writeDigits(dest: []u8, value: u64) void {
    var rest = value;
    var end = dest.len;
    while (end > 8) {
        writeEight(dest[end - 8 ..][0..8], @intCast(rest % 100_000_000));
        rest /= 100_000_000;
        end -= 8;
    }
    var small: u32 = @intCast(rest);
    while (end >= 2) {
        end -= 2;
        dest[end..][0..2].* = digit_pairs[2 * (small % 100) ..][0..2].*;
        small /= 100;
    }
    if (end == 1) dest[0] = '0' + @as(u8, @intCast(small));
}

fn writeEight(dest: *[8]u8, value: u32) void {
    const high = value / 10_000;
    const low = value % 10_000;
    dest[0..2].* = digit_pairs[2 * (high / 100) ..][0..2].*;
    dest[2..4].* = digit_pairs[2 * (high % 100) ..][0..2].*;
    dest[4..6].* = digit_pairs[2 * (low / 100) ..][0..2].*;
    dest[6..8].* = digit_pairs[2 * (low % 100) ..][0..2].*;
}

/// The limb printer `writeDecimal` replaced, as the reference its tests compare against.
fn limbDecimal(buffer: []u8, value: u256) []const u8 {
    const base: u256 = limb_base;
    var limbs: [5]u64 = undefined;
    var count: usize = 0;
    var rest = value;
    while (true) {
        limbs[count] = @intCast(rest % base);
        count += 1;
        rest /= base;
        if (rest == 0) break;
    }
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("{d}", .{limbs[count - 1]}) catch unreachable;
    var index = count - 1;
    while (index > 0) {
        index -= 1;
        writer.print("{d:0>19}", .{limbs[index]}) catch unreachable;
    }
    return writer.buffered();
}

fn expectDecimal(value: u256) !void {
    var expected: [80]u8 = undefined;
    var old: [80]u8 = undefined;
    var buffer: [80]u8 = undefined;
    const text = try std.fmt.bufPrint(&expected, "{d}", .{value});
    try std.testing.expectEqualStrings(text, limbDecimal(&old, value));
    try std.testing.expectEqual(text.len, length(value));
    write(buffer[0..text.len], value);
    try std.testing.expectEqualStrings(text, buffer[0..text.len]);
}

test "decimals print as {d} does" {
    for ([_]u256{
        0,                                1,                                    9,             10,                   99,                    100,
        limb_base - 1,                    limb_base,                            limb_base + 1, std.math.maxInt(u64), 1 << 64,               (1 << 64) + 1,
        @as(u256, limb_base) * limb_base, @as(u256, limb_base) * limb_base - 1, 1 << 253,      (1 << 254) - 1,       1 << 254,              (1 << 255) + 12345,
        std.math.maxInt(u256),            std.math.maxInt(u256) - 1,            powers[77],    powers[77] - 1,       std.math.maxInt(u128), @as(u256, std.math.maxInt(u128)) + 1,
    }) |value| try expectDecimal(value);
    for (powers) |power| {
        try expectDecimal(power);
        try expectDecimal(power - 1);
        if (power > 1) try expectDecimal(power + 1);
    }
    for ([_]api.Prime{ .bn128, .goldilocks, .secq256r1, .bls12381 }) |prime| {
        const modulus = prime.modulus();
        for (1..300) |small| try expectDecimal(modulus - small);
        if (modulus > std.math.maxInt(u64)) try expectDecimal(modulus - std.math.maxInt(u64));
        try expectDecimal(modulus >> 1);
        try expectDecimal(modulus);
    }
}

test "print returns the text at the start of the buffer" {
    var buffer: [max_length]u8 = undefined;
    try std.testing.expectEqualStrings("0", print(&buffer, 0));
    try std.testing.expectEqualStrings("115792089237316195423570985008687907853269984665640564039457584007913129639935", print(&buffer, std.math.maxInt(u256)));
}

test "random decimals print as the limb printer did" {
    var prng = std.Random.DefaultPrng.init(0x6f6a_6a73_6f6e);
    const random = prng.random();
    for ([_]api.Prime{ .bn128, .goldilocks, .secq256r1 }) |prime| {
        const modulus = prime.modulus();
        for (0..20_000) |_| {
            const bits = random.uintAtMost(u16, 256);
            const value = if (bits == 256) random.int(u256) else random.int(u256) & ((@as(u256, 1) << @intCast(bits)) - 1);
            try expectDecimal(value % modulus);
            try expectDecimal(modulus - 1 - value % modulus);
        }
    }
}

test "the limb division matches u128 division" {
    var prng = std.Random.DefaultPrng.init(19);
    const random = prng.random();
    for (0..100_000) |round| {
        const high = if (round % 3 == 0) limb_base - 1 - random.uintAtMost(u64, 1000) else random.uintLessThan(u64, limb_base);
        const low = if (round % 5 == 0) std.math.maxInt(u64) - random.uintAtMost(u64, 1000) else random.int(u64);
        const quotient, const remainder = divideLimb(high, low);
        const whole = (@as(u128, high) << 64) | low;
        try std.testing.expectEqual(whole / limb_base, quotient);
        try std.testing.expectEqual(whole % limb_base, remainder);
    }
}
