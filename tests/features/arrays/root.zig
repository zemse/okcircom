const std = @import("std");
const lane = @import("lane");
const circom = @import("circom");

test "lane registration rejects unsupported work" {
    try std.testing.expectError(error.UnsupportedFeature, lane.checkSupport());
}

test "the registered pipeline dispatches here and the declining defaults fail closed" {
    try std.testing.expect(lane.lowering.lowerFn == null);
    try std.testing.expect(lane.analysis.definition == null and lane.analysis.node == null);
    try std.testing.expect(lane.elaboration.definition == null and lane.elaboration.statement == null and lane.elaboration.expression == null);
    const source: circom.api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = "template T() { signal input a; signal output o; var v[2] = [1, 2]; o <== a * v[1]; } component main = T();" };
    var report: circom.Report = .{};
    try std.testing.expectError(error.UnsupportedFeature, circom.compileSources(std.testing.allocator, &.{source}, .{}, null, &report));
    try std.testing.expectEqualStrings("unsupported_feature", report.code);
}
