//! Filesystem `Publication` for compiled artifacts in one output directory. Artifacts are written and synced
//! into a fresh staging directory inside it, then promoted one by one by rename in publication order, as
//! Circom writes its outputs one after another: a prior regular file at a target name is replaced, and when a
//! promotion fails the artifacts promoted before it stay published (`Directory.published`). Each file appears
//! whole; no directory sync makes the promotion durable.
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

/// The first failed file operation of a run, from any thread: what was tried, on what and the system's error,
/// which `api.Failure` reduces to `Io`. `path` is read once the threads that may set it are joined.
pub const Fault = struct {
    state: std.atomic.Value(enum(u8) { empty, setting, set }) = .init(.empty),
    action: []const u8 = "",
    /// The folder, empty for the output directory, and the entry in it, empty for the folder itself; borrowed.
    folder: []const u8 = "",
    name: []const u8 = "",
    err: anyerror = error.Io,

    pub fn set(self: *Fault, action: []const u8, folder: []const u8, name: []const u8, err: anyerror) void {
        if (self.state.cmpxchgStrong(.empty, .setting, .acquire, .monotonic) != null) return;
        self.action = action;
        self.folder = folder;
        self.name = name;
        self.err = err;
        self.state.store(.set, .release);
    }

    pub fn isSet(self: *const Fault) bool {
        return self.state.load(.acquire) == .set;
    }
};

/// Why a file operation failed, in words.
pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.ReadOnlyFileSystem => "the file system is read-only",
        error.NoSpaceLeft => "no space left on the disk",
        error.DiskQuota => "the disk quota is used up",
        error.FileTooBig => "the file is too big for the file system",
        error.NameTooLong => "the name is too long",
        error.FileNotFound => "no such file or folder",
        error.IsDir => "a folder already has that name",
        error.IsSymLink => "a symbolic link already has that name, and okcircom does not write through one",
        error.NotRegularFile => "something that is not a regular file already has that name",
        error.PathAlreadyExists => "a file already has that name",
        error.NotDir => "part of the path is not a folder",
        error.InputOutput => "the disk reported an input/output error",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "too many open files",
        error.FileBusy, error.DeviceBusy => "it is in use",
        error.NoDevice => "the device is gone",
        error.OutOfMemory, error.SystemResources => "out of memory",
        error.CapacityExceeded => "the circuit is too large for the format",
        error.InvalidCircuit => "an internal check failed, which is a bug in okcircom",
        error.Unexpected => "the system returned an unexpected error",
        else => "the operation failed",
    };
}

