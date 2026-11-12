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
    return @enumFromInt(0);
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
    const span: api.Span = .{ .source = @enumFromInt(0), .start = 0, .end = 1 };
    const tokens = [_]api.Token{ .{ .kind = .number, .span = span }, .{ .kind = .eof, .span = .{ .source = span.source, .start = 1, .end = 1 } } };
    var count: u32 = 0;
    var cursor: api.TokenCursor = .{ .tokens = &tokens };
    var context: api.ParseContext = .{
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
