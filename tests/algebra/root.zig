const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const bn128 = @import("field").bn128;

// Fixtures are hand-derived from circom_algebra/src/algebra.rs and constraint_generation/src/execute.rs at the
// pinned revision. Maps compare as entry sets: key presence (explicit zeros included) and value, not order.
const E = lane.expression;
const C = lane.constraint;
const Expression = lane.Expression;
const Map = lane.Map;
const gpa = std.testing.allocator;
const seed: u64 = 0x0b09_a19e_b4a5_0001;

const Entry = struct { u32, u256 };
const x: Expression = .{ .signal = sig(1) };
const y: Expression = .{ .signal = sig(2) };
const z: Expression = .{ .signal = sig(3) };

fn sig(index: u32) api.SignalId {
    return @fromBackingInt(index);
}

fn neg(value: u256) u256 {
    return bn128.neg(value);
}

fn number(value: u256) Expression {
    return .{ .number = value };
}

fn mapOf(entries: []const Entry) !Map {
    var map: Map = .empty;
    errdefer map.deinit(gpa);
    for (entries) |entry| try map.putNoClobber(gpa, sig(entry[0]), entry[1]);
    return map;
}

fn linear(entries: []const Entry) !Expression {
    return .{ .linear = try mapOf(entries) };
}

fn quadratic(a: []const Entry, b: []const Entry, c: []const Entry) !Expression {
    var qa = try mapOf(a);
    errdefer qa.deinit(gpa);
    var qb = try mapOf(b);
    errdefer qb.deinit(gpa);
    return .{ .quadratic = .{ .a = qa, .b = qb, .c = try mapOf(c) } };
}

fn row(a: []const Entry, b: []const Entry, c: []const Entry) !lane.Constraint {
    const q = try quadratic(a, b, c);
    return .{ .a = q.quadratic.a, .b = q.quadratic.b, .c = q.quadratic.c };
}

fn expectMap(map: Map, expected: []const Entry) !void {
    for (expected) |entry| {
        const value = map.get(sig(entry[0])) orelse {
            std.debug.print("missing key {d}\n", .{entry[0]});
            return error.TestExpectedEqual;
        };
        try std.testing.expectEqual(entry[1], value);
    }
    try std.testing.expectEqual(expected.len, map.count());
}

fn expectLinear(value: Expression, expected: []const Entry) !void {
    try std.testing.expect(value == .linear);
    try expectMap(value.linear, expected);
}

fn expectQuadratic(value: Expression, a: []const Entry, b: []const Entry, c: []const Entry) !void {
    try std.testing.expect(value == .quadratic);
    try expectMap(value.quadratic.a, a);
    try expectMap(value.quadratic.b, b);
    try expectMap(value.quadratic.c, c);
}

fn expectRow(value: lane.Constraint, a: []const Entry, b: []const Entry, c: []const Entry) !void {
    try expectMap(value.a, a);
    try expectMap(value.b, b);
    try expectMap(value.c, c);
}

const Op = *const fn (std.mem.Allocator, Expression, Expression) E.Error!Expression;

fn apply(op: Op, left: Expression, right: Expression) !Expression {
    return op(gpa, left, right);
}

fn expectNonQuadratic(op: Op, left: Expression, right: Expression) !void {
    var result = try op(gpa, left, right);
    defer result.deinit(gpa);
    try std.testing.expect(result == .non_quadratic);
}

/// Statement lowering in execute.rs: `lhs <== rhs` and `lhs === rhs` both build `sub(lhs, rhs)`.
fn statement(left: Expression, right: Expression) !lane.Constraint {
    var difference = try E.sub(gpa, left, right);
    defer difference.deinit(gpa);
    return (try C.fromExpression(gpa, difference)).?;
}

test "lane registration accepts implemented algebra" {
    try lane.checkSupport();
    try std.testing.expect(!lane.bootstrap_stub);
}

test "every fresh reference map carries an explicit zero constant entry" {
    var sum = try E.add(gpa, x, y);
    defer sum.deinit(gpa);
    try expectLinear(sum, &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 1 } });
    var twice = try E.add(gpa, x, x);
    defer twice.deinit(gpa);
    try expectLinear(twice, &.{ .{ 0, 0 }, .{ 1, 2 } });
    var shifted = try E.add(gpa, number(5), x);
    defer shifted.deinit(gpa);
    try expectLinear(shifted, &.{ .{ 0, 5 }, .{ 1, 1 } });
    var scaled = try E.mul(gpa, x, number(7));
    defer scaled.deinit(gpa);
    try expectLinear(scaled, &.{ .{ 0, 0 }, .{ 1, 7 } });
    var product = try E.mul(gpa, x, y);
    defer product.deinit(gpa);
    try expectQuadratic(product, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{.{ 0, 0 }});
}

test "signal zero is the constant key and merges with constant contributions" {
    var sum = try E.add(gpa, number(3), .{ .signal = sig(0) });
    defer sum.deinit(gpa);
    try expectLinear(sum, &.{.{ 0, 4 }});
}

