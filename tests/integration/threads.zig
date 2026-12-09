//! `--threads N` through the built executable: every thread count from 1 to 12, and 1 and 12 again, writes the
//! same `.r1cs`, `.sym`, `--json`, substitution log, `<stem>_js/` and `<stem>_cpp/` bytes and console lines as a
//! run without the flag. The large circuit crosses every parallel threshold (elaboration's 2^16 rows and terms,
//! O2's 10000 rows and the encoders' 10000 rows, symbols and log entries); the small one stays under them all.
const std = @import("std");
const build_options = @import("build_options");

const testing = std.testing;

/// 6000 components: 36000 raw rows, 18000 after O1 and 12000 after O2, 48001 symbols, 24000 O2 substitutions.
const large =
    \\pragma circom 2.0.0;
    \\template Mul() {
    \\    signal input x;
    \\    signal input y;
    \\    signal output z;
    \\    signal t;
    \\    t <== x * y;
    \\    z <== t + x + 1;
    \\}
    \\template Big(n) {
    \\    signal input a[n];
    \\    signal input b[n];
    \\    signal output c[n];
    \\    signal e[n];
    \\    component m[n];
    \\    for (var i = 0; i < n; i++) {
    \\        e[i] <== b[i];
    \\        m[i] = Mul();
    \\        m[i].x <== a[i];
    \\        m[i].y <== e[i];
    \\        c[i] <== m[i].z * a[i];
    \\    }
    \\}
    \\component main {public [a]} = Big(6000);
    \\
;

const small =
    \\pragma circom 2.1.5;
    \\bus Point() {
    \\    signal x;
    \\    signal y;
    \\}
    \\template Scale(k) {
    \\    input Point() p;
    \\    output Point() q;
    \\    q.x <== p.x * k;
    \\    q.y <== p.y * p.x;
    \\}
    \\template Main(n) {
    \\    input Point() p[n];
    \\    output Point() q[n];
    \\    signal output sum;
    \\    var acc = 0;
    \\    for (var i = 0; i < n; i++) {
    \\        q[i] <== Scale(i + 2)(p[i]);
    \\        acc += q[i].y;
    \\    }
    \\    sum <== acc;
    \\}
    \\component main = Main(4);
    \\
;

const Case = struct { source: []const u8, flags: []const []const u8 };

const cases = [_]Case{
    .{ .source = large, .flags = &.{ "--r1cs", "--sym", "--json", "--wasm", "--c" } },
    .{ .source = large, .flags = &.{ "--O2", "--r1cs", "--sym", "--json", "--simplification_substitution" } },
    .{ .source = small, .flags = &.{ "--O2", "--r1cs", "--sym", "--json", "--simplification_substitution", "--wasm", "--c" } },
};

/// The thread counts run after the run without the flag: 1 to 12, then 1 and 12 again.
const counts = [_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "1", "12" };

const File = struct { path: []const u8, bytes: []const u8 };
const Run = struct { stdout: []const u8, stderr: []const u8, files: []const File };

/// Runs the executable on `source` in a fresh directory, writing to `o`, and returns its console and files.
fn compile(arena: std.mem.Allocator, exe: []const u8, source: []const u8, flags: []const []const u8, threads: ?[]const u8) !Run {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.circom", .data = source });
    try tmp.dir.createDirPath(testing.io, "o");
    const extra: []const []const u8 = if (threads) |count| &.{ "--threads", count } else &.{};
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{ exe, "c.circom", "-o", "o" }, flags, extra });
    const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    var files: std.ArrayList(File) = .empty;
    var out = try tmp.dir.openDir(testing.io, "o", .{ .iterate = true });
    defer out.close(testing.io);
    var walker = try out.walk(arena);
    defer walker.deinit();
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind == .directory) continue;
        try files.append(arena, .{ .path = try arena.dupe(u8, entry.path), .bytes = try out.readFileAlloc(testing.io, entry.path, arena, .limited(1 << 28)) });
    }
    std.mem.sort(File, files.items, {}, struct {
        fn less(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    return .{ .stdout = result.stdout, .stderr = result.stderr, .files = files.items };
}

test "every --threads count writes the same artifacts and console lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
    for (cases) |case| {
        const expected = try compile(arena, exe, case.source, case.flags, null);
        try testing.expect(expected.files.len >= 3);
        for (counts) |count| {
            const run = try compile(arena, exe, case.source, case.flags, count);
            errdefer std.debug.print("--threads {s} {any} differs from the run without it\n", .{ count, case.flags });
            try testing.expectEqualStrings(expected.stdout, run.stdout);
            try testing.expectEqualStrings(expected.stderr, run.stderr);
            try testing.expectEqual(expected.files.len, run.files.len);
            for (expected.files, run.files) |want, got| {
                try testing.expectEqualStrings(want.path, got.path);
                try testing.expect(std.mem.eql(u8, want.bytes, got.bytes));
            }
        }
    }
}

test "--threads takes a whole number from 1" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.circom", .data = small });
    for ([_][]const u8{ "0", "x", "" }) |count| {
        const given = try std.fmt.allocPrint(arena, "--threads={s}", .{count});
        const result = try std.process.run(arena, testing.io, .{ .argv = &.{ exe, "c.circom", "--r1cs", given }, .cwd = .{ .dir = tmp.dir } });
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        try testing.expectEqualStrings("", result.stdout);
        const message = try std.fmt.allocPrint(arena, "okcircom: error[InvalidArgument]: --threads takes a whole number from 1: {s}\n\x1b[31mprevious errors were found\x1b[0m\n", .{count});
        try testing.expectEqualStrings(message, result.stderr);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "c.r1cs", .{}));
    }
}
