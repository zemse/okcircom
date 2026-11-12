const std = @import("std");
const api = @import("api");
pub const lexical = @import("lexical.zig");
pub const include = @import("include.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Resolves through a private single-threaded `Io`; use `resolveIo` to supply one.
pub fn resolve(allocator: std.mem.Allocator, request: api.SourceRequest) api.Failure!api.Owned([]const api.Source) {
    var threaded: std.Io.Threaded = .init_single_threaded;
    return resolveIo(allocator, threaded.io(), request);
}

/// Loads the entry and every included file in the reference `FileStack` order (parser/src/lib.rs and
/// include_logic.rs): a LIFO stack of paths, each popped path loaded once, its includes pushed in source order
/// unless already loaded. Includes search the including file's directory, then `include_dirs` in order, taking
/// the first canonical regular file. The entry keeps its spelling as its identity, so a later include of the
/// entry by canonical path loads it again, as the reference does. Relative paths resolve against the
/// process working directory. `max_bytes` bounds the total of all source bytes.
pub fn resolveIo(allocator: std.mem.Allocator, io: std.Io, request: api.SourceRequest) api.Failure!api.Owned([]const api.Source) {
    var owned = try api.Owned([]const api.Source).init(allocator);
    errdefer owned.deinit();
    const retained = owned.arena.allocator();
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var sources: std.ArrayList(api.Source) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    var loaded: std.StringHashMapUnmanaged(void) = .empty;
    var total: u64 = 0;
    try stack.append(scratch, request.entry);
    while (stack.pop()) |path| {
        if (loaded.contains(path)) continue;
        try loaded.put(scratch, path, {});
        if (sources.items.len >= request.max_files) return error.CapacityExceeded;
        const id = try api.SourceId.fromIndex(sources.items.len);
        const file = try load(retained, scratch, io, path, request.include_dirs, request.max_bytes - total);
        total += file.bytes.len;
        try sources.append(retained, .{ .id = id, .path = file.path, .bytes = file.bytes });

        const directory = include.parent(path);
        var directives: include.Directives = .{ .bytes = file.bytes };
        while (directives.next()) |quote| {
            const name = lexical.stringValue(scratch, file.bytes, quote) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnterminatedString, error.UnclosedComment => unreachable,
            };
            const found = try locate(scratch, io, directory, name, request.include_dirs) orelse return error.InvalidSource;
            if (!loaded.contains(found)) try stack.append(scratch, found);
        }
    }
    owned.value = sources.items;
    return owned;
}

const Loaded = struct { path: []const u8, bytes: []const u8 };

/// `find_file`: the path as spelled, then joined under each include directory; the first readable UTF-8 file wins.
fn load(retained: std.mem.Allocator, scratch: std.mem.Allocator, io: std.Io, path: []const u8, include_dirs: []const []const u8, remaining: u64) api.Failure!Loaded {
    for (0..include_dirs.len + 1) |index| {
        const candidate = try include.join(scratch, if (index == 0) "" else include_dirs[index - 1], path);
        const limit = std.math.cast(usize, std.math.add(u64, remaining, 1) catch remaining) orelse std.math.maxInt(usize);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, candidate, retained, .limited(limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.CapacityExceeded,
            else => continue,
        };
        if (bytes.len > std.math.maxInt(u32)) return error.CapacityExceeded;
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            retained.free(bytes);
            continue;
        }
        return .{ .path = try retained.dupe(u8, candidate), .bytes = bytes };
    }
    return error.Io;
}

/// `FileStack::add_include`: canonical path of the first regular file named under the search directories.
fn locate(scratch: std.mem.Allocator, io: std.Io, directory: []const u8, name: []const u8, include_dirs: []const []const u8) error{OutOfMemory}!?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    for (0..include_dirs.len + 1) |index| {
        const candidate = try include.join(scratch, if (index == 0) directory else include_dirs[index - 1], name);
        const canonical = cwd.realPathFileAlloc(io, candidate, scratch) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const stat = cwd.statFile(io, canonical, .{}) catch continue;
        if (stat.kind == .file) return canonical;
    }
    return null;
}

test "lane root resolves nothing without an entry" {
    try checkSupport();
    try std.testing.expectError(error.Io, resolve(std.testing.allocator, .{ .entry = "", .include_dirs = &.{}, .max_bytes = 1, .max_files = 1 }));
    std.testing.refAllDecls(@This());
}
