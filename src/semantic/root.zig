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

pub fn analyze(allocator: std.mem.Allocator, program: api.Program) api.Failure!api.Owned(api.TypedProgram) {
    _ = allocator;
    _ = program;
    return error.UnsupportedFeature;
}
