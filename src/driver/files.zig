//! Filesystem `Publication` for compiled artifacts in one output directory. Artifacts are written and synced
//! into a fresh staging directory inside it, then promoted by rename. A prior regular file at a target name is
//! first moved aside into staging and restored if any promotion fails, so a failed publication leaves the
//! previous set in place. Separate renames are not one atomic multi-file operation: a crash mid-commit can
//! leave a mixed set, and no directory sync makes the promotion durable.
const std = @import("std");
const api = @import("api");
const Publication = @import("root.zig").Publication;

const Io = std.Io;
const Dir = Io.Dir;

pub const max_artifacts = std.enums.values(api.ArtifactKind).len;
pub const stage_prefix = ".okcircom-stage-";

/// Largest single write: Darwin's `write` and `writev` fail with EINVAL past `maxInt(i32)` bytes, and Linux
/// moves at most this many per call. Zig 0.17.1's streaming file write passes the whole slice as one iovec.
pub const max_write = 0x7ffff000;

/// `File.writeStreamingAll` in chunks of at most `max_write` bytes.
pub fn writeAll(io: Io, file: Io.File, bytes: []const u8) Io.File.Writer.Error!void {
    var index: usize = 0;
    while (index < bytes.len) {
        const end = index + @min(bytes.len - index, max_write);
        try file.writeStreamingAll(io, bytes[index..end]);
        index = end;
    }
}

/// `File.writePositionalAll` in chunks of at most `max_write` bytes.
pub fn writePositionalAll(io: Io, file: Io.File, bytes: []const u8, offset: u64) Io.File.WritePositionalError!void {
    var index: usize = 0;
    while (index < bytes.len) {
        const end = index + @min(bytes.len - index, max_write);
        try file.writePositionalAll(io, bytes[index..end], offset + index);
        index = end;
    }
}

/// `writer.writeAll` in chunks of at most `max_write` bytes, for a file writer that hands each slice to one
/// `writev`; its buffer adds at most a few KiB to each call.
pub fn writeChunks(writer: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    var index: usize = 0;
    while (index < bytes.len) {
        const end = index + @min(bytes.len - index, max_write);
        try writer.writeAll(bytes[index..end]);
        index = end;
    }
}

/// `Dir.writeFile` through `writeAll`.
pub fn writeFile(io: Io, dir: Dir, sub_path: []const u8, bytes: []const u8) Dir.WriteFileError!void {
    const file = try dir.createFile(io, sub_path, .{});
    defer file.close(io);
    try writeAll(io, file, bytes);
}

