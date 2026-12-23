//! B40 gate, `zig build cpp`: runs okcircom on every case of `tests/corpus/cpp/goldens.json` and
//! `tests/corpus/real/cpp.json` (`tools/reference/json_capture.zig` captures with `--c`) and
//! compares the exit code, stdout, stderr and every created file by SHA-256. A case okcircom rejects naming
//! a bucket is a gap and must write nothing; a reference rejection must be rejected too and write nothing (its
//! report is the console gates' concern); a case okcircom refuses because the reference panics on it is
//! listed when the reference did panic, once okcircom wrote the files and stdout the reference wrote first. A
//! case of `improved`, where the reference panics and okcircom compiles, must succeed, print what the reference
//! printed before the panic first and write the files the reference wrote, byte for byte, beside its own.
//! Anything else that differs is a failure. The files must match one captured repetition of the reference, the
//! first or one of its `output_variants`, since circom writes some outputs in a HashSet order that varies between
//! runs. Two cases with one ID, in one record or two, fail the gate before any case runs.
//!
//! `--prime NAME` checks the records captured at another prime instead (`tests/corpus/cpp/primes/NAME*.json`,
//! `PRIME=NAME tools/reference/json_capture.sh`, console by digest, of stderr with staged paths unstaged);
//! `--shard K/N` runs the cases whose position is K modulo N.
//!
//!   cpp-gate OKCIRCOM REPO_ROOT CIRCOMLIB WORK_DIR [FILTER] [--prime NAME] [--shard K/N]
const std = @import("std");

const Dir = std.Io.Dir;

const File = struct { path: []const u8, bytes: []const u8 };
const Output = struct { path: []const u8, sha256: []const u8, byte_length: u64, stable: bool, entries_sha256: ?[]const u8 = null, constants_sha256: ?[]const u8 = null, rows_sha256: ?[]const u8 = null, bytes: ?[]const u8 = null };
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
    /// The outputs' digests of the other repetitions whose files differed from the first's, in output order.
    output_variants: []const []const []const u8 = &.{},
};
const Goldens = struct { binary_sha256: []const u8, version: []const u8, prime: []const u8 = "bn128", repetitions: u32, cases: []const Case };
const Manifest = struct { sources: []const struct { file: struct { path: []const u8 } } };

/// The fewest exact cases at each other prime (`--prime`); a change that loses one fails the gate.
const minimum_exact_at = [_]struct { []const u8, u32 }{
    .{ "bls12377", 1038 },
    .{ "bls12381", 1038 },
    .{ "goldilocks", 1038 },
    .{ "grumpkin", 1038 },
    .{ "pallas", 1038 },
    .{ "secq256r1", 1038 },
    .{ "vesta", 1038 },
};

/// The fewest exact BN128 cases; a change that loses one fails the gate.
const minimum_exact = 1038;

/// Cases okcircom writes although they differ. It must stay empty: a circuit the C producer cannot
/// reproduce is refused before anything is written, as a gap.
const known_gaps = [_][]const u8{};

/// Cases okcircom rejects, writing nothing, with a report of another owner rather than an
/// unimplemented-feature line. None since B42 landed custom templates.
const rejected_gaps = [_][]const u8{};

/// Cases whose reference output cannot be reproduced, with why. A listed case fails if it starts matching.
const deliberate = [_]struct { []const u8, []const u8 }{};

/// Cases the reference panics on (exit 101) that okcircom compiles (COMPATIBILITY.md section 9): a bus or a bus
/// array of main of no elements, an inline switch or a call kept as a side of `===`, an inline switch kept as
/// a `log` or `assert` argument, a call or an inline switch in an inline switch condition, `_` in a function,
/// sugar in a branch or loop body without braces and a function array whose length varies between runs.
/// `zig build cpp-witness` checks what they compute.
const improved = [_][]const u8{
    "buses/bus_edges_o0",
    "buses/bus_edges_o1",
    "buses/switch_kept_eq_o1",
    "switch/kept_log_o1",
    "switch/kept_assert_o1",
    "refusal/bus_edges_inputs_json_o1",
    "refusal/kept_log_substitution_o1",
    "refusal/kept_eq_json_o2",
    "refusal/underscore_function_o1",
    "refusal/extracted_call_inputs_o1",
    "refusal/extracted_switch_json_o0",
    "refusal/bare_return_array_json_o1",
    "refusal/bare_switch_template_o1",
    "refusal/bare_return_call_while_inputs_o0",
    "cw/eq_call_left_o1",
    "cw/eq_call_sides_json_o1",
    "cw/eq_call_right_inputs_o0",
    "cw/eq_call_array_o2",
    "cw/eq_call_loop_o1",
    "cw/eq_call_subcomponent_o1",
    "cw/eq_call_both_o1",
    "cw/eq_call_variable_o1",
    "vl/loop_length_o1",
    "vl/nested_call_o0",
    "vl/two_dims_o1",
    "vl/return_row_o2",
    "vl/rows_of_rows_o1",
    "vl/unknown_branch_o1",
    "vl/template_loop_o1",
    "vl/bound_per_site_o0",
    "vl/nested_loop_o1",
    "vl/loop_length_folded_o1",
    "vl/loop_length_logged_o1",
};

