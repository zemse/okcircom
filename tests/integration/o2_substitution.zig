//! `okcircom o2-substitution` through the built executable: the substitution logs of a run at O1 and O2 pack and
//! unpack to the same lines, the unpacked log packs to the same bytes, and bad arguments, logs and files fail with
//! exit 1, leaving any file at the output path as it was. `--okcircomsub` writes the bytes `--from-circom` packs
//! from the run's `--simplification_substitution` log, at every level and thread count, with or without the log.
const std = @import("std");
const build_options = @import("build_options");

const testing = std.testing;

const source = "pragma circom 2.0.0;\ntemplate T() {\n  signal input a; signal input b; signal input c; signal output out;\n" ++
    "  signal d; signal e; signal f;\n  d <== a + b; e <== d * 3 + c - 7; f <== e - 2 * a;\n  out <== f * e + d;\n}\ncomponent main = T();\n";

/// A log as Circom 2.2.3 writes it: one key twice, an empty entry, a zero coefficient.
const circom_log = "{\n\"224\" : {},\n\"4\" : {\"0\":\"0\",\"2\":\"1\",\"3\":\"1\"},\n\"224\" : {},\n" ++
    "\"6\" : {\"0\":\"21888242871839275222246405745257275088548364400416034343698204186575808495610\",\"4\":\"3\"}\n}";

const written = "\x1b[32mWritten successfully:\x1b[0m ";

fn run(arena: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8) !std.process.RunResult {
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
    return std.process.run(arena, testing.io, .{ .argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, argv }), .cwd = .{ .dir = dir } });
}

fn expectExit(result: std.process.RunResult, code: u8) !void {
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
}

/// The lines of `log` without their separators, sorted.
fn lines(arena: std.mem.Allocator, log: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, log, '\n');
    while (split.next()) |line| try list.append(arena, std.mem.trimEnd(u8, line, ","));
    std.sort.pdq([]const u8, list.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.less);
    return list.items;
}

/// Packs `name`, unpacks it, and checks the lines and that the unpacked log packs to the same bytes.
fn roundTrip(arena: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) !void {
    const packed_result = try run(arena, dir, &.{ "o2-substitution", "--from-circom", name, "s.okcircomsub" });
    try expectExit(packed_result, 0);
    try testing.expectEqualStrings(written ++ "s.okcircomsub\n", packed_result.stdout);
    try expectExit(try run(arena, dir, &.{ "o2-substitution", "--to-circom", "s.okcircomsub", "back.json" }), 0);
    const log = try dir.readFileAlloc(testing.io, name, arena, .unlimited);
    const back = try dir.readFileAlloc(testing.io, "back.json", arena, .unlimited);
    const expected = try lines(arena, log);
    const actual = try lines(arena, back);
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| try testing.expectEqualStrings(left, right);
    try expectExit(try run(arena, dir, &.{ "o2-substitution", "--from-circom", "back.json", "again.okcircomsub" }), 0);
    try testing.expectEqualSlices(u8, try dir.readFileAlloc(testing.io, "s.okcircomsub", arena, .unlimited), try dir.readFileAlloc(testing.io, "again.okcircomsub", arena, .unlimited));
}

test "o2-substitution round trips the logs of a run and a Circom log" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.circom", .data = source });
    for ([_][]const u8{ "--O2", "--O1" }) |level| {
        try expectExit(try run(arena, tmp.dir, &.{ "c.circom", level, "--simplification_substitution" }), 0);
        try roundTrip(arena, tmp.dir, "c_substitutions.json");
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "circom.json", .data = circom_log });
    try roundTrip(arena, tmp.dir, "circom.json");
    try testing.expectEqualStrings("{\n\"4\" : {\"0\":\"0\",\"2\":\"1\",\"3\":\"1\"},\n\"6\" : {\"0\":\"21888242871839275222246405745257275088548364400416034343698204186575808495610\",\"4\":\"3\"},\n\"224\" : {},\n\"224\" : {}\n}", try tmp.dir.readFileAlloc(testing.io, "back.json", arena, .unlimited));
}

