//! B41 diagnostics parity through the built executable. `tests/corpus/diagnostics/goldens.json` holds the pinned
//! reference's exit code, stdout, stderr and created files for each case of `cases.json`, run in a copy of
//! `cases/<name>` (captured by `tools/reference/diagnostics_capture.zig`), with the case directory's canonical
//! path written `{root}`. Every case must match byte for byte, except a case naming a `gap`, which must still
//! differ so the list stays current. Where circom orders reports by hash map iteration, stderr may match any
//! of the texts the capture saw (`variants`). A goldens file giving two cases one name fails before any case
//! runs; the primes diagnostics goldens (`tests/integration/primes.zig`) are checked here too. In a build without
//! circom's parser tables (COMPATIBILITY.md section 9), a case the reference rejects with a parse error need not
//! match its text: okcircom must still exit as the reference did, print its stdout, report an error and write
//! no file (`parse_only`).
const std = @import("std");
const build_options = @import("build_options");
const parallel = @import("parallel");

const testing = std.testing;
const Dir = std.Io.Dir;

const Captured = struct {
    name: []const u8,
    args: []const []const u8,
    gap: []const u8,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8,
    variants: []const []const u8 = &.{},
    files: []const []const u8,
};
const Goldens = struct { binary_sha256: []const u8, version: []const u8, cases: []const Captured };

fn sortedFiles(arena: std.mem.Allocator, dir: Dir) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind == .directory) continue;
        try list.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return list.items;
}

/// Fails, naming `path` and the name, when two cases of `bytes` have one name.
fn uniqueNames(arena: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const Named = struct { cases: []const struct { name: []const u8 } };
    const goldens = try std.json.parseFromSliceLeaky(Named, arena, bytes, .{ .ignore_unknown_fields = true });
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (goldens.cases) |case| if (try seen.fetchPut(arena, case.name, {}) != null) {
        std.debug.print("{s}: two cases have the name {s}\n", .{ path, case.name });
        return error.DuplicateCaseName;
    };
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

test "diagnostics match the reference's goldens through the executable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = @embedFile("../corpus/diagnostics/goldens.json");
    try uniqueNames(arena, "tests/corpus/diagnostics/goldens.json", bytes);
    const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, bytes, .{});
    try testing.expectEqualStrings("circom compiler 2.2.3", goldens.version);
    const exe = try Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
    var cases = try Dir.cwd().openDir(testing.io, "tests/corpus/diagnostics/cases", .{});
    defer cases.close(testing.io);
    const outcomes = try arena.alloc(anyerror!Outcome, goldens.cases.len);
    const run: Run = .{ .arena = arena, .exe = exe, .cases = cases, .goldens = goldens.cases, .outcomes = outcomes };
    parallel.forEach(outcomes.len, &run, Run.one);
    var totals = struct { exact: u32 = 0, gaps: u32 = 0, parse_only: u32 = 0, failures: u32 = 0 }{};
    for (goldens.cases, outcomes) |case, outcome| switch (outcome catch |err| {
        std.debug.print("{s}: {t}\n", .{ case.name, err });
        return err;
    }) {
        .exact => totals.exact += 1,
        .gap => totals.gaps += 1,
        .parse_only => totals.parse_only += 1,
        .failure => |why| {
            totals.failures += 1;
            std.debug.print("{s}", .{why});
        },
    };
    errdefer std.debug.print("diagnostics: exact={d} gaps={d} parse_only={d} failures={d}\n", .{ totals.exact, totals.gaps, totals.parse_only, totals.failures });
    try testing.expectEqual(@as(u32, 0), totals.failures);
}

const Outcome = union(enum) { exact, gap, parse_only, failure: []const u8 };

const trailer = "\x1b[31mprevious errors were found\x1b[0m\n";

/// Whether the reference's `stderr` holds one of circom's parser reports (`P1xxx`), whose text a build without
/// the parser tables does not reproduce.
fn parseError(stderr: []const u8) bool {
    return std.mem.indexOf(u8, stderr, "error[P1") != null;
}

/// The contract a parse error keeps without the parser tables: the reference's exit code and stdout, an error
/// report ending with circom's trailer, and only the files the reference left.
fn rejectsLikeReference(exit: u8, stdout: []const u8, stderr: []const u8, reference_exit: u8, reference_stdout: []const u8) bool {
    return exit == reference_exit and reference_exit != 0 and std.mem.eql(u8, stdout, reference_stdout) and
        std.mem.indexOf(u8, stderr, "error[") != null and std.mem.endsWith(u8, stderr, trailer);
}

/// The cases of one goldens file, run on `parallel.forEach`'s threads.
const Run = struct {
    arena: std.mem.Allocator,
    exe: []const u8,
    cases: Dir,
    goldens: []const Captured,
    outcomes: []anyerror!Outcome,

    fn one(run: *const Run, index: usize) void {
        run.outcomes[index] = runCase(run.arena, run.exe, run.cases, run.goldens[index]);
    }
};

/// Runs `case` in a copy of `cases/<name>` and compares it with the golden; a failure carries its report.
fn runCase(arena: std.mem.Allocator, exe: []const u8, cases: Dir, case: Captured) !Outcome {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var source = try cases.openDir(testing.io, case.name, .{ .iterate = true });
    defer source.close(testing.io);
    const sources = try sortedFiles(arena, source);
    for (sources) |path| {
        if (std.fs.path.dirname(path)) |parent| try tmp.dir.createDirPath(testing.io, parent);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = try source.readFileAlloc(testing.io, path, arena, .limited(1 << 24)) });
    }
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, case.args });
    const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
    const exit: u8 = switch (result.term) {
        .exited => |code| code,
        else => 255,
    };
    var files: std.ArrayList([]const u8) = .empty;
    for (try sortedFiles(arena, tmp.dir)) |path| if (!contains(sources, path)) try files.append(arena, path);
    const stdout = try std.mem.replaceOwned(u8, arena, result.stdout, root, "{root}");
    const stderr = try std.mem.replaceOwned(u8, arena, result.stderr, root, "{root}");
    const same_stderr = std.mem.eql(u8, stderr, case.stderr) or for (case.variants) |variant| {
        if (std.mem.eql(u8, stderr, variant)) break true;
    } else false;
    const same_files = files.items.len == case.files.len and for (files.items, case.files) |a, b| {
        if (!std.mem.eql(u8, a, b)) break false;
    } else true;
    const same = exit == case.exit and std.mem.eql(u8, stdout, case.stdout) and same_stderr and same_files;
    if (same and case.gap.len == 0) return .exact;
    if (!build_options.parser_tables and case.gap.len == 0 and parseError(case.stderr) and same_files and files.items.len == 0 and
        rejectsLikeReference(exit, stdout, stderr, case.exit, case.stdout)) return .parse_only;
    if (!same and case.gap.len > 0) return .gap;
    return .{ .failure = try std.fmt.allocPrint(arena, "{s}{s}: exit {d} (reference {d})\nstdout:\n{s}\nreference stdout:\n{s}\nstderr:\n{s}\nreference stderr:\n{s}\n", .{ case.name, if (same) " matches; remove its gap" else "", exit, case.exit, stdout, case.stdout, stderr, case.stderr }) };
}

test "the primes diagnostics goldens give each case one name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try uniqueNames(arena_state.allocator(), "tests/corpus/primes/diagnostics/goldens.json", @embedFile("../corpus/primes/diagnostics/goldens.json"));
}
