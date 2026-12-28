//! B35 console parity through the built executable. `tests/corpus/cli/goldens.json` holds the pinned
//! reference's exit code, stdout, stderr and created files for each case of `cases.json` (captured by
//! `tools/reference/cli_capture.zig`, invoked as `okcircom`); every capture of the foundation, mixed and
//! adversarial corpora holds its own. Exact cases must match byte for byte; `help` is the reference help
//! followed by the okcircom extensions; `version` is the reference's version line with ` (okcircom <version>)`
//! before its newline; `unsupported` fails naming the owning bucket and writes nothing. A case's
//! `setup` (directories, then files) is staged after the fixture, and a setup file left in place must keep its
//! bytes, except one the case `replaces`, whose bytes must have the SHA-256 the reference left (`after`). A
//! `listed` case differs from the reference for its `reason`: it must fail with Circom's trailer and still differ,
//! so it fails once it matches. Where the reference panics (exit 101), okcircom's refusal must also print its
//! stdout, create its files and start its stderr with what the reference printed before the panic, unless the
//! case is `improved` (okcircom compiles what the reference panics on): it must then succeed, start its stdout
//! and stderr with what the reference printed before the panic and create its files among others, or, asking for
//! code okcircom does not generate there yet (`codegen_gaps`), fail naming B39 or B40. A stderr may
//! also match one of the case's `variants`, the other texts the reference printed over the capture's runs.
//! Reference rejections must give the same exit code, stdout and stderr too (B41), except the cases in
//! `report_gaps`, which must still differ. In a build without circom's parser tables (COMPATIBILITY.md section
//! 9), a case the reference rejects with a parse error need not match its stderr: okcircom must still exit as
//! the reference did, print its stdout, report an error and leave only the files the reference left.
const std = @import("std");
const core = @import("circom");
const manifest = @import("manifest");
const build_options = @import("build_options");
const parallel = @import("parallel");

const testing = std.testing;
const Dir = std.Io.Dir;

const trailer = "\x1b[31mprevious errors were found\x1b[0m\n";

const File = struct { path: []const u8, bytes: []const u8 };
const Fixture = struct { files: []const File, directories: []const []const u8 };
const Captured = struct {
    args: []const []const u8,
    expect: enum { exact, help, rejected, unsupported, listed, version },
    bucket: []const u8,
    setup: ?Fixture = null,
    reason: ?[]const u8 = null,
    replaces: ?[]const []const u8 = null,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8,
    variants: []const []const u8 = &.{},
    files: []const []const u8,
    after: ?[]const struct { path: []const u8, sha256: []const u8 } = null,
};
const Goldens = struct { binary_sha256: []const u8, version: []const u8, fixture: Fixture, cases: []const Captured };

fn executable(arena: std.mem.Allocator) ![]const u8 {
    return Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
}

/// The files under `dir` that `fixture` did not create, sorted.
fn created(arena: std.mem.Allocator, dir: Dir, fixture: Fixture) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind == .directory) continue;
        const known = for (fixture.files) |file| {
            if (std.mem.eql(u8, file.path, entry.path)) break true;
        } else false;
        if (!known) try list.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return list.items;
}

/// Whether every setup file still in `dir` holds the bytes the setup wrote, and each the case replaces the
/// bytes the reference left.
fn setupKept(arena: std.mem.Allocator, dir: Dir, setup: Fixture, case: Captured) !bool {
    for (case.after orelse &.{}) |after| {
        const bytes = dir.readFileAlloc(testing.io, after.path, arena, .limited(1 << 30)) catch return false;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), after.sha256)) return false;
    }
    files: for (setup.files) |file| {
        for (case.replaces orelse &.{}) |path| if (std.mem.eql(u8, path, file.path)) continue :files;
        const stat = dir.statFile(testing.io, file.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        if (stat.kind != .file) continue;
        const bytes = try dir.readFileAlloc(testing.io, file.path, arena, .limited(1 << 20));
        if (!std.mem.eql(u8, bytes, file.bytes)) return false;
    }
    return true;
}

/// Whether every path of `wanted` is in `files`.
fn contains(files: []const []const u8, wanted: []const []const u8) bool {
    for (wanted) |path| {
        for (files) |file| {
            if (std.mem.eql(u8, file, path)) break;
        } else return false;
    }
    return true;
}

