//! B37 `--json` and `--simplification_substitution` parity through the built executable.
//! `tests/corpus/json/goldens.json` holds, per case of `cases.json`, the pinned reference's exit code, stdout,
//! stderr and every file it created (`tools/reference/json_capture.zig`). Accepted cases must match all of
//! them byte for byte, except that a substitution log, whose order the reference varies under O1, must hold
//! the same entries with its constant substitutions in the same order (`json_log.sameLog`). Rejections keep
//! the reference's exit code, stdout and last stderr line and write nothing. `gaps` lists cases outside B37.
//! B38: `tests/corpus/o2/goldens.json` holds the same for `--O2`, `--O2round N` and
//! `--use_old_simplification_heuristics` (`tests/corpus/o2/cases.json`). An O2 log matches by its entries
//! alone, and where a bounded `--O2round N > 1` leaves rows in the reference's varying order
//! (`json_log.rowOrderVaries`), `.r1cs` and `--json` match by their sorted rows (`rows_sha256`).
//! `tests/corpus/o2/variants/goldens.json` holds O2 cases whose log entry set the reference varies from round 3
//! on (20 runs each, `entries_variants`); a log matches any set seen. A case marked `row_order_varies` holds a
//! program whose unbounded `--O2` rows the reference orders by thread completion (COMPATIBILITY.md §9), so its
//! `.r1cs` and `--json` match by their sorted rows too.
//! B39: `tests/corpus/json/no_init/goldens.json` holds the same for `--no_init` at O0, O1 and O2.
//! B36a: `tests/corpus/json/primes/<prime>.json`, `tests/corpus/o2/primes/<prime>.json` and
//! `tests/corpus/o2/variants/primes/<prime>.json` (20 runs each) hold the same plans captured at every other
//! prime (`PRIME=<prime> tools/reference/json_capture.sh`), with stdout and stderr by digest; they are checked
//! the same way. A record giving two cases one ID fails before any case runs.
const std = @import("std");
const reference = @import("reference");
const build_options = @import("build_options");
const parallel = @import("parallel.zig");

const testing = std.testing;
const Dir = std.Io.Dir;

const trailer = "\x1b[31mprevious errors were found\x1b[0m\n";

const File = struct { path: []const u8, bytes: []const u8 };
const Output = struct { path: []const u8, sha256: []const u8, byte_length: u64, stable: bool, entries_sha256: ?[]const u8 = null, entries_variants: []const []const u8 = &.{}, constants_sha256: ?[]const u8 = null, rows_sha256: ?[]const u8 = null, bytes: ?[]const u8 = null };

/// Cases okcircom does not reproduce for reasons outside B37, by owner. A listed case that matches fails
/// until it is removed.
const gaps = [_]struct { []const u8, enum { outcome, stderr }, []const u8 }{};
const Case = struct {
    id: []const u8,
    dir: []const u8 = "",
    files: []const File = &.{},
    directories: []const []const u8 = &.{},
    args: []const []const u8,
    exit: u8,
    /// BN128 goldens hold the console; the records of other primes hold its digest.
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
    stdout_sha256: ?[]const u8 = null,
    stderr_sha256: ?[]const u8 = null,
    console_stable: bool,
    outputs: []const Output,
    /// The reference's row order is a race here, whatever the arguments (`rows_sha256`).
    row_order_varies: bool = false,
};
const Goldens = struct { binary_sha256: []const u8, version: []const u8, prime: []const u8 = "bn128", repetitions: u32, cases: []const Case };

const other_primes = [_][]const u8{ "bls12377", "bls12381", "goldilocks", "grumpkin", "pallas", "secq256r1", "vesta" };

