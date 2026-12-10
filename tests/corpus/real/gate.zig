//! B24 circomlib gate: compiles every committed circomlib wrapper (`circomlib/fixtures/`) with okcircom against the
//! pinned circomlib clone and compares the `.r1cs` and `.sym` SHA-256 with the reference capture. B35: the
//! stdout and stderr bytes must match too, except for the cases in `console_gaps`. B41: a report names an
//! included file by its canonical path, under the capture's staging directory; both sides replace their own
//! case root with `{root}` before comparing. B38: every O1 case runs again as `o2.json` captured it
//! (`--O2`, `--O2 --use_old_simplification_heuristics`, `--O2round 1` and `--O2round 2`, each with `--json`
//! and `--simplification_substitution`), compared as `compareJson` does; `o2_exact` counts those that match.
//!
//!   zig build circomlib -Doptimize=ReleaseSafe [-- --circomlib PATH] [--only TEXT] [--out DIR] [--timeout-ms N] [--prime NAME] [--real-src PATH]
//!
//! The build passes okcircom, this directory and the clone, by default the main checkout's `tools/local/circomlib`
//! even from a linked worktree (`-Dcircomlib=PATH` replaces it); `--circomlib` or CIRCOMLIB replaces it too. Each case is staged as the reference saw it: the wrapper, then every
//! circomlib file its plan names, read from the clone and checked against the plan's digest. A missing
//! clone or a file that differs from the pin stops the gate before anything runs. `recorded` in
//! `circomlib.json` lists cases expected to differ; one that matches fails until the record is updated.
//! Outputs: OUT/work/<case> per case, kept only for cases that differ.
//!
//! B36: `--prime NAME` (other than bn128) runs every wrapper with `--prime NAME` against
//! `circomlib/primes/NAME.json`, the reference outcomes at that prime by digest (`tools/reference/primes.py`).
//! A case the reference rejects there must be rejected (exit 1); `recorded` does not apply. B36a: the
//! `json.json` and `o2.json` runs take `circomlib/primes/NAME-json.json` and `NAME-o2.json` instead, the same
//! plans captured at that prime (`PRIME=NAME tools/reference/json_capture.sh`) with stdout by digest.
//! Two cases with one ID, in one record or two, fail the gate before any case runs.
//!
//! C1: the real-world corpora of `projects.json` run next (`projects.zig`), at another prime against
//! `projects-primes/NAME.json`, their GPL-3.0 sources read from the shallow clones under `--real-src` or REAL_SRC
//! (default `real-src` beside the circomlib clone; `tools/README.md` has the clone commands). `--only` selects
//! among both sets; the gate fails when either set fails or no case ran.
const std = @import("std");
const manifest = @import("manifest");
const reference = @import("reference");
const projects = @import("projects.zig");

const Io = std.Io;
const Dir = Io.Dir;

const Config = struct {
    okcircom: []const u8,
    corpus: []const u8,
    circomlib: []const u8,
    only: []const u8 = "",
    out: []const u8 = "zig-out/circomlib",
    timeout_ms: u64 = 120_000,
    prime: []const u8 = "bn128",
    real_src: ?[]const u8 = null,
};

/// A reference outcome at another prime, as `tools/reference/primes.py` records it.
const PrimeEntry = struct {
    case: []const u8,
    classification: manifest.Classification,
    exit_code: ?i32,
    signal: ?u32,
    r1cs_sha256: ?[]const u8,
    sym_sha256: ?[]const u8,
    stdout_sha256: []const u8,
    stderr_sha256: ?[]const u8,
};

const PrimeRecord = struct {
    record_version: u32,
    prime: []const u8,
    oracle_binary_sha256: []const u8,
    timeout_ms: u64,
    repetitions: u32,
    capture: []const u8,
    suites: std.json.ArrayHashMap([]const PrimeEntry),
};

const Pin = struct {
    tag: []const u8,
    commit: []const u8,
    recorded: []const struct { case: []const u8, owner: []const u8, okcircom: []const u8 },
};

fn usage() noreturn {
    std.debug.print("usage: circomlib OKCIRCOM CORPUS CIRCOMLIB [--circomlib PATH] [--only TEXT] [--out DIR] [--timeout-ms N] [--prime NAME] [--real-src PATH]\n", .{});
    std.process.exit(2);
}

