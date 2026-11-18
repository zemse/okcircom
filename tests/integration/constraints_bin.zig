//! `--json-bin` through the built executable: `<stem>_constraints.bin` reads back as the `--json` file of the same
//! run at O0, O1 and O2 and at a narrow prime, its `Written successfully:` line follows Circom's, and `--json-bin`
//! alone writes it without the `.json` file. `zig build constraints-bin-gate` covers every `--json` golden case.
const std = @import("std");
const reader = @import("output").constraints_bin.reader;
const build_options = @import("build_options");

const testing = std.testing;

const source = "pragma circom 2.0.0;\ntemplate T() {\n  signal input a; signal input b; signal output c; signal d; signal e;\n" ++
    "  c <== a * b * 21888242871839275222246405745257275088548364400416034343698204186575808495616 + b * 12345678901234567890123456789012345678901234567890 - 5;\n" ++
    "  d <== -a * 10944121435919637611123202872628637544274182200208017171849102093287904247808;\n  e <== d * d - 7 * a + c;\n}\ncomponent main {public [b]} = T();\n";

const written = "\x1b[32mWritten successfully:\x1b[0m ";
const okay = "\x1b[32mEverything went okay\x1b[0m\n";

fn run(arena: std.mem.Allocator, dir: std.Io.Dir, extra: []const []const u8) !std.process.RunResult {
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{ exe, "c.circom", "-o", "o" }, extra });
    const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    return result;
}

test "--json-bin reads back as the --json file of the same run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.circom", .data = source });
    try tmp.dir.createDirPath(testing.io, "o");
    for ([_][]const []const u8{ &.{"--O0"}, &.{"--O1"}, &.{"--O2"}, &.{ "--O2", "--prime", "goldilocks" }, &.{ "--O1", "--prime", "secq256r1" } }) |level| {
        const result = try run(arena, tmp.dir, try std.mem.concat(arena, []const u8, &.{ level, &.{ "--json-bin", "--r1cs", "--json" } }));
        try testing.expect(std.mem.endsWith(u8, result.stdout, "\x1b[32mConstraints written in:\x1b[0m o/c_constraints.json\n" ++ written ++ "o/c_constraints.bin\n" ++ okay));
        const json = try tmp.dir.readFileAlloc(testing.io, "o/c_constraints.json", arena, .unlimited);
        const bin = try tmp.dir.readFileAlloc(testing.io, "o/c_constraints.bin", arena, .unlimited);
        try testing.expectEqualStrings(reader.magic, bin[0..reader.magic.len]);
        try testing.expect(std.enums.fromInt(reader.Body, bin[reader.header_length - 1]) != null);
        var text: std.Io.Writer.Allocating = .init(arena);
        try reader.writeJson(arena, bin, &text.writer);
        try testing.expectEqualStrings(json, text.written());

        // Alone, it writes the same file and no `.json`.
        try tmp.dir.deleteTree(testing.io, "o");
        try tmp.dir.createDirPath(testing.io, "o");
        const alone = try run(arena, tmp.dir, try std.mem.concat(arena, []const u8, &.{ level, &.{"--json-bin"} }));
        try testing.expectEqualStrings("\x1b[32mtemplate instances\x1b[0m: 1\n" ++ written ++ "o/c_constraints.bin\n" ++ okay, alone.stdout);
        try testing.expectEqualSlices(u8, bin, try tmp.dir.readFileAlloc(testing.io, "o/c_constraints.bin", arena, .unlimited));
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "o/c_constraints.json", .{}));
    }
}
