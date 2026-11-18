//! Reads `<stem>_constraints.bin` (docs/design/constraints-bin-v1.md) and prints Circom's `--json` text from it.
//! Depends on `std` alone, so it can be copied out as is.
const std = @import("std");

const Writer = std.Io.Writer;

pub const magic = "ocjb";
pub const version: u8 = 1;

/// Circom's `--prime` names, in the order of the header's prime byte.
pub const primes = [_][]const u8{ "bn128", "bls12377", "bls12381", "goldilocks", "grumpkin", "pallas", "secq256r1", "vesta" };

pub const Error = error{ InvalidFormat, UnsupportedVersion, OutOfMemory };

/// The header's body byte: how the rest of the file is stored.
pub const Body = enum(u8) {
    plain = 0,
    /// The plain body as one zlib stream (RFC 1950).
    zlib = 1,
};

pub const header_length = magic.len + 4;

/// A term: its wire and its coefficient's index in `Reader.coefficients`.
pub const Term = struct { wire: u64, coefficient: u32 };

/// A cursor over the file: the header and coefficient table read up front, then one combination at a time,
/// three per row (A, B, C).
pub const Reader = struct {
    /// The plain body.
    bytes: []const u8,
    /// The inflated body, when the file holds a zlib one.
    inflated: ?[]u8,
    offset: usize,
    prime: u8,
    field_bytes: u8,
    body: Body,
    coefficients: []u256,
    rows: u64,
    /// Combinations left to read: three per row.
    remaining: u64,

    pub fn init(allocator: std.mem.Allocator, file: []const u8) Error!Reader {
        if (file.len < header_length or !std.mem.eql(u8, file[0..magic.len], magic)) return error.InvalidFormat;
        if (file[magic.len] != version) return error.UnsupportedVersion;
        const prime = file[magic.len + 1];
        const field_bytes = file[magic.len + 2];
        if (prime >= primes.len or field_bytes == 0 or field_bytes > 32) return error.InvalidFormat;
        const body = std.enums.fromInt(Body, file[magic.len + 3]) orelse return error.InvalidFormat;
        const inflated: ?[]u8 = switch (body) {
            .plain => null,
            .zlib => try inflate(allocator, file[header_length..]),
        };
        errdefer if (inflated) |owned| allocator.free(owned);
        const bytes = inflated orelse file[header_length..];
        var self: Reader = .{ .bytes = bytes, .inflated = inflated, .offset = 0, .prime = prime, .field_bytes = field_bytes, .body = body, .coefficients = &.{}, .rows = 0, .remaining = 0 };
        const count = try self.varint();
        // Each entry takes at least its length byte.
        if (count > bytes.len - self.offset or count > std.math.maxInt(u32)) return error.InvalidFormat;
        self.coefficients = try allocator.alloc(u256, @intCast(count));
        errdefer allocator.free(self.coefficients);
        for (self.coefficients) |*value| {
            const length = try self.byte();
            if (length > field_bytes or length > bytes.len - self.offset) return error.InvalidFormat;
            var little: [32]u8 = @splat(0);
            @memcpy(little[0..length], bytes[self.offset..][0..length]);
            self.offset += length;
            value.* = std.mem.readInt(u256, &little, .little);
        }
        self.rows = try self.varint();
        // Each row takes at least three length bytes.
        if (self.rows > (bytes.len - self.offset) / 3) return error.InvalidFormat;
        self.remaining = self.rows * 3;
        return self;
    }

    pub fn deinit(self: *Reader, allocator: std.mem.Allocator) void {
        allocator.free(self.coefficients);
        if (self.inflated) |owned| allocator.free(owned);
        self.* = undefined;
    }

    pub fn primeName(self: Reader) []const u8 {
        return primes[self.prime];
    }

    /// The next combination's terms, wires ascending, into `terms`; null after the last row. Bytes past the
    /// last row are rejected.
    pub fn next(self: *Reader, allocator: std.mem.Allocator, terms: *std.ArrayList(Term)) Error!?[]const Term {
        if (self.remaining == 0) {
            if (self.offset != self.bytes.len) return error.InvalidFormat;
            return null;
        }
        self.remaining -= 1;
        const length = try self.varint();
        // Each term takes at least two bytes.
        if (length > (self.bytes.len - self.offset) / 2) return error.InvalidFormat;
        terms.clearRetainingCapacity();
        try terms.ensureTotalCapacity(allocator, @intCast(length));
        var wire: u64 = 0;
        for (0..@intCast(length)) |_| {
            wire = std.math.add(u64, wire, try self.varint()) catch return error.InvalidFormat;
            const index = try self.varint();
            if (index >= self.coefficients.len) return error.InvalidFormat;
            terms.appendAssumeCapacity(.{ .wire = wire, .coefficient = @intCast(index) });
            wire = std.math.add(u64, wire, 1) catch return error.InvalidFormat;
        }
        return terms.items;
    }

    fn byte(self: *Reader) Error!u8 {
        if (self.offset >= self.bytes.len) return error.InvalidFormat;
        self.offset += 1;
        return self.bytes[self.offset - 1];
    }

    /// Unsigned LEB128, at most ten bytes for a `u64`.
    fn varint(self: *Reader) Error!u64 {
        var value: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const next_byte = try self.byte();
            const bits: u64 = next_byte & 0x7f;
            if (shift == 63 and bits > 1) return error.InvalidFormat;
            value |= bits << @intCast(shift);
            if (next_byte & 0x80 == 0) return value;
            shift += 7;
            if (shift > 63) return error.InvalidFormat;
        }
    }
};

