const std = @import("std");
const api = @import("api");
pub const expression = @import("expression.zig");
pub const constraint = @import("constraint.zig");

pub const Expression = expression.Expression;
pub const Map = expression.Map;
pub const Substitution = expression.Substitution;
pub const Constraint = constraint.Constraint;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Copies a view into a map; duplicate IDs and noncanonical residues are rejected, not merged, the first
/// failing term deciding the error as in `LinearCombination.validate`.
pub fn mapFrom(gpa: std.mem.Allocator, combination: api.LinearCombination) api.Failure!Map {
    var map: Map = .empty;
    errdefer map.deinit(gpa);
    try map.ensureTotalCapacity(gpa, combination.terms.len);
    const modulus = api.modulus();
    for (combination.terms) |term| {
        const coefficient = expression.residue(term.coefficient);
        if (coefficient >= modulus) return error.NonCanonical;
        const entry = map.getOrPutAssumeCapacity(term.signal);
        if (entry.found_existing) return error.InvalidCircuit;
        entry.value_ptr.* = coefficient;
    }
    return map;
}

/// Publishes every entry, zero coefficients included, in map order.
pub fn combinationFrom(gpa: std.mem.Allocator, map: Map) error{OutOfMemory}!api.LinearCombination {
    const terms = try gpa.alloc(api.Term, map.count());
    for (terms, map.keys(), map.values()) |*term, signal, coefficient|
        term.* = .{ .signal = signal, .coefficient = expression.element(coefficient) };
    return .{ .terms = terms };
}

/// Boundary reading: empty A and B denote the linear state over C, anything else the quadratic state.
/// Number and signal states have no distinct `QuadraticExpression` form; use `Expression` to keep them.
fn decode(gpa: std.mem.Allocator, value: api.QuadraticExpression) api.Failure!Expression {
    if (value.a.terms.len == 0 and value.b.terms.len == 0) return .{ .linear = try mapFrom(gpa, value.c) };
    return .{ .quadratic = .{ .a = try mapFrom(gpa, value.a), .b = try mapFrom(gpa, value.b), .c = try mapFrom(gpa, value.c) } };
}

fn encode(gpa: std.mem.Allocator, value: Expression) api.Failure!api.QuadraticExpression {
    const empty: api.LinearCombination = .{ .terms = &.{} };
    return switch (value) {
        .number => |number| .{ .a = empty, .b = empty, .c = .{ .terms = try gpa.dupe(api.Term, &.{.{ .signal = expression.constant, .coefficient = expression.element(number) }}) } },
        .signal => |signal| .{ .a = empty, .b = empty, .c = .{ .terms = try gpa.dupe(api.Term, &.{.{ .signal = signal, .coefficient = expression.element(1) }}) } },
        .linear => |map| .{ .a = empty, .b = empty, .c = try combinationFrom(gpa, map) },
        .quadratic => |q| .{ .a = try combinationFrom(gpa, q.a), .b = try combinationFrom(gpa, q.b), .c = try combinationFrom(gpa, q.c) },
        .non_quadratic => error.UnsupportedFeature,
    };
}

/// Applies one reference operator to two boundary expressions. A non-quadratic result has no
/// `QuadraticExpression` form and returns `UnsupportedFeature`.
pub fn combine(allocator: std.mem.Allocator, op: api.Operator, left: api.QuadraticExpression, right: api.QuadraticExpression) api.Failure!api.Owned(api.QuadraticExpression) {
    var owned = try api.Owned(api.QuadraticExpression).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const result = try expression.binary(arena, op, try decode(arena, left), try decode(arena, right));
    owned.value = try encode(arena, result);
    return owned;
}

/// `a*b+c` to `a*b-c=0`: A and B are copied unchanged and C is negated entry by entry. No cleanup.
pub fn constrain(allocator: std.mem.Allocator, value: api.QuadraticExpression, span: ?api.Span) api.Failure!api.Owned(api.Constraint) {
    var owned = try api.Owned(api.Constraint).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const quadratic: Expression = .{ .quadratic = .{ .a = try mapFrom(arena, value.a), .b = try mapFrom(arena, value.b), .c = try mapFrom(arena, value.c) } };
    owned.value = try publish(arena, (try constraint.fromExpression(arena, quadratic)).?, span);
    return owned;
}

