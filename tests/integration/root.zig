const std = @import("std");
const api = @import("api");

fn append(raw: *anyopaque, node: api.Node) api.ParseError!api.NodeId {
    const count: *u32 = @ptrCast(@alignCast(raw));
    _ = node;
    const id = try api.NodeId.fromIndex(count.*);
    count.* += 1;
    return id;
}

fn intern(_: *anyopaque, _: []const u8) api.ParseError!api.NameId {
    return @fromBackingInt(@intCast(0));
}

fn lookup(_: *anyopaque, _: api.NameId) []const u8 {
    return "test";
}

fn expression(_: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
    const token = context.cursor.tokens[context.cursor.position];
    context.cursor.position += 1;
    return context.sink.append(.{ .span = token.span, .data = .{ .number = token.span } });
}

fn statement(_: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
    const parser = context.expression orelse return error.UnsupportedFeature;
    return parser.parse(context);
}

test "parser fragments share a pool without sibling implementations" {
    const span: api.Span = .{ .source = @fromBackingInt(@intCast(0)), .start = 0, .end = 1 };
    const tokens = [_]api.Token{ .{ .kind = .number, .span = span }, .{ .kind = .eof, .span = .{ .source = span.source, .start = 1, .end = 1 } } };
    var count: u32 = 0;
    var cursor: api.TokenCursor = .{ .tokens = &tokens };
    var context: api.ParseContext = .{
        .scratch_allocator = std.testing.allocator,
        .cursor = &cursor,
        .sink = .{ .context = &count, .appendFn = append },
        .sources = &.{.{ .id = span.source, .path = "test.circom", .bytes = "1" }},
        .names = .{ .context = &count, .internFn = intern, .lookupFn = lookup },
        .expression = .{ .context = &count, .parseFn = expression },
        .statement = .{ .context = &count, .parseFn = statement },
    };
    const node = try context.statement.?.parse(&context);
    try std.testing.expectEqual(@as(usize, 0), node.index());
    try std.testing.expectEqual(@as(u32, 1), count);
    try std.testing.expectEqual(@as(usize, 1), cursor.position);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
    context.max_depth = 0;
    try std.testing.expectError(error.CapacityExceeded, context.expression.?.parse(&context));
    context.max_depth = 1;
    try std.testing.expectError(error.CapacityExceeded, context.statement.?.parse(&context));
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

const PayloadPool = struct {
    arena: *std.heap.ArenaAllocator,
    nodes: [4]api.Node = undefined,
    count: usize = 0,

    fn appendNode(raw: *anyopaque, node: api.Node) api.ParseError!api.NodeId {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.count == self.nodes.len) return error.CapacityExceeded;
        var copy = node;
        const allocator = self.arena.allocator();
        switch (copy.data) {
            .call => |*call| call.arguments = try allocator.dupe(api.NodeId, call.arguments),
            .block => |*block| block.* = try allocator.dupe(api.NodeId, block.*),
            .declaration => |*declaration| declaration.dimensions = try allocator.dupe(api.NodeId, declaration.dimensions),
            .template => |*template| template.parameters = try allocator.dupe(api.NameId, template.parameters),
            else => return error.UnsupportedFeature,
        }
        const id = try api.NodeId.fromIndex(self.count);
        self.nodes[self.count] = copy;
        self.count += 1;
        return id;
    }
};

const PayloadAdapter = struct {
    kind: enum { arguments, block, dimensions, parameters },
    temporary_address: usize = 0,

    fn parse(raw: *anyopaque, context: *api.ParseContext) api.ParseError!api.NodeId {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const span: api.Span = .{ .source = @fromBackingInt(@intCast(0)), .start = 0, .end = 0 };
        if (self.kind == .parameters) {
            const parameters = try context.scratch_allocator.alloc(api.NameId, 2);
            defer context.scratch_allocator.free(parameters);
            parameters[0] = @fromBackingInt(@intCast(7));
            parameters[1] = @fromBackingInt(@intCast(11));
            self.temporary_address = @intFromPtr(parameters.ptr);
            const id = try context.sink.append(.{ .span = span, .data = .{ .template = .{ .name = @fromBackingInt(@intCast(0)), .parameters = parameters, .body = @fromBackingInt(@intCast(0)) } } });
            @memset(parameters, @fromBackingInt(@intCast(99)));
            return id;
        }
        const children = try context.scratch_allocator.alloc(api.NodeId, 2);
        defer context.scratch_allocator.free(children);
        children[0] = @fromBackingInt(@intCast(7));
        children[1] = @fromBackingInt(@intCast(11));
        self.temporary_address = @intFromPtr(children.ptr);
        const node: api.Node = .{ .span = span, .data = switch (self.kind) {
            .arguments => .{ .call = .{ .callee = @fromBackingInt(@intCast(0)), .arguments = children } },
            .block => .{ .block = children },
            .dimensions => .{ .declaration = .{ .kind = .variable, .name = @fromBackingInt(@intCast(0)), .dimensions = children, .initializer = null } },
            .parameters => unreachable,
        } };
        const id = try context.sink.append(node);
        @memset(children, @fromBackingInt(@intCast(99)));
        return id;
    }
};

test "standalone fragment adapters allocate temporary lists and sinks retain copies" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var pool: PayloadPool = .{ .arena = &storage };
    var adapter: PayloadAdapter = .{ .kind = .arguments };
    var cursor: api.TokenCursor = .{ .tokens = &.{.{ .kind = .eof, .span = .{ .source = @fromBackingInt(@intCast(0)), .start = 0, .end = 0 } }} };
    var context: api.ParseContext = .{
        .scratch_allocator = scratch.allocator(),
        .cursor = &cursor,
        .sink = .{ .context = &pool, .appendFn = PayloadPool.appendNode },
        .sources = &.{.{ .id = @fromBackingInt(@intCast(0)), .path = "payload.circom", .bytes = "" }},
        .names = .{ .context = &pool, .internFn = intern, .lookupFn = lookup },
    };
    const parser: api.FragmentParser = .{ .context = &adapter, .parseFn = PayloadAdapter.parse };
    inline for (.{ .arguments, .block, .dimensions, .parameters }) |kind| {
        adapter.kind = kind;
        const id = try parser.parse(&context);
        const node = pool.nodes[id.index()];
        const address = switch (node.data) {
            .call => |call| @intFromPtr(call.arguments.ptr),
            .block => |block| @intFromPtr(block.ptr),
            .declaration => |declaration| @intFromPtr(declaration.dimensions.ptr),
            .template => |template| @intFromPtr(template.parameters.ptr),
            else => unreachable,
        };
        try std.testing.expect(address != adapter.temporary_address);
    }
    _ = scratch.reset(.free_all);
    try std.testing.expectEqual(@as(usize, 7), pool.nodes[0].data.call.arguments[0].index());
    try std.testing.expectEqual(@as(usize, 11), pool.nodes[1].data.block[1].index());
    try std.testing.expectEqual(@as(usize, 7), pool.nodes[2].data.declaration.dimensions[0].index());
    try std.testing.expectEqual(@as(usize, 11), pool.nodes[3].data.template.parameters[1].index());
    var buffer: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&buffer);
    context.scratch_allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, parser.parse(&context));
    try std.testing.expectEqual(@as(usize, 4), pool.count);
    try std.testing.expectEqual(@as(u32, 0), context.depth);
}

test {
    _ = @import("console.zig");
    _ = @import("constraints_bin.zig");
    _ = @import("diagnostics.zig");
    _ = @import("json.zig");
    _ = @import("primes.zig");
    _ = @import("threads.zig");
}