/// Whether `bytes` are the golden's text, or have its digest.
fn sameText(bytes: []const u8, text: ?[]const u8, digest: ?[]const u8) bool {
    if (text) |expected| return std.mem.eql(u8, bytes, expected);
    return std.mem.eql(u8, &hexDigest(bytes), digest orelse return false);
}
const Manifest = struct { sources: []const struct { file: struct { path: []const u8 } } };

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// Stages `case` into `dir`: a corpus case's manifest sources, or an inline case's files; then the output directory.
fn stage(arena: std.mem.Allocator, dir: Dir, case: Case) !void {
    var files: std.ArrayList(File) = .empty;
    if (case.dir.len > 0) {
        var source = try Dir.cwd().openDir(testing.io, case.dir, .{});
        defer source.close(testing.io);
        const plan = try std.json.parseFromSliceLeaky(Manifest, arena, try source.readFileAlloc(testing.io, "manifest.json", arena, .limited(1 << 22)), .{ .ignore_unknown_fields = true });
        for (plan.sources) |entry| try files.append(arena, .{ .path = entry.file.path, .bytes = try source.readFileAlloc(testing.io, entry.file.path, arena, .limited(1 << 24)) });
    } else try files.appendSlice(arena, case.files);
    for (files.items) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try dir.createDirPath(testing.io, parent);
        try dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
    }
    for (case.directories) |path| try dir.createDirPath(testing.io, path);
    for (case.args, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "-o") and index + 1 < case.args.len) try dir.createDirPath(testing.io, case.args[index + 1]);
    }
}

/// Files under `dir` other than the staged sources, sorted by path.
fn created(arena: std.mem.Allocator, dir: Dir, case: Case) ![]const File {
    var known: std.StringHashMapUnmanaged(void) = .empty;
    if (case.dir.len > 0) {
        var source = try Dir.cwd().openDir(testing.io, case.dir, .{});
        defer source.close(testing.io);
        const plan = try std.json.parseFromSliceLeaky(Manifest, arena, try source.readFileAlloc(testing.io, "manifest.json", arena, .limited(1 << 22)), .{ .ignore_unknown_fields = true });
        for (plan.sources) |entry| try known.put(arena, entry.file.path, {});
    }
    for (case.files) |file| try known.put(arena, file.path, {});
    var list: std.ArrayList(File) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind == .directory or known.contains(entry.path)) continue;
        const path = try arena.dupe(u8, entry.path);
        try list.append(arena, .{ .path = path, .bytes = try dir.readFileAlloc(testing.io, path, arena, .limited(1 << 30)) });
    }
    std.mem.sort(File, list.items, {}, struct {
        fn less(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    return list.items;
}

/// Null when `files` match the golden outputs, else why not.
fn compareOutputs(arena: std.mem.Allocator, args: []const []const u8, row_order_varies: bool, files: []const File, outputs: []const Output, reordered: *u32, rows: *u32) !?[]const u8 {
    if (files.len != outputs.len) return try std.fmt.allocPrint(arena, "{d} files written, the reference wrote {d}", .{ files.len, outputs.len });
    for (files, outputs) |file, output| {
        if (!std.mem.eql(u8, file.path, output.path)) return try std.fmt.allocPrint(arena, "wrote {s}, the reference wrote {s}", .{ file.path, output.path });
        if (std.mem.eql(u8, &hexDigest(file.bytes), output.sha256)) continue;
        // A log matches in another order even where three reference runs agreed: a two-signal cluster's
        // hash-set order repeats by chance.
        if (output.entries_sha256) |entries| {
            const matches = try reference.json_log.matchesDigests(arena, file.bytes, entries, output.constants_sha256) or for (output.entries_variants) |variant| {
                if (try reference.json_log.matchesDigests(arena, file.bytes, variant, output.constants_sha256)) break true;
            } else false;
            if (matches) {
                reordered.* += 1;
                continue;
            }
        }
        if (output.rows_sha256) |expected| if (row_order_varies or reference.json_log.rowOrderVaries(args)) {
            if (try reference.json_log.rowsDigest(arena, file.path, file.bytes)) |digest| if (std.mem.eql(u8, &digest, expected)) {
                rows.* += 1;
                continue;
            };
        };
        return try std.fmt.allocPrint(arena, "{s} differs ({d} bytes, the reference wrote {d}){s}{s}", .{ file.path, file.bytes.len, output.byte_length, if (output.bytes != null) "\nreference:\n" else "", output.bytes orelse "" });
    }
    return null;
}

test "--json and --simplification_substitution match the reference's goldens through the executable" {
    try checkGoldens("json", "corpus/json/goldens.json", 60);
}

test "--O2, --O2round and the old heuristics match the reference's goldens through the executable" {
    try checkGoldens("o2", "corpus/o2/goldens.json", 200);
}

test "--no_init matches the reference's goldens through the executable" {
    try checkGoldens("no_init", "corpus/json/no_init/goldens.json", 21);
}

test "an O2 log whose entry set the reference varies matches one of the sets it gave" {
    try checkGoldens("o2 variants", "corpus/o2/variants/goldens.json", 2);
}

test "--json, the substitution log and O2 match the reference's records at every other prime" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var records: std.ArrayList(Record) = .empty;
    for ([_]struct { []const u8, u32 }{ .{ "json", 60 }, .{ "o2", 200 }, .{ "o2/variants", 5 } }) |set| {
        for (other_primes) |prime| {
            const path = try std.fmt.allocPrint(arena, "tests/corpus/{s}/primes/{s}.json", .{ set[0], prime });
            try records.append(arena, .{
                .label = try std.fmt.allocPrint(arena, "{s} {s}", .{ set[0], prime }),
                .path = path,
                .bytes = try Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 26)),
                .prime = prime,
                .minimum = set[1],
            });
        }
    }
    try checkRecords(records.items);
}