test "cancellation and zero factors keep zero-valued entries" {
    var sum = try linear(&.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 1 } });
    defer sum.deinit(gpa);
    var difference = try E.sub(gpa, sum, x);
    defer difference.deinit(gpa);
    try expectLinear(difference, &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 1 } });
    var same = try E.sub(gpa, x, x);
    defer same.deinit(gpa);
    try expectLinear(same, &.{ .{ 0, 0 }, .{ 1, 0 } });
    var zero_signal = try E.mul(gpa, number(0), x);
    defer zero_signal.deinit(gpa);
    try expectLinear(zero_signal, &.{ .{ 0, 0 }, .{ 1, 0 } });
    var zero_linear = try E.mul(gpa, sum, number(0));
    defer zero_linear.deinit(gpa);
    try expectLinear(zero_linear, &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 } });
    var known = try E.sub(gpa, number(4), number(4));
    defer known.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 0 }, known);
}

test "addition across states" {
    var q = try quadratic(&.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{.{ 0, 0 }});
    defer q.deinit(gpa);
    var l = try linear(&.{ .{ 0, 9 }, .{ 3, 2 } });
    defer l.deinit(gpa);
    for ([2]bool{ false, true }) |swap| {
        var with_number = if (swap) try E.add(gpa, q, number(5)) else try E.add(gpa, number(5), q);
        defer with_number.deinit(gpa);
        try expectQuadratic(with_number, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{.{ 0, 5 }});
        var with_signal = if (swap) try E.add(gpa, q, z) else try E.add(gpa, z, q);
        defer with_signal.deinit(gpa);
        try expectQuadratic(with_signal, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, 1 } });
        var with_linear = if (swap) try E.add(gpa, q, l) else try E.add(gpa, l, q);
        defer with_linear.deinit(gpa);
        try expectQuadratic(with_linear, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{ .{ 0, 9 }, .{ 3, 2 } });
        var number_linear = if (swap) try E.add(gpa, l, number(1)) else try E.add(gpa, number(1), l);
        defer number_linear.deinit(gpa);
        try expectLinear(number_linear, &.{ .{ 0, 10 }, .{ 3, 2 } });
        var signal_linear = if (swap) try E.add(gpa, l, z) else try E.add(gpa, z, l);
        defer signal_linear.deinit(gpa);
        try expectLinear(signal_linear, &.{ .{ 0, 9 }, .{ 3, 3 } });
    }
    try expectNonQuadratic(E.add, q, q);
    try expectNonQuadratic(E.add, .non_quadratic, number(1));
    try expectNonQuadratic(E.add, x, .non_quadratic);
    var wrap = try E.add(gpa, number(bn128.modulus - 1), number(2));
    defer wrap.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 1 }, wrap);
}

test "product orientation: linear factor goes to A against a signal, else left goes to A" {
    var l = try linear(&.{ .{ 0, 4 }, .{ 3, 2 } });
    defer l.deinit(gpa);
    var m = try linear(&.{ .{ 0, 0 }, .{ 2, 5 } });
    defer m.deinit(gpa);
    var signal_linear = try E.mul(gpa, x, l);
    defer signal_linear.deinit(gpa);
    try expectQuadratic(signal_linear, &.{ .{ 0, 4 }, .{ 3, 2 } }, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{.{ 0, 0 }});
    var linear_signal = try E.mul(gpa, l, x);
    defer linear_signal.deinit(gpa);
    try expectQuadratic(linear_signal, &.{ .{ 0, 4 }, .{ 3, 2 } }, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{.{ 0, 0 }});
    var lm = try E.mul(gpa, l, m);
    defer lm.deinit(gpa);
    try expectQuadratic(lm, &.{ .{ 0, 4 }, .{ 3, 2 } }, &.{ .{ 0, 0 }, .{ 2, 5 } }, &.{.{ 0, 0 }});
    var ml = try E.mul(gpa, m, l);
    defer ml.deinit(gpa);
    try expectQuadratic(ml, &.{ .{ 0, 0 }, .{ 2, 5 } }, &.{ .{ 0, 4 }, .{ 3, 2 } }, &.{.{ 0, 0 }});
    var yx = try E.mul(gpa, y, x);
    defer yx.deinit(gpa);
    try expectQuadratic(yx, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{.{ 0, 0 }});
}

test "constant factors scale A and C of a quadratic, never B" {
    var q = try quadratic(&.{ .{ 0, 1 }, .{ 1, 2 } }, &.{ .{ 0, 3 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, 5 } });
    defer q.deinit(gpa);
    for ([2]bool{ false, true }) |swap| {
        var scaled = if (swap) try E.mul(gpa, q, number(3)) else try E.mul(gpa, number(3), q);
        defer scaled.deinit(gpa);
        try expectQuadratic(scaled, &.{ .{ 0, 3 }, .{ 1, 6 } }, &.{ .{ 0, 3 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, 15 } });
    }
    var negated = try E.negate(gpa, q);
    defer negated.deinit(gpa);
    try expectQuadratic(negated, &.{ .{ 0, neg(1) }, .{ 1, neg(2) } }, &.{ .{ 0, 3 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, neg(5) } });
    var halved = try E.div(gpa, q, number(2));
    defer halved.deinit(gpa);
    const half = try bn128.div(1, 2);
    try expectQuadratic(halved, &.{ .{ 0, half }, .{ 1, 1 } }, &.{ .{ 0, 3 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, try bn128.mul(5, half) } });
    var zero = try E.mul(gpa, q, number(0));
    defer zero.deinit(gpa);
    try expectQuadratic(zero, &.{ .{ 0, 0 }, .{ 1, 0 } }, &.{ .{ 0, 3 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, 0 } });
}