/// The reference `fix_constraint`: zero removal, empty-factor clearing and constant-factor folding.
pub fn fixConstraint(allocator: std.mem.Allocator, value: api.Constraint) api.Failure!api.Owned(api.Constraint) {
    var owned = try api.Owned(api.Constraint).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    var row: Constraint = .{ .a = try mapFrom(arena, value.a), .b = try mapFrom(arena, value.b), .c = try mapFrom(arena, value.c) };
    try constraint.fix(arena, &row);
    owned.value = try publish(arena, row, value.span);
    return owned;
}

pub fn publish(gpa: std.mem.Allocator, row: Constraint, span: ?api.Span) error{OutOfMemory}!api.Constraint {
    return .{ .a = try combinationFrom(gpa, row.a), .b = try combinationFrom(gpa, row.b), .c = try combinationFrom(gpa, row.c), .span = span };
}

test "algebra root" {
    try checkSupport();
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(expression);
    std.testing.refAllDecls(constraint);
}

test "boundary conversion negates only C and keeps zero entries" {
    const x: api.SignalId = @fromBackingInt(3);
    const terms = [_]api.Term{ .{ .signal = expression.constant, .coefficient = expression.element(0) }, .{ .signal = x, .coefficient = expression.element(2) } };
    const lc: api.LinearCombination = .{ .terms = &terms };
    var row = try constrain(std.testing.allocator, .{ .a = lc, .b = lc, .c = lc }, null);
    defer row.deinit();
    try std.testing.expectEqualSlices(api.Term, &terms, row.value.a.terms);
    try std.testing.expectEqualSlices(api.Term, &terms, row.value.b.terms);
    try std.testing.expectEqual(@as(usize, 2), row.value.c.terms.len);
    try std.testing.expectEqual(@as(u256, 0), expression.residue(row.value.c.terms[0].coefficient));
    try std.testing.expectEqual(expression.minusOne() - 1, expression.residue(row.value.c.terms[1].coefficient));
}

test "cloneExact keeps order, zero entries and lookups at exactly the map's size" {
    const gpa = std.testing.allocator;
    var map: expression.Map = .empty;
    defer map.deinit(gpa);
    for (0..40) |index| try map.put(gpa, @fromBackingInt(@as(u32, @intCast(80 - 2 * index))), index % 3);
    var copy = try expression.cloneExact(gpa, map);
    defer copy.deinit(gpa);
    try std.testing.expectEqual(map.count(), copy.entries.capacity);
    try std.testing.expectEqualSlices(api.SignalId, map.keys(), copy.keys());
    try std.testing.expectEqualSlices(u256, map.values(), copy.values());
    for (map.keys(), map.values()) |signal, value| try std.testing.expectEqual(value, copy.get(signal).?);
    try std.testing.expect(!copy.contains(@fromBackingInt(1)));
    try copy.put(gpa, @fromBackingInt(1), 7);
    try std.testing.expectEqual(@as(u256, 7), copy.get(@fromBackingInt(1)).?);
    var empty = try expression.cloneExact(gpa, .empty);
    defer empty.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty.count());
}

test "mapFrom fails on the first bad term as validate does, below and above the indexed size" {
    const gpa = std.testing.allocator;
    const bad: api.FieldElement = .{ .little_endian = @bitCast(api.modulus()) };
    var terms: [40]api.Term = undefined;
    for (&terms, 0..) |*term, index| term.* = .{ .signal = @fromBackingInt(@as(u32, @intCast(2 * index))), .coefficient = expression.element(index) };
    for ([_]usize{ 5, 40 }) |len| {
        const lc: api.LinearCombination = .{ .terms = terms[0..len] };
        var map = try mapFrom(gpa, lc);
        defer map.deinit(gpa);
        try std.testing.expectEqual(len, map.count());
        for (lc.terms, map.keys(), map.values()) |term, signal, value| {
            try std.testing.expectEqual(term.signal, signal);
            try std.testing.expectEqual(expression.residue(term.coefficient), value);
        }
        var broken = terms;
        broken[len - 1].signal = broken[0].signal;
        try std.testing.expectError(error.InvalidCircuit, mapFrom(gpa, .{ .terms = broken[0..len] }));
        try std.testing.expectError(error.InvalidCircuit, (api.LinearCombination{ .terms = broken[0..len] }).validate());
        broken[len - 1].coefficient = bad;
        try std.testing.expectError(error.NonCanonical, mapFrom(gpa, .{ .terms = broken[0..len] }));
        broken[len - 2].signal = broken[0].signal;
        try std.testing.expectError(error.InvalidCircuit, mapFrom(gpa, .{ .terms = broken[0..len] }));
        try std.testing.expectError(error.InvalidCircuit, (api.LinearCombination{ .terms = broken[0..len] }).validate());
    }
}
