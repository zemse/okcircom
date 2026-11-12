const std = @import("std");
const api = @import("api");

fn decimal(comptime T: type, text: []const u8) api.Failure!T {
    if (text.len == 0 or (text.len > 1 and text[0] == '0')) return error.InvalidSource;
    for (text) |byte| if (byte < '0' or byte > '9') return error.InvalidSource;
    return std.fmt.parseInt(T, text, 10) catch return error.CapacityExceeded;
}

fn symbol(allocator: std.mem.Allocator, line: []const u8) api.Failure!api.Symbol {
    var fields = std.mem.splitScalar(u8, line, ',');
    const label = try decimal(u64, fields.next().?);
    const wire_text = fields.next() orelse return error.InvalidSource;
    const instance = try decimal(u32, fields.next() orelse return error.InvalidSource);
    const name = fields.rest();
    if (name.len == 0) return error.InvalidSource;
    const wire: ?api.WireId = if (std.mem.eql(u8, wire_text, "-1")) null else @fromBackingInt(try decimal(u32, wire_text));
    return .{ .label = label, .wire = wire, .instance = @fromBackingInt(instance), .name = try allocator.dupe(u8, name) };
}

/// Each record is `label,wire,component,name\n`; the name is the remainder of its line and may contain commas.
pub fn symbols(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned([]const api.Symbol) {
    var owner = try api.Owned([]const api.Symbol).init(allocator);
    errdefer owner.deinit();
    const arena = owner.arena.allocator();
    if (bytes.len != 0 and bytes[bytes.len - 1] != '\n') return error.InvalidSource;
    const result = try arena.alloc(api.Symbol, std.mem.countScalar(u8, bytes, '\n'));
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    for (result) |*record| record.* = try symbol(arena, lines.next().?);
    owner.value = result;
    return owner;
}
