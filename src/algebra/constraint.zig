//! Circom v2.2.3 `Constraint` (`A*B-C=0`) construction and cleanup (circom_algebra/src/algebra.rs).
const std = @import("std");
const api = @import("api");
const bn128 = @import("field").bn128;
const expression = @import("expression.zig");

const Error = expression.Error;
const Map = expression.Map;
const Expression = expression.Expression;
const Substitution = expression.Substitution;
const constant = expression.constant;

pub const Constraint = struct {
    a: Map,
    b: Map,
    c: Map,

    pub fn deinit(self: *Constraint, gpa: std.mem.Allocator) void {
        self.a.deinit(gpa);
        self.b.deinit(gpa);
        self.c.deinit(gpa);
        self.* = undefined;
    }

    pub fn clone(self: Constraint, gpa: std.mem.Allocator) Error!Constraint {
        var a = try self.a.clone(gpa);
        errdefer a.deinit(gpa);
        var b = try self.b.clone(gpa);
        errdefer b.deinit(gpa);
        return .{ .a = a, .b = b, .c = try self.c.clone(gpa) };
    }

    /// `is_linear`: emptiness, not zero-valued entries, so `{0: 0}` factors are not linear.
    pub fn isLinear(self: Constraint) bool {
        return self.a.count() == 0 and self.b.count() == 0;
    }

    pub fn isEmpty(self: Constraint) bool {
        return self.isLinear() and self.c.count() == 0;
    }

    /// `is_equality`: two non-constant entries with opposite coefficients (two zeros qualify).
    pub fn isEquality(self: Constraint) bool {
        if (!self.isLinear() or self.c.contains(constant) or self.c.count() != 2) return false;
        const values = self.c.values();
        return bn128.neg(values[1]) == values[0];
    }

    /// `is_constant_equality`: one non-constant entry, optionally with a constant entry.
    pub fn isConstantEquality(self: Constraint) bool {
        if (!self.isLinear()) return false;
        return if (self.c.contains(constant)) self.c.count() == 2 else self.c.count() == 1;
    }

    /// Reference quirk kept: `has_constant_coefficient` tests A twice and never C.
    pub fn hasConstantCoefficient(self: Constraint) bool {
        return self.a.contains(constant) or self.b.contains(constant) or self.a.contains(constant);
    }
};

/// `transform_expression_to_constraint_form`: null for non-quadratic. Non-quadratic states keep
/// `{0: 0}` A and B factors; quadratic states keep their maps as they are. C is negated entrywise.
pub fn fromExpression(gpa: std.mem.Allocator, value: Expression) Error!?Constraint {
    if (value == .non_quadratic) return null;
    if (value == .quadratic) {
        var result = try (Constraint{ .a = value.quadratic.a, .b = value.quadratic.b, .c = value.quadratic.c }).clone(gpa);
        errdefer result.deinit(gpa);
        try expression.scale(&result.c, expression.minus_one);
        return result;
    }
    var a = try expression.initialized(gpa);
    errdefer a.deinit(gpa);
    var b = try expression.initialized(gpa);
    errdefer b.deinit(gpa);
    var c = switch (value) {
        .number => |number| blk: {
            var map = try expression.initialized(gpa);
            map.putAssumeCapacity(constant, number);
            break :blk map;
        },
        .signal => |signal| blk: {
            var map = try expression.initialized(gpa);
            errdefer map.deinit(gpa);
            try map.put(gpa, signal, 1);
            break :blk map;
        },
        .linear => |map| try map.clone(gpa),
        .quadratic, .non_quadratic => unreachable,
    };
    errdefer c.deinit(gpa);
    try expression.scale(&c, expression.minus_one);
    return .{ .a = a, .b = b, .c = c };
}

/// `substitution_into_constraint`: `to - from = 0` as a linear expression, then converted.
pub fn fromSubstitution(gpa: std.mem.Allocator, substitution: Substitution) Error!Constraint {
    var map = try substitution.to.clone(gpa);
    defer map.deinit(gpa);
    try expression.ensureConstant(gpa, &map);
    try map.put(gpa, substitution.from, expression.minus_one);
    return (try fromExpression(gpa, .{ .linear = map })).?;
}

/// `Constraint::apply_substitution`: raw on A, B and C. Each factor gains a constant entry, so an
/// empty A or B becomes `{0: 0}` until `fix` runs.
pub fn substitute(gpa: std.mem.Allocator, self: *Constraint, substitution: Substitution) Error!void {
    for ([_]*Map{ &self.a, &self.b, &self.c }) |map| try expression.substituteRaw(gpa, map, substitution);
}

pub fn removeZeroes(gpa: std.mem.Allocator, self: *Constraint) Error!void {
    for ([_]*Map{ &self.a, &self.b, &self.c }) |map| try expression.removeZeroes(gpa, map);
}

/// `fix_constraint`: removes zero entries, clears both factors when either is empty, otherwise folds
/// a constant-only A (checked first) or B into C.
pub fn fix(gpa: std.mem.Allocator, self: *Constraint) Error!void {
    try removeZeroes(gpa, self);
    if (self.a.count() == 0 or self.b.count() == 0) {
        self.a.clearRetainingCapacity();
        self.b.clearRetainingCapacity();
    } else if (constantOnly(self.a)) {
        try fold(gpa, &self.a, &self.b, &self.c);
    } else if (constantOnly(self.b)) {
        try fold(gpa, &self.b, &self.a, &self.c);
    }
}

fn constantOnly(map: Map) bool {
    return map.count() == 1 and map.contains(constant);
}

/// `constant_linear_linear_reduction`: `k*L - C` becomes `0*0 - (C - k*L)`.
fn fold(gpa: std.mem.Allocator, factor: *Map, linear: *Map, c: *Map) Error!void {
    try expression.ensureConstant(gpa, c);
    try expression.ensureConstant(gpa, linear);
    const k = factor.get(constant).?;
    try expression.scale(linear, k);
    try expression.scale(linear, expression.minus_one);
    try expression.addInto(gpa, linear.*, c);
    try expression.removeZeroes(gpa, c);
    factor.clearRetainingCapacity();
    linear.clearRetainingCapacity();
}

pub const Cleared = struct { coefficient: u256, substitution: Substitution };

/// `clear_signal_from_linear`: solves C for `signal`, normalized and cleaned of zero entries.
/// The reference asserts linearity and a nonzero coefficient; both are `InvalidCircuit` here.
pub fn clearSignal(gpa: std.mem.Allocator, self: Constraint, signal: api.SignalId) Error!Substitution {
    var cleared = try clearSignalNotNormalized(gpa, self, signal);
    errdefer cleared.substitution.deinit(gpa);
    try expression.divide(&cleared.substitution.to, cleared.coefficient);
    try cleared.substitution.pruneZeroes(gpa);
    return cleared.substitution;
}

/// `clear_signal_from_linear_not_normalized`: the negated coefficient and the undivided remainder,
/// with a constant entry and no zero cleanup.
pub fn clearSignalNotNormalized(gpa: std.mem.Allocator, self: Constraint, signal: api.SignalId) Error!Cleared {
    if (!self.isLinear()) return error.InvalidCircuit;
    const coefficient = self.c.get(signal) orelse return error.InvalidCircuit;
    if (coefficient == 0) return error.InvalidCircuit;
    var to = try self.c.clone(gpa);
    errdefer to.deinit(gpa);
    _ = to.orderedRemove(signal);
    try expression.ensureConstant(gpa, &to);
    return .{ .coefficient = bn128.neg(coefficient), .substitution = .{ .from = signal, .to = to } };
}
