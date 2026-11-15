//! Comparing `--simplification_substitution` logs. Under `--O1` the pinned reference appends the
//! substitutions of equality clusters with more than one row in thread completion and hash-set order, so
//! the same circuit yields different log bytes from run to run (COMPATIBILITY.md §9). Two logs are the
//! same log when their bytes are equal or when they hold the same entry lines in another order.
const std = @import("std");

/// SHA-256, lowercase hex, of the entry lines (`"signal" : {...}`, trailing comma removed) sorted
/// bytewise and joined by `\n`. Null when `bytes` is not a log in the reference's layout.
pub fn entriesDigest(allocator: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?[64]u8 {
    if (!std.mem.startsWith(u8, bytes, "{") or !std.mem.endsWith(u8, bytes, "\n}")) return null;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    if (bytes.len > "{\n}".len) {
        if (bytes[1] != '\n') return null;
        var iterator = std.mem.splitScalar(u8, bytes[2 .. bytes.len - 2], '\n');
        while (iterator.next()) |line| {
            const entry = if (iterator.peek() != null) std.mem.trimEnd(u8, line, ",") else line;
            if (entry.len == line.len and iterator.peek() != null) return null;
            if (entry.len == 0 or entry[0] != '"') return null;
            try lines.append(allocator, entry);
        }
    } else if (bytes.len != "{\n}".len) return null;
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (lines.items, 0..) |line, index| {
        if (index > 0) hash.update("\n");
        hash.update(line);
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// Equal bytes, or the same entry lines in a different order with the constant substitutions (`{"0":..}`
/// or `{}`, which the reference logs last and in row order) still in the same order.
pub fn sameLog(allocator: std.mem.Allocator, left: []const u8, right: []const u8) error{OutOfMemory}!bool {
    if (std.mem.eql(u8, left, right)) return true;
    const a = try entriesDigest(allocator, left) orelse return false;
    const b = try entriesDigest(allocator, right) orelse return false;
    if (!std.mem.eql(u8, &a, &b)) return false;
    var left_constants = constants(left);
    var right_constants = constants(right);
    while (left_constants.next()) |entry| {
        if (!std.mem.eql(u8, entry, right_constants.next() orelse return false)) return false;
    }
    return right_constants.next() == null;
}

/// SHA-256, lowercase hex, of the constant substitutions in log order, joined by `\n`.
pub fn constantsDigest(bytes: []const u8) [64]u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var iterator = constants(bytes);
    var first = true;
    while (iterator.next()) |entry| {
        if (!first) hash.update("\n");
        first = false;
        hash.update(entry);
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// Whether `bytes` is the same log as one with `entries` and `constants` digests (`sameLog`).
pub fn matchesDigests(allocator: std.mem.Allocator, bytes: []const u8, entries: []const u8, constants_sha256: []const u8) error{OutOfMemory}!bool {
    const digest = try entriesDigest(allocator, bytes) orelse return false;
    return std.mem.eql(u8, &digest, entries) and std.mem.eql(u8, &constantsDigest(bytes), constants_sha256);
}

/// The constant substitutions of a well-formed log, in order.
pub fn constants(bytes: []const u8) Constants {
    return .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
}

pub const Constants = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn next(self: *Constants) ?[]const u8 {
        while (self.lines.next()) |line| {
            const entry = std.mem.trimEnd(u8, line, ",");
            const value = entry[(std.mem.indexOf(u8, entry, "\" : ") orelse continue) + 4 ..];
            if (std.mem.eql(u8, value, "{}") or std.mem.startsWith(u8, value, "{\"0\":")) return entry;
        }
        return null;
    }
};

test "logs in another order are the same log" {
    const gpa = std.testing.allocator;
    const first = "{\n\"9\" : {\"2\":\"1\"},\n\"4\" : {\"2\":\"1\"},\n\"6\" : {\"0\":\"5\"},\n\"7\" : {}\n}";
    const second = "{\n\"4\" : {\"2\":\"1\"},\n\"9\" : {\"2\":\"1\"},\n\"6\" : {\"0\":\"5\"},\n\"7\" : {}\n}";
    try std.testing.expect(try sameLog(gpa, first, second));
    try std.testing.expect(!try sameLog(gpa, first, "{\n\"4\" : {\"2\":\"1\"},\n\"9\" : {\"2\":\"1\"},\n\"6\" : {\"0\":\"5\"}\n}"));
    try std.testing.expect(try sameLog(gpa, "{\n}", "{\n}"));
    // Constant substitutions keep their row order, repeats included.
    const constant_a = "{\n\"4\" : {\"2\":\"1\"},\n\"6\" : {\"0\":\"5\"},\n\"6\" : {}\n}";
    const constant_b = "{\n\"4\" : {\"2\":\"1\"},\n\"6\" : {},\n\"6\" : {\"0\":\"5\"}\n}";
    try std.testing.expect(!try sameLog(gpa, constant_a, constant_b));
    try std.testing.expect((try entriesDigest(gpa, "{\n}")) != null);
}

test "malformed logs have no digest" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "", "{", "{}", "{\n\"1\" : {}\n\"2\" : {}\n}", "{\n\n}", "[\n]" }) |bytes| {
        try std.testing.expect((try entriesDigest(gpa, bytes)) == null);
    }
}
