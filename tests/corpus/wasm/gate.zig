//! B39 gate, `zig build wasm`: runs okcircom on every case of `tests/corpus/wasm/goldens.json` and
//! `tests/corpus/real/wasm.json` (`tools/reference/json_capture.zig` captures with `--wasm`/`--wat`) and
//! compares the exit code, stdout, stderr and every created file by SHA-256. A case okcircom rejects naming
//! B39 is a gap and must write nothing; a reference rejection must be rejected too and write nothing (its
//! report is the console gates' concern). Anything else that differs is a failure.
//!
//!   wasm-gate OKCIRCOM REPO_ROOT CIRCOMLIB WORK_DIR [FILTER]
const std = @import("std");

const Dir = std.Io.Dir;

const File = struct { path: []const u8, bytes: []const u8 };
const Output = struct { path: []const u8, sha256: []const u8, byte_length: u64, stable: bool, entries_sha256: ?[]const u8 = null, constants_sha256: ?[]const u8 = null, bytes: ?[]const u8 = null };
const Case = struct {
    id: []const u8,
    dir: []const u8 = "",
    files: []const File = &.{},
    directories: []const []const u8 = &.{},
    args: []const []const u8,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8,
    console_stable: bool,
    outputs: []const Output,
};
const Goldens = struct { binary_sha256: []const u8, version: []const u8, repetitions: u32, cases: []const Case };
const Manifest = struct { sources: []const struct { file: struct { path: []const u8 } } };

/// The fewest exact cases; a change that loses one fails the gate.
const minimum_exact = 313;

/// Gaps okcircom does not reject before generating, with the owner. B39: a read circom's analysis folds
/// that okcircom's sees as unknown (`EscalarMulW4Table` reassigns `dbl` from a folded `pointAdd` in a loop;
/// the arrays lane keeps its cells stale, so later reads stay loads where circom has constants), and array
/// stores the arrays lane lowers differently (arguments of `main`, stores of a shorter array). B42: custom
/// templates, which okcircom rejects while the reference compiles them. A listed case fails if it starts
/// matching.
const known_gaps = [_][]const u8{
    "circomlib/escalarmul_old_o0",     "circomlib/escalarmul_old_o1",     "circomlib/escalarmulw4table_o0", "circomlib/escalarmulw4table_o1",
    "circomlib/pedersen_old_500_o0",   "circomlib/pedersen_old_500_o1",   "circomlib/pedersen_old_o0",      "circomlib/pedersen_old_o1",
    "arrays/array_main_args_o0",       "arrays/array_main_args_o1",       "arrays/array_weak_stores_o0",    "arrays/array_weak_stores_o1",
    "adversarial/custom_templates_o0", "adversarial/custom_templates_o1",
};

/// Cases whose reference output cannot be reproduced, with why. A listed case fails if it starts matching.
const deliberate = [_]struct { []const u8, []const u8 }{
    .{ "buses/bus_edges_o0", "the reference panics in get_info_buses (divide by zero), printing its thread id" },
    .{ "buses/bus_edges_o1", "the reference panics in get_info_buses (divide by zero), printing its thread id" },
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

const Verdict = union(enum) { exact, rejected, gap, failure: []const u8 };

fn judge(arena: std.mem.Allocator, case: Case, exit: u8, stdout: []const u8, stderr: []const u8, files: []const File) !Verdict {
    // A feature okcircom names a backlog owner for: B39 for wasm constructs, another bucket for the rest.
    if (exit == 1 and std.mem.indexOf(u8, stderr, "not implemented yet (owner B") != null) {
        if (files.len != 0) return .{ .failure = try std.fmt.allocPrint(arena, "an unimplemented-feature rejection wrote {d} files", .{files.len}) };
        return .gap;
    }
    if (exit != case.exit) return .{ .failure = try std.fmt.allocPrint(arena, "exit {d}, the reference exited {d}\nstderr:\n{s}", .{ exit, case.exit, stderr }) };
    if (case.exit != 0) {
        if (files.len != 0) return .{ .failure = try std.fmt.allocPrint(arena, "a rejection wrote {d} files", .{files.len}) };
        return .rejected;
    }
    if (!std.mem.eql(u8, stdout, case.stdout)) return .{ .failure = try std.fmt.allocPrint(arena, "stdout:\n{s}\nreference stdout:\n{s}", .{ stdout, case.stdout }) };
    const console_gap = for (console_gaps) |id| {
        if (std.mem.eql(u8, id, case.id)) break true;
    } else false;
    if (!console_gap and !std.mem.eql(u8, try unstaged(arena, stderr), try unstaged(arena, case.stderr))) return .{ .failure = try std.fmt.allocPrint(arena, "stderr:\n{s}\nreference stderr:\n{s}", .{ stderr, case.stderr }) };
    if (files.len != case.outputs.len) return .{ .failure = try std.fmt.allocPrint(arena, "{d} files written, the reference wrote {d}", .{ files.len, case.outputs.len }) };
    for (files, case.outputs) |file, output| {
        if (!std.mem.eql(u8, file.path, output.path)) return .{ .failure = try std.fmt.allocPrint(arena, "wrote {s}, the reference wrote {s}", .{ file.path, output.path }) };
        if (std.mem.eql(u8, &hexDigest(file.bytes), output.sha256)) continue;
        // `--json` and the substitution log have their own gates; here only wasm outputs must match.
        if (output.entries_sha256 != null) continue;
        return .{ .failure = try std.fmt.allocPrint(arena, "{s} differs ({d} bytes, the reference wrote {d})", .{ file.path, file.bytes.len, output.byte_length }) };
    }
    return .exact;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5 and args.len != 6) {
        std.log.err("usage: wasm-gate OKCIRCOM REPO_ROOT CIRCOMLIB WORK_DIR [FILTER]", .{});
        std.process.exit(2);
    }
    const cwd = Dir.cwd();
    const exe = try cwd.realPathFileAlloc(io, args[1], arena);
    var repo = try cwd.openDir(io, args[2], .{});
    defer repo.close(io);
    var library: ?Dir = cwd.openDir(io, args[3], .{}) catch null;
    defer if (library) |*l| l.close(io);
    try cwd.createDirPath(io, args[4]);
    var work = try cwd.openDir(io, args[4], .{});
    defer work.close(io);
    const filter: ?[]const u8 = if (args.len == 6) args[5] else null;

    var totals = struct { cases: u32 = 0, exact: u32 = 0, rejected: u32 = 0, gaps: u32 = 0, deliberate: u32 = 0, failures: u32 = 0, skipped: u32 = 0 }{};
    for ([_][]const u8{ "tests/corpus/wasm/goldens.json", "tests/corpus/real/wasm.json" }) |golden_path| {
        const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, try repo.readFileAlloc(io, golden_path, arena, .limited(1 << 28)), .{});
        for (goldens.cases) |case| {
            if (filter) |f| if (std.mem.indexOf(u8, case.id, f) == null) continue;
            if (std.mem.startsWith(u8, case.dir, "tests/corpus/real/") and library == null) {
                totals.skipped += 1;
                continue;
            }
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
    std.debug.print("wasm: cases={d} exact={d} rejected={d} gaps={d} listed={d} failures={d} skipped={d}\n", .{ totals.cases, totals.exact, totals.rejected, totals.gaps, totals.deliberate, totals.failures, totals.skipped });
    if (totals.failures != 0) std.process.exit(1);
    if (filter == null and totals.exact < minimum_exact) {
        std.debug.print("wasm: exact={d} is below the floor {d}\n", .{ totals.exact, minimum_exact });
        std.process.exit(1);
    }
}
