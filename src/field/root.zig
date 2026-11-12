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

pub fn parse(bytes: []const u8, radix: u8) api.ParseError!api.FieldElement {
    _ = bytes;
    _ = radix;
    return error.UnsupportedFeature;
}

pub fn unary(op: api.Operator, value: api.FieldElement) api.Failure!api.FieldElement {
    _ = op;
    _ = value;
    return error.UnsupportedFeature;
}

pub fn binary(op: api.Operator, left: api.FieldElement, right: api.FieldElement) api.Failure!api.FieldElement {
    _ = op;
    _ = left;
    _ = right;
    return error.UnsupportedFeature;
}

pub fn encode(value: api.FieldElement) api.Failure![32]u8 {
    _ = value;
    return error.UnsupportedFeature;
}