/// Sources of listed cases where the reference panics (exit 101) and okcircom compiles instead (COMPATIBILITY.md
/// section 9): sugar left in a branch without braces, a function length read from a loop variable, `_` in a
/// function, a tag read constraint generation does not evaluate, an inline array whose first element is folded
/// to one cell, and an inline array of bus arrays of no elements.
const improved = [_][]const u8{
    "rp0001_bare_return_array.circom",
    "rp0002_bare_switch_template.circom",
    "rp0003_bare_return_call_while.circom",
    "rp0004_loop_length_function.circom",
    "rp0005_tag_known_false_arm.circom",
    "rp0006_tag_unknown_arm.circom",
    "rp0007_tag_own_signal_unknown_arm.circom",
    "rp0008_tag_unreached_while.circom",
    "rp0011_underscore_function_r1cs.circom",
    "rp0012_underscore_function_unevaluated_arm.circom",
    "rf01_inspect_tag_known_false_arm.circom",
    "rf02_inspect_tag_unknown_arm_t3002.circom",
    "rf03_inspect_loop_length_function.circom",
    "rf04_inspect_underscore_function.circom",
    "rf05_inspect_underscore_function_unevaluated_arm.circom",
    "rf06_inspect_bare_return_array.circom",
    "tg01_underscore_call_log_unknown_o1.circom",
    "tg02_underscore_call_assert_unknown_o1.circom",
    "tg03_underscore_call_log_known_o1.circom",
    "tg04_underscore_call_log_in_unknown_if_o1.circom",
    "tg05_underscore_callee_of_logging_call_o1.circom",
    "tb02_arm_bus_field_tag_o1.circom",
    "tb04_arm_component_bus_field_tag_o1.circom",
    "tb05_arm_later_component_bus_field_tag_o1.circom",
    "tb08_arm_tag_named_like_signal_o1.circom",
    "tb10_arm_bus_field_tag_named_like_signal_o1.circom",
    "tb14_tag_named_like_signal_known_and_arm_o1.circom",
    "tb15_arm_component_tag_named_like_signal_o1.circom",
    "tb16_arm_component_bus_field_tag_named_like_signal_o1.circom",
    "tb17_component_tag_named_like_signal_unreached_while_o1.circom",
    "tb18_arm_component_array_tag_named_like_signal_o1.circom",
    "tb19_arm_later_component_bus_field_tag_named_like_signal_o1.circom",
    "ua15_arm_component_output_tag_o1.circom",
    "ua16_arm_own_signal_tag_o1.circom",
    "a0347_folded_switch_in_inline.circom",
    "a0347c_unknown_index_in_inline.circom",
    "al39_inline_array_unknown_index_whole_signal_same_lengths_o1.circom",
    "l2_p19_empty_bus_array.circom",
};

/// Sources of `improved` whose tag read `--wasm`, `--wat` and `--c` do not generate yet: those cases must fail
/// naming B39 or B40, writing nothing.
const codegen_gaps = [_][]const u8{
    "rp0005_tag_known_false_arm.circom",
    "rp0007_tag_own_signal_unknown_arm.circom",
};

/// Whether `case` of an improved source asks for code that `codegen_gaps` does not generate.
fn codegenGap(case: Captured) bool {
    for (codegen_gaps) |source| if (std.mem.eql(u8, case.args[0], source)) {
        for (case.args[1..]) |arg| if (std.mem.eql(u8, arg, "--wasm") or std.mem.eql(u8, arg, "--wat") or std.mem.eql(u8, arg, "--c")) return true;
    };
    return false;
}

fn isImproved(case: Captured) bool {
    if (case.exit != 101 or case.args.len == 0) return false;
    for (improved) |source| if (std.mem.eql(u8, case.args[0], source)) return true;
    return false;
}

fn equalLists(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}

/// Writes a test's totals line beside the test binary, where build.zig's `cat` step prints it to stdout (also on a
/// cached run), and to stderr as well when the check fails: a passing run step that writes to stderr gets a stray
/// `failed command:` line from Zig 0.17.1's build runner.
fn recordTotals(arena: std.mem.Allocator, name: []const u8, line: []const u8, failed: bool) !void {
    if (failed) std.debug.print("{s}", .{line});
    const path = try std.fs.path.join(arena, &.{ try std.process.executableDirPathAlloc(testing.io, arena), name });
    try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = line });
}