/// Cases whose stderr differs for reasons the console gates own (B41: T3001 run-time warnings); their files
/// are still compared.
const console_gaps = [_][]const u8{ "arrays/array_main_args_o0", "arrays/array_main_args_o1", "arrays/array_weak_stores_o0", "arrays/array_weak_stores_o1" };

/// Reports name an included file by its canonical path: the staging directory differs between the capture
/// and this run, so everything up to `/stage/` is dropped.
fn unstaged(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "/stage/")) |at| {
        const start = if (std.mem.lastIndexOfScalar(u8, rest[0..at], '"')) |q| q + 1 else at;
        try out.appendSlice(arena, rest[0..start]);
        try out.appendSlice(arena, "{stage}/");
        rest = rest[at + "/stage/".len ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// `got` against the reference's text, or its digest in a record of another prime, both unstaged.
fn sameText(arena: std.mem.Allocator, got: []const u8, text: ?[]const u8, digest: ?[]const u8) !bool {
    if (text) |t| return std.mem.eql(u8, try unstaged(arena, got), try unstaged(arena, t));
    return std.mem.eql(u8, &hexDigest(try unstaged(arena, got)), digest orelse return false);
}

fn stage(arena: std.mem.Allocator, io: std.Io, repo: Dir, library: ?Dir, dir: Dir, case: Case) !std.StringHashMapUnmanaged(void) {
    var known: std.StringHashMapUnmanaged(void) = .empty;
    var files: std.ArrayList(File) = .empty;
    if (case.dir.len > 0) {
        var source = try repo.openDir(io, case.dir, .{});
        defer source.close(io);
        const plan = try std.json.parseFromSliceLeaky(Manifest, arena, try source.readFileAlloc(io, "manifest.json", arena, .limited(1 << 22)), .{ .ignore_unknown_fields = true });
        for (plan.sources) |entry| {
            const path = entry.file.path;
            const bytes = if (std.mem.startsWith(u8, path, "circomlib/"))
                try (library orelse return error.CircomlibRequired).readFileAlloc(io, path["circomlib/".len..], arena, .limited(1 << 24))
            else
                try source.readFileAlloc(io, path, arena, .limited(1 << 24));
            try files.append(arena, .{ .path = path, .bytes = bytes });
        }
    } else try files.appendSlice(arena, case.files);
    for (files.items) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
        try known.put(arena, file.path, {});
    }
    for (case.directories) |path| try dir.createDirPath(io, path);
    for (case.args, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "-o") and index + 1 < case.args.len) try dir.createDirPath(io, case.args[index + 1]);
    }
    return known;
}

