//! Circom's verbatim support files (`code_producers/src/<dir>`, GPL-3.0), which neither the repository nor the
//! binary carries. Each comes from `OKCIRCOM_CIRCOM_SOURCE`, else the build option `circom_source`, else the
//! cache, else circom's GitHub at the pinned revision (then cached); every source is checked against the
//! pinned 2.2.3 digest.
const std = @import("std");
const options = @import("wasm_options");

/// The circom v2.2.3 commit the digests pin.
pub const revision = "ad44e915a12bb047b05745c2884aad9cc8326bc6";
pub const default_url = "https://raw.githubusercontent.com/iden3/circom/" ++ revision ++ "/code_producers/src";

pub const Dir = enum { wasm_elements, c_elements };

/// Where support files are looked for, in order.
pub const Locations = struct {
    /// `OKCIRCOM_CIRCOM_SOURCE`: when set, the only source.
    override: ?[]const u8 = null,
    /// A circom checkout, used only when its file has the pinned digest.
    checkout: ?[]const u8 = options.circom_source,
    /// The cache root; files go under `circom-<revision>/<dir>/`.
    cache: ?[]const u8 = null,
    /// The URL `<dir>/<name>` is downloaded under; null never downloads.
    url: ?[]const u8 = default_url,
    /// For the proxies the download honours (`https_proxy` and the like).
    environ: ?*const std.process.Environ.Map = null,

    /// The locations `environ` names: `OKCIRCOM_CIRCOM_SOURCE`, and the cache `$OKCIRCOM_CACHE_DIR`, else
    /// `$XDG_CACHE_HOME/okcircom`, else `$HOME/.cache/okcircom`.
    pub fn fromEnviron(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) error{OutOfMemory}!Locations {
        var locations: Locations = .{ .override = nonEmpty(environ, "OKCIRCOM_CIRCOM_SOURCE"), .environ = environ };
        if (nonEmpty(environ, "OKCIRCOM_CACHE_DIR")) |dir| {
            locations.cache = dir;
        } else if (nonEmpty(environ, "XDG_CACHE_HOME")) |dir| {
            locations.cache = try std.fs.path.join(arena, &.{ dir, "okcircom" });
        } else if (nonEmpty(environ, "HOME")) |dir| {
            locations.cache = try std.fs.path.join(arena, &.{ dir, ".cache", "okcircom" });
        }
        return locations;
    }

    fn nonEmpty(environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
        const value = environ.get(name) orelse return null;
        return if (value.len == 0) null else value;
    }
};

/// Why a file could not be had.
pub const Failure = struct {
    /// `OKCIRCOM_CIRCOM_SOURCE` was set and lacks the file, rather than the download failing.
    override: bool = false,
    reason: []const u8 = "",
};

