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

pub fn number(allocator: std.mem.Allocator, raw: api.RawCircuit, simplified: api.O1Result) api.Failure!api.Owned(api.ArtifactCircuit) {
    _ = allocator;
    _ = raw;
    _ = simplified;
    return error.UnsupportedFeature;
}