test "multiplication legality: anything above degree two is non-quadratic" {
    var q = try E.mul(gpa, x, y);
    defer q.deinit(gpa);
    var l = try linear(&.{ .{ 0, 1 }, .{ 3, 1 } });
    defer l.deinit(gpa);
    try expectNonQuadratic(E.mul, q, q);
    try expectNonQuadratic(E.mul, q, z);
    try expectNonQuadratic(E.mul, z, q);
    try expectNonQuadratic(E.mul, q, l);
    try expectNonQuadratic(E.mul, l, q);
    try expectNonQuadratic(E.mul, .non_quadratic, number(0));
    try expectNonQuadratic(E.mul, number(0), .non_quadratic);
    var known = try E.mul(gpa, number(bn128.modulus - 1), number(bn128.modulus - 1));
    defer known.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 1 }, known);
}

test "field division needs a known divisor and reports zero divisors" {
    var l = try linear(&.{ .{ 0, 0 }, .{ 1, 4 } });
    defer l.deinit(gpa);
    var q = try E.mul(gpa, x, y);
    defer q.deinit(gpa);
    var signal = try E.div(gpa, x, number(2));
    defer signal.deinit(gpa);
    try expectLinear(signal, &.{ .{ 0, 0 }, .{ 1, try bn128.div(1, 2) } });
    var known = try E.div(gpa, number(6), number(3));
    defer known.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 2 }, known);
    var lin = try E.div(gpa, l, number(4));
    defer lin.deinit(gpa);
    try expectLinear(lin, &.{ .{ 0, 0 }, .{ 1, 1 } });
    try std.testing.expectError(error.DivisionByZero, E.div(gpa, number(1), number(0)));
    try std.testing.expectError(error.DivisionByZero, E.div(gpa, x, number(0)));
    try std.testing.expectError(error.DivisionByZero, E.div(gpa, l, number(0)));
    try std.testing.expectError(error.DivisionByZero, E.div(gpa, q, number(0)));
    try expectNonQuadratic(E.div, .non_quadratic, number(0));
    try expectNonQuadratic(E.div, number(1), x);
    try expectNonQuadratic(E.div, x, x);
    try expectNonQuadratic(E.div, number(1), l);
}

test "powers stay quadratic only for an exact square of a signal or linear base" {
    var l = try linear(&.{ .{ 0, 1 }, .{ 1, 2 } });
    defer l.deinit(gpa);
    var square = try E.pow(gpa, x, number(2));
    defer square.deinit(gpa);
    try expectQuadratic(square, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{.{ 0, 0 }});
    var linear_square = try E.pow(gpa, l, number(2));
    defer linear_square.deinit(gpa);
    try expectQuadratic(linear_square, &.{ .{ 0, 1 }, .{ 1, 2 } }, &.{ .{ 0, 1 }, .{ 1, 2 } }, &.{.{ 0, 0 }});
    var known = try E.pow(gpa, number(3), number(4));
    defer known.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 81 }, known);
    var zero = try E.pow(gpa, number(0), number(0));
    defer zero.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 1 }, zero);
    try expectNonQuadratic(E.pow, x, number(1));
    try expectNonQuadratic(E.pow, x, number(0));
    try expectNonQuadratic(E.pow, x, number(3));
    try expectNonQuadratic(E.pow, square, number(1));
    try expectNonQuadratic(E.pow, number(2), x);
}

test "operator dispatch evaluates language operators only on known operands" {
    var less = try E.binary(gpa, .less, number(bn128.modulus - 1), number(0));
    defer less.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 1 }, less);
    var unknown = try E.binary(gpa, .integer_div, x, number(0));
    defer unknown.deinit(gpa);
    try std.testing.expect(unknown == .non_quadratic);
    var compare = try E.binary(gpa, .equal, x, x);
    defer compare.deinit(gpa);
    try std.testing.expect(compare == .non_quadratic);
    try std.testing.expectError(error.DivisionByZero, E.binary(gpa, .integer_div, number(1), number(0)));
    try std.testing.expectError(error.DivisionByZero, E.binary(gpa, .remainder, number(1), number(0)));
    try std.testing.expectError(error.UnsupportedFeature, E.binary(gpa, .negate, number(1), number(1)));
    var minus = try E.unary(gpa, .negate, x);
    defer minus.deinit(gpa);
    try expectLinear(minus, &.{ .{ 0, 0 }, .{ 1, neg(1) } });
    var not = try E.unary(gpa, .logical_not, number(0));
    defer not.deinit(gpa);
    try std.testing.expectEqual(Expression{ .number = 1 }, not);
    var complement = try E.unary(gpa, .bit_not, x);
    defer complement.deinit(gpa);
    try std.testing.expect(complement == .non_quadratic);
    try std.testing.expectError(error.UnsupportedFeature, E.unary(gpa, .add, x));
}