pub const Directory = struct {
    io: Io,
    /// The output directory; borrowed, not closed.
    dir: Dir,
    stage_name: [stage_prefix.len + 16]u8 = undefined,
    staging: ?Dir = null,
    names: [max_artifacts][]const u8 = undefined,
    count: usize = 0,
    /// Per artifact: a prior file moved aside into staging, and whether the new file is in place.
    moved: [max_artifacts]bool = @splat(false),
    promoted: [max_artifacts]bool = @splat(false),
    committed: bool = false,

    pub fn init(io: Io, dir: Dir) Directory {
        return .{ .io = io, .dir = dir };
    }

    pub fn publication(self: *Directory) Publication {
        return .{ .context = self, .stageFn = begin, .writeFn = write, .commitFn = commit, .abortFn = abort };
    }

    fn begin(raw: *anyopaque) api.Failure!void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        if (self.staging != null or self.committed) return error.InvalidCircuit;
        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        self.stage_name = (stage_prefix ++ "0000000000000000").*;
        @memcpy(self.stage_name[stage_prefix.len..], &std.fmt.bytesToHex(nonce, .lower));
        self.dir.createDir(self.io, &self.stage_name, .default_dir) catch return error.Io;
        self.staging = self.dir.openDir(self.io, &self.stage_name, .{ .follow_symlinks = false }) catch {
            self.dir.deleteDir(self.io, &self.stage_name) catch {};
            return error.Io;
        };
    }

    /// Adds `metadata.path` to the set as `write` does and returns its new staged file, for an artifact written
    /// in pieces; the caller writes, syncs and closes it.
    pub fn create(self: *Directory, metadata: api.ArtifactMetadata) api.Failure!Io.File {
        const staging = self.staging orelse return error.InvalidCircuit;
        if (self.count == max_artifacts or !self.plainName(metadata.path)) return error.InvalidCircuit;
        for (self.names[0..self.count]) |name| if (std.mem.eql(u8, name, metadata.path)) return error.InvalidCircuit;
        self.names[self.count] = metadata.path;
        self.count += 1;
        return staging.createFile(self.io, metadata.path, .{ .exclusive = true }) catch error.Io;
    }

    /// One path component, as `driver.artifactName` allows, that is neither the staging directory nor a prior
    /// file's name inside it.
    fn plainName(self: *const Directory, name: []const u8) bool {
        if (!@import("root.zig").artifactName(name) or std.mem.eql(u8, name, &self.stage_name)) return false;
        for (0..max_artifacts) |index| if (std.mem.eql(u8, name, priorName(index))) return false;
        return true;
    }

    fn write(raw: *anyopaque, metadata: api.ArtifactMetadata, bytes: []const u8) api.Failure!void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        const file = try self.create(metadata);
        defer file.close(self.io);
        writeAll(self.io, file, bytes) catch return error.Io;
        file.sync(self.io) catch return error.Io;
    }

    fn commit(raw: *anyopaque) api.Failure!void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        const staging = self.staging orelse return error.InvalidCircuit;
        const names = self.names[0..self.count];
        var exists: [max_artifacts]bool = @splat(false);
        for (names, exists[0..names.len]) |name, *found| {
            const stat = self.dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return error.Io,
            };
            // Never replace a directory, symlink or device.
            if (stat.kind != .file) return error.Io;
            found.* = true;
        }
        errdefer self.rollback();
        for (names, exists[0..names.len], 0..) |name, found, index| {
            if (!found) continue;
            self.dir.rename(name, staging, priorName(index), self.io) catch return error.Io;
            self.moved[index] = true;
        }
        for (names, 0..) |name, index| {
            staging.rename(name, self.dir, name, self.io) catch return error.Io;
            self.promoted[index] = true;
        }
        self.committed = true;
        self.discard();
    }

    /// Idempotent: undoes any partial promotion, then removes staging. Never fails; leftovers stay unreferenced.
    fn abort(raw: *anyopaque) void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        if (self.committed) return;
        self.rollback();
        self.discard();
    }

    fn rollback(self: *Directory) void {
        const staging = self.staging orelse return;
        for (self.names[0..self.count], 0..) |name, index| {
            if (self.promoted[index]) {
                self.dir.rename(name, staging, name, self.io) catch |err| warn("cannot withdraw", name, err);
                self.promoted[index] = false;
            }
            if (self.moved[index]) {
                staging.rename(priorName(index), self.dir, name, self.io) catch |err| warn("cannot restore", name, err);
                self.moved[index] = false;
            }
        }
    }

    fn discard(self: *Directory) void {
        const staging = self.staging orelse return;
        staging.close(self.io);
        self.staging = null;
        self.dir.deleteTree(self.io, &self.stage_name) catch |err| warn("orphan staging directory", &self.stage_name, err);
    }
};

fn priorName(index: usize) []const u8 {
    const names = comptime names: {
        var list: [max_artifacts][]const u8 = undefined;
        for (&list, 0..) |*name, slot| name.* = std.fmt.comptimePrint(".prior-{d}", .{slot});
        break :names list;
    };
    return names[index];
}

fn warn(what: []const u8, name: []const u8, err: anyerror) void {
    std.log.warn("okcircom: {s} {s}: {t}", .{ what, name, err });
}

const testing = std.testing;
const publish = @import("root.zig").publish;
const Artifact = @import("root.zig").Artifact;

fn artifact(kind: api.ArtifactKind, path: []const u8, bytes: []const u8) Artifact {
    return .{ .metadata = .{ .kind = kind, .path = path, .byte_length = bytes.len }, .bytes = bytes };
}

fn expectContents(dir: Dir, path: []const u8, expected: []const u8) !void {
    const bytes = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 10));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