fn parse(args: []const []const u8, environ: *std.process.Environ.Map) !Config {
    if (args.len < 4) usage();
    var config: Config = .{ .okcircom = args[1], .corpus = args[2], .circomlib = environ.get("CIRCOMLIB") orelse args[3], .real_src = environ.get("REAL_SRC") };
    var index: usize = 4;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) usage();
        const flag = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--circomlib")) {
            config.circomlib = value;
        } else if (std.mem.eql(u8, flag, "--only")) {
            config.only = value;
        } else if (std.mem.eql(u8, flag, "--out")) {
            config.out = value;
        } else if (std.mem.eql(u8, flag, "--timeout-ms")) {
            config.timeout_ms = try std.fmt.parseUnsigned(u64, value, 10);
        } else if (std.mem.eql(u8, flag, "--prime")) {
            config.prime = value;
        } else if (std.mem.eql(u8, flag, "--real-src")) {
            config.real_src = value;
        } else usage();
    }
    return config;
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

fn matches(record: manifest.File, bytes: []const u8) bool {
    return bytes.len == record.byte_length and std.mem.eql(u8, &hexDigest(bytes), record.sha256);
}

/// `bytes` with every `root` replaced by `{root}`.
fn rooted(arena: std.mem.Allocator, bytes: []const u8, root: []const u8) ![]const u8 {
    if (root.len == 0) return bytes;
    return std.mem.replaceOwned(u8, arena, bytes, root, "{root}");
}

/// The directory a capture staged `source` under, as its absolute path in a quoted report path: the text
/// between the quote and `/<source>"`. Empty when no report names it.
fn stagingRoot(bytes: []const u8, source: []const u8, scratch: std.mem.Allocator) ![]const u8 {
    const needle = try std.fmt.allocPrint(scratch, "/{s}\"", .{source});
    const end = std.mem.indexOf(u8, bytes, needle) orelse return "";
    const quote = std.mem.lastIndexOfScalar(u8, bytes[0..end], '"') orelse return "";
    return bytes[quote + 1 .. end];
}

const Result = enum { exact, differs, rejected, crashed, timeout };

/// `json.json` (`tools/reference/json_capture.zig`): the reference run again with `--json` and
/// `--simplification_substitution` on each case.
const JsonOutput = struct { path: []const u8, sha256: []const u8, byte_length: u64, stable: bool, entries_sha256: ?[]const u8 = null, constants_sha256: ?[]const u8 = null, rows_sha256: ?[]const u8 = null };
const JsonCase = struct { id: []const u8, args: []const []const u8, exit: u8, stdout: ?[]const u8 = null, stdout_sha256: ?[]const u8 = null, outputs: []const JsonOutput };
const JsonGoldens = struct { prime: []const u8 = "bn128", cases: []const JsonCase };

/// Runs okcircom with the golden's arguments in `stage` and compares its stdout and every output: bytes, or
/// for a substitution log, its entries and constant order (`json_log.sameLog`; entries only under O2), and where
/// the reference's row order varies (`json_log.rowOrderVaries`) the sorted rows. Null when all match, else what
/// differed.
fn compareJson(gpa: std.mem.Allocator, io: Io, stage: Dir, okcircom: []const u8, case: JsonCase, timeout_ms: u64, console: bool, reordered: *u32) !?[]const u8 {
    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{okcircom}, case.args });
    defer gpa.free(argv);
    const waited = waited: {
        const stdout = try stage.createFile(io, "json-stdout", .{});
        defer stdout.close(io);
        const stderr = try stage.createFile(io, "json-stderr", .{});
        defer stderr.close(io);
        var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .dir = stage }, .stdin = .ignore, .stdout = .{ .file = stdout }, .stderr = .{ .file = stderr }, .pgid = 0 });
        break :waited try reference.waitBounded(io, &child, .{ .timeout_ms = timeout_ms });
    };
    if (waited.timed_out) return "timeout";
    switch (waited.term) {
        .exited => |code| if (code != case.exit) return "exit code",
        else => return "crashed",
    }
    if (console) {
        const stdout = try stage.readFileAlloc(io, "json-stdout", gpa, .limited(1 << 24));
        defer gpa.free(stdout);
        if (case.stdout) |expected| {
            if (!std.mem.eql(u8, stdout, expected)) return "stdout";
        } else if (!std.mem.eql(u8, &hexDigest(stdout), case.stdout_sha256 orelse "")) return "stdout";
    }
    for (case.outputs) |output| {
        const bytes = stage.readFileAlloc(io, output.path, gpa, .limited(1 << 31)) catch return output.path;
        defer gpa.free(bytes);
        if (std.mem.eql(u8, &hexDigest(bytes), output.sha256)) continue;
        if (output.rows_sha256) |expected| if (reference.json_log.rowOrderVaries(case.args)) {
            const digest = try reference.json_log.rowsDigest(gpa, output.path, bytes) orelse return output.path;
            if (!std.mem.eql(u8, &digest, expected)) return output.path;
            continue;
        };
        const entries = output.entries_sha256 orelse return output.path;
        if (!try reference.json_log.matchesDigests(gpa, bytes, entries, output.constants_sha256)) return output.path;
        reordered.* += 1;
    }
    return null;
}