test "constraint conversion keeps zero-constant A and B for non-quadratic states" {
    var known = (try C.fromExpression(gpa, number(5))).?;
    defer known.deinit(gpa);
    try expectRow(known, &.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{.{ 0, neg(5) }});
    var signal = (try C.fromExpression(gpa, x)).?;
    defer signal.deinit(gpa);
    try expectRow(signal, &.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{ .{ 0, 0 }, .{ 1, neg(1) } });
    try std.testing.expect(!signal.isLinear());
    var bare = try quadratic(&.{.{ 1, 1 }}, &.{.{ 2, 1 }}, &.{});
    defer bare.deinit(gpa);
    var verbatim = (try C.fromExpression(gpa, bare)).?;
    defer verbatim.deinit(gpa);
    try expectRow(verbatim, &.{.{ 1, 1 }}, &.{.{ 2, 1 }}, &.{});
    try std.testing.expect(try C.fromExpression(gpa, .non_quadratic) == null);
}

test "statement signs: c <== a*b negates A and C, a*b === c does not" {
    var q = try E.mul(gpa, x, y);
    defer q.deinit(gpa);
    var assigned = try statement(z, q);
    defer assigned.deinit(gpa);
    try expectRow(assigned, &.{ .{ 0, 0 }, .{ 1, neg(1) } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, neg(1) } });
    try C.fix(gpa, &assigned);
    try expectRow(assigned, &.{.{ 1, neg(1) }}, &.{.{ 2, 1 }}, &.{.{ 3, neg(1) }});
    var equated = try statement(q, z);
    defer equated.deinit(gpa);
    try expectRow(equated, &.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{ .{ 0, 0 }, .{ 3, 1 } });
}

test "statement signs: linear equalities and constant assignments" {
    var equality = try statement(x, y);
    defer equality.deinit(gpa);
    try expectRow(equality, &.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{ .{ 0, 0 }, .{ 1, neg(1) }, .{ 2, 1 } });
    try std.testing.expect(!equality.isEquality());
    try C.fix(gpa, &equality);
    try expectRow(equality, &.{}, &.{}, &.{ .{ 1, neg(1) }, .{ 2, 1 } });
    try std.testing.expect(equality.isEquality());
    var assigned = try statement(z, number(3));
    defer assigned.deinit(gpa);
    try expectRow(assigned, &.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{ .{ 0, 3 }, .{ 3, neg(1) } });
    try C.fix(gpa, &assigned);
    try std.testing.expect(assigned.isConstantEquality());
    var trivial = try statement(x, x);
    defer trivial.deinit(gpa);
    try expectRow(trivial, &.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{ .{ 0, 0 }, .{ 1, 0 } });
    try C.fix(gpa, &trivial);
    try std.testing.expect(trivial.isEmpty());
}

test "fix removes zeros and clears both factors when either becomes empty" {
    var zero_a = try row(&.{.{ 0, 0 }}, &.{.{ 1, 1 }}, &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 5 } });
    defer zero_a.deinit(gpa);
    try C.fix(gpa, &zero_a);
    try expectRow(zero_a, &.{}, &.{}, &.{.{ 2, 5 }});
    var zero_b = try row(&.{ .{ 0, 0 }, .{ 1, 3 } }, &.{ .{ 2, 0 }, .{ 0, 0 } }, &.{.{ 3, 1 }});
    defer zero_b.deinit(gpa);
    try C.fix(gpa, &zero_b);
    try expectRow(zero_b, &.{}, &.{}, &.{.{ 3, 1 }});
    var kept = try row(&.{ .{ 0, 0 }, .{ 1, 1 } }, &.{ .{ 0, 0 }, .{ 2, 1 } }, &.{.{ 3, 1 }});
    defer kept.deinit(gpa);
    try C.fix(gpa, &kept);
    try expectRow(kept, &.{.{ 1, 1 }}, &.{.{ 2, 1 }}, &.{.{ 3, 1 }});
    var affine = try row(&.{ .{ 0, 2 }, .{ 1, 1 } }, &.{.{ 2, 1 }}, &.{});
    defer affine.deinit(gpa);
    try C.fix(gpa, &affine);
    try expectRow(affine, &.{ .{ 0, 2 }, .{ 1, 1 } }, &.{.{ 2, 1 }}, &.{});
}