test "o2-substitution fails with exit 1 and leaves the output path alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "circom.json", .data = circom_log });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.json", .data = "{\n\"4\" : {\"0\":\"0\"},\n\"5\" : {\"1\":2}\n}" });
    try expectExit(try run(arena, tmp.dir, &.{ "o2-substitution", "--from-circom", "circom.json", "good.okcircomsub" }), 0);
    const good = try tmp.dir.readFileAlloc(testing.io, "good.okcircomsub", arena, .unlimited);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "short.okcircomsub", .data = good[0 .. good.len - 3] });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out", .data = "kept" });
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "o2-substitution", "circom.json", "out" }, "okcircom: error[InvalidArgument]: o2-substitution give exactly one of --from-circom and --to-circom\n\nFor more information try " },
        .{ &.{ "o2-substitution", "--from-circom", "--to-circom", "circom.json", "out" }, "okcircom: error[InvalidArgument]: o2-substitution give exactly one of --from-circom and --to-circom\n" },
        .{ &.{ "o2-substitution", "--from-circom", "circom.json" }, "okcircom: error[InvalidArgument]: o2-substitution give two paths, the input then the output\n" },
        .{ &.{ "o2-substitution", "--from-circom", "missing.json", "out" }, "okcircom: error[FileNotFound]: cannot read: missing.json\n" },
        .{ &.{ "o2-substitution", "--from-circom", "bad.json", "out" }, "okcircom: error[InvalidLog]: line 3, column 12: expected `\"`: bad.json\n" },
        .{ &.{ "o2-substitution", "--to-circom", "circom.json", "out" }, "okcircom: error[InvalidFormat]: not a .okcircomsub file: circom.json\n" },
        .{ &.{ "o2-substitution", "--to-circom", "short.okcircomsub", "out" }, "okcircom: error[InvalidFormat]: truncated: short.okcircomsub\n" },
    };
    for (cases) |case| {
        const argv, const stderr = case;
        const result = try run(arena, tmp.dir, argv);
        try expectExit(result, 1);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expect(std.mem.startsWith(u8, result.stderr, stderr));
        try testing.expectEqualStrings("kept", try tmp.dir.readFileAlloc(testing.io, "out", arena, .unlimited));
    }
    const help = try run(arena, tmp.dir, &.{ "o2-substitution", "--help" });
    try expectExit(help, 0);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "--from-circom <IN.json> <OUT.okcircomsub>") != null);
}

const okay = "\x1b[32mEverything went okay\x1b[0m\n";

/// `log` with its entries in signal order, a repeated signal's by line text: the log `--to-circom` writes.
fn sorted(arena: std.mem.Allocator, log: []const u8) ![]const u8 {
    const body = log["{\n".len .. log.len - "}".len];
    var entries: std.ArrayList([]const u8) = .empty;
    if (body.len > 0) {
        var split = std.mem.splitSequence(u8, body[0 .. body.len - "\n".len], ",\n");
        while (split.next()) |entry| try entries.append(arena, entry);
    }
    std.sort.pdq([]const u8, entries.items, {}, struct {
        fn key(entry: []const u8) u64 {
            return std.fmt.parseInt(u64, entry[1..std.mem.indexOfScalarPos(u8, entry, 1, '"').?], 10) catch unreachable;
        }
        fn less(_: void, left: []const u8, right: []const u8) bool {
            if (key(left) != key(right)) return key(left) < key(right);
            return std.mem.order(u8, left, right) == .lt;
        }
    }.less);
    const joined = try std.mem.join(arena, ",\n", entries.items);
    return std.mem.concat(arena, u8, &.{ "{\n", joined, if (entries.items.len == 0) "}" else "\n}" });
}

