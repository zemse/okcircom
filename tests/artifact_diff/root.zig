const std = @import("std");
const lane = @import("lane");

test "lane registration rejects unsupported work" {
    try std.testing.expectError(error.UnsupportedFeature, lane.checkSupport());
}