test "the command line matches the reference's goldens through the executable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, @embedFile("../corpus/cli/goldens.json"), .{});
    try testing.expectEqualStrings("circom compiler 2.2.3", goldens.version);
    var parse_only: std.atomic.Value(usize) = .init(0);
    const run: Golden = .{ .arena = arena, .exe = try executable(arena), .goldens = goldens, .reports = try arena.alloc(anyerror!?[]const u8, goldens.cases.len), .parse_only = &parse_only };
    parallel.forEach(goldens.cases.len, &run, Golden.one);
    var mismatches: usize = 0;
    for (run.reports) |report| if (try report) |text| {
        mismatches += 1;
        std.debug.print("{s}", .{text});
    };
    try recordTotals(arena, "console-cli.txt", try std.fmt.allocPrint(arena, "console cli: cases={d} parse_only={d} mismatches={d}\n", .{ goldens.cases.len, parse_only.load(.monotonic), mismatches }), mismatches != 0);
    try testing.expectEqual(@as(usize, 0), mismatches);
}

/// `stderr` without the `okcircom: error[...]: cannot ...` line before the trailer; empty, which matches no
/// failure, when that line is missing.
fn withoutReason(arena: std.mem.Allocator, stderr: []const u8) ![]const u8 {
    if (!std.mem.endsWith(u8, stderr, "\n" ++ trailer)) return "";
    const end = stderr.len - trailer.len;
    const start = if (std.mem.lastIndexOfScalar(u8, stderr[0 .. end - 1], '\n')) |newline| newline + 1 else 0;
    const line = stderr[start..end];
    if (!std.mem.startsWith(u8, line, "okcircom: error[") or std.mem.indexOf(u8, line, "]: cannot ") == null) return "";
    return std.mem.concat(arena, u8, &.{ stderr[0..start], trailer });
}

