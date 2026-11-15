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

/// Whether `bytes` is the same log as one with `entries` and `constants` digests (`sameLog`). Without a
/// constants digest (an O2 log, whose linear passes log constant substitutions in thread order too) the
/// entries alone decide.
pub fn matchesDigests(allocator: std.mem.Allocator, bytes: []const u8, entries: []const u8, constants_sha256: ?[]const u8) error{OutOfMemory}!bool {
    const digest = try entriesDigest(allocator, bytes) orelse return false;
    if (!std.mem.eql(u8, &digest, entries)) return false;
    const constants_digest = constants_sha256 orelse return true;
    return std.mem.eql(u8, &constantsDigest(bytes), constants_digest);
}

/// The simplification `args` select, with Circom's precedence O0, O1, `--O2round N` (0 is O1), `--O2`.
/// The O2 payload is null for `--O2`'s unbounded rounds.
pub const Level = union(enum) { O0, O1, O2: ?u64 };

pub fn level(args: []const []const u8) Level {
    var o0 = false;
    var o1 = false;
    var o2 = false;
    var rounds: ?[]const u8 = null;
    for (args, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--O0")) o0 = true;
        if (std.mem.eql(u8, arg, "--O1")) o1 = true;
        if (std.mem.eql(u8, arg, "--O2")) o2 = true;
        if (std.mem.eql(u8, arg, "--O2round") and index + 1 < args.len) rounds = args[index + 1];
        if (std.mem.startsWith(u8, arg, "--O2round=")) rounds = arg["--O2round=".len..];
    }
    if (o0) return .O0;
    if (o1) return .O1;
    if (rounds) |text| {
        const digits = if (std.mem.startsWith(u8, text, "+")) text[1..] else text;
        const count = std.fmt.parseUnsigned(u64, digits, 10) catch return .O1;
        return if (count == 0) .O1 else .{ .O2 = count };
    }
    return if (o2) .{ .O2 = null } else .O1;
}

/// Under O2 the reference collects each linear pass in thread completion and hash map order. Measured on
/// circomlib and the corpus, `.r1cs` and `--json` bytes held under `--O2` and `--O2round 1`, while a bounded
/// `--O2round N` with N > 1 that runs out of rounds appends its leftover linear rows in a varying order.
/// Those outputs compare by `rowsDigest`.
pub fn rowOrderVaries(args: []const []const u8) bool {
    return switch (level(args)) {
        .O2 => |rounds| if (rounds) |count| count > 1 else false,
        else => false,
    };
}

fn lessBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// An order-insensitive digest of the rows of a `.r1cs` file (every section verbatim except the constraints
/// section, whose rows are sorted bytewise) or of a `_constraints.json` file (its row lines sorted). Null
/// for any other file or a malformed one.
pub fn rowsDigest(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) error{OutOfMemory}!?[64]u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    defer rows.deinit(allocator);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    if (std.mem.endsWith(u8, path, "_constraints.json")) {
        const head = "{\n\"constraints\": [";
        const tail = "\n]\n}";
        if (!std.mem.startsWith(u8, bytes, head) or !std.mem.endsWith(u8, bytes, tail) or bytes.len < head.len + tail.len) return null;
        var lines = std.mem.splitScalar(u8, bytes[head.len .. bytes.len - tail.len], '\n');
        while (lines.next()) |line| {
            if (line.len > 0) try rows.append(allocator, std.mem.trimEnd(u8, line, ","));
        }
    } else if (std.mem.endsWith(u8, path, ".r1cs")) {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "r1cs")) return null;
        const count = std.mem.readInt(u32, bytes[8..12], .little);
        // The header section's field size sizes every coefficient.
        var field_bytes: ?usize = null;
        var offset: usize = 12;
        for (0..count) |_| {
            if (offset + 12 > bytes.len) return null;
            const kind = std.mem.readInt(u32, bytes[offset..][0..4], .little);
            const size = std.mem.readInt(u64, bytes[offset + 4 ..][0..8], .little);
            if (size > bytes.len - offset - 12) return null;
            if (kind == 1 and size >= 4) field_bytes = std.mem.readInt(u32, bytes[offset + 12 ..][0..4], .little);
            offset += 12 + @as(usize, @intCast(size));
        }
        const width = field_bytes orelse return null;
        offset = 12;
        for (0..count) |_| {
            const kind = std.mem.readInt(u32, bytes[offset..][0..4], .little);
            const size: usize = @intCast(std.mem.readInt(u64, bytes[offset + 4 ..][0..8], .little));
            const body = bytes[offset + 12 .. offset + 12 + size];
            if (kind == 2) {
                var at: usize = 0;
                while (at < body.len) {
                    const start = at;
                    for (0..3) |_| {
                        if (at + 4 > body.len) return null;
                        const terms = std.mem.readInt(u32, body[at..][0..4], .little);
                        at += 4 + @as(usize, terms) * (4 + width);
                        if (at > body.len) return null;
                    }
                    try rows.append(allocator, body[start..at]);
                }
            } else hash.update(bytes[offset .. offset + 12 + size]);
            offset += 12 + size;
        }
    } else return null;
    std.mem.sort([]const u8, rows.items, {}, lessBytes);
    for (rows.items) |row| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, row.len, .little);
        hash.update(&length);
        hash.update(row);
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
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

test "the simplification level follows Circom's precedence" {
    try std.testing.expectEqual(Level.O1, level(&.{}));
    try std.testing.expectEqual(Level.O0, level(&.{ "--O2", "--O0" }));
    try std.testing.expectEqual(Level{ .O2 = null }, level(&.{"--O2"}));
    try std.testing.expectEqual(Level{ .O2 = 3 }, level(&.{ "--O2", "--O2round", "3" }));
    try std.testing.expectEqual(Level.O1, level(&.{"--O2round=0"}));
    try std.testing.expect(rowOrderVaries(&.{ "--O2round", "2" }) and !rowOrderVaries(&.{ "--O2round", "1" }) and !rowOrderVaries(&.{"--O2"}));
}

test "row digests ignore row order only" {
    const gpa = std.testing.allocator;
    const a = "{\n\"constraints\": [\n[{},{},{\"1\":\"1\"}],\n[{},{},{\"2\":\"1\"}]\n]\n}";
    const b = "{\n\"constraints\": [\n[{},{},{\"2\":\"1\"}],\n[{},{},{\"1\":\"1\"}]\n]\n}";
    const c = "{\n\"constraints\": [\n[{},{},{\"2\":\"1\"}],\n[{},{},{\"1\":\"2\"}]\n]\n}";
    const path = "main_constraints.json";
    try std.testing.expectEqual((try rowsDigest(gpa, path, a)).?, (try rowsDigest(gpa, path, b)).?);
    try std.testing.expect(!std.mem.eql(u8, &(try rowsDigest(gpa, path, a)).?, &(try rowsDigest(gpa, path, c)).?));
    try std.testing.expect((try rowsDigest(gpa, "main.sym", a)) == null);
}

test "malformed logs have no digest" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "", "{", "{}", "{\n\"1\" : {}\n\"2\" : {}\n}", "{\n\n}", "[\n]" }) |bytes| {
        try std.testing.expect((try entriesDigest(gpa, bytes)) == null);
    }
}
