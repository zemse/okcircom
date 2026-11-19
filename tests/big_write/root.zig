//! Writes more than 2 GiB through the driver's file writers. Darwin's `write` and `writev` refuse a single
//! call past `maxInt(i32)` bytes, so an unchunked write fails with nothing written. Needs about 2 GiB of
//! memory and 4 GiB of free disk, so it runs only under `zig build big-write`.
const std = @import("std");
const driver = @import("driver");

const testing = std.testing;
const files = driver.files;

/// Past `maxInt(i32)`, crossing the first chunk boundary, and not a multiple of 8.
const length = (2 << 30) + (1 << 20) + 3;

/// Byte `offset` of the pattern: each 8-byte word is its index times an odd constant, so a dropped,
/// repeated or shifted chunk changes the sampled bytes.
fn expected(offset: usize) u8 {
    const word = @as(u64, offset / 8) *% 0x9E3779B97F4A7C15;
    return std.mem.toBytes(word)[offset % 8];
}

fn fill(allocator: std.mem.Allocator) ![]u8 {
    const words = try allocator.alloc(u64, length / 8 + 1);
    for (words, 0..) |*word, index| word.* = @as(u64, index) *% 0x9E3779B97F4A7C15;
    return std.mem.sliceAsBytes(words)[0..length];
}

fn release(allocator: std.mem.Allocator, bytes: []u8) void {
    const words: [*]u64 = @ptrCast(@alignCast(bytes.ptr));
    allocator.free(words[0 .. length / 8 + 1]);
}

fn expectWritten(dir: std.Io.Dir, path: []const u8) !void {
    const io = testing.io;
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    try testing.expectEqual(@as(u64, length), try file.length(io));
    var window: [1 << 16]u8 = undefined;
    var starts: [72]usize = undefined;
    starts[0] = 0;
    starts[1] = files.max_write - window.len / 2;
    starts[2] = files.max_write;
    starts[3] = std.math.maxInt(i32) - window.len / 2;
    starts[4] = (1 << 31) - window.len / 2;
    starts[5] = files.max_write - 1;
    starts[6] = files.max_write + 1;
    starts[7] = length - window.len;
    var prng: std.Random.DefaultPrng = .init(0x6269_6777_7269_7465);
    for (starts[8..]) |*start| start.* = prng.random().uintLessThan(usize, length - window.len);
    for (starts) |start| {
        try testing.expectEqual(window.len, try file.readPositionalAll(io, &window, start));
        for (window, start..) |byte, offset| if (byte != expected(offset)) {
            std.debug.print("byte {d}: expected {d}, found {d}\n", .{ offset, expected(offset), byte });
            return error.TestExpectedEqual;
        };
    }
}

test "files over 2 GiB are written whole" {
    const allocator = std.heap.page_allocator;
    const bytes = try fill(allocator);
    defer release(allocator, bytes);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try files.writeFile(testing.io, tmp.dir, "plain.bin", bytes);
    try expectWritten(tmp.dir, "plain.bin");
    try tmp.dir.deleteFile(testing.io, "plain.bin");

    var directory: files.Directory = .init(testing.io, tmp.dir);
    try driver.publish(directory.publication(), &.{.{ .metadata = .{ .kind = .json_substitutions, .path = "main_substitutions.json", .byte_length = bytes.len }, .bytes = bytes }});
    try expectWritten(tmp.dir, "main_substitutions.json");
    try tmp.dir.deleteFile(testing.io, "main_substitutions.json");

    // At offsets, as the substitutions file's chunks are written: the tail past 2 GiB first, then the head.
    {
        const file = try tmp.dir.createFile(testing.io, "positional.bin", .{});
        defer file.close(testing.io);
        try files.writePositionalAll(testing.io, file, bytes[4096..], 4096);
        try files.writePositionalAll(testing.io, file, bytes[0..4096], 0);
    }
    try expectWritten(tmp.dir, "positional.bin");
    try tmp.dir.deleteFile(testing.io, "positional.bin");

    // Through a buffered streaming writer, as stdout and stderr are written.
    const file = try tmp.dir.createFile(testing.io, "stream.bin", .{});
    defer file.close(testing.io);
    var buffer: [1024]u8 = undefined;
    var writer = file.writerStreaming(testing.io, &buffer);
    try files.writeChunks(&writer.interface, bytes);
    try writer.interface.flush();
    try expectWritten(tmp.dir, "stream.bin");
}
