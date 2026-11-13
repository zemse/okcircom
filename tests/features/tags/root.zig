const std = @import("std");
const lane = @import("lane");

test "lane root" {
    try lane.checkSupport();
}
