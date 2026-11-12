const std = @import("std");
const lane = @import("lane");

test "lane registration rejects unsupported work" {
    try std.testing.expectError(error.UnsupportedFeature, lane.checkSupport());
}

test "elaboration imports field and algebra directly" {
    std.testing.refAllDecls(@import("field"));
    std.testing.refAllDecls(@import("algebra"));
}