/// The CLI goldens on `parallel.forEach`'s threads, each case's mismatch report (null when it matches) kept at
/// its index.
const Golden = struct {
    arena: std.mem.Allocator,
    exe: []const u8,
    goldens: Goldens,
    reports: []anyerror!?[]const u8,
    /// The parse errors passed by the contract of a build without the parser tables.
    parse_only: *std.atomic.Value(usize),

    fn one(run: *const Golden, index: usize) void {
        run.reports[index] = run.check(run.goldens.cases[index]);
    }

    fn check(run: *const Golden, case: Captured) !?[]const u8 {
        const arena = run.arena;
        const goldens = run.goldens;
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        for (goldens.fixture.files) |file| try tmp.dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
        for (goldens.fixture.directories) |path| try tmp.dir.createDirPath(testing.io, path);
        if (case.setup) |setup| {
            for (setup.directories) |path| try tmp.dir.createDirPath(testing.io, path);
            for (setup.files) |file| {
                if (std.fs.path.dirname(file.path)) |parent| try tmp.dir.createDirPath(testing.io, parent);
                try tmp.dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
            }
        }
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{run.exe}, case.args });
        const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        const exit: u8 = switch (result.term) {
            .exited => |code| code,
            else => 255,
        };
        const files = try created(arena, tmp.dir, goldens.fixture);
        const kept = if (case.setup) |setup| try setupKept(arena, tmp.dir, setup, case) else true;
        // A blocked output's failure is Circom's, plus the line naming the file and the reason.
        const blocked = case.setup != null and case.expect == .exact and case.exit == 1 and (std.mem.eql(u8, case.stderr, trailer) or std.mem.endsWith(u8, case.stderr, "Could not write the output in the given path\x1b[0m\n" ++ trailer));
        const stderr = if (blocked) try withoutReason(arena, result.stderr) else result.stderr;
        const same_stderr = std.mem.eql(u8, stderr, case.stderr) or for (case.variants) |variant| {
            if (std.mem.eql(u8, stderr, variant)) break true;
        } else false;
        const same = kept and exit == case.exit and std.mem.eql(u8, result.stdout, case.stdout) and same_stderr and equalLists(files, case.files);
        const matched = kept and switch (case.expect) {
            .exact => same,
            .help => exit == case.exit and std.mem.eql(u8, result.stdout, try std.mem.concat(arena, u8, &.{ case.stdout, core.driver.cli.extensions_help })) and result.stderr.len == 0,
            .version => exit == case.exit and std.mem.endsWith(u8, case.stdout, "\n") and std.mem.eql(u8, result.stdout, try std.mem.concat(arena, u8, &.{ case.stdout[0 .. case.stdout.len - 1], " (okcircom ", core.driver.cli.okcircom_version, ")\n" })) and same_stderr and equalLists(files, case.files),
            .rejected => exit == case.exit and std.mem.eql(u8, result.stdout, case.stdout) and same_stderr and files.len == 0,
            .unsupported => exit == core.exit_failure and std.mem.indexOf(u8, result.stderr, case.bucket) != null and std.mem.endsWith(u8, result.stderr, trailer) and files.len == 0,
            .listed => if (isImproved(case) and codegenGap(case)) exit == core.exit_failure and equalLists(files, case.files) and std.mem.endsWith(u8, result.stderr, trailer) and
                (std.mem.indexOf(u8, result.stderr, "(owner B39)") != null or std.mem.indexOf(u8, result.stderr, "(owner B40)") != null) else if (isImproved(case)) exit == 0 and std.mem.startsWith(u8, result.stdout, case.stdout) and contains(files, case.files) and improved: {
                const panic = std.mem.indexOf(u8, case.stderr, "\nthread 'main'") orelse break :improved false;
                break :improved std.mem.startsWith(u8, result.stderr, case.stderr[0..panic]) and std.mem.indexOf(u8, result.stderr, "error[") == null;
            } else !same and exit == core.exit_failure and std.mem.endsWith(u8, result.stderr, trailer) and (case.exit != 101 or refusal: {
                const panic = std.mem.indexOf(u8, case.stderr, "\nthread 'main'") orelse break :refusal false;
                break :refusal std.mem.eql(u8, result.stdout, case.stdout) and equalLists(files, case.files) and std.mem.startsWith(u8, result.stderr, case.stderr[0..panic]);
            }),
        };
        if (matched) return null;
        if (!build_options.parser_tables and case.expect != .listed and std.mem.indexOf(u8, case.stderr, "error[P1") != null and
            kept and exit == case.exit and case.exit != 0 and std.mem.eql(u8, result.stdout, case.stdout) and equalLists(files, case.files) and
            std.mem.indexOf(u8, result.stderr, "error[") != null and std.mem.endsWith(u8, result.stderr, trailer))
        {
            _ = run.parse_only.fetchAdd(1, .monotonic);
            return null;
        }
        const now_matches = if (case.expect == .listed and same) "listed case now matches, make it exact: " else "";
        return try std.fmt.allocPrint(arena, "{s}{t} {any}: exit {d} (reference {d})\nstdout:\n{s}\nreference stdout:\n{s}\nstderr:\n{s}\nreference stderr:\n{s}\n", .{ now_matches, case.expect, case.args, exit, case.exit, result.stdout, case.stdout, result.stderr, case.stderr });
    }
};

/// okcircom's aliases and the argument each names.
const aliases = [_]struct { alias: []const u8, originals: []const []const u8 }{
    .{ .alias = "--witness-cpp", .originals = &.{ "--c", "-c" } },
    .{ .alias = "--witness-rust", .originals = &.{"--rust"} },
};

/// `--rust` invocations over the CLI fixture, beside the golden cases that give `--c`.
const rust_cases = [_][]const []const u8{
    &.{ "c.circom", "-o", "o", "--rust" },
    &.{ "main.circom", "-o", "o", "--rust", "--zig", "--r1cs", "--sym" },
    &.{ "main.circom", "-o", "o", "-c", "--rust", "--wasm", "--threads", "1" },
    &.{ "warn.circom", "-o", "d", "--rust", "--c", "--O2" },
    &.{ "bad.circom", "-o", "o", "--rust" },
    &.{ "c.circom", "-o", "o", "--rust", "--rust" },
    &.{ "c.circom", "-o", "o", "--c", "--c" },
    &.{ "c.circom", "-o", "o", "--rust", "--wasmm" },
    &.{ "c.circom", "-o", "missing", "--rust" },
};

