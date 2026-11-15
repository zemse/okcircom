//! B37 capture of `--json` and `--simplification_substitution`:
//!
//!   json-capture CIRCOM PLAN_JSON REPETITIONS OUT_JSON [CIRCOMLIB]
//!
//! For every case of the plan (schema `Plan`, e.g. `tests/corpus/json/cases.json`) runs the pinned reference
//! REPETITIONS times, each in a fresh staging directory, and writes OUT_JSON: per case its arguments, exit
//! code, stdout, stderr and every file the run created, by SHA-256 and length, with whether the repetitions
//! agreed byte for byte. A substitution log also records `entries_sha256` and, below O2, `constants_sha256`
//! (`json_log`), and under O2 `.r1cs` and `_constraints.json` record `rows_sha256`; repetitions must agree on
//! these even where the reference's order varies. Small files are inlined. A corpus case
//! takes a committed manifest's argv, without `drop`, plus `extra`; its sources come from the case directory,
//! and `circomlib/` paths from CIRCOMLIB. Never builds the reference.
const std = @import("std");
const manifest = @import("manifest");
const json_log = @import("json_log.zig");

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
    } = &.{},
};

pub const Output = struct {
    path: []const u8,
    sha256: []const u8,
    byte_length: u64,
    /// Every repetition wrote the same bytes.
    stable: bool,
    /// Substitution logs only: the order-insensitive digest, equal in every repetition.
    entries_sha256: ?[]const u8 = null,
    /// Substitution logs only: the constant substitutions in order, equal in every repetition. Null under O2,
    /// whose linear passes log constants in thread order too (`json_log.matchesDigests`).
    constants_sha256: ?[]const u8 = null,
    /// O2 `.r1cs` and `_constraints.json` only: the order-insensitive row digest (`json_log.rowsDigest`), equal
    /// in every repetition.
    rows_sha256: ?[]const u8 = null,
    /// The first repetition's bytes of a `.json` output at most `inline_limit` long.
    bytes: ?[]const u8 = null,
};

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
};

pub const Goldens = struct { binary_sha256: []const u8, version: []const u8, repetitions: u32, cases: []const Case };

pub const inline_limit = 2048;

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
    return .{ .exit = exit, .stdout = result.stdout, .stderr = result.stderr, .files = try created(arena, io, dir, staged) };
}

fn capture(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, work: Dir, circom: []const u8, repetitions: u32, staged: Staged, args: []const []const u8) !struct { Run, bool, []const Output } {
    const o2 = json_log.level(args) == .O2;
    var first: ?Run = null;
    var console_stable = true;
    var outputs: []Output = &.{};
    for (0..repetitions) |_| {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const run = try runOnce(scratch.allocator(), io, work, circom, staged, args);
        if (first) |reference| {
            if (run.exit != reference.exit or !std.mem.eql(u8, run.stdout, reference.stdout) or !std.mem.eql(u8, run.stderr, reference.stderr)) console_stable = false;
            if (run.files.len != outputs.len) return error.UnstableOutputs;
            for (run.files, outputs) |file, *output| {
                if (!std.mem.eql(u8, file.path, output.path)) return error.UnstableOutputs;
                if (!std.mem.eql(u8, &hexDigest(file.bytes), output.sha256)) output.stable = false;
                if (output.entries_sha256) |expected| {
                    const digest = (try json_log.entriesDigest(scratch.allocator(), file.bytes)) orelse return error.MalformedLog;
                    if (!std.mem.eql(u8, &digest, expected)) return error.UnstableLogEntries;
                    if (output.constants_sha256) |constants| {
                        if (!std.mem.eql(u8, &json_log.constantsDigest(file.bytes), constants)) return error.UnstableLogConstants;
                    }
                }
                if (output.rows_sha256) |expected| {
                    const digest = (try json_log.rowsDigest(scratch.allocator(), file.path, file.bytes)) orelse return error.MalformedRows;
                    if (!std.mem.eql(u8, &digest, expected)) return error.UnstableRows;
                }
            }
        } else {
            first = .{ .exit = run.exit, .stdout = try arena.dupe(u8, run.stdout), .stderr = try arena.dupe(u8, run.stderr), .files = &.{} };
            outputs = try arena.alloc(Output, run.files.len);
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
    return .{ first.?, console_stable, outputs };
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
    if (cwd.access(io, args[4], .{})) |_| {
        std.log.err("{s} exists; refusing to overwrite captures", .{args[4]});
        std.process.exit(2);
    } else |err| if (err != error.FileNotFound) return err;
    var library: ?Dir = if (args.len == 6) try cwd.openDir(io, args[5], .{}) else null;
    defer if (library) |*dir| dir.close(io);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try cwd.readFileAlloc(io, circom, arena, .limited(1 << 30)), &digest, .{});
    const version = try std.process.run(arena, io, .{ .argv = &.{ circom, "--version" } });

    const work_path = try std.fmt.allocPrint(arena, "{s}.work", .{args[4]});
    try cwd.createDirPath(io, work_path);
    var work = try cwd.openDir(io, work_path, .{});
    defer work.close(io);

    var cases: std.ArrayList(Case) = .empty;
    var unstable: u32 = 0;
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
            const staged: Staged = .{ .files = files, .directories = &.{output_dir} };
            const run, const console_stable, const outputs = try capture(gpa, arena, io, work, circom, repetitions, staged, case_args.items);
            for (outputs) |output| if (!output.stable) {
                unstable += 1;
            };
            const id = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ set.name, name, set.label });
            try cases.append(arena, .{ .id = id, .dir = try std.fs.path.join(arena, &.{ set.corpus, name }), .args = case_args.items, .exit = run.exit, .stdout = run.stdout, .stderr = run.stderr, .console_stable = console_stable, .outputs = outputs });
            std.debug.print("{s} exit={d} outputs={d}{s}\n", .{ id, run.exit, outputs.len, if (console_stable) "" else " console-unstable" });
        }
    }
    for (plan.inline_cases) |entry| {
        const staged: Staged = .{ .files = entry.files, .directories = entry.directories };
        const run, const console_stable, const outputs = try capture(gpa, arena, io, work, circom, repetitions, staged, entry.args);
        for (outputs) |output| if (!output.stable) {
            unstable += 1;
        };
        try cases.append(arena, .{ .id = entry.id, .files = entry.files, .directories = entry.directories, .args = entry.args, .exit = run.exit, .stdout = run.stdout, .stderr = run.stderr, .console_stable = console_stable, .outputs = outputs });
        std.debug.print("{s} exit={d} outputs={d}{s}\n", .{ entry.id, run.exit, outputs.len, if (console_stable) "" else " console-unstable" });
    }
    cwd.deleteTree(io, work_path) catch {};
    const goldens: Goldens = .{
        .binary_sha256 = &std.fmt.bytesToHex(digest, .lower),
        .version = std.mem.trimEnd(u8, version.stdout, "\n"),
        .repetitions = repetitions,
        .cases = cases.items,
    };
    try cwd.writeFile(io, .{ .sub_path = args[4], .data = try std.json.Stringify.valueAlloc(arena, goldens, .{ .whitespace = .indent_1 }) });
    std.debug.print("json-capture: cases={d} unstable_outputs={d}\n", .{ cases.items.len, unstable });
}
