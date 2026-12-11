//! B37 capture of `--json` and `--simplification_substitution`:
//!
//!   json-capture CIRCOM PLAN_JSON REPETITIONS OUT_JSON [CIRCOMLIB]
//!
//! For every case of the plan (schema `Plan`, e.g. `tests/corpus/json/cases.json`) runs the pinned reference
//! REPETITIONS times, each in a fresh staging directory, and writes OUT_JSON: per case its arguments, exit
//! code, stdout, stderr and every file the run created, by SHA-256 and length, with whether the repetitions
//! agreed byte for byte; the outputs' digests of each repetition whose files differed from the first's go to
//! `output_variants`, so a gate can accept any order the reference wrote. A substitution log also records
//! `entries_sha256` and, below O2, `constants_sha256` (`json_log`), and under O2 `.r1cs` and `_constraints.json`
//! record `rows_sha256`; repetitions must agree on these even where the reference's order varies, except that an O2
//! log's entry set may vary from round 3 on (COMPATIBILITY.md §9), so the other sets seen go to
//! `entries_variants`. An inline case may declare
//! `row_order_varies` where the reference's unbounded O2 row order is a race its runs need not show; its
//! golden carries the flag. Small files are inlined. A corpus case
//! takes a committed manifest's argv, without `drop`, plus `extra`; its sources come from the case directory,
//! and `circomlib/` paths from CIRCOMLIB. A plan giving two cases one ID fails before any run. Never builds the
//! reference. A Rust panic message names the thread's OS id, new on every run, so the id is written `{thread}`
//! (`cli_capture.threadless`).
//!
//! B36a: with PRIME set to a prime other than bn128, every case runs with `--prime PRIME` (replacing any
//! `--prime` value it has) and OUT_JSON is a `PrimeGoldens` record, one case per line: stdout and stderr by
//! digest and no inlined files. OUT_JSON is written through a temporary file, so a rerun replaces it.
const std = @import("std");
const manifest = @import("manifest");
const json_log = @import("json_log.zig");
const cli_capture = @import("cli_capture.zig");

const Dir = std.Io.Dir;

pub const File = struct { path: []const u8, bytes: []const u8 };

pub const Plan = struct {
    sets: []const struct {
        name: []const u8,
        /// Directories, relative to the repository root, holding one case directory each.
        corpus: []const u8,
        /// Case directory names; empty means every one whose manifest expects acceptance.
        cases: []const []const u8 = &.{},
        /// With `cases` empty: only directories whose name ends with this.
        suffix: []const u8 = "",
        /// Appended to the case directory name in the case ID.
        label: []const u8 = "",
        drop: []const []const u8 = &.{},
        extra: []const []const u8,
    } = &.{},
    inline_cases: []const struct {
        id: []const u8,
        files: []const File,
        directories: []const []const u8 = &.{},
        args: []const []const u8,
        /// The reference orders the rows by thread completion, so they match in any order.
        row_order_varies: bool = false,
    } = &.{},
};

pub const Output = struct {
    path: []const u8,
    sha256: []const u8,
    byte_length: u64,
    /// Every repetition wrote the same bytes.
    stable: bool,
    /// Substitution logs only: the order-insensitive digest, equal in every repetition but for O2's variants.
    entries_sha256: ?[]const u8 = null,
    /// O2 substitution logs only: the other entry digests the repetitions gave, sorted; omitted when none.
    entries_variants: []const []const u8 = &.{},
    /// Substitution logs only: the constant substitutions in order, equal in every repetition. Null under O2,
    /// whose linear passes log constants in thread order too (`json_log.matchesDigests`).
    constants_sha256: ?[]const u8 = null,
    /// O2 `.r1cs` and `_constraints.json` only: the order-insensitive row digest (`json_log.rowsDigest`), equal
    /// in every repetition.
    rows_sha256: ?[]const u8 = null,
    /// The first repetition's bytes of a `.json` output at most `inline_limit` long.
    bytes: ?[]const u8 = null,

    /// The default layout without an empty `entries_variants`, so goldens without variants keep their bytes.
    pub fn jsonStringify(self: Output, jw: anytype) !void {
        try stringifyWithout(self, jw, &.{"entries_variants"}, &.{self.entries_variants.len == 0});
    }
};