test "fix folds a constant-only factor into C, checking A before B" {
    var a_constant = try row(&.{.{ 0, 2 }}, &.{ .{ 0, 5 }, .{ 1, 1 } }, &.{.{ 2, 1 }});
    defer a_constant.deinit(gpa);
    try C.fix(gpa, &a_constant);
    try expectRow(a_constant, &.{}, &.{}, &.{ .{ 2, 1 }, .{ 0, neg(10) }, .{ 1, neg(2) } });
    var b_constant = try row(&.{ .{ 1, 1 }, .{ 0, 0 } }, &.{.{ 0, 3 }}, &.{ .{ 0, 0 }, .{ 2, 1 } });
    defer b_constant.deinit(gpa);
    try C.fix(gpa, &b_constant);
    try expectRow(b_constant, &.{}, &.{}, &.{ .{ 2, 1 }, .{ 1, neg(3) } });
    var both = try row(&.{.{ 0, 2 }}, &.{.{ 0, 3 }}, &.{.{ 0, 7 }});
    defer both.deinit(gpa);
    try C.fix(gpa, &both);
    try expectRow(both, &.{}, &.{}, &.{.{ 0, 1 }});
    var cancelled = try row(&.{.{ 0, 1 }}, &.{.{ 1, 1 }}, &.{.{ 1, 1 }});
    defer cancelled.deinit(gpa);
    try C.fix(gpa, &cancelled);
    try std.testing.expect(cancelled.isEmpty());
}

test "constraint substitution is raw and materializes constant entries in every factor" {
    var linear_row = try row(&.{}, &.{}, &.{ .{ 1, 1 }, .{ 2, 1 }, .{ 0, 4 } });
    defer linear_row.deinit(gpa);
    var to = try linear(&.{ .{ 2, 2 }, .{ 0, 3 } });
    defer to.deinit(gpa);
    var substitution = (try lane.Substitution.init(gpa, sig(1), to)).?;
    defer substitution.deinit(gpa);
    try C.substitute(gpa, &linear_row, substitution);
    try expectRow(linear_row, &.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{ .{ 2, 3 }, .{ 0, 7 } });
    try std.testing.expect(!linear_row.isLinear());
    try C.fix(gpa, &linear_row);
    try expectRow(linear_row, &.{}, &.{}, &.{ .{ 2, 3 }, .{ 0, 7 } });
    var cancel = try row(&.{.{ 1, 1 }}, &.{.{ 3, 1 }}, &.{ .{ 2, neg(2) }, .{ 1, 1 } });
    defer cancel.deinit(gpa);
    try C.substitute(gpa, &cancel, substitution);
    try expectRow(cancel, &.{ .{ 0, 3 }, .{ 2, 2 } }, &.{ .{ 3, 1 }, .{ 0, 0 } }, &.{ .{ 2, 0 }, .{ 0, 3 } });
}

test "expression substitution cleans zero entries even without a match" {
    var untouched = try linear(&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 5 } });
    defer untouched.deinit(gpa);
    var to_number = (try lane.Substitution.init(gpa, sig(3), number(1))).?;
    defer to_number.deinit(gpa);
    try E.substitute(gpa, &untouched, to_number);
    try expectLinear(untouched, &.{.{ 2, 5 }});
    var to_signal = (try lane.Substitution.init(gpa, sig(1), y)).?;
    defer to_signal.deinit(gpa);
    var signal = x;
    try E.substitute(gpa, &signal, to_signal);
    defer signal.deinit(gpa);
    try expectLinear(signal, &.{.{ 2, 1 }});
    var other = z;
    try E.substitute(gpa, &other, to_signal);
    try std.testing.expectEqual(z, other);
    var q = try E.mul(gpa, x, y);
    defer q.deinit(gpa);
    var to_seven = (try lane.Substitution.init(gpa, sig(1), number(7))).?;
    defer to_seven.deinit(gpa);
    try E.substitute(gpa, &q, to_seven);
    try expectQuadratic(q, &.{.{ 0, 7 }}, &.{.{ 2, 1 }}, &.{});
    var known = number(4);
    try E.substitute(gpa, &known, to_seven);
    try std.testing.expectEqual(number(4), known);
}

test "substitution construction, composition and conversion" {
    var mentions = try linear(&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 1 } });
    defer mentions.deinit(gpa);
    try std.testing.expect(try lane.Substitution.init(gpa, sig(1), mentions) == null);
    var q = try E.mul(gpa, x, y);
    defer q.deinit(gpa);
    try std.testing.expect(try lane.Substitution.init(gpa, sig(3), q) == null);
    try std.testing.expect(try lane.Substitution.init(gpa, sig(3), .non_quadratic) == null);
    var known = (try lane.Substitution.init(gpa, sig(3), number(5))).?;
    defer known.deinit(gpa);
    try expectMap(known.to, &.{.{ 0, 5 }});
    var renamed = (try lane.Substitution.init(gpa, sig(3), y)).?;
    defer renamed.deinit(gpa);
    try expectMap(renamed.to, &.{.{ 2, 1 }});

    var difference = try linear(&.{ .{ 2, 1 }, .{ 3, neg(1) } });
    defer difference.deinit(gpa);
    var composed = (try lane.Substitution.init(gpa, sig(1), difference)).?;
    defer composed.deinit(gpa);
    try composed.compose(gpa, renamed);
    try expectMap(composed.to, &.{ .{ 2, 0 }, .{ 0, 0 } });
    try composed.pruneZeroes(gpa);
    try expectMap(composed.to, &.{});

    var affine = try linear(&.{ .{ 2, 2 }, .{ 0, 3 } });
    defer affine.deinit(gpa);
    var solved = (try lane.Substitution.init(gpa, sig(1), affine)).?;
    defer solved.deinit(gpa);
    var as_row = try C.fromSubstitution(gpa, solved);
    defer as_row.deinit(gpa);
    try expectRow(as_row, &.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{ .{ 2, neg(2) }, .{ 0, neg(3) }, .{ 1, 1 } });
    var as_expression = try solved.toExpression(gpa);
    defer as_expression.deinit(gpa);
    try expectLinear(as_expression, &.{ .{ 0, 3 }, .{ 1, neg(1) }, .{ 2, 2 } });
}

