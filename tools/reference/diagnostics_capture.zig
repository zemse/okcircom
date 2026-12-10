//! B41 diagnostics capture: `diagnostics-capture CIRCOM CORPUS_DIR OUT_DIR` runs the pinned reference once per
//! case of `CORPUS_DIR/cases.json`, each in a fresh copy of `CORPUS_DIR/cases/<dir or name>` under
//! `OUT_DIR/stage/<name>` as its working directory, and writes `OUT_DIR/goldens.json`: every case with its exit
//! code, stdout, stderr and the files it created. Circom names an included file by its canonical path, so the
//! stage's canonical path is replaced by `{root}` in both streams; the test substitutes its own run directory.
//! Each case runs `runs` times (`--runs N` sets another count), as circom orders some reports by hash map
//! iteration: `stderr` is the first of the distinct stderr texts in byte order and `variants` the others. A Rust
//! panic message's thread id, new on every run, is written `{thread}` (`cli_capture.threadless`).
//! Never builds the reference.
//! `--only NAME[,NAME...]` (repeatable) runs only the named cases and takes every other case's entry from
//! `CORPUS_DIR/goldens.json` as it is, so adding a fixture does not resample the others' variants.
//! A plan giving two cases one name fails before any run, as does, with `--only`, a goldens.json doing so.
const std = @import("std");
const Dir = std.Io.Dir;
const cli_capture = @import("cli_capture.zig");

/// `dir` names the case directory under `cases/` when several cases share one; it defaults to `name`.
pub const Case = struct { name: []const u8, dir: []const u8 = "", args: []const []const u8, gap: []const u8 = "" };
pub const Cases = struct { cases: []const Case };

pub const Captured = struct {
    name: []const u8,
    args: []const []const u8,
    gap: []const u8,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8,
    variants: []const []const u8,
    files: []const []const u8,
};

/// Reference runs per case unless `--runs` gives another count.
pub const runs = 8;
pub const Goldens = struct { binary_sha256: []const u8, version: []const u8, cases: []const Captured };

/// The case's source files, relative to its directory, sorted.
pub fn listFiles(arena: std.mem.Allocator, io: std.Io, dir: Dir) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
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

/// Copies every file of `from` into `to`, creating directories.
pub fn copyTree(arena: std.mem.Allocator, io: std.Io, from: Dir, to: Dir) ![]const []const u8 {
    const files = try listFiles(arena, io, from);
    for (files) |path| {
        if (std.fs.path.dirname(path)) |parent| try to.createDirPath(io, parent);
        try to.writeFile(io, .{ .sub_path = path, .data = try from.readFileAlloc(io, path, arena, .limited(1 << 24)) });
    }
    return files;
}

/// The files under `dir` not in `sources`, sorted.
pub fn created(arena: std.mem.Allocator, io: std.Io, dir: Dir, sources: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (try listFiles(arena, io, dir)) |path| {
        for (sources) |source| {
            if (std.mem.eql(u8, source, path)) break;
        } else try list.append(arena, path);
    }
    return list.items;
}

/// `bytes` with every `root` replaced by `{root}`.
pub fn rooted(arena: std.mem.Allocator, bytes: []const u8, root: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, bytes, root, "{root}");
}

fn usage(program: []const u8) noreturn {
    std.log.err("usage: {s} CIRCOM CORPUS_DIR OUT_DIR [--runs N] [--only NAME[,NAME...]]...", .{program});
    std.process.exit(2);
}

/// Whether `name` is one of the comma-separated names in `only`.
fn listed(only: []const []const u8, name: []const u8) bool {
    for (only) |list| {
        var parts = std.mem.splitScalar(u8, list, ',');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, name)) return true;
        }
    }
    return false;
}

/// Runs `case` `count` times, each in a fresh copy of its directory under `out/stage/<name>`.
fn capture(arena: std.mem.Allocator, io: std.Io, circom: []const u8, corpus: Dir, out: Dir, case: Case, count: usize) !Captured {
    var entry: Captured = undefined;
    var texts: std.ArrayList([]const u8) = .empty;
    for (0..count) |run| {
        const name = try std.fmt.allocPrint(arena, "stage/{s}/{d}", .{ case.name, run });
        try out.createDirPath(io, name);
        var dir = try out.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        var source = try corpus.openDir(io, try std.fmt.allocPrint(arena, "cases/{s}", .{if (case.dir.len > 0) case.dir else case.name}), .{ .iterate = true });
        defer source.close(io);
        const sources = try copyTree(arena, io, source, dir);
        const root = try dir.realPathFileAlloc(io, ".", arena);
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{circom}, case.args });
        const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
        const exit: u8 = switch (result.term) {
            .exited => |code| code,
            else => return error.ReferenceCrashed,
        };
        const stdout = try rooted(arena, result.stdout, root);
        const stderr = try cli_capture.threadless(arena, try rooted(arena, result.stderr, root));
        const files = try created(arena, io, dir, sources);
        if (run == 0) {
            entry = .{ .name = case.name, .args = case.args, .gap = case.gap, .exit = exit, .stdout = stdout, .stderr = stderr, .variants = &.{}, .files = files };
        } else if (exit != entry.exit or !std.mem.eql(u8, stdout, entry.stdout) or files.len != entry.files.len) {
            std.log.err("{s}: the reference's exit code, stdout or files vary between runs", .{case.name});
            return error.ReferenceVaries;
        }
        for (texts.items) |text| {
            if (std.mem.eql(u8, text, stderr)) break;
        } else try texts.append(arena, stderr);
    }
    std.mem.sort([]const u8, texts.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    entry.stderr = texts.items[0];
    entry.variants = texts.items[1..];
    return entry;
}

