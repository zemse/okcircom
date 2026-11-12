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

pub fn inputs(allocator: std.mem.Allocator, json: []const u8, signals: []const api.Signal) api.Failure!api.Owned([]const api.SignalValue) {
    _ = allocator;
    _ = json;
    _ = signals;
    return error.UnsupportedFeature;
}

pub fn wtns(allocator: std.mem.Allocator, values: []const api.FieldElement) api.Failure!api.Owned([]const u8) {
    _ = allocator;
    _ = values;
    return error.UnsupportedFeature;
}