pub const Directory = struct {
    io: Io,
    /// The output directory; borrowed, not closed.
    dir: Dir,
    stage_name: [stage_prefix.len + 16]u8 = undefined,
    staging: ?Dir = null,
    names: [max_artifacts][]const u8 = undefined,
    count: usize = 0,
    /// The first `published` artifacts are in place, including after a failed commit.
    published: usize = 0,
    committed: bool = false,
    /// Where each file `write` writes shows on the progress display.
    progress: std.Progress.Node = .none,
    /// Takes the system's error behind a failure.
    fault: ?*Fault = null,

    pub fn init(io: Io, dir: Dir) Directory {
        return .{ .io = io, .dir = dir };
    }

    pub fn publication(self: *Directory) Publication {
        return .{ .context = self, .stageFn = begin, .writeFn = write, .commitFn = commit, .abortFn = abort };
    }

    fn fail(self: *Directory, action: []const u8, name: []const u8, err: anyerror) api.Failure {
        if (self.fault) |fault| fault.set(action, "", name, err);
        return if (err == error.InvalidCircuit) error.InvalidCircuit else error.Io;
    }

    fn begin(raw: *anyopaque) api.Failure!void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        if (self.staging != null or self.committed) return error.InvalidCircuit;
        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        self.stage_name = (stage_prefix ++ "0000000000000000").*;
        @memcpy(self.stage_name[stage_prefix.len..], &std.fmt.bytesToHex(nonce, .lower));
        self.dir.createDir(self.io, &self.stage_name, .default_dir) catch |err| return self.fail("cannot create files in", "", err);
        self.staging = self.dir.openDir(self.io, &self.stage_name, .{ .follow_symlinks = false }) catch |err| {
            self.dir.deleteDir(self.io, &self.stage_name) catch {};
            return self.fail("cannot create files in", "", err);
        };
    }

    /// Adds `metadata.path` to the set as `write` does and returns its new staged file, for an artifact written
    /// in pieces; the caller writes, syncs and closes it.
    pub fn create(self: *Directory, metadata: api.ArtifactMetadata) api.Failure!Io.File {
        const staging = self.staging orelse return error.InvalidCircuit;
        if (self.count == max_artifacts or !self.plainName(metadata.path)) return self.fail("cannot write", metadata.path, error.InvalidCircuit);
        for (self.names[0..self.count]) |name| if (std.mem.eql(u8, name, metadata.path)) return self.fail("cannot write", metadata.path, error.InvalidCircuit);
        self.names[self.count] = metadata.path;
        self.count += 1;
        return staging.createFile(self.io, metadata.path, .{ .exclusive = true }) catch |err| self.fail("cannot write", metadata.path, err);
    }

    /// One path component, as `driver.artifactName` allows, that is not the staging directory.
    fn plainName(self: *const Directory, name: []const u8) bool {
        return @import("root.zig").artifactName(name) and !std.mem.eql(u8, name, &self.stage_name);
    }

    fn write(raw: *anyopaque, metadata: api.ArtifactMetadata, bytes: []const u8) api.Failure!void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        const node = self.progress.start(metadata.path, 0);
        defer node.end();
        const file = try self.create(metadata);
        defer file.close(self.io);
        writeAll(self.io, file, bytes) catch |err| return self.fail("cannot write", metadata.path, err);
        file.sync(self.io) catch |err| return self.fail("cannot write", metadata.path, err);
    }

    /// Promotes the staged files in order; the first that cannot take its name fails the commit, and those
    /// before it stay published.
    fn commit(raw: *anyopaque) api.Failure!void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        const staging = self.staging orelse return error.InvalidCircuit;
        for (self.names[self.published..self.count]) |name| {
            if (self.dir.statFile(self.io, name, .{ .follow_symlinks = false })) |stat| {
                // Never replace a directory, symlink or device.
                switch (stat.kind) {
                    .file => {},
                    .directory => return self.fail("cannot write", name, error.IsDir),
                    .sym_link => return self.fail("cannot write", name, error.IsSymLink),
                    else => return self.fail("cannot write", name, error.NotRegularFile),
                }
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return self.fail("cannot write", name, err),
            }
            staging.rename(name, self.dir, name, self.io) catch |err| return self.fail("cannot write", name, err);
            self.published += 1;
        }
        self.committed = true;
        self.discard();
    }

    /// Idempotent: removes staging and what is still in it. Never fails; leftovers stay unreferenced.
    fn abort(raw: *anyopaque) void {
        const self: *Directory = @ptrCast(@alignCast(raw));
        if (self.committed) return;
        self.discard();
    }

    fn discard(self: *Directory) void {
        const staging = self.staging orelse return;
        staging.close(self.io);
        self.staging = null;
        self.dir.deleteTree(self.io, &self.stage_name) catch |err| warn("orphan staging directory", &self.stage_name, err);
    }
};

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

test "a target that is not a regular file fails there and keeps the files promoted before it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.r1cs", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.json", .data = "old json" });
    try tmp.dir.createDir(testing.io, "main.sym", .default_dir);
    var directory: Directory = .init(testing.io, tmp.dir);
    var fault: Fault = .{};
    directory.fault = &fault;
    try testing.expectError(error.Io, publish(directory.publication(), &.{ artifact(.r1cs, "main.r1cs", "new"), artifact(.sym, "main.sym", "new"), artifact(.json_constraints, "main.json", "new json") }));
    try testing.expectEqual(@as(usize, 1), directory.published);
    try testing.expect(fault.isSet());
    try testing.expectEqualStrings("main.sym", fault.name);
    try testing.expectEqual(@as(anyerror, error.IsDir), fault.err);
    try expectContents(tmp.dir, "main.r1cs", "new");
    try expectContents(tmp.dir, "main.json", "old json");
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("main.json main.r1cs main.sym", try listing(tmp.dir, &buffer));
}

test "a failed promotion keeps the files before it and removes staging" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.r1cs", .data = "old r1cs" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.sym", .data = "old sym" });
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
    try expectContents(tmp.dir, "main.r1cs", "new r1cs");
    try expectContents(tmp.dir, "main.sym", "old sym");
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("main.r1cs main.sym", try listing(tmp.dir, &buffer));
}

test "abort after staging writes nothing and invalid names are refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var directory: Directory = .init(testing.io, tmp.dir);
    const publication = directory.publication();
    try publication.stageFn(publication.context);
    const staged = artifact(.r1cs, "main.r1cs", "data");
    try publication.writeFn(publication.context, staged.metadata, staged.bytes);
    for ([_][]const u8{ "a/b", "", ".", "..", "main.r1cs", &directory.stage_name }) |path| {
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