/// Entry names in `dir`, sorted, joined by spaces.
fn listing(dir: Dir, buffer: []u8) ![]const u8 {
    var names: [8][]const u8 = undefined;
    var storage: [8][64]u8 = undefined;
    var count: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(testing.io)) |entry| {
        @memcpy(storage[count][0..entry.name.len], entry.name);
        names[count] = storage[count][0..entry.name.len];
        count += 1;
    }
    std.mem.sortUnstable([]const u8, names[0..count], {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    var writer: Io.Writer = .fixed(buffer);
    for (names[0..count], 0..) |name, index| try writer.print("{s}{s}", .{ if (index == 0) "" else " ", name });
    return writer.buffered();
}

test "a published set replaces prior files and leaves no staging" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.r1cs", .data = "old" });
    var directory: Directory = .init(testing.io, tmp.dir);
    try publish(directory.publication(), &.{ artifact(.r1cs, "main.r1cs", "new r1cs"), artifact(.sym, "main.sym", "new sym") });
    try expectContents(tmp.dir, "main.r1cs", "new r1cs");
    try expectContents(tmp.dir, "main.sym", "new sym");
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("main.r1cs main.sym", try listing(tmp.dir, &buffer));
}

test "a target that is not a regular file aborts before replacing anything" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.r1cs", .data = "old" });
    try tmp.dir.createDir(testing.io, "main.sym", .default_dir);
    var directory: Directory = .init(testing.io, tmp.dir);
    try testing.expectError(error.Io, publish(directory.publication(), &.{ artifact(.r1cs, "main.r1cs", "new"), artifact(.sym, "main.sym", "new") }));
    try expectContents(tmp.dir, "main.r1cs", "old");
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("main.r1cs main.sym", try listing(tmp.dir, &buffer));
}

test "a failed promotion restores the prior set" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.r1cs", .data = "old r1cs" });
    var directory: Directory = .init(testing.io, tmp.dir);
    const publication = directory.publication();
    try publication.stageFn(publication.context);
    const first = artifact(.r1cs, "main.r1cs", "new r1cs");
    const second = artifact(.sym, "main.sym", "new sym");
    try publication.writeFn(publication.context, first.metadata, first.bytes);
    try publication.writeFn(publication.context, second.metadata, second.bytes);
    // The second staged file vanishes, so its promotion fails after the first succeeded.
    try directory.staging.?.deleteFile(testing.io, "main.sym");
    try testing.expectError(error.Io, publication.commitFn(publication.context));
    publication.abortFn(publication.context);
    publication.abortFn(publication.context);
    try expectContents(tmp.dir, "main.r1cs", "old r1cs");
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("main.r1cs", try listing(tmp.dir, &buffer));
}

test "abort after staging writes nothing and invalid names are refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var directory: Directory = .init(testing.io, tmp.dir);
    const publication = directory.publication();
    try publication.stageFn(publication.context);
    const staged = artifact(.r1cs, "main.r1cs", "data");
    try publication.writeFn(publication.context, staged.metadata, staged.bytes);
    for ([_][]const u8{ "a/b", "", ".", "..", "main.r1cs", ".prior-0", &directory.stage_name }) |path| {
        try testing.expectError(error.InvalidCircuit, publication.writeFn(publication.context, artifact(.sym, path, "x").metadata, "x"));
    }
    publication.abortFn(publication.context);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("", try listing(tmp.dir, &buffer));
    var again: Directory = .init(testing.io, tmp.dir);
    try testing.expectError(error.InvalidCircuit, publish(again.publication(), &.{artifact(.r1cs, "../main.r1cs", "data")}));
    try testing.expectEqualStrings("", try listing(tmp.dir, &buffer));
}

test "names Circom derives from any input stem are published" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var directory: Directory = .init(testing.io, tmp.dir);
    try publish(directory.publication(), &.{ artifact(.r1cs, ".circom.r1cs", "r1cs"), artifact(.sym, "a:b\\c.sym", "sym"), artifact(.wtns, "..wtns", "wtns") });
    try expectContents(tmp.dir, ".circom.r1cs", "r1cs");
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("..wtns .circom.r1cs a:b\\c.sym", try listing(tmp.dir, &buffer));
}