fn created(arena: std.mem.Allocator, io: std.Io, dir: Dir, known: std.StringHashMapUnmanaged(void)) ![]const File {
    var list: std.ArrayList(File) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory or known.contains(entry.path)) continue;
        const path = try arena.dupe(u8, entry.path);
        try list.append(arena, .{ .path = path, .bytes = try dir.readFileAlloc(io, path, arena, .limited(1 << 30)) });
    }
    std.mem.sort(File, list.items, {}, struct {
        fn less(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    return list.items;
}

/// Whether every file has the digest the reference wrote in one repetition: the first's, or one of
/// `output_variants` where the reference's output varies between runs (a HashSet order). `--json` and the
/// substitution log have their own gates.
fn sameRepetition(case: Case, files: []const File) bool {
    if (sameDigests(case, files, null)) return true;
    for (case.output_variants) |variant| if (sameDigests(case, files, variant)) return true;
    return false;
}

fn sameDigests(case: Case, files: []const File, variant: ?[]const []const u8) bool {
    if (variant) |digests| if (digests.len != case.outputs.len) return false;
    for (files, case.outputs, 0..) |file, output, index| {
        if (output.entries_sha256 != null) continue;
        if (!std.mem.eql(u8, &hexDigest(file.bytes), if (variant) |digests| digests[index] else output.sha256)) return false;
    }
    return true;
}

/// The first file differing from the reference's first repetition, when no repetition matches.
fn differing(case: Case, files: []const File) ?struct { File, Output } {
    if (sameRepetition(case, files)) return null;
    for (files, case.outputs) |file, output| {
        if (output.entries_sha256 == null and !std.mem.eql(u8, &hexDigest(file.bytes), output.sha256)) return .{ file, output };
    }
    return .{ files[0], case.outputs[0] };
}

const Verdict = union(enum) { exact, rejected, gap, crash, improved, failure: []const u8 };

/// A case of `improved`: okcircom must succeed, start its stdout and stderr with what the reference printed
/// before it panicked and write every file the reference wrote, byte for byte, among its own.
fn improvedVerdict(arena: std.mem.Allocator, case: Case, exit: u8, stdout: []const u8, stderr: []const u8, files: []const File) !Verdict {
    if (case.exit != 101) return .{ .failure = try std.fmt.allocPrint(arena, "listed as improved, the reference exited {d}", .{case.exit}) };
    if (exit != 0) return .{ .failure = try std.fmt.allocPrint(arena, "listed as improved, exit {d}\nstderr:\n{s}", .{ exit, stderr }) };
    if (case.stdout) |text| if (!std.mem.startsWith(u8, try unstaged(arena, stdout), try unstaged(arena, text))) return .{ .failure = try std.fmt.allocPrint(arena, "stdout:\n{s}\ndoes not start with the reference's:\n{s}", .{ stdout, text }) };
    if (case.stderr) |text| {
        const before = text[0 .. std.mem.indexOf(u8, text, "\nthread 'main'") orelse text.len];
        if (!std.mem.startsWith(u8, try unstaged(arena, stderr), try unstaged(arena, before))) return .{ .failure = try std.fmt.allocPrint(arena, "stderr:\n{s}\ndoes not start with the reference's:\n{s}", .{ stderr, before }) };
    }
    if (std.mem.indexOf(u8, stderr, "error[") != null) return .{ .failure = try std.fmt.allocPrint(arena, "stderr reports an error:\n{s}", .{stderr}) };
    for (case.outputs) |output| {
        const file = for (files) |file| {
            if (std.mem.eql(u8, file.path, output.path)) break file;
        } else return .{ .failure = try std.fmt.allocPrint(arena, "did not write {s}", .{output.path}) };
        if (output.entries_sha256 == null and !std.mem.eql(u8, &hexDigest(file.bytes), output.sha256)) return .{ .failure = try std.fmt.allocPrint(arena, "{s} differs from the reference's", .{output.path}) };
    }
    return .improved;
}

/// A refusal of a construct the reference panics on (exit 101): okcircom must first write every file the
/// reference wrote before it panicked, byte for byte, and print the same stdout.
fn crashVerdict(arena: std.mem.Allocator, case: Case, stdout: []const u8, files: []const File) !Verdict {
    if (case.exit != 101) return .{ .failure = try std.fmt.allocPrint(arena, "refused as a reference panic, the reference exited {d}", .{case.exit}) };
    if (!try sameText(arena, stdout, case.stdout, case.stdout_sha256)) return .{ .failure = try std.fmt.allocPrint(arena, "a reference-panic refusal printed stdout:\n{s}\nreference stdout:\n{s}", .{ stdout, case.stdout orelse "(by digest)" }) };
    if (files.len != case.outputs.len) return .{ .failure = try std.fmt.allocPrint(arena, "a reference-panic refusal wrote {d} files, the reference wrote {d} before it panicked", .{ files.len, case.outputs.len }) };
    for (files, case.outputs) |file, output| {
        if (!std.mem.eql(u8, file.path, output.path)) return .{ .failure = try std.fmt.allocPrint(arena, "a reference-panic refusal wrote {s}, the reference wrote {s}", .{ file.path, output.path }) };
    }
    if (differing(case, files)) |pair| return .{ .failure = try std.fmt.allocPrint(arena, "a reference-panic refusal wrote {s} differing from the reference's", .{pair[0].path}) };
    return .crash;
}

fn judge(arena: std.mem.Allocator, case: Case, exit: u8, stdout: []const u8, stderr: []const u8, files: []const File) !Verdict {
    for (improved) |id| if (std.mem.eql(u8, id, case.id)) return improvedVerdict(arena, case, exit, stdout, stderr, files);
    // A feature okcircom names a backlog owner for: B40 for C constructs, another bucket for the rest.
    const foreign = for (rejected_gaps) |id| {
        if (std.mem.eql(u8, id, case.id)) break true;
    } else false;
    if (exit == 1 and (foreign or std.mem.indexOf(u8, stderr, "not implemented yet (owner B") != null)) {
        if (files.len != 0) return .{ .failure = try std.fmt.allocPrint(arena, "an unimplemented-feature rejection wrote {d} files", .{files.len}) };
        return .gap;
    }
    if (exit == 1 and std.mem.indexOf(u8, stderr, "error[UnsupportedFeature]: the reference panics on") != null) return crashVerdict(arena, case, stdout, files);
    if (exit != case.exit) return .{ .failure = try std.fmt.allocPrint(arena, "exit {d}, the reference exited {d}\nstderr:\n{s}", .{ exit, case.exit, stderr }) };
    if (case.exit != 0) {
        if (files.len != 0) return .{ .failure = try std.fmt.allocPrint(arena, "a rejection wrote {d} files", .{files.len}) };
        return .rejected;
    }
    if (!try sameText(arena, stdout, case.stdout, case.stdout_sha256)) return .{ .failure = try std.fmt.allocPrint(arena, "stdout:\n{s}\nreference stdout:\n{s}", .{ stdout, case.stdout orelse "(by digest)" }) };
    const console_gap = for (console_gaps) |id| {
        if (std.mem.eql(u8, id, case.id)) break true;
    } else false;
    if (!console_gap and !try sameText(arena, stderr, case.stderr, case.stderr_sha256)) return .{ .failure = try std.fmt.allocPrint(arena, "stderr:\n{s}\nreference stderr:\n{s}", .{ stderr, case.stderr orelse "(by digest)" }) };
    if (files.len != case.outputs.len) return .{ .failure = try std.fmt.allocPrint(arena, "{d} files written, the reference wrote {d}", .{ files.len, case.outputs.len }) };
    for (files, case.outputs) |file, output| {
        if (!std.mem.eql(u8, file.path, output.path)) return .{ .failure = try std.fmt.allocPrint(arena, "wrote {s}, the reference wrote {s}", .{ file.path, output.path }) };
    }
    if (differing(case, files)) |pair| return .{ .failure = try std.fmt.allocPrint(arena, "{s} differs ({d} bytes, the reference wrote {d})", .{ pair[0].path, pair[0].bytes.len, pair[1].byte_length }) };
    return .exact;
}

fn usage() noreturn {
    std.log.err("usage: cpp-gate OKCIRCOM REPO_ROOT CIRCOMLIB WORK_DIR [FILTER] [--prime NAME] [--shard K/N]", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 5) usage();
    const cwd = Dir.cwd();
    const exe = try cwd.realPathFileAlloc(io, args[1], arena);
    var repo = try cwd.openDir(io, args[2], .{});
    defer repo.close(io);
    var library: ?Dir = cwd.openDir(io, args[3], .{}) catch null;
    defer if (library) |*l| l.close(io);
    try cwd.createDirPath(io, args[4]);
    var work = try cwd.openDir(io, args[4], .{});
    defer work.close(io);
    var filter: ?[]const u8 = null;
    var prime: []const u8 = "bn128";
    var shard: usize = 0;
    var shards: usize = 1;
    var rest: usize = 5;
    while (rest < args.len) : (rest += 1) {
        if (std.mem.eql(u8, args[rest], "--prime") and rest + 1 < args.len) {
            rest += 1;
            prime = args[rest];
        } else if (std.mem.eql(u8, args[rest], "--shard") and rest + 1 < args.len) {
            rest += 1;
            const slash = std.mem.indexOfScalar(u8, args[rest], '/') orelse usage();
            shard = std.fmt.parseUnsigned(usize, args[rest][0..slash], 10) catch usage();
            shards = std.fmt.parseUnsigned(usize, args[rest][slash + 1 ..], 10) catch usage();
            if (shards == 0 or shard >= shards) usage();
        } else if (filter == null) filter = args[rest] else usage();
    }
    const bn128 = std.mem.eql(u8, prime, "bn128");
    var position: usize = 0;

    var totals = struct { cases: u32 = 0, exact: u32 = 0, rejected: u32 = 0, gaps: u32 = 0, deliberate: u32 = 0, improved: u32 = 0, failures: u32 = 0, skipped: u32 = 0 }{};
    const primed = [_][]const u8{ "tests/corpus/cpp/primes/{s}.json", "tests/corpus/cpp/primes/{s}-circomlib.json" };
    var golden_paths: std.ArrayList([]const u8) = .empty;
    if (bn128) {
        try golden_paths.appendSlice(arena, &.{ "tests/corpus/cpp/goldens.json", "tests/corpus/real/cpp.json" });
    } else for (primed) |pattern| try golden_paths.append(arena, try std.mem.replaceOwned(u8, arena, pattern, "{s}", prime));
    var records: std.ArrayList(Goldens) = .empty;
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (golden_paths.items) |golden_path| {
        const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, try repo.readFileAlloc(io, golden_path, arena, .limited(1 << 28)), .{ .ignore_unknown_fields = true });
        for (goldens.cases) |case| if (try seen.fetchPut(arena, case.id, golden_path)) |first| {
            std.debug.print("FAIL duplicate case id {s} (in {s} and {s})\n", .{ case.id, first.value, golden_path });
            std.process.exit(1);
        };
        try records.append(arena, goldens);
    }
    for (records.items) |goldens| {
        for (goldens.cases) |case| {
            if (filter) |f| if (std.mem.indexOf(u8, case.id, f) == null) continue;
            if (std.mem.startsWith(u8, case.dir, "tests/corpus/real/") and library == null) {
                totals.skipped += 1;
                continue;
            }
            position += 1;
            if ((position - 1) % shards != shard) continue;
            totals.cases += 1;
            var case_arena: std.heap.ArenaAllocator = .init(gpa);
            defer case_arena.deinit();
            const scratch = case_arena.allocator();
            work.deleteTree(io, "stage") catch {};
            try work.createDirPath(io, "stage");
            var dir = try work.openDir(io, "stage", .{ .iterate = true });
            defer dir.close(io);
            const known = try stage(scratch, io, repo, library, dir, case);
            const argv = try std.mem.concat(scratch, []const u8, &.{ &.{exe}, case.args });
            const result = try std.process.run(scratch, io, .{ .argv = argv, .cwd = .{ .dir = dir }, .stdout_limit = .limited(1 << 26), .stderr_limit = .limited(1 << 26) });
            const exit: u8 = switch (result.term) {
                .exited => |code| code,
                else => 255,
            };
            const files = try created(scratch, io, dir, known);
            const verdict = try judge(scratch, case, exit, result.stdout, result.stderr, files);
            const listed = for (deliberate) |entry| {
                if (std.mem.eql(u8, entry[0], case.id)) break true;
            } else for (known_gaps) |id| {
                if (std.mem.eql(u8, id, case.id)) break true;
            } else false;
            if (listed and verdict == .exact) {
                totals.failures += 1;
                std.debug.print("FAIL {s}: listed as a gap but now {s}; remove it from the list\n", .{ case.id, @tagName(verdict) });
                continue;
            }
            switch (verdict) {
                .exact => totals.exact += 1,
                .rejected => totals.rejected += 1,
                .gap => totals.gaps += 1,
                .crash => totals.deliberate += 1,
                .improved => totals.improved += 1,
                .failure => |why| {
                    if (listed) {
                        totals.deliberate += 1;
                        continue;
                    }
                    totals.failures += 1;
                    std.debug.print("FAIL {s} [{s}]: {s}\n", .{ case.id, try std.mem.join(scratch, " ", case.args), why });
                },
            }
        }
    }
    std.debug.print("cpp {s}: cases={d} exact={d} rejected={d} gaps={d} listed={d} improved={d} failures={d} skipped={d}\n", .{ prime, totals.cases, totals.exact, totals.rejected, totals.gaps, totals.deliberate, totals.improved, totals.failures, totals.skipped });
    if (totals.failures != 0) std.process.exit(1);
    const floor: u32 = if (bn128) minimum_exact else for (minimum_exact_at) |entry| {
        if (std.mem.eql(u8, entry[0], prime)) break entry[1];
    } else 0;
    if (filter == null and shards == 1 and totals.exact < floor) {
        std.debug.print("cpp: exact={d} is below the floor {d}\n", .{ totals.exact, floor });
        std.process.exit(1);
    }
}