/// Loads support files for one run, sharing one HTTP client between downloads.
pub const Loader = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    locations: Locations,
    failure: Failure = .{},
    client: ?std.http.Client = null,
    /// The files loaded so far, by `<dir>/<name>`.
    loaded: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn init(arena: std.mem.Allocator, io: std.Io, locations: Locations) Loader {
        return .{ .arena = arena, .io = io, .locations = locations };
    }

    pub fn deinit(self: *Loader) void {
        if (self.client) |*client| client.deinit();
        self.client = null;
    }

    /// `<dir>/<name>` with SHA-256 `digest` (lower-case hex); `error.MissingSupport` with `failure` set when
    /// no source has it. A file loaded before is found without allocating, so threads may read it at once.
    pub fn load(self: *Loader, dir: Dir, name: []const u8, digest: []const u8) error{ OutOfMemory, MissingSupport }![]const u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&buffer, "{s}" ++ std.fs.path.sep_str ++ "{s}", .{ @tagName(dir), name })) |key| {
            if (self.loaded.get(key)) |bytes| return bytes;
        } else |_| {}
        const relative = try std.fs.path.join(self.arena, &.{ @tagName(dir), name });
        const bytes = try self.find(dir, name, relative, digest);
        try self.loaded.put(self.arena, relative, bytes);
        return bytes;
    }

    fn find(self: *Loader, dir: Dir, name: []const u8, relative: []const u8, digest: []const u8) error{ OutOfMemory, MissingSupport }![]const u8 {
        if (self.locations.override) |root| {
            const path = try std.fs.path.join(self.arena, &.{ root, "code_producers/src", relative });
            const bytes = self.read(path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail(true, "cannot read {s}: {t}", .{ path, err }),
            };
            if (!matches(bytes, digest)) return self.fail(true, "{s} is not circom v2.2.3's", .{path});
            return bytes;
        }
        if (self.locations.checkout) |root| {
            const path = try std.fs.path.join(self.arena, &.{ root, "code_producers/src", relative });
            if (try self.readMatching(path, digest)) |bytes| return bytes;
        }
        const cached = if (self.locations.cache) |root| try std.fs.path.join(self.arena, &.{ root, "circom-" ++ revision, relative }) else null;
        if (cached) |path| if (try self.readMatching(path, digest)) |bytes| return bytes;
        const base = self.locations.url orelse return self.fail(false, "downloads are off", .{});
        const url = try std.fmt.allocPrint(self.arena, "{s}/{s}/{s}", .{ base, @tagName(dir), name });
        const bytes = try self.download(url, relative);
        if (!matches(bytes, digest)) return self.fail(false, "{s} has the wrong SHA-256", .{url});
        if (cached) |path| self.store(path, bytes);
        return bytes;
    }

    fn read(self: *Loader, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(1 << 26));
    }

    fn readMatching(self: *Loader, path: []const u8, digest: []const u8) error{OutOfMemory}!?[]const u8 {
        const bytes = self.read(path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return if (matches(bytes, digest)) bytes else null;
    }

    fn download(self: *Loader, url: []const u8, relative: []const u8) error{ OutOfMemory, MissingSupport }![]const u8 {
        if (self.client == null) {
            self.client = .{ .allocator = self.arena, .io = self.io };
            if (self.locations.environ) |environ| self.client.?.initDefaultProxies(self.arena, environ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail(false, "the proxy settings: {t}", .{err}),
            };
        }
        var body: std.Io.Writer.Allocating = .init(self.arena);
        const result = self.client.?.fetch(.{ .location = .{ .url = url }, .response_writer = &body.writer }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(false, "{s}: {t}", .{ relative, err }),
        };
        if (result.status != .ok) return self.fail(false, "{s}: HTTP {d}", .{ relative, @backingInt(result.status) });
        return body.written();
    }

    /// Writes `bytes` to `path` whole or not at all; a cache that cannot be written only costs a download.
    fn store(self: *Loader, path: []const u8, bytes: []const u8) void {
        var atomic = std.Io.Dir.cwd().createFileAtomic(self.io, path, .{ .make_path = true, .replace = true }) catch return;
        defer atomic.deinit(self.io);
        atomic.file.writeStreamingAll(self.io, bytes) catch return;
        atomic.replace(self.io) catch return;
    }

    fn fail(self: *Loader, override: bool, comptime format: []const u8, args: anytype) error{ OutOfMemory, MissingSupport } {
        self.failure = .{ .override = override, .reason = try std.fmt.allocPrint(self.arena, format, args) };
        return error.MissingSupport;
    }
};

fn matches(bytes: []const u8, digest: []const u8) bool {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), digest);
}

const testing = std.testing;
const hello_digest = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

fn tmpPath(arena: std.mem.Allocator, tmp: *const testing.TmpDir, sub: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp.sub_path, sub });
}

test "a cached file with the pinned digest is used without a download" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "cache/circom-" ++ revision ++ "/c_elements/common");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cache/circom-" ++ revision ++ "/c_elements/common/a.txt", .data = "hello" });
    var loader: Loader = .init(arena, testing.io, .{ .checkout = try tmpPath(arena, &tmp, "none"), .cache = try tmpPath(arena, &tmp, "cache"), .url = null });
    defer loader.deinit();
    try testing.expectEqualStrings("hello", try loader.load(.c_elements, "common/a.txt", hello_digest));
}