/// Cases whose console output okcircom does not reproduce yet, and why. One that matches fails until removed.
const console_gaps = [_]struct { []const u8, []const u8 }{};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var config = try parse(args, init.environ_map);
    const cwd = Dir.cwd();
    config.okcircom = try cwd.realPathFileAlloc(io, config.okcircom, arena);

    var library = cwd.openDir(io, config.circomlib, .{}) catch |err| {
        std.debug.print(
            \\circomlib: no clone at {s} ({t}).
            \\  Clone the pin into the main checkout's ignored tools/local, which every worktree uses, then rerun:
            \\    git clone --branch v2.0.5 https://github.com/iden3/circomlib tools/local/circomlib
            \\  or point -Dcircomlib=PATH, --circomlib PATH or CIRCOMLIB at another clone.
            \\
        , .{ config.circomlib, err });
        std.process.exit(2);
    };
    defer library.close(io);
    var corpus = try cwd.openDir(io, config.corpus, .{});
    defer corpus.close(io);
    const pin = try std.json.parseFromSliceLeaky(Pin, arena, try corpus.readFileAlloc(io, "circomlib.json", arena, .limited(1 << 20)), .{ .ignore_unknown_fields = true });
    const other_prime = !std.mem.eql(u8, config.prime, "bn128");
    const json_path = if (other_prime) try std.fmt.allocPrint(arena, "circomlib/primes/{s}-json.json", .{config.prime}) else "json.json";
    const o2_path = if (other_prime) try std.fmt.allocPrint(arena, "circomlib/primes/{s}-o2.json", .{config.prime}) else "o2.json";
    const json_goldens = try std.json.parseFromSliceLeaky(JsonGoldens, arena, try corpus.readFileAlloc(io, json_path, arena, .limited(1 << 26)), .{ .ignore_unknown_fields = true });
    const o2_goldens = try std.json.parseFromSliceLeaky(JsonGoldens, arena, try corpus.readFileAlloc(io, o2_path, arena, .limited(1 << 26)), .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, json_goldens.prime, config.prime) or !std.mem.eql(u8, o2_goldens.prime, config.prime)) return error.InvalidManifest;
    const prime_entries: []const PrimeEntry = if (other_prime) entries: {
        const path = try std.fmt.allocPrint(arena, "circomlib/primes/{s}.json", .{config.prime});
        const record = try std.json.parseFromSliceLeaky(PrimeRecord, arena, try corpus.readFileAlloc(io, path, arena, .limited(1 << 24)), .{});
        if (!std.mem.eql(u8, record.prime, config.prime) or record.suites.map.count() != 1) return error.InvalidManifest;
        break :entries record.suites.map.values()[0];
    } else &.{};
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for ([_]struct { []const u8, JsonGoldens }{ .{ json_path, json_goldens }, .{ o2_path, o2_goldens } }) |record| {
        for (record[1].cases) |case| if (try seen.fetchPut(arena, case.id, record[0])) |first| {
            std.debug.print("FAIL duplicate case id {s} (in {s} and {s})\n", .{ case.id, first.value, record[0] });
            std.process.exit(1);
        };
    }
    var seen_entries: std.StringHashMapUnmanaged(void) = .empty;
    for (prime_entries) |entry| if (try seen_entries.fetchPut(arena, entry.case, {}) != null) {
        std.debug.print("FAIL duplicate case {s} in circomlib/primes/{s}.json\n", .{ entry.case, config.prime });
        std.process.exit(1);
    };

    var names: std.ArrayList([]const u8) = .empty;
    {
        var fixtures = try corpus.openDir(io, "circomlib/fixtures", .{ .iterate = true });
        defer fixtures.close(io);
        var entries = fixtures.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .directory or std.mem.indexOf(u8, entry.name, config.only) == null) continue;
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    // Checks every planned circomlib file against the pin before running anything.
    var checked: std.StringHashMapUnmanaged(void) = .empty;
    for (names.items) |name| {
        const plan = try manifest.parse(arena, try corpus.readFileAlloc(io, try std.fmt.allocPrint(arena, "circomlib/fixtures/{s}/manifest.json", .{name}), arena, .limited(1 << 22)));
        for (plan.value.sources[1..]) |source| {
            if ((try checked.fetchPut(arena, source.file.path, {})) != null) continue;
            const relative = source.file.path["circomlib/".len..];
            const bytes = library.readFileAlloc(io, relative, arena, .limited(1 << 24)) catch |err| {
                std.debug.print("circomlib: {s}/{s}: {t}; the clone is not circomlib {s} ({s})\n", .{ config.circomlib, relative, err, pin.tag, pin.commit });
                std.process.exit(2);
            };
            if (!matches(source.file, bytes)) {
                std.debug.print("circomlib: {s}/{s} differs from the pinned {s} ({s}) bytes\n", .{ config.circomlib, relative, pin.tag, pin.commit });
                std.process.exit(2);
            }
        }
    }

    try cwd.createDirPath(io, config.out);
    var out = try cwd.openDir(io, config.out, .{});
    defer out.close(io);
    try out.createDirPath(io, "work");
    var work = try out.openDir(io, "work", .{});
    defer work.close(io);

    var totals = struct { cases: u32 = 0, exact: u32 = 0, recorded: u32 = 0, failures: u32 = 0, console: u32 = 0, console_gaps: u32 = 0, json: u32 = 0, json_reordered: u32 = 0, o2: u32 = 0, o2_exact: u32 = 0, o2_ms: i64 = 0 }{};
    var wall_ms: i64 = 0;
    for (names.items) |name| {
        var case_arena: std.heap.ArenaAllocator = .init(gpa);
        defer case_arena.deinit();
        const scratch = case_arena.allocator();
        const plan = (try manifest.parse(scratch, try corpus.readFileAlloc(io, try std.fmt.allocPrint(scratch, "circomlib/fixtures/{s}/manifest.json", .{name}), scratch, .limited(1 << 22)))).value;
        const golden = (try manifest.parse(scratch, try corpus.readFileAlloc(io, try std.fmt.allocPrint(scratch, "circomlib/captures/{s}/manifest.json", .{name}), scratch, .limited(1 << 22)))).value;
        const prime_entry: ?PrimeEntry = if (other_prime) for (prime_entries) |entry| {
            if (std.mem.eql(u8, entry.case, name)) break entry;
        } else return error.InvalidManifest else null;
        const invocation = try reference.checkInvocation(plan);

        work.deleteTree(io, name) catch {};
        try work.createDirPath(io, name);
        var stage = try work.openDir(io, name, .{});
        defer stage.close(io);
        for (plan.sources, 0..) |source, index| {
            const bytes = if (index == 0)
                try corpus.readFileAlloc(io, try std.fmt.allocPrint(scratch, "circomlib/fixtures/{s}/{s}", .{ name, source.file.path }), scratch, .limited(1 << 20))
            else
                try library.readFileAlloc(io, source.file.path["circomlib/".len..], scratch, .limited(1 << 24));
            if (!matches(source.file, bytes)) return error.InvalidManifest;
            if (std.fs.path.dirname(source.file.path)) |parent| try stage.createDirPath(io, parent);
            try stage.writeFile(io, .{ .sub_path = source.file.path, .data = bytes });
        }
        try stage.createDirPath(io, invocation.output_dir);

        const argv = try scratch.dupe([]const u8, plan.argv);
        argv[0] = config.okcircom;
        for (argv[1 .. argv.len - 1], 1..) |arg, index| {
            if (std.mem.eql(u8, arg, "--prime")) argv[index + 1] = config.prime;
        }
        const start = Io.Timestamp.now(io, .awake);
        const waited = waited: {
            const stdout = try stage.createFile(io, "stdout", .{});
            defer stdout.close(io);
            const stderr = try stage.createFile(io, "stderr", .{});
            defer stderr.close(io);
            var child = try std.process.spawn(io, .{
                .argv = argv,
                .cwd = .{ .dir = stage },
                .stdin = .ignore,
                .stdout = .{ .file = stdout },
                .stderr = .{ .file = stderr },
                .pgid = 0,
            });
            break :waited try reference.waitBounded(io, &child, .{ .timeout_ms = config.timeout_ms });
        };
        const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        wall_ms += elapsed;

        const result: Result = result: {
            if (waited.timed_out) break :result .timeout;
            if (prime_entry) |entry| if (entry.classification != .accepted) {
                // The reference rejects (or crashes on) the wrapper at this prime: okcircom must reject it.
                break :result if (std.meta.eql(waited.term, std.process.Child.Term{ .exited = 1 })) .exact else .differs;
            };
            switch (waited.term) {
                .exited => |code| if (code == 1) break :result .rejected else if (code != 0) break :result .crashed,
                else => break :result .crashed,
            }
            if (prime_entry) |entry| {
                for ([_]struct { []const u8, ?[]const u8 }{ .{ "r1cs", entry.r1cs_sha256 }, .{ "sym", entry.sym_sha256 } }) |artifact| {
                    const path = try std.fmt.allocPrint(scratch, "{s}/{s}.{s}", .{ invocation.output_dir, invocation.stem, artifact[0] });
                    const bytes = stage.readFileAlloc(io, path, scratch, .limited(1 << 30)) catch break :result .differs;
                    if (!std.mem.eql(u8, &hexDigest(bytes), artifact[1] orelse "")) break :result .differs;
                }
                break :result .exact;
            }
            const artifacts = golden.capture.?.artifacts;
            for (artifacts) |artifact| {
                const path = try std.fmt.allocPrint(scratch, "{s}/{s}.{t}", .{ invocation.output_dir, invocation.stem, artifact.kind });
                const bytes = stage.readFileAlloc(io, path, scratch, .limited(1 << 30)) catch break :result .differs;
                if (!matches(artifact.file, bytes)) break :result .differs;
            }
            break :result .exact;
        };
        const recorded = if (other_prime) null else for (pin.recorded) |entry| {
            if (std.mem.eql(u8, entry.case, name)) break entry;
        } else null;
        totals.cases += 1;
        const capture = golden.capture.?;
        const console_same = same: {
            const stdout = stage.readFileAlloc(io, "stdout", scratch, .limited(1 << 24)) catch break :same false;
            if (prime_entry) |entry| {
                if (!std.mem.eql(u8, &hexDigest(stdout), entry.stdout_sha256)) break :same false;
            } else if (!matches(capture.stdout, stdout)) break :same false;
            const stderr = stage.readFileAlloc(io, "stderr", scratch, .limited(1 << 24)) catch break :same false;
            // At another prime a stderr recorded as null differed between reference runs by its staging path;
            // it is compared with the BN128 capture's, rooted, as at BN128.
            if (prime_entry) |entry| {
                if (entry.stderr_sha256) |digest| break :same std.mem.eql(u8, &hexDigest(stderr), digest);
            } else if (matches(capture.stderr, stderr)) break :same true;
            const golden_stderr = try corpus.readFileAlloc(io, try std.fmt.allocPrint(scratch, "circomlib/captures/{s}/{s}", .{ name, capture.stderr.path }), scratch, .limited(1 << 24));
            var golden_root: []const u8 = "";
            for (plan.sources) |source| {
                golden_root = try stagingRoot(golden_stderr, source.file.path, scratch);
                if (golden_root.len > 0) break;
            }
            if (golden_root.len == 0) break :same false;
            const stage_root = try stage.realPathFileAlloc(io, ".", scratch);
            break :same std.mem.eql(u8, try rooted(scratch, golden_stderr, golden_root), try rooted(scratch, stderr, stage_root));
        };
        const gap = for (console_gaps) |entry| {
            if (std.mem.eql(u8, entry[0], name)) break entry[1];
        } else null;
        const console_failed = result == .exact and (if (gap != null) console_same else !console_same);
        if (result == .exact and console_same) totals.console += 1;
        if (gap != null and !console_same) totals.console_gaps += 1;
        // B37: the same case with `--json --simplification_substitution`, after the plain run matched. At
        // another prime a wrapper the reference rejects has no json run.
        const rejected_here = if (prime_entry) |entry| entry.classification != .accepted else false;
        const json_problem: ?[]const u8 = if (result != .exact or rejected_here) null else json: {
            const id = try std.fmt.allocPrint(scratch, "circomlib/{s}", .{name});
            const json_case = for (json_goldens.cases) |entry| {
                if (std.mem.eql(u8, entry.id, id)) break entry;
            } else break :json "no json.json golden";
            break :json try compareJson(scratch, io, stage, config.okcircom, json_case, config.timeout_ms, gap == null, &totals.json_reordered);
        };
        if (result == .exact and json_problem == null and !rejected_here) totals.json += 1;
        // B38: the O2 variants of an O1 case.
        var o2_problem: ?[]const u8 = null;
        if (result == .exact and !rejected_here) {
            const prefix = try std.fmt.allocPrint(scratch, "circomlib/{s}_", .{name});
            for (o2_goldens.cases) |entry| {
                if (!std.mem.startsWith(u8, entry.id, prefix)) continue;
                totals.o2 += 1;
                const o2_started = Io.Timestamp.now(io, .awake);
                const problem = try compareJson(scratch, io, stage, config.okcircom, entry, config.timeout_ms, true, &totals.json_reordered);
                totals.o2_ms += o2_started.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
                if (problem) |what| {
                    if (o2_problem == null) o2_problem = try std.fmt.allocPrint(scratch, "{s}: {s}", .{ entry.id[prefix.len..], what });
                } else totals.o2_exact += 1;
            }
        }
        const failed = console_failed or json_problem != null or o2_problem != null or if (recorded != null) result == .exact else result != .exact;
        if (failed) {
            totals.failures += 1;
        } else if (recorded != null) {
            totals.recorded += 1;
        } else {
            totals.exact += 1;
        }
        const note = if (recorded) |entry| (if (result == .exact) "; recorded defect now matches, update circomlib.json" else entry.owner) else "";
        const console_note = if (!console_failed) "" else if (gap != null) "; console now matches, remove it from console_gaps" else "; console differs";
        std.debug.print("{s} {t} {d}ms{s}{s}{s}{s}{s}{s}{s}{s}\n", .{ name, result, elapsed, if (failed) " FAIL" else "", note, console_note, if (gap != null and !console_same) "; console gap" else "", if (json_problem != null) "; json differs: " else "", json_problem orelse "", if (o2_problem != null) "; O2 differs: " else "", o2_problem orelse "" });
        if (failed and (result != .exact or console_failed or json_problem != null or o2_problem != null)) {
            const stderr = stage.readFileAlloc(io, "stderr", scratch, .limited(4096)) catch "";
            std.debug.print("  {s}/work/{s}: {s}\n", .{ config.out, name, stderr });
        } else {
            work.deleteTree(io, name) catch {};
        }
    }
    const real = try projects.run(gpa, io, corpus, work, config.out, .{
        .okcircom = config.okcircom,
        .circomlib = config.circomlib,
        .real_src = config.real_src orelse try std.fs.path.join(arena, &.{ std.fs.path.dirname(config.circomlib) orelse ".", "real-src" }),
        .only = config.only,
        .timeout_ms = config.timeout_ms,
        .prime = config.prime,
    });
    std.debug.print("circomlib {s} ({s}) {s}: cases={d} exact={d} recorded={d} failures={d} console={d} console_gaps={d} json={d} json_reordered_logs={d} o2={d} o2_exact={d} okcircom_ms={d} o2_ms={d}\n", .{ pin.tag, pin.commit[0..12], config.prime, totals.cases, totals.exact, totals.recorded, totals.failures, totals.console, totals.console_gaps, totals.json, totals.json_reordered, totals.o2, totals.o2_exact, wall_ms, totals.o2_ms });
    if (totals.failures > 0 or real.failures > 0 or totals.cases + real.cases == 0) std.process.exit(1);
}