fn checkGoldens(label: []const u8, comptime path: []const u8, minimum: u32) !void {
    try checkRecords(&.{.{ .label = label, .path = "tests/" ++ path, .bytes = @embedFile("../" ++ path), .prime = "bn128", .minimum = minimum }});
}

/// A goldens file and the accepted cases it must hold at least.
const Record = struct { label: []const u8, path: []const u8, bytes: []const u8, prime: []const u8, minimum: u32 };

/// Runs the cases of every record together, so one record's slow case overlaps the others', then checks each
/// record in turn; every record is checked, so one failing does not hide another.
fn checkRecords(records: []const Record) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try arena.alloc(Goldens, records.len);
    var cases: std.ArrayList(Case) = .empty;
    for (records, parsed) |record, *goldens| {
        goldens.* = try std.json.parseFromSliceLeaky(Goldens, arena, record.bytes, .{});
        try testing.expectEqualStrings("circom compiler 2.2.3", goldens.version);
        try testing.expectEqualStrings(record.prime, goldens.prime);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (goldens.cases) |case| if (try seen.fetchPut(arena, case.id, {}) != null) {
            std.debug.print("{s}: two cases have the ID {s}\n", .{ record.path, case.id });
            return error.DuplicateCaseId;
        };
        try cases.appendSlice(arena, goldens.cases);
    }
    const exe = try Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
    const outcomes = try arena.alloc(anyerror!Outcome, cases.items.len);
    const run: Run = .{ .arena = arena, .exe = exe, .cases = cases.items, .outcomes = outcomes };
    parallel.forEach(outcomes.len, &run, Run.one);
    var failure: anyerror!void = {};
    var offset: usize = 0;
    for (records, parsed) |record, goldens| {
        tally(arena, record, goldens.cases, outcomes[offset..][0..goldens.cases.len]) catch |err| {
            failure = err;
        };
        offset += goldens.cases.len;
    }
    return failure;
}