fn render(arena: std.mem.Allocator, goldens: Goldens) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, goldens, .{ .whitespace = .indent_2 });
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const program = if (args.len > 0) args[0] else "diagnostics-capture";
    var positional: std.ArrayList([]const u8) = .empty;
    var only: std.ArrayList([]const u8) = .empty;
    var count: usize = runs;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--only")) {
            index += 1;
            if (index >= args.len) usage(program);
            try only.append(arena, args[index]);
        } else if (std.mem.eql(u8, args[index], "--runs")) {
            index += 1;
            if (index >= args.len) usage(program);
            count = std.fmt.parseUnsigned(usize, args[index], 10) catch usage(program);
            if (count == 0) usage(program);
        } else try positional.append(arena, args[index]);
    }
    if (positional.items.len != 3) usage(program);
    const cwd = Dir.cwd();
    const circom = try cwd.realPathFileAlloc(io, positional.items[0], arena);
    var corpus = try cwd.openDir(io, positional.items[1], .{});
    defer corpus.close(io);
    const plan = try std.json.parseFromSliceLeaky(Cases, arena, try corpus.readFileAlloc(io, "cases.json", arena, .limited(1 << 20)), .{});
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (plan.cases) |case| if (try seen.fetchPut(arena, case.name, {}) != null) {
        std.log.err("{s}/cases.json: two cases have the name {s}", .{ positional.items[1], case.name });
        std.process.exit(1);
    };
    for (only.items) |list| {
        var parts = std.mem.splitScalar(u8, list, ',');
        while (parts.next()) |part| {
            for (plan.cases) |case| {
                if (std.mem.eql(u8, case.name, part)) break;
            } else {
                std.log.err("--only {s}: no such case in cases.json", .{part});
                std.process.exit(2);
            }
        }
    }
    if (cwd.access(io, positional.items[2], .{})) |_| {
        std.log.err("{s} exists; refusing to overwrite captures", .{positional.items[2]});
        std.process.exit(2);
    } else |err| if (err != error.FileNotFound) return err;

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try cwd.readFileAlloc(io, circom, arena, .limited(1 << 30)), &digest, .{});
    const version = try std.process.run(arena, io, .{ .argv = &.{ circom, "--version" } });
    const hex = std.fmt.bytesToHex(digest, .lower);
    const binary_sha256: []const u8 = &hex;
    const version_line = std.mem.trimEnd(u8, version.stdout, "\n");

    var previous: ?Goldens = null;
    if (only.items.len > 0) {
        const bytes = try corpus.readFileAlloc(io, "goldens.json", arena, .limited(1 << 26));
        const parsed = try std.json.parseFromSliceLeaky(Goldens, arena, bytes, .{});
        var kept: std.StringHashMapUnmanaged(void) = .empty;
        for (parsed.cases) |case| if (try kept.fetchPut(arena, case.name, {}) != null) {
            std.log.err("{s}/goldens.json: two cases have the name {s}; recapture without --only", .{ positional.items[1], case.name });
            std.process.exit(2);
        };
        if (!std.mem.eql(u8, try render(arena, parsed), bytes)) {
            std.log.err("goldens.json does not round-trip byte for byte; recapture without --only", .{});
            std.process.exit(2);
        }
        if (!std.mem.eql(u8, parsed.binary_sha256, binary_sha256) or !std.mem.eql(u8, parsed.version, version_line)) {
            std.log.err("goldens.json was captured from another binary; recapture without --only", .{});
            std.process.exit(2);
        }
        previous = parsed;
    }

    try cwd.createDirPath(io, positional.items[2]);
    var out = try cwd.openDir(io, positional.items[2], .{});
    defer out.close(io);

    const captured = try arena.alloc(Captured, plan.cases.len);
    for (plan.cases, captured) |case, *entry| {
        if (previous == null or listed(only.items, case.name)) {
            entry.* = try capture(arena, io, circom, corpus, out, case, count);
            continue;
        }
        for (previous.?.cases) |kept| {
            if (std.mem.eql(u8, kept.name, case.name)) {
                entry.* = kept;
                break;
            }
        } else {
            std.log.err("{s}: not in goldens.json; name it with --only", .{case.name});
            std.process.exit(2);
        }
    }
    const goldens: Goldens = .{ .binary_sha256 = binary_sha256, .version = version_line, .cases = captured };
    try out.writeFile(io, .{ .sub_path = "goldens.json", .data = try render(arena, goldens) });
}
