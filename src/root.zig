const std = @import("std");
pub const api = @import("api");
pub const driver = @import("driver");
pub const lanes = @import("api/lanes.zig");

pub fn compile(allocator: std.mem.Allocator, program: api.Program, options: api.CompileOptions) api.Failure!api.Owned(api.ArtifactCircuit) {
    _ = allocator;
    _ = program;
    _ = options;
    return error.UnsupportedFeature;
}

test "bootstrap cannot report a successful compile" {
    try std.testing.expectError(error.UnsupportedFeature, compile(std.testing.allocator, .{ .sources = &.{}, .names = &.{}, .nodes = &.{}, .roots = &.{} }, .{}));
}