/// Runs `argv` in `dir` with `--simplification_substitution --okcircomsub -o out`, then alone and at
/// `--threads 1`, and checks `out/<stem>.okcircomsub` each time against `--from-circom` on the log.
fn expectPacked(arena: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8, stem: []const u8) !void {
    const log_path = try std.mem.concat(arena, u8, &.{ "out/", stem, "_substitutions.json" });
    const bin_path = try std.mem.concat(arena, u8, &.{ "out/", stem, ".okcircomsub" });
    try dir.deleteTree(testing.io, "out");
    try dir.createDirPath(testing.io, "out");
    const both = try run(arena, dir, try std.mem.concat(arena, []const u8, &.{ argv, &.{ "--simplification_substitution", "--okcircomsub", "-o", "out" } }));
    try expectExit(both, 0);
    // Circom's lines first, the extension's last.
    try testing.expect(std.mem.indexOf(u8, both.stdout, written ++ "out/") == std.mem.indexOf(u8, both.stdout, try std.mem.concat(arena, u8, &.{ written, log_path })));
    try testing.expect(std.mem.endsWith(u8, both.stdout, try std.mem.concat(arena, u8, &.{ written, bin_path, "\n", okay })));
    const log = try dir.readFileAlloc(testing.io, log_path, arena, .unlimited);
    const bin = try dir.readFileAlloc(testing.io, bin_path, arena, .unlimited);
    try expectExit(try run(arena, dir, &.{ "o2-substitution", "--from-circom", log_path, "packed.okcircomsub" }), 0);
    try testing.expectEqualSlices(u8, try dir.readFileAlloc(testing.io, "packed.okcircomsub", arena, .unlimited), bin);
    try expectExit(try run(arena, dir, &.{ "o2-substitution", "--to-circom", bin_path, "back.json" }), 0);
    try testing.expectEqualStrings(try sorted(arena, log), try dir.readFileAlloc(testing.io, "back.json", arena, .unlimited));
    for ([_][]const []const u8{ &.{}, &.{ "--threads", "1" } }) |threads| {
        try dir.deleteTree(testing.io, "out");
        try dir.createDirPath(testing.io, "out");
        try expectExit(try run(arena, dir, try std.mem.concat(arena, []const u8, &.{ argv, threads, &.{ "--okcircomsub", "-o", "out" } })), 0);
        try testing.expectEqualSlices(u8, bin, try dir.readFileAlloc(testing.io, bin_path, arena, .unlimited));
        try testing.expectError(error.FileNotFound, dir.access(testing.io, log_path, .{}));
    }
}

test "--okcircomsub writes the packed substitution log at every level" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.circom", .data = source });
    for ([_][]const []const u8{ &.{"--O0"}, &.{"--O1"}, &.{"--O2"}, &.{ "--O2", "--prime", "goldilocks" }, &.{ "--O1", "--r1cs", "--json-bin" } }) |level| {
        try expectPacked(arena, tmp.dir, try std.mem.concat(arena, []const u8, &.{ &.{"c.circom"}, level }), "c");
    }
    try tmp.dir.deleteTree(testing.io, "out");
    try tmp.dir.createDirPath(testing.io, "out");
    const both = try run(arena, tmp.dir, &.{ "c.circom", "--O2", "--r1cs", "--json-bin", "--okcircomsub", "-o", "out" });
    try expectExit(both, 0);
    try testing.expect(std.mem.endsWith(u8, both.stdout, written ++ "out/c_constraints.bin\n" ++ written ++ "out/c.okcircomsub\n" ++ okay));
}

test "--okcircomsub matches the log on an O2 corpus case" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Goldens = struct { cases: []const struct { id: []const u8, files: []const struct { path: []const u8, bytes: []const u8 } } };
    const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, try std.Io.Dir.cwd().readFileAlloc(testing.io, "tests/corpus/o2/goldens.json", arena, .unlimited), .{ .ignore_unknown_fields = true });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (goldens.cases) |case| {
        // The largest log of the corpus.
        if (!std.mem.eql(u8, case.id, "inline/cluster420_old")) continue;
        for (case.files) |file| try tmp.dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
        try expectPacked(arena, tmp.dir, &.{ "c.circom", "--O2", "--use_old_simplification_heuristics" }, "c");
        try expectPacked(arena, tmp.dir, &.{ "c.circom", "--O2" }, "c");
        try expectPacked(arena, tmp.dir, &.{ "c.circom", "--O1" }, "c");
        return;
    }
    return error.TestUnexpectedResult;
}

test "--okcircomsub matches the log on circomlib wrappers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const library = std.Io.Dir.cwd().realPathFileAlloc(testing.io, build_options.circomlib, arena) catch {
        std.debug.print("--okcircomsub circomlib cases skipped: no clone at {s} (pass -Dcircomlib=PATH)\n", .{build_options.circomlib});
        return error.SkipZigTest;
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "aliascheck_o1", "escalarmulany_o1", "babyjub_pbk_o1", "poseidon_3_o1" }) |fixture| {
        const main = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, try std.mem.concat(arena, u8, &.{ "tests/corpus/real/circomlib/fixtures/", fixture, "/sources/main.circom" }), arena);
        for ([_][]const u8{ "--O1", "--O2" }) |level| try expectPacked(arena, tmp.dir, &.{ main, "-l", library, level }, "main");
    }
}
