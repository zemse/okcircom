//! B35 CLI capture: `cli-capture CIRCOM CASES_JSON OUT_DIR` runs the pinned reference once per case of
//! `tests/corpus/cli/cases.json`, each in a fresh copy of the fixture under `OUT_DIR/stage/<n>`, invoked
//! through a symlink named `okcircom` so clap prints that program name, and writes `OUT_DIR/goldens.json`:
//! every case with its exit code, stdout, stderr and the files it created. A case's `setup` adds directories,
//! then files, after the fixture, such as an entry blocking an output; a setup file still there afterwards is
//! listed among the created files and must keep its bytes. Never builds the reference.
const std = @import("std");
const Dir = std.Io.Dir;

pub const File = struct { path: []const u8, bytes: []const u8 };
pub const Fixture = struct { files: []const File, directories: []const []const u8 };
pub const Expect = enum { exact, help, rejected, unsupported, listed };
/// `reason` says why a `listed` case differs from the reference.
pub const Case = struct { args: []const []const u8, expect: Expect, bucket: []const u8 = "", setup: ?Fixture = null, reason: ?[]const u8 = null };
pub const Cases = struct { fixture: Fixture, cases: []const Case };

pub const Captured = struct {
    args: []const []const u8,
    expect: Expect,
    bucket: []const u8,
    setup: ?Fixture = null,
    reason: ?[]const u8 = null,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8,
    files: []const []const u8,
};
pub const Goldens = struct { binary_sha256: []const u8, version: []const u8, fixture: Fixture, cases: []const Captured };

/// Writes the fixture files and directories into `dir`.
pub fn stage(io: std.Io, dir: Dir, fixture: Fixture) !void {
    for (fixture.files) |file| try dir.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
    for (fixture.directories) |path| try dir.createDirPath(io, path);
}

/// Writes a case's setup into `dir` after the fixture: its directories, then its files.
pub fn stageSetup(io: std.Io, dir: Dir, setup: Fixture) !void {
    for (setup.directories) |path| try dir.createDirPath(io, path);
    for (setup.files) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
    }
}

/// Whether every setup file still in `dir` holds the bytes the setup wrote.
pub fn setupKept(arena: std.mem.Allocator, io: std.Io, dir: Dir, setup: Fixture) !bool {
    for (setup.files) |file| {
        const stat = dir.statFile(io, file.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        if (stat.kind != .file) continue;
        const bytes = try dir.readFileAlloc(io, file.path, arena, .limited(1 << 20));
        if (!std.mem.eql(u8, bytes, file.bytes)) return false;
    }
    return true;
}

/// The files under `dir` that the fixture did not create, sorted.
pub fn created(arena: std.mem.Allocator, io: std.Io, dir: Dir, fixture: Fixture) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const known = for (fixture.files) |file| {
            if (std.mem.eql(u8, file.path, entry.path)) break true;
        } else false;
        if (known or std.mem.eql(u8, entry.path, "okcircom")) continue;
        try list.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return list.items;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.log.err("usage: {s} CIRCOM CASES_JSON OUT_DIR", .{if (args.len > 0) args[0] else "cli-capture"});
        std.process.exit(2);
    }
    const cwd = Dir.cwd();
    const circom = try cwd.realPathFileAlloc(io, args[1], arena);
    const plan = try std.json.parseFromSliceLeaky(Cases, arena, try cwd.readFileAlloc(io, args[2], arena, .limited(1 << 20)), .{});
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
    for (plan.cases, captured, 0..) |case, *entry, index| {
        const name = try std.fmt.allocPrint(arena, "stage/{d}", .{index});
        try out.createDirPath(io, name);
        var dir = try out.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        try stage(io, dir, plan.fixture);
        if (case.setup) |setup| try stageSetup(io, dir, setup);
        try dir.symLink(io, circom, "okcircom", .{});
        // The link's own path, not its target, so the reference sees `okcircom` as its name.
        const program = try std.fs.path.join(arena, &.{ try dir.realPathFileAlloc(io, ".", arena), "okcircom" });
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{program}, case.args });
        const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
        const exit: u8 = switch (result.term) {
            .exited => |code| code,
            else => return error.ReferenceCrashed,
        };
        if (case.setup) |setup| if (!try setupKept(arena, io, dir, setup)) {
            std.log.err("case {d}: the reference rewrote a setup file", .{index});
            return error.SetupChanged;
        };
        entry.* = .{ .args = case.args, .expect = case.expect, .bucket = case.bucket, .setup = case.setup, .reason = case.reason, .exit = exit, .stdout = result.stdout, .stderr = result.stderr, .files = try created(arena, io, dir, plan.fixture) };
    }
    const goldens: Goldens = .{
        .binary_sha256 = &std.fmt.bytesToHex(digest, .lower),
        .version = std.mem.trimEnd(u8, version.stdout, "\n"),
        .fixture = plan.fixture,
        .cases = captured,
    };
    try out.writeFile(io, .{ .sub_path = "goldens.json", .data = try std.json.Stringify.valueAlloc(arena, goldens, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }) });
}
