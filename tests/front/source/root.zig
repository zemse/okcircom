const std = @import("std");
const api = @import("api");
const lane = @import("lane");

// Order and search expectations transcribe parser/src/lib.rs `run_parser` and include_logic.rs `FileStack` at the
// pinned revision. They are reading-derived assumptions until B04/B22 reference captures confirm them.
const io = std.testing.io;
const unlimited: u64 = std.math.maxInt(u64);

const Tree = struct {
    tmp: std.testing.TmpDir,

    fn init() Tree {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn deinit(self: *Tree) void {
        self.tmp.cleanup();
    }

    fn write(self: *Tree, sub: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub)) |directory| try self.tmp.dir.createDirPath(io, directory);
        try self.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = data });
    }

    /// Working-directory-relative spelling, as a command line would pass it.
    fn path(self: *const Tree, allocator: std.mem.Allocator, sub: []const u8) ![]u8 {
        if (sub.len == 0) return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&self.tmp.sub_path});
        return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ &self.tmp.sub_path, sub });
    }

    fn canonical(self: *const Tree, allocator: std.mem.Allocator, sub: []const u8) ![:0]u8 {
        return self.tmp.dir.realPathFileAlloc(io, sub, allocator);
    }
};

fn request(entry: []const u8, include_dirs: []const []const u8) api.SourceRequest {
    return .{ .entry = entry, .include_dirs = include_dirs, .max_bytes = unlimited, .max_files = std.math.maxInt(u32) };
}

fn expectPaths(tree: *const Tree, sources: []const api.Source, entry: []const u8, rest: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(rest.len + 1, sources.len);
    try std.testing.expectEqualStrings(entry, sources[0].path);
    for (rest, sources[1..]) |sub, source| try std.testing.expectEqualStrings(try tree.canonical(arena.allocator(), sub), source.path);
    for (sources, 0..) |source, index| try std.testing.expectEqual(index, source.id.index());
}

test "lane is implemented" {
    try lane.checkSupport();
    try std.testing.expect(!lane.bootstrap_stub);
}

test "entry without includes keeps its spelling, bytes and first ID" {
    var tree: Tree = .init();
    defer tree.deinit();
    try tree.write("main.circom", "pragma circom 2.2.3;\ncomponent main = A();\n");
    const entry = try tree.path(std.testing.allocator, "main.circom");
    defer std.testing.allocator.free(entry);
    var owned = try lane.resolve(std.testing.allocator, request(entry, &.{}));
    defer owned.deinit();
    try expectPaths(&tree, owned.value, entry, &.{});
    try std.testing.expectEqualStrings("pragma circom 2.2.3;\ncomponent main = A();\n", owned.value[0].bytes);
}

test "traversal pops the last pushed include first and loads each canonical file once" {
    var tree: Tree = .init();
    defer tree.deinit();
    try tree.write("main.circom", "include \"a.circom\";\ninclude \"b.circom\";\n");
    try tree.write("a.circom", "include \"c.circom\";\n");
    try tree.write("b.circom", "include \"c.circom\"; include \"d.circom\";\n");
    try tree.write("c.circom", "include \"main.circom\";\n");
    try tree.write("d.circom", "include \"./b.circom\";\n");
    const entry = try tree.path(std.testing.allocator, "main.circom");
    defer std.testing.allocator.free(entry);
    var owned = try lane.resolveIo(std.testing.allocator, io, request(entry, &.{}));
    defer owned.deinit();
    // Stack [a, b] -> b pushes [c, d] -> d (b loaded) -> c pushes canonical main -> main again -> a.
    try expectPaths(&tree, owned.value, entry, &.{ "b.circom", "d.circom", "c.circom", "main.circom", "a.circom" });
}

test "entry included by its canonical path deduplicates when spelled canonically" {
    var tree: Tree = .init();
    defer tree.deinit();
    try tree.write("main.circom", "include \"main.circom\";\ninclude \"a.circom\";\n");
    try tree.write("a.circom", "include \"a.circom\";\ninclude \"main.circom\";\n");
    const entry = try tree.canonical(std.testing.allocator, "main.circom");
    defer std.testing.allocator.free(entry);
    var owned = try lane.resolveIo(std.testing.allocator, io, request(entry, &.{}));
    defer owned.deinit();
    try expectPaths(&tree, owned.value, entry, &.{"a.circom"});
}