/// The zlib stream `compressed`, inflated; bytes after its end are rejected.
fn inflate(allocator: std.mem.Allocator, compressed: []const u8) Error![]u8 {
    var input: std.Io.Reader = .fixed(compressed);
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var decompress: std.compress.flate.Decompress = .init(&input, .zlib, window);
    const bytes = decompress.reader.allocRemaining(allocator, .unlimited) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed, error.StreamTooLong => error.InvalidFormat,
    };
    if (input.bufferedLen() != 0) {
        allocator.free(bytes);
        return error.InvalidFormat;
    }
    return bytes;
}

/// Prints the `--json` file the binary file stands for: `{\n"constraints": [`, one `[{A},{B},{C}]` line per row,
/// keys ascending, values in decimal, then `\n]\n}`.
pub fn writeJson(allocator: std.mem.Allocator, bytes: []const u8, writer: *Writer) (Error || Writer.Error)!void {
    var reader: Reader = try .init(allocator, bytes);
    defer reader.deinit(allocator);
    // Each coefficient's decimal text, printed once.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    const ends = try allocator.alloc(usize, reader.coefficients.len);
    defer allocator.free(ends);
    for (reader.coefficients, ends) |value, *end| {
        try text.print(allocator, "{d}", .{value});
        end.* = text.items.len;
    }
    var terms: std.ArrayList(Term) = .empty;
    defer terms.deinit(allocator);
    try writer.writeAll("{\n\"constraints\": [");
    var factor: usize = 0;
    var row: u64 = 0;
    while (try reader.next(allocator, &terms)) |combination| {
        if (factor == 0) {
            try writer.writeAll(if (row == 0) "\n[" else ",\n[");
        } else try writer.writeByte(',');
        try writer.writeByte('{');
        for (combination, 0..) |term, index| {
            if (index > 0) try writer.writeByte(',');
            const at = term.coefficient;
            try writer.print("\"{d}\":\"{s}\"", .{ term.wire, text.items[if (at == 0) 0 else ends[at - 1]..ends[at]] });
        }
        try writer.writeByte('}');
        factor += 1;
        if (factor == 3) {
            try writer.writeByte(']');
            factor = 0;
            row += 1;
        }
    }
    try writer.writeAll("\n]\n}");
}