test "a cached file with another digest is rejected" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "cache/circom-" ++ revision ++ "/wasm_elements");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cache/circom-" ++ revision ++ "/wasm_elements/a.txt", .data = "tampered" });
    var loader: Loader = .init(arena, testing.io, .{ .checkout = null, .cache = try tmpPath(arena, &tmp, "cache"), .url = null });
    defer loader.deinit();
    try testing.expectError(error.MissingSupport, loader.load(.wasm_elements, "a.txt", hello_digest));
    try testing.expect(!loader.failure.override);
    // It is downloaded again: an unreachable server fails the load with its reason.
    loader.locations.url = "http://127.0.0.1:1";
    try testing.expectError(error.MissingSupport, loader.load(.wasm_elements, "a.txt", hello_digest));
    try testing.expect(std.mem.startsWith(u8, loader.failure.reason, "wasm_elements/a.txt: "));
}

test "OKCIRCOM_CIRCOM_SOURCE is the only source when set" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "override", "checkout" }, [_][]const u8{ "hello", "other" }) |root, data| {
        const dir = try std.fmt.allocPrint(arena, "{s}/code_producers/src/c_elements", .{root});
        try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/a.txt", .{dir}), .data = data });
    }
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("OKCIRCOM_CIRCOM_SOURCE", try tmpPath(arena, &tmp, "override"));
    try environ.put("HOME", "/home/someone");
    var locations: Locations = try .fromEnviron(arena, &environ);
    try testing.expectEqualStrings("/home/someone/.cache/okcircom", locations.cache.?);
    locations.checkout = try tmpPath(arena, &tmp, "checkout");
    locations.url = null;
    var loader: Loader = .init(arena, testing.io, locations);
    defer loader.deinit();
    try testing.expectEqualStrings("hello", try loader.load(.c_elements, "a.txt", hello_digest));
    // The checkout has the file with the right digest, but a wrong override is not passed over.
    var other: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("other", &other, .{});
    var again: Loader = .init(arena, testing.io, locations);
    defer again.deinit();
    try testing.expectError(error.MissingSupport, again.load(.c_elements, "a.txt", &std.fmt.bytesToHex(other, .lower)));
    try testing.expect(again.failure.override);
}

test "the cache root comes from OKCIRCOM_CACHE_DIR, then XDG_CACHE_HOME, then HOME" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try testing.expectEqual(null, (try Locations.fromEnviron(arena, &environ)).cache);
    try environ.put("HOME", "/h");
    try environ.put("XDG_CACHE_HOME", "/x");
    try testing.expectEqualStrings("/x/okcircom", (try Locations.fromEnviron(arena, &environ)).cache.?);
    try environ.put("OKCIRCOM_CACHE_DIR", "/c");
    try testing.expectEqualStrings("/c", (try Locations.fromEnviron(arena, &environ)).cache.?);
    try testing.expectEqual(null, (try Locations.fromEnviron(arena, &environ)).override);
}

test "downloads a pinned file from circom's GitHub (OKCIRCOM_NET_TEST=1)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try testing.environ.createMap(arena);
    const enabled = environ.get("OKCIRCOM_NET_TEST") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, enabled, "1")) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try tmpPath(arena, &tmp, "cache");
    var loader: Loader = .init(arena, testing.io, .{ .checkout = null, .cache = cache, .environ = &environ });
    defer loader.deinit();
    const digest = "4995a2e6b01432f76182abec6a831fdaf7f840384035072002ccaa43101b14d4";
    const bytes = loader.load(.wasm_elements, "common/generate_witness.js", digest) catch |err| {
        std.debug.print("download failed: {s}\n", .{loader.failure.reason});
        return err;
    };
    // The download was cached: a loader that cannot download finds it.
    var offline: Loader = .init(arena, testing.io, .{ .checkout = null, .cache = cache, .url = null });
    defer offline.deinit();
    try testing.expectEqualStrings(bytes, try offline.load(.wasm_elements, "common/generate_witness.js", digest));
}