test "symlinked and dotted spellings share one canonical identity" {
    var tree: Tree = .init();
    defer tree.deinit();
    try tree.write("main.circom", "include \"lib/../x.circom\"; include \"link.circom\"; include \"x.circom\";\n");
    try tree.write("x.circom", "");
    try tree.write("lib/keep", "");
    try tree.tmp.dir.symLink(io, "x.circom", "link.circom", .{});
    const entry = try tree.path(std.testing.allocator, "main.circom");
    defer std.testing.allocator.free(entry);
    var owned = try lane.resolveIo(std.testing.allocator, io, request(entry, &.{}));
    defer owned.deinit();
    try expectPaths(&tree, owned.value, entry, &.{"x.circom"});
}

test "includes search the including directory, then include directories in order" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try tree.write("src/main.circom", "include \"local.circom\"; include \"shared.circom\"; include \"dir.circom\";\n");
    try tree.write("src/local.circom", "// src\n");
    try tree.write("one/local.circom", "// one\n");
    try tree.write("two/shared.circom", "// two shared\n");
    try tree.write("three/shared.circom", "// three shared\n");
    try tree.write("one/dir.circom/inner", "");
    try tree.write("three/dir.circom", "include \"nested.circom\";\n");
    try tree.write("two/nested.circom", "// two nested\n");
    const dirs = [_][]const u8{ try tree.path(allocator, "one"), try tree.path(allocator, "two"), try tree.path(allocator, "three") };
    const entry = try tree.path(allocator, "src/main.circom");
    var owned = try lane.resolveIo(std.testing.allocator, io, request(entry, &dirs));
    defer owned.deinit();
    // A directory named like the include is skipped; nested includes search the canonical file's directory first.
    try expectPaths(&tree, owned.value, entry, &.{ "three/dir.circom", "two/nested.circom", "two/shared.circom", "src/local.circom" });
    try std.testing.expectEqualStrings("// src\n", owned.value[4].bytes);
}

test "entry falls back to include directories but includes still search its spelled directory" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // The spelled entry directory does not exist under the working directory, so the reference skips it.
    const spelled = "b05-entry-fallback/main.circom";
    try tree.write(spelled, "include \"helper.circom\";\n");
    try tree.write("b05-entry-fallback/helper.circom", "// beside the loaded entry\n");
    try tree.write("helper.circom", "// include directory\n");
    const dirs = [_][]const u8{try tree.path(allocator, "")};
    var owned = try lane.resolveIo(std.testing.allocator, io, request(spelled, &dirs));
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 2), owned.value.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dirs[0], spelled }), owned.value[0].path);
    try std.testing.expectEqualStrings(try tree.canonical(allocator, "helper.circom"), owned.value[1].path);
}

test "absolute include names replace the search directory" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try tree.write("deep/x.circom", "");
    const absolute = try tree.canonical(allocator, "deep/x.circom");
    try tree.write("main.circom", try std.fmt.allocPrint(allocator, "include \"{s}\";\n", .{absolute}));
    var owned = try lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, "main.circom"), &.{}));
    defer owned.deinit();
    try std.testing.expectEqualStrings(absolute, owned.value[1].path);
}

test "only head directives include, with comments blanked and literals read after blanking" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try tree.write("main.circom",
        \\// include "comment.circom";
        \\pragma circom 2.2.3; /* include "block.circom"; */ pragma custom_templates;
        \\include/* gap */"a.circom"  // trailing
        \\  ;
        \\include "sp/*x*/ce.circom";
        \\template T() {}
        \\include "late.circom";
        \\
    );
    try tree.write("a.circom", "pragma circom 2.0.0; include \"b.circom\"; pragma custom_templates; include \"never.circom\";");
    try tree.write("b.circom", "");
    try tree.write("sp     ce.circom", "");
    var owned = try lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, "main.circom"), &.{}));
    defer owned.deinit();
    try expectPaths(&tree, owned.value, owned.value[0].path, &.{ "sp     ce.circom", "a.circom", "b.circom" });
}

test "repeated resolution preserves identity and order" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try tree.write("main.circom", "include \"a.circom\"; include \"b.circom\"; include \"c.circom\";");
    for ([_][]const u8{ "a.circom", "b.circom", "c.circom" }) |name| try tree.write(name, "include \"main.circom\";");
    const entry = try tree.path(allocator, "main.circom");
    var first = try lane.resolveIo(std.testing.allocator, io, request(entry, &.{}));
    defer first.deinit();
    for (0..3) |_| {
        var again = try lane.resolveIo(std.testing.allocator, io, request(entry, &.{}));
        defer again.deinit();
        try std.testing.expectEqual(first.value.len, again.value.len);
        for (first.value, again.value) |a, b| {
            try std.testing.expectEqual(a.id, b.id);
            try std.testing.expectEqualStrings(a.path, b.path);
            try std.testing.expectEqualStrings(a.bytes, b.bytes);
        }
    }
}

