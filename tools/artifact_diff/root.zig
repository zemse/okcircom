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

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned(api.DecodedR1cs) {
    _ = allocator;
    _ = bytes;
    return error.UnsupportedFeature;
}

pub fn symbols(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned([]const api.Symbol) {
    _ = allocator;
    _ = bytes;
    return error.UnsupportedFeature;
}

pub fn compare(allocator: std.mem.Allocator, kind: api.ArtifactKind, expected: []const u8, actual: []const u8) api.Failure!?api.Difference {
    _ = allocator;
    _ = kind;
    _ = expected;
    _ = actual;
    return error.UnsupportedFeature;
}
