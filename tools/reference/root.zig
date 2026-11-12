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

pub fn run(allocator: std.mem.Allocator, request: api.ReferenceRequest) api.Failure!api.Owned(@import("manifest").Manifest) {
    _ = allocator;
    _ = request;
    return error.UnsupportedFeature;
}