test "missing entries, missing includes and unreadable files fail explicitly" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectError(error.Io, lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, "absent.circom"), &.{})));
    try std.testing.expectError(error.Io, lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, ""), &.{})));
    try tree.write("missing.circom", "include \"absent.circom\";");
    try std.testing.expectError(error.InvalidSource, lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, "missing.circom"), &.{})));
    try tree.write("empty.circom", "include \"\";");
    try std.testing.expectError(error.InvalidSource, lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, "empty.circom"), &.{})));
    try tree.write("bad.circom", "\xff");
    try std.testing.expectError(error.Io, lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, "bad.circom"), &.{})));
    try tree.write("includes_bad.circom", "include \"bad.circom\";");
    try std.testing.expectError(error.Io, lane.resolveIo(std.testing.allocator, io, request(try tree.path(allocator, "includes_bad.circom"), &.{})));
}

test "file and byte limits are exact" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const main = "include \"a.circom\";";
    try tree.write("main.circom", main);
    try tree.write("a.circom", "12345");
    var limits = request(try tree.path(allocator, "main.circom"), &.{});
    limits.max_files = 2;
    limits.max_bytes = main.len + 5;
    var owned = try lane.resolveIo(std.testing.allocator, io, limits);
    owned.deinit();
    limits.max_files = 1;
    try std.testing.expectError(error.CapacityExceeded, lane.resolveIo(std.testing.allocator, io, limits));
    limits.max_files = 0;
    try std.testing.expectError(error.CapacityExceeded, lane.resolveIo(std.testing.allocator, io, limits));
    limits.max_files = 2;
    limits.max_bytes = main.len + 4;
    try std.testing.expectError(error.CapacityExceeded, lane.resolveIo(std.testing.allocator, io, limits));
    limits.max_bytes = main.len - 1;
    try std.testing.expectError(error.CapacityExceeded, lane.resolveIo(std.testing.allocator, io, limits));
}

fn resolveForFailures(allocator: std.mem.Allocator, entry: []const u8, dirs: []const []const u8) !void {
    var owned = try lane.resolveIo(allocator, io, request(entry, dirs));
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 4), owned.value.len);
}

test "allocation failures propagate without leaks" {
    var tree: Tree = .init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try tree.write("main.circom", "include \"a.circom\"; include \"b.circom\";");
    try tree.write("a.circom", "include \"c.circom\";");
    try tree.write("lib/b.circom", "include \"../c.circom\";");
    try tree.write("c.circom", "");
    const dirs = [_][]const u8{try tree.path(allocator, "lib")};
    try std.testing.checkAllAllocationFailures(std.testing.allocator, resolveForFailures, .{ try tree.path(allocator, "main.circom"), &dirs });
}

test "head scanner yields include literals in order and stops at the head's end" {
    const bytes = "pragma circom 2.2.3;include\"a\";include \"b\"/**/;include c;include \"d\";";
    var directives: lane.include.Directives = .{ .bytes = bytes };
    try std.testing.expectEqual(@as(?usize, 27), directives.next());
    try std.testing.expectEqual(@as(?usize, 39), directives.next());
    try std.testing.expectEqual(@as(?usize, null), directives.next());
    try std.testing.expectEqual(@as(?usize, null), directives.next());
    for ([_][]const u8{ "include \"a\"", "include \"a\n\";", "includes \"a\";", "/* include \"a\";", "include \"a//\";" }) |malformed| {
        var scanner: lane.include.Directives = .{ .bytes = malformed };
        try std.testing.expectEqual(@as(?usize, null), scanner.next());
    }
}

test "path helpers follow PathBuf push and pop" {
    const allocator = std.testing.allocator;
    for ([_][3][]const u8{
        .{ "", "a.circom", "a.circom" },
        .{ "dir", "a.circom", "dir/a.circom" },
        .{ "dir/", "a.circom", "dir/a.circom" },
        .{ "dir", "/abs/a.circom", "/abs/a.circom" },
        .{ "dir", "", "dir/" },
    }) |case| {
        const joined = try lane.include.join(allocator, case[0], case[1]);
        defer allocator.free(joined);
        try std.testing.expectEqualStrings(case[2], joined);
    }
    try std.testing.expectEqualStrings("", lane.include.parent("main.circom"));
    try std.testing.expectEqualStrings("a/b", lane.include.parent("a/b/main.circom"));
    try std.testing.expectEqualStrings("/", lane.include.parent("/main.circom"));
}