test "map reclassification into expression states" {
    var lone_constant = try E.fromMap(gpa, try mapOf(&.{.{ 0, 1 }}));
    defer lone_constant.deinit(gpa);
    try std.testing.expectEqual(number(1), lone_constant);
    var lone_signal = try E.fromMap(gpa, try mapOf(&.{.{ 2, 1 }}));
    defer lone_signal.deinit(gpa);
    try std.testing.expectEqual(y, lone_signal);
    var scaled = try E.fromMap(gpa, try mapOf(&.{.{ 2, 3 }}));
    defer scaled.deinit(gpa);
    try expectLinear(scaled, &.{ .{ 2, 3 }, .{ 0, 0 } });
    var empty = try E.fromMap(gpa, .empty);
    defer empty.deinit(gpa);
    try expectLinear(empty, &.{.{ 0, 0 }});
    var pair = try E.fromMap(gpa, try mapOf(&.{ .{ 2, 1 }, .{ 0, 1 } }));
    defer pair.deinit(gpa);
    try expectLinear(pair, &.{ .{ 2, 1 }, .{ 0, 1 } });
}

test "clearing a signal from a linear constraint" {
    var plain = try row(&.{}, &.{}, &.{ .{ 1, 1 }, .{ 2, 1 }, .{ 0, 3 } });
    defer plain.deinit(gpa);
    var solved = try C.clearSignal(gpa, plain, sig(1));
    defer solved.deinit(gpa);
    try std.testing.expectEqual(sig(1), solved.from);
    try expectMap(solved.to, &.{ .{ 2, neg(1) }, .{ 0, neg(3) } });
    var scaled = try row(&.{}, &.{}, &.{ .{ 1, 2 }, .{ 2, 4 } });
    defer scaled.deinit(gpa);
    var normalized = try C.clearSignal(gpa, scaled, sig(1));
    defer normalized.deinit(gpa);
    try expectMap(normalized.to, &.{.{ 2, neg(2) }});
    var raw = try C.clearSignalNotNormalized(gpa, scaled, sig(1));
    defer raw.substitution.deinit(gpa);
    try std.testing.expectEqual(neg(2), raw.coefficient);
    try expectMap(raw.substitution.to, &.{ .{ 2, 4 }, .{ 0, 0 } });
    var zero = try row(&.{}, &.{}, &.{ .{ 1, 0 }, .{ 2, 1 } });
    defer zero.deinit(gpa);
    try std.testing.expectError(error.InvalidCircuit, C.clearSignal(gpa, zero, sig(1)));
    try std.testing.expectError(error.InvalidCircuit, C.clearSignal(gpa, zero, sig(3)));
    var nonlinear = try row(&.{.{ 0, 0 }}, &.{}, &.{.{ 1, 1 }});
    defer nonlinear.deinit(gpa);
    try std.testing.expectError(error.InvalidCircuit, C.clearSignal(gpa, nonlinear, sig(1)));
}

test "row classification predicates follow the reference, quirks included" {
    const Case = struct { c: []const Entry, equality: bool, constant_equality: bool };
    const cases = [_]Case{
        .{ .c = &.{ .{ 1, 1 }, .{ 2, neg(1) } }, .equality = true, .constant_equality = false },
        .{ .c = &.{ .{ 1, 3 }, .{ 2, neg(3) } }, .equality = true, .constant_equality = false },
        .{ .c = &.{ .{ 1, 1 }, .{ 2, neg(2) } }, .equality = false, .constant_equality = false },
        .{ .c = &.{ .{ 1, 0 }, .{ 2, 0 } }, .equality = true, .constant_equality = false },
        .{ .c = &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, neg(1) } }, .equality = false, .constant_equality = false },
        .{ .c = &.{.{ 1, 5 }}, .equality = false, .constant_equality = true },
        .{ .c = &.{ .{ 1, 1 }, .{ 0, 3 } }, .equality = false, .constant_equality = true },
        .{ .c = &.{.{ 0, 3 }}, .equality = false, .constant_equality = false },
    };
    for (cases) |case| {
        var linear_row = try row(&.{}, &.{}, case.c);
        defer linear_row.deinit(gpa);
        try std.testing.expectEqual(case.equality, linear_row.isEquality());
        try std.testing.expectEqual(case.constant_equality, linear_row.isConstantEquality());
    }
    var nonlinear = try row(&.{.{ 0, 0 }}, &.{.{ 0, 0 }}, &.{.{ 1, 5 }});
    defer nonlinear.deinit(gpa);
    try std.testing.expect(!nonlinear.isConstantEquality());
    var c_only = try row(&.{}, &.{}, &.{.{ 0, 1 }});
    defer c_only.deinit(gpa);
    try std.testing.expect(!c_only.hasConstantCoefficient());
    var b_constant = try row(&.{.{ 1, 1 }}, &.{.{ 0, 1 }}, &.{});
    defer b_constant.deinit(gpa);
    try std.testing.expect(b_constant.hasConstantCoefficient());
}