test "each alias writes and prints what the argument it names does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, @embedFile("../corpus/cli/goldens.json"), .{});
    var pairs: std.ArrayList(AliasRun.Pair) = .empty;
    for (goldens.cases) |case| try addAliased(arena, &pairs, case.args, case.setup);
    for (rust_cases) |args| try addAliased(arena, &pairs, args, null);
    const run: AliasRun = .{ .arena = arena, .exe = try executable(arena), .fixture = goldens.fixture, .pairs = pairs.items, .reports = try arena.alloc(anyerror!?[]const u8, pairs.items.len) };
    parallel.forEach(pairs.items.len, &run, AliasRun.one);
    var mismatches: usize = 0;
    for (run.reports) |report| if (try report) |text| {
        mismatches += 1;
        std.debug.print("{s}", .{text});
    };
    try recordTotals(arena, "console-aliases.txt", try std.fmt.allocPrint(arena, "console aliases: pairs={d} mismatches={d}\n", .{ pairs.items.len, mismatches }), mismatches != 0 or pairs.items.len < 40);
    try testing.expectEqual(@as(usize, 0), mismatches);
    try testing.expect(pairs.items.len >= 40);
}

/// Queues `args` with every original an alias names replaced by the alias, and, where the original occurs more
/// than once, with only its first occurrence replaced.
fn addAliased(arena: std.mem.Allocator, pairs: *std.ArrayList(AliasRun.Pair), args: []const []const u8, setup: ?Fixture) !void {
    for (aliases) |alias| {
        var first: ?usize = null;
        var count: usize = 0;
        for (args, 0..) |arg, i| for (alias.originals) |original| if (std.mem.eql(u8, arg, original)) {
            if (first == null) first = i;
            count += 1;
        };
        const at = first orelse continue;
        const all = try arena.dupe([]const u8, args);
        for (all) |*arg| for (alias.originals) |original| if (std.mem.eql(u8, arg.*, original)) {
            arg.* = alias.alias;
        };
        try pairs.append(arena, .{ .original = args, .aliased = all, .setup = setup });
        if (count < 2) continue;
        const one = try arena.dupe([]const u8, args);
        one[at] = alias.alias;
        try pairs.append(arena, .{ .original = args, .aliased = one, .setup = setup });
    }
}

/// Each original and aliased invocation run one after the other in the same directory, on `parallel.forEach`'s
/// threads, each mismatch report (null when they agree) kept at its index.
const AliasRun = struct {
    arena: std.mem.Allocator,
    exe: []const u8,
    fixture: Fixture,
    pairs: []const Pair,
    reports: []anyerror!?[]const u8,

    const Pair = struct { original: []const []const u8, aliased: []const []const u8, setup: ?Fixture };

    const Outcome = struct { exit: u8, stdout: []const u8, stderr: []const u8, files: []const []const u8, bytes: []const []const u8 };

    fn one(run: *const AliasRun, index: usize) void {
        run.reports[index] = run.check(run.pairs[index]);
    }

    fn invoke(run: *const AliasRun, parent: Dir, args: []const []const u8, setup: ?Fixture) !Outcome {
        const arena = run.arena;
        try parent.deleteTree(testing.io, "run");
        var dir = try parent.createDirPathOpen(testing.io, "run", .{ .open_options = .{ .iterate = true } });
        defer dir.close(testing.io);
        for (run.fixture.files) |file| try dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
        for (run.fixture.directories) |path| try dir.createDirPath(testing.io, path);
        if (setup) |staged| {
            for (staged.directories) |path| try dir.createDirPath(testing.io, path);
            for (staged.files) |file| {
                if (std.fs.path.dirname(file.path)) |up| try dir.createDirPath(testing.io, up);
                try dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
            }
        }
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{run.exe}, args });
        const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
        const files = try created(arena, dir, run.fixture);
        const bytes = try arena.alloc([]const u8, files.len);
        for (files, bytes) |path, *out| out.* = try dir.readFileAlloc(testing.io, path, arena, .limited(1 << 30));
        return .{ .exit = switch (result.term) {
            .exited => |code| code,
            else => 255,
        }, .stdout = result.stdout, .stderr = result.stderr, .files = files, .bytes = bytes };
    }

    fn check(run: *const AliasRun, pair: Pair) !?[]const u8 {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try run.invoke(tmp.dir, pair.original, pair.setup);
        const aliased = try run.invoke(tmp.dir, pair.aliased, pair.setup);
        const same_bytes = original.bytes.len == aliased.bytes.len and for (original.bytes, aliased.bytes) |a, b| {
            if (!std.mem.eql(u8, a, b)) break false;
        } else true;
        if (original.exit == aliased.exit and std.mem.eql(u8, original.stdout, aliased.stdout) and std.mem.eql(u8, original.stderr, aliased.stderr) and
            equalLists(original.files, aliased.files) and same_bytes) return null;
        return try std.fmt.allocPrint(run.arena, "{any} differs from {any}: exit {d} ({d}), files {any} ({any}), same bytes {}\nstdout:\n{s}\noriginal stdout:\n{s}\nstderr:\n{s}\noriginal stderr:\n{s}\n", .{ pair.aliased, pair.original, aliased.exit, original.exit, aliased.files, original.files, same_bytes, aliased.stdout, original.stdout, aliased.stderr, original.stderr });
    }
};

