const std = @import("std");
const lane = @import("lane");

test "lane is registered as implemented" {
    try std.testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
}
