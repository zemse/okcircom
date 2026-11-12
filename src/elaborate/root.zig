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

pub fn elaborate(allocator: std.mem.Allocator, program: api.TypedProgram) api.Failure!api.Owned(api.Elaborated) {
    _ = allocator;
    _ = program;
    return error.UnsupportedFeature;
}