fn view(terms: []const api.Term) api.LinearCombination {
    return .{ .terms = terms };
}

fn term(index: u32, value: u256) api.Term {
    return .{ .signal = sig(index), .coefficient = E.element(value) };
}

test "boundary combine reads empty A and B as linear and rejects non-quadratic results" {
    const empty = view(&.{});
    const left = [_]api.Term{ term(0, 0), term(1, 1) };
    const right = [_]api.Term{ term(0, 2), term(2, 1) };
    var sum = try lane.combine(gpa, .add, .{ .a = empty, .b = empty, .c = view(&left) }, .{ .a = empty, .b = empty, .c = view(&right) });
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 0), sum.value.a.terms.len);
    try expectMap(try lane.mapFrom(sum.arena.allocator(), sum.value.c), &.{ .{ 0, 2 }, .{ 1, 1 }, .{ 2, 1 } });
    var product = try lane.combine(gpa, .mul, .{ .a = empty, .b = empty, .c = view(&left) }, .{ .a = empty, .b = empty, .c = view(&right) });
    defer product.deinit();
    try std.testing.expectEqualSlices(api.Term, &left, product.value.a.terms);
    try std.testing.expectEqualSlices(api.Term, &right, product.value.b.terms);
    try std.testing.expectEqualSlices(api.Term, &.{term(0, 0)}, product.value.c.terms);
    try std.testing.expectError(error.UnsupportedFeature, lane.combine(gpa, .mul, product.value, .{ .a = empty, .b = empty, .c = view(&left) }));
    try std.testing.expectError(error.UnsupportedFeature, lane.combine(gpa, .negate, product.value, product.value));
    const duplicate = [_]api.Term{ term(1, 1), term(1, 2) };
    try std.testing.expectError(error.InvalidCircuit, lane.combine(gpa, .add, .{ .a = empty, .b = empty, .c = view(&duplicate) }, product.value));
    var noncanonical = [_]api.Term{term(1, 1)};
    std.mem.writeInt(u256, &noncanonical[0].coefficient.little_endian, api.field_modulus, .little);
    try std.testing.expectError(error.NonCanonical, lane.combine(gpa, .add, .{ .a = empty, .b = empty, .c = view(&noncanonical) }, product.value));
}

test "boundary constrain and fixConstraint keep spans and the reference cleanup" {
    const span: api.Span = .{ .source = @fromBackingInt(0), .start = 2, .end = 9 };
    const a = [_]api.Term{ term(0, 0), term(1, 1) };
    const b = [_]api.Term{ term(0, 0), term(2, 1) };
    const c = [_]api.Term{ term(0, 0), term(3, 1) };
    var converted = try lane.constrain(gpa, .{ .a = view(&a), .b = view(&b), .c = view(&c) }, span);
    defer converted.deinit();
    try std.testing.expectEqual(span, converted.value.span.?);
    try std.testing.expectEqualSlices(api.Term, &.{ term(0, 0), term(3, neg(1)) }, converted.value.c.terms);
    var fixed = try lane.fixConstraint(gpa, converted.value);
    defer fixed.deinit();
    try std.testing.expectEqual(span, fixed.value.span.?);
    try std.testing.expectEqualSlices(api.Term, &.{term(1, 1)}, fixed.value.a.terms);
    try std.testing.expectEqualSlices(api.Term, &.{term(2, 1)}, fixed.value.b.terms);
    try std.testing.expectEqualSlices(api.Term, &.{term(3, neg(1))}, fixed.value.c.terms);
    const folded_a = [_]api.Term{term(0, 2)};
    var folded = try lane.fixConstraint(gpa, .{ .a = view(&folded_a), .b = view(&b), .c = view(&c) });
    defer folded.deinit();
    try std.testing.expectEqual(@as(usize, 0), folded.value.a.terms.len + folded.value.b.terms.len);
    try std.testing.expectEqualSlices(api.Term, &.{ term(3, 1), term(2, neg(2)) }, folded.value.c.terms);
}

// Independent model of the reference state table plus direct field evaluation. Every algebra result must
// have the modeled state, evaluate to the directly computed value, and keep that value through constraint
// conversion (`A*B - C`) and `fix`.
const Kind = enum { number, signal, linear, quadratic, non_quadratic };

fn modelAdd(l: Kind, r: Kind) Kind {
    if (l == .non_quadratic or r == .non_quadratic or (l == .quadratic and r == .quadratic)) return .non_quadratic;
    if (l == .quadratic or r == .quadratic) return .quadratic;
    if (l == .number and r == .number) return .number;
    return .linear;
}