test "the in-process run prints the reference's lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    try testing.expectEqual(@as(u8, 0), core.runConsole(testing.allocator, testing.io, .{ .program = "circom" }, &.{"--version"}, &out.writer, &err.writer));
    try testing.expectEqualStrings("circom compiler 2.2.3 (okcircom " ++ core.driver.cli.okcircom_version ++ ")\n", out.written());
    out.clearRetainingCapacity();
    try testing.expectEqual(core.exit_failure, core.runConsole(testing.allocator, testing.io, .{ .program = "circom", .color = true }, &.{"--zzz"}, &out.writer, &err.writer));
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqualStrings("\x1b[1;31merror:\x1b[0m Found argument '\x1b[33m--zzz\x1b[0m' which wasn't expected, or isn't valid in this context\n\nUSAGE:\n    circom [FLAGS] [OPTIONS] [--] [input]\n\nFor more information try \x1b[32m--help\x1b[0m\n", err.written());
}

/// Rejections whose reports okcircom does not reproduce yet, and why. One that matches fails until removed.
const report_gaps = [_]struct { []const u8, []const u8 }{};

const corpora = [_][]const u8{ "tests/corpus/foundation/captures", "tests/corpus/mixed/captures", "tests/corpus/adversarial/captures", "tests/corpus/custom/captures" };

