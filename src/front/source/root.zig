const std = @import("std");
const api = @import("api");
pub const lexical = @import("lexical.zig");
pub const include = @import("include.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Loads the entry and every included file in the reference `FileStack` order (parser/src/lib.rs and
/// include_logic.rs): a LIFO stack of paths, each popped path loaded once, its includes pushed in source order
/// unless already loaded. Includes search the including file's directory, then `include_dirs` in order, taking
/// the first canonical regular file. The entry keeps its spelling as its identity, so a later include of the
/// entry by canonical path loads it again, as the reference does. Relative paths resolve against the
/// process working directory. `max_bytes` bounds the total of all source bytes. Each source lists the sources
/// its includes resolved to in `includes`.
pub fn resolve(allocator: std.mem.Allocator, io: std.Io, request: api.SourceRequest) api.Failure!api.Owned([]const api.Source) {
    return resolveNaming(allocator, io, request, null);
}

/// An include no search directory holds, as written: what circom's P1014 report names.
pub const Missing = struct {
    arena: std.mem.Allocator,
    name: []const u8 = "",
    /// The paths tried for a file no candidate could be read from as UTF-8, in search order (P1006).
    unreadable: []const []const u8 = &.{},
    /// The sources loaded before the failure, in load order and copied into `arena`: circom parses each before
    /// it looks for the next (B41c).
    loaded: []const api.Source = &.{},
};

/// `resolve`; when an include is not found, a non-null `missing` receives its name.
pub fn resolveNaming(allocator: std.mem.Allocator, io: std.Io, request: api.SourceRequest, missing: ?*Missing) api.Failure!api.Owned([]const api.Source) {
    var owned = try api.Owned([]const api.Source).init(allocator);
    errdefer owned.deinit();
    const retained = owned.arena.allocator();
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var sources: std.ArrayList(api.Source) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    // Stack path to its source; each source's includes as the stack paths they resolved to.
    var loaded: std.StringHashMapUnmanaged(api.SourceId) = .empty;
    var included: std.ArrayList([]const []const u8) = .empty;
    var total: u64 = 0;
    try stack.append(scratch, request.entry);
    while (stack.pop()) |path| {
        if (loaded.contains(path)) continue;
        try loaded.put(scratch, path, try api.SourceId.fromIndex(sources.items.len));
        if (sources.items.len >= request.max_files) return error.CapacityExceeded;
        const id = try api.SourceId.fromIndex(sources.items.len);
        const file = load(retained, scratch, io, path, request.include_dirs, request.max_bytes - total) catch |err| {
            if (err == error.Io) if (missing) |out| {
                const tried = try out.arena.alloc([]const u8, request.include_dirs.len + 1);
                for (tried, 0..) |*slot, index| slot.* = try include.join(out.arena, if (index == 0) "" else request.include_dirs[index - 1], path);
                out.unreadable = tried;
                out.loaded = try copies(out.arena, sources.items);
            };
            return err;
        };
        total += file.bytes.len;
        try sources.append(retained, .{ .id = id, .path = file.path, .bytes = file.bytes });

        const directory = include.parent(path);
        var directives: include.Directives = .{ .bytes = file.bytes };
        var targets: std.ArrayList([]const u8) = .empty;
        while (directives.next()) |quote| {
            const name = lexical.stringValue(scratch, file.bytes, quote) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnterminatedString, error.UnclosedComment => unreachable,
            };
            const found = try locate(scratch, io, directory, name, request.include_dirs) orelse {
                if (missing) |out| {
                    out.name = try out.arena.dupe(u8, name);
                    out.loaded = try copies(out.arena, sources.items);
                }
                return error.InvalidSource;
            };
            try targets.append(scratch, found);
            if (!loaded.contains(found)) try stack.append(scratch, found);
        }
        try included.append(scratch, targets.items);
    }
    // Every include target was loaded, so each resolves to a source.
    for (sources.items, included.items) |*src, targets| {
        const ids = try retained.alloc(api.SourceId, targets.len);
        for (ids, targets) |*id, target| id.* = loaded.get(target).?;
        src.includes = ids;
    }
    owned.value = sources.items;
    return owned;
}

/// `sources` with their paths and bytes in `arena`.
fn copies(arena: std.mem.Allocator, sources: []const api.Source) error{OutOfMemory}![]const api.Source {
    const out = try arena.alloc(api.Source, sources.len);
    for (out, sources) |*copy, src| copy.* = .{ .id = src.id, .path = try arena.dupe(u8, src.path), .bytes = try arena.dupe(u8, src.bytes) };
    return out;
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
    try std.testing.expectError(error.Io, resolve(std.testing.allocator, std.testing.io, .{ .entry = "", .include_dirs = &.{}, .max_bytes = 1, .max_files = 1 }));
    std.testing.refAllDecls(@This());
}
