//! B36a prime-dependent diagnostics through the built executable. `tests/corpus/primes/diagnostics/goldens.json`
//! holds the pinned reference's exit code, stdout, stderr and created files for each case of `cases.json`: every
//! circuit of `cases/<dir>` whose reports, assertions, constant folding or sizes depend on the prime, run at each
//! of the eight primes as `<dir>/<prime>` (`tools/reference/diagnostics_capture.zig`, the case directory's
//! canonical path written `{root}`). Every case must match byte for byte, except a case naming a `gap`, which
//! must still differ; stderr may match any text the capture saw (`variants`).
const std = @import("std");
const build_options = @import("build_options");
const parallel = @import("parallel.zig");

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

const primes = [_][]const u8{ "bn128", "bls12377", "bls12381", "goldilocks", "grumpkin", "pallas", "secq256r1", "vesta" };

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

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

test "prime-dependent diagnostics match the reference's goldens at every prime" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, @embedFile("../corpus/primes/diagnostics/goldens.json"), .{});
    try testing.expectEqualStrings("circom compiler 2.2.3", goldens.version);
    const exe = try Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
    var cases = try Dir.cwd().openDir(testing.io, "tests/corpus/primes/diagnostics/cases", .{});
    defer cases.close(testing.io);
    const outcomes = try arena.alloc(anyerror!Outcome, goldens.cases.len);
    const run: Run = .{ .arena = arena, .exe = exe, .cases = cases, .goldens = goldens.cases, .outcomes = outcomes };
    parallel.forEach(outcomes.len, &run, Run.one);
    var totals = struct { exact: u32 = 0, gaps: u32 = 0, failures: u32 = 0, differing: u32 = 0 }{};
    var previous: ?Captured = null;
    var circuit_differs = false;
    for (goldens.cases, outcomes, 0..) |case, outcome, index| {
        const slash = std.mem.indexOfScalar(u8, case.name, '/') orelse return error.InvalidGoldens;
        const prime = case.name[slash + 1 ..];
        // Cases come in runs of eight, one per prime in `primes` order; count the circuits whose console differs.
        if (!std.mem.eql(u8, prime, primes[index % primes.len])) return error.InvalidGoldens;
        if (previous) |before| if (index % primes.len != 0 and (before.exit != case.exit or !std.mem.eql(u8, before.stdout, case.stdout) or !std.mem.eql(u8, before.stderr, case.stderr))) {
            circuit_differs = true;
        };
        if (index % primes.len == primes.len - 1) {
            if (circuit_differs) totals.differing += 1;
            circuit_differs = false;
        }
        previous = case;
        switch (outcome catch |err| {
            std.debug.print("{s}: {t}\n", .{ case.name, err });
            return err;
        }) {
            .exact => totals.exact += 1,
            .gap => totals.gaps += 1,
            .failure => |why| {
                totals.failures += 1;
                std.debug.print("{s}", .{why});
            },
        }
    }
    errdefer std.debug.print("prime diagnostics: exact={d} gaps={d} failures={d} circuits_differing_by_prime={d}\n", .{ totals.exact, totals.gaps, totals.failures, totals.differing });
    try testing.expectEqual(@as(u32, 0), totals.failures);
    try testing.expectEqual(goldens.cases.len / primes.len, totals.differing);
}

const Outcome = union(enum) { exact, gap, failure: []const u8 };

/// The cases of the goldens, run on `parallel.forEach`'s threads.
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

/// Runs `case` in a copy of `cases/<dir>` and compares it with the golden; a failure carries its report.
fn runCase(arena: std.mem.Allocator, exe: []const u8, cases: Dir, case: Captured) !Outcome {
    const slash = std.mem.indexOfScalar(u8, case.name, '/') orelse return error.InvalidGoldens;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var source = try cases.openDir(testing.io, case.name[0..slash], .{ .iterate = true });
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
    const same = exit == case.exit and std.mem.eql(u8, stdout, case.stdout) and same_stderr and
        files.items.len == case.files.len and for (files.items, case.files) |a, b|
    {
        if (!std.mem.eql(u8, a, b)) break false;
    } else true;
    if (same and case.gap.len == 0) return .exact;
    if (!same and case.gap.len > 0) return .gap;
    return .{ .failure = try std.fmt.allocPrint(arena, "{s}{s}: exit {d} (reference {d})\nstdout:\n{s}\nreference stdout:\n{s}\nstderr:\n{s}\nreference stderr:\n{s}\n", .{ case.name, if (same) " matches; remove its gap" else "", exit, case.exit, stdout, case.stdout, stderr, case.stderr }) };
}