/// Reports the failed cases of `record` and its totals, and fails if any case failed or too few were accepted.
fn tally(arena: std.mem.Allocator, record: Record, cases: []const Case, outcomes: []const anyerror!Outcome) !void {
    var totals = struct { accepted: u32 = 0, rejected: u32 = 0, files: u32 = 0, reordered: u32 = 0, rows: u32 = 0, gaps: u32 = 0, failures: u32 = 0 }{};
    for (cases, outcomes) |case, result| {
        const outcome = result catch |err| {
            std.debug.print("{s} [{s}]: {t}\n", .{ case.id, try std.mem.join(arena, " ", case.args), err });
            return err;
        };
        if (outcome.gap) totals.gaps += 1 else if (case.exit == 0) totals.accepted += 1 else totals.rejected += 1;
        if (!outcome.gap and case.exit == 0) totals.files += @intCast(case.outputs.len);
        totals.reordered += outcome.reordered;
        totals.rows += outcome.rows;
        if (outcome.problem) |why| {
            totals.failures += 1;
            std.debug.print("{s} [{s}]: {s}\n", .{ case.id, try std.mem.join(arena, " ", case.args), why });
        }
    }
    errdefer std.debug.print("{s}: accepted={d} rejected={d} files={d} (substitution logs in another order: {d}, rows in another order: {d}) gaps={d} failures={d}\n", .{ record.label, totals.accepted, totals.rejected, totals.files, totals.reordered, totals.rows, totals.gaps, totals.failures });
    try testing.expectEqual(@as(u32, 0), totals.failures);
    try testing.expect(totals.accepted >= record.minimum);
}

/// One case's result: why it differs, if it does, and its counts.
const Outcome = struct { problem: ?[]const u8, gap: bool, reordered: u32 = 0, rows: u32 = 0 };

/// The cases of one record, run on `parallel.forEach`'s threads.
const Run = struct {
    arena: std.mem.Allocator,
    exe: []const u8,
    cases: []const Case,
    outcomes: []anyerror!Outcome,

    fn one(run: *const Run, index: usize) void {
        run.outcomes[index] = checkCase(run.arena, run.exe, run.cases[index]);
    }
};

/// Runs `case` in a scratch directory and compares it with its golden; the problem lives in `arena`.
fn checkCase(arena: std.mem.Allocator, exe: []const u8, case: Case) !Outcome {
    var case_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer case_arena.deinit();
    const scratch = case_arena.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try stage(scratch, tmp.dir, case);
    const argv = try std.mem.concat(scratch, []const u8, &.{ &.{exe}, case.args });
    const result = try std.process.run(scratch, testing.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir }, .stdout_limit = .limited(1 << 26), .stderr_limit = .limited(1 << 26) });
    const exit: u8 = switch (result.term) {
        .exited => |code| code,
        else => 255,
    };
    const files = try created(scratch, tmp.dir, case);
    const gap = for (gaps) |entry| {
        if (std.mem.eql(u8, entry[0], case.id)) break entry;
    } else null;
    var outcome: Outcome = .{ .problem = null, .gap = gap != null };
    const problem: ?[]const u8 = problem: {
        if (exit != case.exit) {
            if (gap != null and gap.?[1] == .outcome) break :problem null;
            break :problem try std.fmt.allocPrint(scratch, "exit {d}, the reference exited {d}", .{ exit, case.exit });
        }
        if (gap != null and gap.?[1] == .outcome) break :problem "the outcome now matches; remove it from gaps";
        if (!sameText(result.stdout, case.stdout, case.stdout_sha256)) break :problem try std.fmt.allocPrint(scratch, "stdout:\n{s}\nreference stdout:\n{s}", .{ result.stdout, case.stdout orelse "(by digest)" });
        if (case.exit != 0) {
            // Circom's own rejections end with its trailer; clap's usage errors match byte for byte.
            if (!(std.mem.endsWith(u8, result.stderr, trailer) or sameText(result.stderr, case.stderr, case.stderr_sha256)) or files.len != 0) break :problem try std.fmt.allocPrint(scratch, "rejection wrote {d} files; stderr:\n{s}", .{ files.len, result.stderr });
            break :problem null;
        }
        const same_stderr = sameText(result.stderr, case.stderr, case.stderr_sha256);
        if (gap != null and same_stderr) break :problem "stderr now matches; remove it from gaps";
        if (gap == null and !same_stderr) break :problem try std.fmt.allocPrint(scratch, "stderr:\n{s}\nreference stderr:\n{s}", .{ result.stderr, case.stderr orelse "(by digest)" });
        break :problem try compareOutputs(scratch, case.args, case.row_order_varies, files, case.outputs, &outcome.reordered, &outcome.rows);
    };
    if (problem) |why| outcome.problem = try arena.dupe(u8, why);
    return outcome;
}
