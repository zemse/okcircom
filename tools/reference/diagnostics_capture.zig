//! B41 diagnostics capture: `diagnostics-capture CIRCOM CORPUS_DIR OUT_DIR` runs the pinned reference once per
//! case of `CORPUS_DIR/cases.json`, each in a fresh copy of `CORPUS_DIR/cases/<dir or name>` under
//! `OUT_DIR/stage/<name>` as its working directory, and writes `OUT_DIR/goldens.json`: every case with its exit
//! code, stdout, stderr and the files it created. Circom names an included file by its canonical path, so the
//! stage's canonical path is replaced by `{root}` in both streams; the test substitutes its own run directory.
//! Each case runs `runs` times, as circom orders some reports by hash map iteration: `stderr` is the first of
//! the distinct stderr texts in byte order and `variants` the others. Never builds the reference.
const std = @import("std");
const Dir = std.Io.Dir;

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

/// Reference runs per case.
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

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.log.err("usage: {s} CIRCOM CORPUS_DIR OUT_DIR", .{if (args.len > 0) args[0] else "diagnostics-capture"});
        std.process.exit(2);
    }
    const cwd = Dir.cwd();
    const circom = try cwd.realPathFileAlloc(io, args[1], arena);
    var corpus = try cwd.openDir(io, args[2], .{});
    defer corpus.close(io);
    const plan = try std.json.parseFromSliceLeaky(Cases, arena, try corpus.readFileAlloc(io, "cases.json", arena, .limited(1 << 20)), .{});
    if (cwd.access(io, args[3], .{})) |_| {
        std.log.err("{s} exists; refusing to overwrite captures", .{args[3]});
        std.process.exit(2);
    } else |err| if (err != error.FileNotFound) return err;
    try cwd.createDirPath(io, args[3]);
    var out = try cwd.openDir(io, args[3], .{});
    defer out.close(io);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try cwd.readFileAlloc(io, circom, arena, .limited(1 << 30)), &digest, .{});
    const version = try std.process.run(arena, io, .{ .argv = &.{ circom, "--version" } });

    const captured = try arena.alloc(Captured, plan.cases.len);
    for (plan.cases, captured) |case, *entry| {
        var texts: std.ArrayList([]const u8) = .empty;
        for (0..runs) |run| {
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
            const stderr = try rooted(arena, result.stderr, root);
            const files = try created(arena, io, dir, sources);
            if (run == 0) {
                entry.* = .{ .name = case.name, .args = case.args, .gap = case.gap, .exit = exit, .stdout = stdout, .stderr = stderr, .variants = &.{}, .files = files };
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
    }
    const goldens: Goldens = .{
        .binary_sha256 = &std.fmt.bytesToHex(digest, .lower),
        .version = std.mem.trimEnd(u8, version.stdout, "\n"),
        .cases = captured,
    };
    try out.writeFile(io, .{ .sub_path = "goldens.json", .data = try std.json.Stringify.valueAlloc(arena, goldens, .{ .whitespace = .indent_2 }) });
}
