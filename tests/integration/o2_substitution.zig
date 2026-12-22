//! `okcircom o2-substitution` through the built executable: the substitution logs of a run at O1 and O2 pack and
//! unpack to the same lines, the unpacked log packs to the same bytes, and bad arguments, logs and files fail with
//! exit 1, leaving any file at the output path as it was.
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
