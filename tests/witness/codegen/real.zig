//! The C1 real-world witness cases (`tests/corpus/real/projects.json`, see `tests/corpus/real/projects.zig`) for
//! the codegen gate: the manifest's cases with an input and a reference witness, their files staged as
//! projects.zig stages them (committed ones from `projects/sources/`, the rest through the mounts under REAL_SRC and
//! the circomlib clone, each checked against its digest) and resolved into sources by the compiler's own include
//! search (the `source` lane, without compiling) from the case's entry and `-l` paths.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const source = @import("source");

const Io = std.Io;
const Dir = Io.Dir;

pub const Digest = struct { sha256: []const u8, byte_length: u64 };
pub const Witness = struct { exit_code: i32, wtns: ?Digest, @"error": ?[]const u8 };
pub const Reference = struct { r1cs: ?Digest, witness: ?Witness = null };
pub const Case = struct {
    id: []const u8,
    entry: []const u8,
    libs: []const []const u8,
    mode: []const u8,
    files: []const []const u8,
    input: ?[]const u8,
    reference: ?Reference,
};
pub const File = struct { path: []const u8, sha256: []const u8, byte_length: u64, committed: bool };
pub const Mount = struct { prefix: []const u8, repo: ?[]const u8, directory: []const u8 };
pub const Record = struct {
    record_version: u32,
    mounts: []const Mount,
    files: []const File,
    cases: []const Case,
};

pub const Config = struct { circomlib: []const u8, real_src: []const u8 };

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

pub fn load(io: Io, arena: std.mem.Allocator, corpus: Dir) !Record {
    const record = try std.json.parseFromSliceLeaky(Record, arena, try corpus.readFileAlloc(io, "projects.json", arena, .limited(1 << 26)), .{ .ignore_unknown_fields = true });
    if (record.record_version != 2) return error.InvalidManifest;
    return record;
}

/// The case's reference witness when it has an input to run.
pub fn witness(case: Case) ?Witness {
    if (case.input == null) return null;
    const expected = case.reference orelse return null;
    return expected.witness;
}

pub fn options(case: Case) !api.CompileOptions {
    for ([_]struct { []const u8, @FieldType(api.CompileOptions, "optimization") }{ .{ "O0", .O0 }, .{ "O1", .O1 }, .{ "O2", .O2 } }) |mode| {
        if (std.mem.eql(u8, case.mode, mode[0])) return .{ .optimization = mode[1] };
    }
    return error.InvalidManifest;
}

/// The bytes of staged `file`: committed under `projects/sources/`, else read through its mount.
fn readStaged(io: Io, arena: std.mem.Allocator, corpus: Dir, config: Config, mounts: []const Mount, file: File) ![]const u8 {
    if (file.committed) return corpus.readFileAlloc(io, try std.fmt.allocPrint(arena, "projects/sources/{s}", .{file.path}), arena, .limited(1 << 24));
    const mount = for (mounts) |mount| {
        if (std.mem.startsWith(u8, file.path, mount.prefix)) break mount;
    } else return error.InvalidManifest;
    const repo = mount.repo orelse return error.InvalidManifest;
    const root = if (std.mem.eql(u8, repo, "circomlib")) config.circomlib else try std.fs.path.join(arena, &.{ config.real_src, repo });
    const path = try std.fs.path.join(arena, &.{ root, mount.directory, file.path[mount.prefix.len..] });
    return Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 24)) catch |err| {
        std.debug.print(
            \\codegen-circomlib: {s}: {t}; clone {s} into {s} as projects.json's `repos` names it
            \\  (`git -c core.hooksPath=/dev/null clone --depth 1 ...`), or pass --real-src PATH (or REAL_SRC).
            \\
        , .{ path, err, repo, root });
        std.process.exit(2);
    };
}

/// Reads and checks every file of `cases` before anything runs; a file that differs from its pinned bytes
/// exits 2. Returns the bytes by path.
pub fn check(io: Io, arena: std.mem.Allocator, corpus: Dir, config: Config, record: Record, cases: []const Case) !std.StringHashMapUnmanaged([]const u8) {
    var files: std.StringHashMapUnmanaged(File) = .empty;
    for (record.files) |file| try files.put(arena, file.path, file);
    var checked: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (cases) |case| {
        for (case.files) |path| {
            if (checked.contains(path)) continue;
            const file = files.get(path) orelse return error.InvalidManifest;
            const bytes = try readStaged(io, arena, corpus, config, record.mounts, file);
            if (bytes.len != file.byte_length or !std.mem.eql(u8, &hexDigest(bytes), file.sha256)) {
                std.debug.print("codegen-circomlib: staging real/{s}: {s} differs from the pinned bytes; the clone is not at projects.json's commit\n", .{ case.id, path });
                std.process.exit(2);
            }
            try checked.put(arena, path, bytes);
        }
    }
    return checked;
}

/// Writes `case`'s checked files under `stage` and resolves its sources from its entry and `-l` paths, the main
/// file first, into `arena`. `stage` is removed afterwards.
pub fn sources(io: Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, checked: std.StringHashMapUnmanaged([]const u8), case: Case, stage: []const u8) ![]const api.Source {
    const cwd = Dir.cwd();
    cwd.deleteTree(io, stage) catch {};
    defer cwd.deleteTree(io, stage) catch {};
    try cwd.createDirPath(io, stage);
    var root = try cwd.openDir(io, stage, .{});
    defer root.close(io);
    for (case.files) |path| {
        if (std.fs.path.dirname(path)) |parent| try root.createDirPath(io, parent);
        try root.writeFile(io, .{ .sub_path = path, .data = checked.get(path).? });
    }
    const include_dirs = try arena.alloc([]const u8, case.libs.len);
    for (include_dirs, case.libs) |*dir, lib| dir.* = try std.fs.path.join(arena, &.{ stage, lib });
    var resolved = try source.resolve(gpa, io, .{ .entry = try std.fs.path.join(arena, &.{ stage, case.entry }), .include_dirs = include_dirs, .max_bytes = circom.default_max_bytes, .max_files = circom.default_max_files });
    defer resolved.deinit();
    const out = try arena.alloc(api.Source, resolved.value.len);
    for (out, resolved.value) |*copy, resolved_source| copy.* = .{
        .id = resolved_source.id,
        .path = try arena.dupe(u8, resolved_source.path),
        .bytes = try arena.dupe(u8, resolved_source.bytes),
        .includes = if (resolved_source.includes) |includes| try arena.dupe(api.SourceId, includes) else null,
    };
    return out;
}