fn modelMul(l: Kind, r: Kind) Kind {
    if (l == .non_quadratic or r == .non_quadratic) return .non_quadratic;
    if (l == .number and r == .number) return .number;
    if (l == .number or r == .number) {
        const other = if (l == .number) r else l;
        return if (other == .signal) .linear else other;
    }
    if (l == .quadratic or r == .quadratic) return .non_quadratic;
    return .quadratic;
}

const Sample = struct { expression: Expression, value: u256, kind: Kind };

const width = 5;

fn evaluate(map: Map, witness: [width]u256) !u256 {
    var sum: u256 = 0;
    for (map.keys(), map.values()) |signal, coefficient| sum = bn128.add(sum, try bn128.mul(coefficient, witness[signal.index()]));
    return sum;
}

fn evaluateExpression(value: Expression, witness: [width]u256) !u256 {
    return switch (value) {
        .number => |n| n,
        .signal => |s| witness[s.index()],
        .linear => |map| evaluate(map, witness),
        .quadratic => |q| bn128.add(try bn128.mul(try evaluate(q.a, witness), try evaluate(q.b, witness)), try evaluate(q.c, witness)),
        .non_quadratic => unreachable,
    };
}

fn evaluateRow(value: lane.Constraint, witness: [width]u256) !u256 {
    return bn128.sub(try bn128.mul(try evaluate(value.a, witness), try evaluate(value.b, witness)), try evaluate(value.c, witness));
}

fn randomField(random: std.Random) u256 {
    return switch (random.uintLessThan(u8, 4)) {
        0 => random.uintLessThan(u256, 4),
        1 => bn128.modulus - 1 - random.uintLessThan(u256, 3),
        else => random.uintLessThan(u256, bn128.modulus),
    };
}

fn generate(random: std.Random, witness: [width]u256, depth: u8) !Sample {
    if (depth == 0 or random.uintLessThan(u8, 4) == 0) {
        if (random.boolean()) {
            const n = randomField(random);
            return .{ .expression = number(n), .value = n, .kind = .number };
        }
        const s = 1 + random.uintLessThan(u32, width - 1);
        return .{ .expression = .{ .signal = sig(s) }, .value = witness[s], .kind = .signal };
    }
    var left = try generate(random, witness, depth - 1);
    defer left.expression.deinit(gpa);
    switch (random.uintLessThan(u8, 6)) {
        0, 1, 2 => {
            var right = try generate(random, witness, depth - 1);
            defer right.expression.deinit(gpa);
            return switch (random.uintLessThan(u8, 3)) {
                0 => .{ .expression = try E.add(gpa, left.expression, right.expression), .value = bn128.add(left.value, right.value), .kind = modelAdd(left.kind, right.kind) },
                1 => .{ .expression = try E.sub(gpa, left.expression, right.expression), .value = bn128.sub(left.value, right.value), .kind = modelAdd(left.kind, modelMul(.number, right.kind)) },
                else => .{ .expression = try E.mul(gpa, left.expression, right.expression), .value = try bn128.mul(left.value, right.value), .kind = modelMul(left.kind, right.kind) },
            };
        },
        3 => {
            const divisor = 1 + random.uintLessThan(u256, bn128.modulus - 1);
            const kind: Kind = if (left.kind == .signal) .linear else left.kind;
            return .{ .expression = try E.div(gpa, left.expression, number(divisor)), .value = try bn128.div(left.value, divisor), .kind = kind };
        },
        4 => return .{ .expression = try E.negate(gpa, left.expression), .value = bn128.neg(left.value), .kind = modelMul(left.kind, .number) },
        else => {
            const kind: Kind = switch (left.kind) {
                .number => .number,
                .signal, .linear => .quadratic,
                .quadratic, .non_quadratic => .non_quadratic,
            };
            return .{ .expression = try E.pow(gpa, left.expression, number(2)), .value = try bn128.mul(left.value, left.value), .kind = kind };
        },
    }
}

test "seeded random expressions agree with the state model and direct evaluation" {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var checked: usize = 0;
    for (0..3000) |_| {
        var witness: [width]u256 = undefined;
        witness[0] = 1;
        for (witness[1..]) |*value| value.* = randomField(random);
        var sample = try generate(random, witness, 4);
        defer sample.expression.deinit(gpa);
        try std.testing.expectEqual(@backingInt(sample.kind), @backingInt(std.meta.activeTag(sample.expression)));
        if (sample.kind == .non_quadratic) continue;
        checked += 1;
        try std.testing.expectEqual(sample.value, try evaluateExpression(sample.expression, witness));
        var converted = (try C.fromExpression(gpa, sample.expression)).?;
        defer converted.deinit(gpa);
        try std.testing.expectEqual(sample.value, try evaluateRow(converted, witness));
        try C.fix(gpa, &converted);
        try std.testing.expectEqual(sample.value, try evaluateRow(converted, witness));
        for ([_]Map{ converted.a, converted.b, converted.c }) |map| {
            for (map.values()) |value| try std.testing.expect(value != 0);
        }
    }
    try std.testing.expect(checked > 1000);
}