/// `value`'s default layout, without each field of `skipped` whose `skip` is set.
fn stringifyWithout(value: anytype, jw: anytype, comptime skipped: []const []const u8, skip: []const bool) !void {
    try jw.beginObject();
    const info = @typeInfo(@TypeOf(value)).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        const item = @field(value, name);
        const at: ?usize = comptime for (skipped, 0..) |entry, index| {
            if (std.mem.eql(u8, entry, name)) break index;
        } else null;
        const omit = if (at) |index|
            skip[index]
        else if (@typeInfo(field_type) == .optional)
            item == null and !jw.options.emit_null_optional_fields
        else
            false;
        if (!omit) {
            try jw.objectField(name);
            try jw.write(item);
        }
    }
    try jw.endObject();
}

pub const Case = struct {
    id: []const u8,
    /// The case directory for a corpus case; empty for an inline one.
    dir: []const u8 = "",
    /// The staged files of an inline case.
    files: []const File = &.{},
    directories: []const []const u8 = &.{},
    args: []const []const u8,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8,
    /// Every repetition printed the same stdout and stderr.
    console_stable: bool,
    outputs: []const Output,
    /// The outputs' digests of each other repetition whose files differed from the first's, in output order, one
    /// list per distinct repetition in the order first seen; omitted when none.
    output_variants: []const []const []const u8 = &.{},
    /// The plan's `row_order_varies`.
    row_order_varies: bool = false,

    /// The default layout without empty `output_variants` or a false `row_order_varies`, so goldens without them
    /// keep their bytes.
    pub fn jsonStringify(self: Case, jw: anytype) !void {
        try stringifyWithout(self, jw, &.{ "output_variants", "row_order_varies" }, &.{ self.output_variants.len == 0, !self.row_order_varies });
    }
};

pub const Goldens = struct { binary_sha256: []const u8, version: []const u8, repetitions: u32, cases: []const Case };

pub const inline_limit = 2048;

/// A case of a `PrimeGoldens` record: `Case` with its console by digest.
pub const PrimeCase = struct {
    id: []const u8,
    dir: []const u8 = "",
    files: []const File = &.{},
    directories: []const []const u8 = &.{},
    args: []const []const u8,
    exit: u8,
    stdout_sha256: []const u8,
    stderr_sha256: []const u8,
    console_stable: bool,
    outputs: []const Output,
    output_variants: []const []const []const u8 = &.{},
    row_order_varies: bool = false,

    pub fn jsonStringify(self: PrimeCase, jw: anytype) !void {
        try stringifyWithout(self, jw, &.{ "output_variants", "row_order_varies" }, &.{ self.output_variants.len == 0, !self.row_order_varies });
    }
};

pub const PrimeGoldens = struct { binary_sha256: []const u8, version: []const u8, prime: []const u8, repetitions: u32, cases: []const PrimeCase };

/// `args` with `--prime` set to `prime`: its value replaced where given, else appended.
pub fn withPrime(arena: std.mem.Allocator, args: []const []const u8, prime: []const u8) ![]const []const u8 {
    const copy = try arena.dupe([]const u8, args);
    for (copy, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--prime") and index + 1 < copy.len) {
            copy[index + 1] = prime;
            return copy;
        }
        if (std.mem.startsWith(u8, arg, "--prime=")) {
            copy[index] = try std.fmt.allocPrint(arena, "--prime={s}", .{prime});
            return copy;
        }
    }
    return std.mem.concat(arena, []const u8, &.{ copy, &.{ "--prime", prime } });
}

/// The record of a capture at another prime, one case per line.
fn primeRecord(arena: std.mem.Allocator, goldens: Goldens, prime: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.print("{{\"binary_sha256\":\"{s}\",\"version\":\"{s}\",\"prime\":\"{s}\",\"repetitions\":{d},\"cases\":[\n", .{ goldens.binary_sha256, goldens.version, prime, goldens.repetitions });
    for (goldens.cases, 0..) |case, index| {
        const outputs = try arena.dupe(Output, case.outputs);
        for (outputs) |*output| output.bytes = null;
        const stdout_digest = hexDigest(case.stdout);
        const stderr_digest = hexDigest(case.stderr);
        const entry: PrimeCase = .{
            .id = case.id,
            .dir = case.dir,
            .files = case.files,
            .directories = case.directories,
            .args = case.args,
            .exit = case.exit,
            .stdout_sha256 = &stdout_digest,
            .stderr_sha256 = &stderr_digest,
            .console_stable = case.console_stable,
            .outputs = outputs,
            .output_variants = case.output_variants,
            .row_order_varies = case.row_order_varies,
        };
        try std.json.Stringify.value(entry, .{ .emit_null_optional_fields = false }, writer);
        try writer.writeAll(if (index + 1 < goldens.cases.len) ",\n" else "\n");
    }
    try writer.writeAll("]}\n");
    return out.written();
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// Whether `path` names a substitution log.
pub fn isLog(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "_substitutions.json");
}