test "every corpus capture prints the reference's console output where the outcome matches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var captures: std.ArrayList(Capture) = .empty;
    for (corpora) |corpus| {
        var dir = try Dir.cwd().openDir(testing.io, corpus, .{ .iterate = true });
        defer dir.close(testing.io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (try iterator.next(testing.io)) |entry| {
            if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (names.items) |name| try captures.append(arena, .{ .corpus = corpus, .name = name });
    }
    const run: Corpus = .{ .arena = arena, .exe = try executable(arena), .captures = captures.items, .verdicts = try arena.alloc(anyerror!Verdict, captures.items.len) };
    parallel.forEach(captures.items.len, &run, Corpus.one);
    var totals = struct { accepted: u32 = 0, rejected: u32 = 0, gaps: u32 = 0, outcome: u32 = 0, failures: u32 = 0 }{};
    for (run.verdicts) |result| {
        const verdict = try result;
        switch (verdict.kind) {
            .uncaptured => {},
            .outcome => totals.outcome += 1,
            .accepted => totals.accepted += 1,
            .rejected => totals.rejected += 1,
        }
        if (verdict.gap) totals.gaps += 1;
        if (verdict.failure) |text| {
            totals.failures += 1;
            std.debug.print("{s}", .{text});
        }
    }
    const line = try std.fmt.allocPrint(arena, "console: accepted={d} exact, rejected={d} ({d} report gaps), outcome differences={d}, failures={d}\n", .{ totals.accepted, totals.rejected, totals.gaps, totals.outcome, totals.failures });
    try recordTotals(arena, "console-corpus.txt", line, totals.failures != 0 or totals.accepted == 0 or totals.rejected == 0);
    try testing.expectEqual(@as(u32, 0), totals.failures);
    try testing.expect(totals.accepted > 0 and totals.rejected > 0);
}

const Capture = struct { corpus: []const u8, name: []const u8 };

/// What one capture counts as, a report gap, and the report of its failure.
const Verdict = struct { kind: enum { uncaptured, outcome, accepted, rejected }, gap: bool = false, failure: ?[]const u8 = null };

/// The corpus captures on `parallel.forEach`'s threads, each verdict kept at its index.
const Corpus = struct {
    arena: std.mem.Allocator,
    exe: []const u8,
    captures: []const Capture,
    verdicts: []anyerror!Verdict,

    fn one(run: *const Corpus, index: usize) void {
        run.verdicts[index] = run.check(run.captures[index]);
    }

    fn check(run: *const Corpus, entry: Capture) !Verdict {
        const arena = run.arena;
        const corpus = entry.corpus;
        const name = entry.name;
        var capture = try Dir.cwd().openDir(testing.io, try std.fs.path.join(arena, &.{ corpus, name }), .{});
        defer capture.close(testing.io);
        const parsed = try manifest.parse(arena, try capture.readFileAlloc(testing.io, "manifest.json", arena, .limited(1 << 22)));
        const plan = parsed.value;
        const recorded = plan.capture orelse return .{ .kind = .uncaptured };
        // The reference timed out: an outcome difference whatever okcircom does, so it is not run.
        if (recorded.exit_code == null) return .{ .kind = .outcome };
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        for (plan.sources) |src| {
            if (std.fs.path.dirname(src.file.path)) |parent| try tmp.dir.createDirPath(testing.io, parent);
            try tmp.dir.writeFile(testing.io, .{ .sub_path = src.file.path, .data = try capture.readFileAlloc(testing.io, src.file.path, arena, .limited(1 << 24)) });
        }
        try tmp.dir.createDirPath(testing.io, "out");
        const stdout = try capture.readFileAlloc(testing.io, recorded.stdout.path, arena, .limited(1 << 24));
        const stderr = try capture.readFileAlloc(testing.io, recorded.stderr.path, arena, .limited(1 << 24));
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{run.exe}, plan.argv[1..] });
        const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        const exit: ?i32 = switch (result.term) {
            .exited => |code| code,
            else => null,
        };
        // An outcome difference is an artifact defect, recorded and gated by its corpus test.
        if (exit == null or exit.? != recorded.exit_code.?) return .{ .kind = .outcome };
        if (recorded.classification == .accepted) {
            if (std.mem.eql(u8, result.stdout, stdout) and std.mem.eql(u8, result.stderr, stderr)) return .{ .kind = .accepted };
            return .{ .kind = .accepted, .failure = try std.fmt.allocPrint(arena, "{s}/{s}: console differs\nstdout:\n{s}\nreference stdout:\n{s}\nstderr:\n{s}\nreference stderr:\n{s}\n", .{ corpus, name, result.stdout, stdout, result.stderr, stderr }) };
        }
        if (!std.mem.eql(u8, result.stdout, stdout) or !std.mem.endsWith(u8, result.stderr, trailer) or !std.mem.endsWith(u8, stderr, trailer)) {
            return .{ .kind = .rejected, .failure = try std.fmt.allocPrint(arena, "{s}/{s}: rejection console differs\nstdout:\n{s}\nstderr:\n{s}\n", .{ corpus, name, result.stdout, result.stderr }) };
        }
        const gap = for (report_gaps) |listed| {
            if (std.mem.eql(u8, listed[0], name)) break true;
        } else false;
        const same = std.mem.eql(u8, result.stderr, stderr);
        if (gap and !same) return .{ .kind = .rejected, .gap = true };
        if (gap or !same) return .{ .kind = .rejected, .failure = try std.fmt.allocPrint(arena, "{s}/{s}: {s}\nstderr:\n{s}\nreference stderr:\n{s}\n", .{ corpus, name, if (gap) "report now matches, remove it from report_gaps" else "report differs", result.stderr, stderr }) };
        return .{ .kind = .rejected };
    }
};
