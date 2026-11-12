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

pub fn combine(allocator: std.mem.Allocator, op: api.Operator, left: api.QuadraticExpression, right: api.QuadraticExpression) api.Failure!api.Owned(api.QuadraticExpression) {
    _ = allocator;
    _ = op;
    _ = left;
    _ = right;
    return error.UnsupportedFeature;
}

pub fn constrain(allocator: std.mem.Allocator, expression: api.QuadraticExpression, span: ?api.Span) api.Failure!api.Owned(api.Constraint) {
    _ = allocator;
    _ = expression;
    _ = span;
    return error.UnsupportedFeature;
}

pub fn fixConstraint(allocator: std.mem.Allocator, constraint: api.Constraint) api.Failure!api.Owned(api.Constraint) {
    _ = allocator;
    _ = constraint;
    return error.UnsupportedFeature;
}

test "constraint cleanup is an explicit unsupported boundary" {
    const empty: api.LinearCombination = .{ .terms = &.{} };
    try std.testing.expectError(error.UnsupportedFeature, fixConstraint(std.testing.allocator, .{ .a = empty, .b = empty, .c = empty }));
}
