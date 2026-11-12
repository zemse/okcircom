const std = @import("std");
const api = @import("api");

pub const bootstrap_stub = true;

pub fn checkSupport() api.Failure!void {
    return error.UnsupportedFeature;
}

test "unsupported bootstrap root" {
    try std.testing.expectError(error.UnsupportedFeature, checkSupport());
    std.testing.refAllDecls(@This());
}

pub fn parseStatement(context: *api.ParseContext) api.ParseError!api.NodeId {
    _ = context;
    return error.UnsupportedFeature;
}

pub fn parseProgram(allocator: std.mem.Allocator, context: *api.ParseContext) api.Failure!api.Owned([]const api.NodeId) {
    _ = allocator;
    _ = context;
    return error.UnsupportedFeature;
}
