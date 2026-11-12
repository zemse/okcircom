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

pub fn simplify(allocator: std.mem.Allocator, circuit: api.RawCircuit) api.Failure!api.Owned(api.O1Result) {
    _ = allocator;
    _ = circuit;
    return error.UnsupportedFeature;
}
