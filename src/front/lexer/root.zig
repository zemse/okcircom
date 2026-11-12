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

pub fn tokenize(allocator: std.mem.Allocator, source: api.Source) api.Failure!api.Owned([]const api.Token) {
    _ = allocator;
    _ = source;
    return error.UnsupportedFeature;
}
