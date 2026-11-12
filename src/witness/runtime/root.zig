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

pub fn execute(allocator: std.mem.Allocator, plan: api.witness.Plan, inputs: []const api.SignalValue) api.Failure!api.Owned([]const api.FieldElement) {
    _ = allocator;
    _ = plan;
    _ = inputs;
    return error.UnsupportedFeature;
}
