//! Reads `--json-bin` files (docs/design/constraints-bin-v1.md).
//!
//!   zig build constraints-bin -- dump FILE.bin           prints the `--json` text the file stands for
//!   zig build constraints-bin -- info FILE.bin           prints the prime, row, term and coefficient counts
//!   zig build constraints-bin -- check FILE.bin FILE.json exits 0 when `dump` gives FILE.json byte for byte
const std = @import("std");
const reader = @import("output").constraints_bin.reader;

fn usage() noreturn {
    std.debug.print("usage: constraints-bin dump FILE.bin | info FILE.bin | check FILE.bin FILE.json\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) usage();
    const command = args[1];
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, args[2], gpa, .unlimited);
    defer gpa.free(bytes);
    if (std.mem.eql(u8, command, "dump") and args.len == 3) {
        var buffer: [1 << 16]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try reader.writeJson(gpa, bytes, &stdout.interface);
        try stdout.interface.flush();
    } else if (std.mem.eql(u8, command, "info") and args.len == 3) {
        var file: reader.Reader = try .init(gpa, bytes);
        defer file.deinit(gpa);
        var terms: std.ArrayList(reader.Term) = .empty;
        defer terms.deinit(gpa);
        var count: u64 = 0;
        while (try file.next(gpa, &terms)) |combination| count += combination.len;
        var buffer: [1024]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.print("prime={s} field_bytes={d} rows={d} terms={d} coefficients={d} bytes={d}\n", .{ file.primeName(), file.field_bytes, file.rows, count, file.coefficients.len, bytes.len });
        try stdout.interface.flush();
    } else if (std.mem.eql(u8, command, "check") and args.len == 4) {
        const expected = try cwd.readFileAlloc(io, args[3], gpa, .unlimited);
        defer gpa.free(expected);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try reader.writeJson(gpa, bytes, &out.writer);
        if (std.mem.indexOfDiff(u8, out.written(), expected)) |offset| {
            std.debug.print("constraints-bin: {s} differs from {s} at byte {d}\n", .{ args[2], args[3], offset });
            std.process.exit(1);
        }
    } else usage();
}
