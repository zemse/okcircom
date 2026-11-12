const std = @import("std");
const api = @import("api");
const lane = @import("lane");

test "lane registration rejects unsupported work" {
    try std.testing.expectError(error.UnsupportedFeature, lane.checkSupport());
}

test "execution takes the contracted plan and rejects until implemented" {
    const plan: api.witness.Plan = .{ .bodies = &.{}, .instances = &.{}, .main = @fromBackingInt(0), .signal_count = 1, .input_signals = &.{} };
    try std.testing.expectError(error.UnsupportedFeature, lane.execute(std.testing.allocator, plan, &.{}));
}