const Staged = struct { files: []const File, directories: []const []const u8 };

/// A case of the plan before its runs: a corpus case has its directory, an inline one stages its files.
const Pending = struct { id: []const u8, dir: []const u8 = "", staged: Staged, args: []const []const u8, row_order_varies: bool = false };

/// The files under `dir` that staging did not create, sorted, with their bytes.
fn created(arena: std.mem.Allocator, io: std.Io, dir: Dir, staged: Staged) ![]const File {
    var list: std.ArrayList(File) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const known = for (staged.files) |file| {
            if (std.mem.eql(u8, file.path, entry.path)) break true;
        } else false;
        if (known) continue;
        const path = try arena.dupe(u8, entry.path);
        try list.append(arena, .{ .path = path, .bytes = try dir.readFileAlloc(io, path, arena, .limited(1 << 31)) });
    }
    std.mem.sort(File, list.items, {}, struct {
        fn less(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    return list.items;
}

const Run = struct { exit: u8, stdout: []const u8, stderr: []const u8, files: []const File };

fn runOnce(arena: std.mem.Allocator, io: std.Io, work: Dir, circom: []const u8, staged: Staged, args: []const []const u8) !Run {
    work.deleteTree(io, "stage") catch {};
    try work.createDirPath(io, "stage");
    var dir = try work.openDir(io, "stage", .{ .iterate = true });
    defer dir.close(io);
    for (staged.files) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
    }
    for (staged.directories) |path| try dir.createDirPath(io, path);
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{circom}, args });
    const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .dir = dir }, .stdout_limit = .limited(1 << 26), .stderr_limit = .limited(1 << 26) });
    const exit: u8 = switch (result.term) {
        .exited => |code| code,
        else => return error.ReferenceCrashed,
    };
    return .{ .exit = exit, .stdout = result.stdout, .stderr = try cli_capture.threadless(arena, result.stderr), .files = try created(arena, io, dir, staged) };
}

