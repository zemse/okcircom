//! The `<stem>.dat` file `generate_dat_file` (code_producers/src/c_elements/c_code_generator.rs) writes, all
//! little endian: the main input hash table, the witness-to-signal list, the constants, then the io map of
//! the templates created in mixed component arrays.
const std = @import("std");

pub const Input = struct { name: []const u8, start: usize, size: usize };
pub const IoDef = struct { offset: usize, lengths: []const usize, size: usize, bus: ?usize = null };
/// `FieldData` of a bus instance's field: `size` is one element's.
pub const FieldDef = IoDef;
pub const IoEntry = struct { template: usize, defs: []const IoDef };

pub const Data = struct {
    inputs: []const Input,
    witness: []const usize,
    /// Decimal residues, in `FieldTracker` order.
    constants: []const []const u8,
    /// By template ID, ascending (`TemplateInstanceIOMap` is a `BTreeMap`).
    io_map: []const IoEntry,
    /// Per bus instance, its fields in declaration order; written only with an io map.
    buses: []const []const FieldDef = &.{},
    prime: u256,
};

/// `get_input_hash_map_entry_size`: `max(2^ceil(log2 n), 256)`.
pub fn hashMapSize(inputs: usize) usize {
    if (inputs <= 256) return 256;
    return std.math.ceilPowerOfTwoAssert(usize, inputs);
}

/// `hasher`: 64-bit FNV-1a.
fn fnv(text: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (text) |byte| {
        h ^= byte;
        h *%= 1099511628211;
    }
    return h;
}

fn put(out: *std.ArrayList(u8), a: std.mem.Allocator, comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(a, &bytes);
}

fn putDef(out: *std.ArrayList(u8), a: std.mem.Allocator, def: IoDef) !void {
    try put(out, a, u32, @intCast(def.offset));
    try put(out, a, u32, @intCast(if (def.lengths.len > 0) def.lengths.len - 1 else 0));
    for (def.lengths[@min(1, def.lengths.len)..]) |length| try put(out, a, u32, @intCast(length));
    try put(out, a, u32, @intCast(def.size));
    try put(out, a, u32, @intCast(def.bus orelse 0));
}

/// 32-bit words of the prime, `size_32_bit`.
pub fn words(prime: u256) usize {
    const bits = 256 - @clz(prime);
    return (bits + 31) / 32;
}

pub fn write(a: std.mem.Allocator, data: Data) error{ OutOfMemory, InvalidConstant }![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const size = hashMapSize(data.inputs.len);
    const table = try a.alloc(struct { u64, u64, u64 }, size);
    @memset(table, .{ 0, 0, 0 });
    for (data.inputs) |input| {
        const h = fnv(input.name);
        var p: usize = @intCast(h % size);
        while (table[p][1] != 0) p = (p + 1) % size;
        table[p] = .{ h, input.start, input.size };
    }
    for (table) |entry| {
        try put(&out, a, u64, entry[0]);
        try put(&out, a, u64, entry[1]);
        try put(&out, a, u64, entry[2]);
    }
    for (data.witness) |signal| try put(&out, a, u64, signal);

    const p = data.prime;
    const bits = 256 - @clz(p);
    const r_bits: u9 = @intCast(((bits + 63) / 64) * 64);
    const width = words(p) * 4;
    for (data.constants) |text| {
        const n = std.fmt.parseUnsigned(u256, text, 10) catch return error.InvalidConstant;
        if (n >= p) return error.InvalidConstant;
        const half = p / 2;
        // Short form when the signed residue fits an i32.
        const short: ?u32 = if (n <= half)
            (if (n <= 2147483647) @intCast(n) else null)
        else if (p - n <= 2147483648)
            @intCast((@as(u64, 1) << 32) - @as(u64, @intCast(p - n)))
        else
            null;
        if (short) |s| {
            try put(&out, a, u32, s);
            try put(&out, a, u32, 0x40000000);
        } else {
            try put(&out, a, u32, 0);
            try put(&out, a, u32, 0xC0000000);
        }
        const montgomery: u256 = @intCast((@as(u512, n) << r_bits) % p);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, montgomery, .little);
        try out.appendSlice(a, bytes[0..@min(width, 32)]);
        if (width > 32) try out.appendNTimes(a, 0, width - 32);
    }

    for (data.io_map) |entry| try put(&out, a, u32, @intCast(entry.template));
    for (data.io_map) |entry| {
        try put(&out, a, u32, @intCast(entry.defs.len));
        for (entry.defs) |def| try putDef(&out, a, def);
    }
    if (data.io_map.len > 0) for (data.buses) |fields| {
        try put(&out, a, u32, @intCast(fields.len));
        for (fields) |def| try putDef(&out, a, def);
    };
    return out.items;
}

test "hash table size and FNV-1a" {
    try std.testing.expectEqual(@as(usize, 256), hashMapSize(0));
    try std.testing.expectEqual(@as(usize, 256), hashMapSize(256));
    try std.testing.expectEqual(@as(usize, 512), hashMapSize(257));
    try std.testing.expectEqual(@as(u64, 0xaf63dc4c8601ec8c), fnv("a"));
}