fn capture(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, work: Dir, circom: []const u8, repetitions: u32, staged: Staged, args: []const []const u8) !struct { Run, bool, []const Output, []const []const []const u8 } {
    const o2 = json_log.level(args) == .O2;
    var first: ?Run = null;
    var console_stable = true;
    var outputs: []Output = &.{};
    var variants: []std.ArrayList([]const u8) = &.{};
    var output_variants: std.ArrayList([]const []const u8) = .empty;
    for (0..repetitions) |_| {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const run = try runOnce(scratch.allocator(), io, work, circom, staged, args);
        if (first) |reference| {
            if (run.exit != reference.exit or !std.mem.eql(u8, run.stdout, reference.stdout) or !std.mem.eql(u8, run.stderr, reference.stderr)) console_stable = false;
            if (run.files.len != outputs.len) return error.UnstableOutputs;
            const digests = try arena.alloc([]const u8, outputs.len);
            for (run.files, outputs, variants, digests) |file, *output, *seen, *file_digest| {
                if (!std.mem.eql(u8, file.path, output.path)) return error.UnstableOutputs;
                file_digest.* = try arena.dupe(u8, &hexDigest(file.bytes));
                if (!std.mem.eql(u8, file_digest.*, output.sha256)) output.stable = false;
                if (output.entries_sha256) |expected| {
                    const digest = (try json_log.entriesDigest(scratch.allocator(), file.bytes)) orelse return error.MalformedLog;
                    if (!std.mem.eql(u8, &digest, expected)) {
                        if (!o2) return error.UnstableLogEntries;
                        if (!contains(seen.items, &digest)) try seen.append(arena, try arena.dupe(u8, &digest));
                    }
                    if (output.constants_sha256) |constants| {
                        if (!std.mem.eql(u8, &json_log.constantsDigest(file.bytes), constants)) return error.UnstableLogConstants;
                    }
                }
                if (output.rows_sha256) |expected| {
                    const rows = (try json_log.rowsDigest(scratch.allocator(), file.path, file.bytes)) orelse return error.MalformedRows;
                    if (!std.mem.eql(u8, &rows, expected)) return error.UnstableRows;
                }
            }
            const first_digests = for (outputs, digests) |output, digest| {
                if (!std.mem.eql(u8, output.sha256, digest)) break false;
            } else true;
            const known = first_digests or for (output_variants.items) |variant| {
                if (equalDigests(variant, digests)) break true;
            } else false;
            if (!known) try output_variants.append(arena, digests);
        } else {
            first = .{ .exit = run.exit, .stdout = try arena.dupe(u8, run.stdout), .stderr = try arena.dupe(u8, run.stderr), .files = &.{} };
            outputs = try arena.alloc(Output, run.files.len);
            variants = try arena.alloc(std.ArrayList([]const u8), run.files.len);
            @memset(variants, .empty);
            for (run.files, outputs) |file, *output| {
                output.* = .{
                    .path = try arena.dupe(u8, file.path),
                    .sha256 = try arena.dupe(u8, &hexDigest(file.bytes)),
                    .byte_length = file.bytes.len,
                    .stable = true,
                    .bytes = if (std.mem.endsWith(u8, file.path, ".json") and file.bytes.len <= inline_limit) try arena.dupe(u8, file.bytes) else null,
                };
                if (isLog(file.path)) {
                    const digest = (try json_log.entriesDigest(scratch.allocator(), file.bytes)) orelse return error.MalformedLog;
                    output.entries_sha256 = try arena.dupe(u8, &digest);
                    if (!o2) output.constants_sha256 = try arena.dupe(u8, &json_log.constantsDigest(file.bytes));
                }
                if (o2) if (try json_log.rowsDigest(scratch.allocator(), file.path, file.bytes)) |digest| {
                    output.rows_sha256 = try arena.dupe(u8, &digest);
                };
            }
        }
    }
    for (outputs, variants) |*output, seen| {
        std.mem.sort([]const u8, seen.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        output.entries_variants = seen.items;
    }
    return .{ first.?, console_stable, outputs, output_variants.items };
}

fn equalDigests(left: []const []const u8, right: []const []const u8) bool {
    for (left, right) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5 and args.len != 6) {
        std.log.err("usage: {s} CIRCOM PLAN_JSON REPETITIONS OUT_JSON [CIRCOMLIB]", .{if (args.len > 0) args[0] else "json-capture"});
        std.process.exit(2);
    }
    const cwd = Dir.cwd();
    const circom = try cwd.realPathFileAlloc(io, args[1], arena);
    const plan = try std.json.parseFromSliceLeaky(Plan, arena, try cwd.readFileAlloc(io, args[2], arena, .limited(1 << 24)), .{});
    const repetitions = try std.fmt.parseUnsigned(u32, args[3], 10);
    if (repetitions == 0) return error.InvalidRepetitions;
    const prime: ?[]const u8 = if (init.environ_map.get("PRIME")) |name| (if (std.mem.eql(u8, name, "bn128") or name.len == 0) null else name) else null;
    var library: ?Dir = if (args.len == 6) try cwd.openDir(io, args[5], .{}) else null;
    defer if (library) |*dir| dir.close(io);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try cwd.readFileAlloc(io, circom, arena, .limited(1 << 30)), &digest, .{});
    const version = try std.process.run(arena, io, .{ .argv = &.{ circom, "--version" } });

    var pending: std.ArrayList(Pending) = .empty;
    for (plan.sets) |set| {
        var corpus = try cwd.openDir(io, set.corpus, .{ .iterate = true });
        defer corpus.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        if (set.cases.len > 0) {
            try names.appendSlice(arena, set.cases);
        } else {
            var iterator = corpus.iterate();
            while (try iterator.next(io)) |entry| {
                if (entry.kind == .directory and std.mem.endsWith(u8, entry.name, set.suffix)) try names.append(arena, try arena.dupe(u8, entry.name));
            }
            std.mem.sort([]const u8, names.items, {}, struct {
                fn less(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.less);
        }
        for (names.items) |name| {
            var case_dir = try corpus.openDir(io, name, .{});
            defer case_dir.close(io);
            const plan_case = (try manifest.parse(arena, try case_dir.readFileAlloc(io, "manifest.json", arena, .limited(1 << 22)))).value;
            if (set.cases.len == 0 and plan_case.expected != .accepted) continue;
            const files = try arena.alloc(File, plan_case.sources.len);
            for (plan_case.sources, files) |source, *file| {
                const path = source.file.path;
                const bytes = if (std.mem.startsWith(u8, path, "circomlib/"))
                    try (library orelse return error.CircomlibRequired).readFileAlloc(io, path["circomlib/".len..], arena, .limited(1 << 24))
                else
                    try case_dir.readFileAlloc(io, path, arena, .limited(1 << 24));
                if (!std.mem.eql(u8, &hexDigest(bytes), source.file.sha256)) return error.SourceDigest;
                file.* = .{ .path = path, .bytes = bytes };
            }
            var case_args: std.ArrayList([]const u8) = .empty;
            var output_dir: []const u8 = ".";
            for (plan_case.argv[1..], 1..) |arg, index| {
                if (contains(set.drop, arg)) continue;
                if (std.mem.eql(u8, arg, "-o") and index + 1 < plan_case.argv.len) output_dir = plan_case.argv[index + 1];
                try case_args.append(arena, arg);
            }
            try case_args.appendSlice(arena, set.extra);
            try pending.append(arena, .{
                .id = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ set.name, name, set.label }),
                .dir = try std.fs.path.join(arena, &.{ set.corpus, name }),
                .staged = .{ .files = files, .directories = try arena.dupe([]const u8, &.{output_dir}) },
                .args = case_args.items,
            });
        }
    }
    for (plan.inline_cases) |entry| try pending.append(arena, .{ .id = entry.id, .staged = .{ .files = entry.files, .directories = entry.directories }, .args = entry.args, .row_order_varies = entry.row_order_varies });
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (pending.items) |entry| if (try seen.fetchPut(arena, entry.id, {}) != null) {
        std.log.err("{s}: two cases have the ID {s}", .{ args[2], entry.id });
        std.process.exit(1);
    };

    const work_path = try std.fmt.allocPrint(arena, "{s}.work", .{args[4]});
    cwd.deleteTree(io, work_path) catch {};
    try cwd.createDirPath(io, work_path);
    var work = try cwd.openDir(io, work_path, .{});
    defer work.close(io);

    var cases: std.ArrayList(Case) = .empty;
    var unstable: u32 = 0;
    for (pending.items) |entry| {
        const run_args = if (prime) |value| try withPrime(arena, entry.args, value) else entry.args;
        const run, const console_stable, const outputs, const output_variants = try capture(gpa, arena, io, work, circom, repetitions, entry.staged, run_args);
        for (outputs) |output| if (!output.stable) {
            unstable += 1;
        };
        const corpus_case = entry.dir.len > 0;
        try cases.append(arena, .{
            .id = entry.id,
            .dir = entry.dir,
            .files = if (corpus_case) &.{} else entry.staged.files,
            .directories = if (corpus_case) &.{} else entry.staged.directories,
            .args = run_args,
            .exit = run.exit,
            .stdout = run.stdout,
            .stderr = run.stderr,
            .console_stable = console_stable,
            .outputs = outputs,
            .output_variants = output_variants,
            .row_order_varies = entry.row_order_varies,
        });
        std.debug.print("{s} exit={d} outputs={d} variants={d}{s}\n", .{ entry.id, run.exit, outputs.len, output_variants.len, if (console_stable) "" else " console-unstable" });
    }
    cwd.deleteTree(io, work_path) catch {};
    const goldens: Goldens = .{
        .binary_sha256 = &std.fmt.bytesToHex(digest, .lower),
        .version = std.mem.trimEnd(u8, version.stdout, "\n"),
        .repetitions = repetitions,
        .cases = cases.items,
    };
    const bytes = if (prime) |value| try primeRecord(arena, goldens, value) else try std.json.Stringify.valueAlloc(arena, goldens, .{ .whitespace = .indent_1 });
    const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{args[4]});
    try cwd.writeFile(io, .{ .sub_path = partial, .data = bytes });
    try cwd.rename(partial, cwd, args[4], io);
    std.debug.print("json-capture: cases={d} unstable_outputs={d}\n", .{ cases.items.len, unstable });
}
