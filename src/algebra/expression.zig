//! Circom v2.2.3 `ArithmeticExpression` states and substitutions (circom_algebra/src/algebra.rs).
const std = @import("std");
const api = @import("api");
const field = @import("field");

pub const Error = error{ OutOfMemory, NonCanonical, DivisionByZero, InvalidCircuit };

/// The reference's `C::default()` key; signal zero is constant one.
pub const constant: api.SignalId = @fromBackingInt(0);
/// The reference's `BigInt::from(-1)`, as a canonical residue of the active prime.
pub fn minusOne() u256 {
    return api.modulus() - 1;
}

/// Coefficient map. Entry order is insertion order and carries no reference meaning.
pub const Map = std.array_hash_map.Custom(api.SignalId, u256, SignalContext, false);

/// Fibonacci hashing of the signal index, far cheaper than Wyhash in Debug; entry order never depends on it.
pub const SignalContext = struct {
    pub fn hash(_: SignalContext, key: api.SignalId) u32 {
        return @truncate((@as(u64, @backingInt(key)) *% 0x9E3779B97F4A7C15) >> 32);
    }

    pub fn eql(_: SignalContext, a: api.SignalId, b: api.SignalId, _: usize) bool {
        return a == b;
    }
};

pub const Quadratic = struct {
    a: Map,
    b: Map,
    c: Map,

    pub fn deinit(self: *Quadratic, gpa: std.mem.Allocator) void {
        self.a.deinit(gpa);
        self.b.deinit(gpa);
        self.c.deinit(gpa);
        self.* = undefined;
    }
};

/// Every state owns its maps; operations borrow their operands and return a fresh state.
pub const Expression = union(enum) {
    number: u256,
    signal: api.SignalId,
    linear: Map,
    quadratic: Quadratic,
    non_quadratic,

    pub fn deinit(self: *Expression, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .linear => |*map| map.deinit(gpa),
            .quadratic => |*q| q.deinit(gpa),
            .number, .signal, .non_quadratic => {},
        }
        self.* = undefined;
    }

    pub fn clone(self: Expression, gpa: std.mem.Allocator) Error!Expression {
        return switch (self) {
            .linear => |map| .{ .linear = try map.clone(gpa) },
            .quadratic => |q| .{ .quadratic = try cloneQuadratic(gpa, q, 1, 1) },
            .number, .signal, .non_quadratic => self,
        };
    }
};

// Map primitives. Every reference map starts with an explicit zero constant entry.

pub fn initialized(gpa: std.mem.Allocator) Error!Map {
    var map: Map = .empty;
    try map.put(gpa, constant, 0);
    return map;
}

/// A copy of `map` allocated at exactly its size, for a map kept at rest; its next insertion regrows it.
pub fn cloneExact(gpa: std.mem.Allocator, map: Map) error{OutOfMemory}!Map {
    var copy: Map = .empty;
    if (map.count() == 0) return copy;
    try copy.entries.setCapacity(gpa, map.count());
    copy.entries.len = map.count();
    @memcpy(copy.keys(), map.keys());
    @memcpy(copy.values(), map.values());
    try copy.reIndex(gpa);
    return copy;
}

pub fn ensureConstant(gpa: std.mem.Allocator, map: *Map) Error!void {
    _ = try map.getOrPutValue(gpa, constant, 0);
}

/// Adds into an existing entry or inserts a new one; cancellation keeps the zero entry.
pub fn addTerm(gpa: std.mem.Allocator, map: *Map, signal: api.SignalId, coefficient: u256) Error!void {
    const entry = try map.getOrPutValue(gpa, signal, 0);
    entry.value_ptr.* = field.add(entry.value_ptr.*, coefficient);
}

/// Adds `source` entry by entry into `target`.
pub fn addInto(gpa: std.mem.Allocator, source: Map, target: *Map) Error!void {
    for (source.keys(), source.values()) |signal, coefficient| try addTerm(gpa, target, signal, coefficient);
}

/// Scales every entry, zero entries included; a non-canonical factor fails only for a non-empty map.
pub fn scale(map: *Map, factor: u256) Error!void {
    if (map.count() == 0) return;
    const prepared = try field.prepare(factor);
    for (map.values()) |*value| value.* = try field.mulPrepared(value.*, prepared);
}

/// Multiplies by the inverse; a zero divisor fails even for an all-zero map.
pub fn divide(map: *Map, divisor: u256) Error!void {
    try scale(map, try field.div(1, divisor));
}

/// `remove_zero_value_coefficients`: drops every zero entry, the constant one included, in place.
pub fn removeZeroes(gpa: std.mem.Allocator, map: *Map) Error!void {
    const keys = map.keys();
    const values = map.values();
    var kept: usize = 0;
    for (keys, values) |signal, coefficient| {
        if (coefficient == 0) continue;
        keys[kept] = signal;
        values[kept] = coefficient;
        kept += 1;
    }
    if (kept == keys.len) return;
    map.entries.shrinkRetainingCapacity(kept);
    if (map.index_header != null) try map.reIndex(gpa);
}

fn single(gpa: std.mem.Allocator, signal: api.SignalId, coefficient: u256) Error!Map {
    var map = try initialized(gpa);
    errdefer map.deinit(gpa);
    try addTerm(gpa, &map, signal, coefficient);
    return map;
}

fn scaledClone(gpa: std.mem.Allocator, map: Map, factor: u256) Error!Map {
    var copy = try map.clone(gpa);
    errdefer copy.deinit(gpa);
    try scale(&copy, factor);
    return copy;
}

/// Copies `a*b+c`, scaling `a` and `c` only; `b` is never rescaled by a constant factor.
fn cloneQuadratic(gpa: std.mem.Allocator, q: Quadratic, a_factor: u256, c_factor: u256) Error!Quadratic {
    var a = try scaledClone(gpa, q.a, a_factor);
    errdefer a.deinit(gpa);
    var b = try q.b.clone(gpa);
    errdefer b.deinit(gpa);
    const c = try scaledClone(gpa, q.c, c_factor);
    return .{ .a = a, .b = b, .c = c };
}

fn withC(gpa: std.mem.Allocator, q: Quadratic, c: Map, comptime take: bool) Error!Expression {
    var owned_c = c;
    errdefer owned_c.deinit(gpa);
    if (take) return .{ .quadratic = .{ .a = q.a, .b = q.b, .c = owned_c } };
    var a = try q.a.clone(gpa);
    errdefer a.deinit(gpa);
    const b = try q.b.clone(gpa);
    return .{ .quadratic = .{ .a = a, .b = b, .c = owned_c } };
}

/// Frees a taken quadratic's A and B.
fn dropFactors(gpa: std.mem.Allocator, q: Quadratic) void {
    var a = q.a;
    a.deinit(gpa);
    var b = q.b;
    b.deinit(gpa);
}

/// `map` itself when taken, else a copy.
fn copied(gpa: std.mem.Allocator, map: Map, comptime take: bool) Error!Map {
    return if (take) map else map.clone(gpa);
}

// Arithmetic. Symmetric reference match arms are handled once with the operands ordered by state.

fn rank(e: Expression) u3 {
    return switch (e) {
        .number => 0,
        .signal => 1,
        .linear => 2,
        .quadratic => 3,
        .non_quadratic => 4,
    };
}

pub fn add(gpa: std.mem.Allocator, left: Expression, right: Expression) Error!Expression {
    return combine(gpa, left, right, false);
}

/// `add`, taking ownership of `right` when `take`: its maps become the result's where `add` copies them.
fn combine(gpa: std.mem.Allocator, left: Expression, right: Expression, comptime take: bool) Error!Expression {
    // What of `right` is still owned here; a map moved into the result leaves it.
    var spent = right;
    defer if (take) spent.deinit(gpa);
    if (left == .linear and right == .linear) {
        var map = try copied(gpa, right.linear, take);
        if (take) spent = .non_quadratic;
        errdefer map.deinit(gpa);
        try addInto(gpa, left.linear, &map);
        return .{ .linear = map };
    }
    if (left == .signal and right == .signal) {
        var map = try single(gpa, left.signal, 1);
        errdefer map.deinit(gpa);
        try addTerm(gpa, &map, right.signal, 1);
        return .{ .linear = map };
    }
    if (take and rank(left) <= rank(right)) return combineOrdered(gpa, left, right, &spent, true);
    const low, const high = if (rank(left) <= rank(right)) .{ left, right } else .{ right, left };
    return combineOrdered(gpa, low, high, &spent, false);
}

/// `combine` with the operands ordered by state; `take` moves `high`'s maps out of `spent`.
fn combineOrdered(gpa: std.mem.Allocator, low: Expression, high: Expression, spent: *Expression, comptime take: bool) Error!Expression {
    if (high == .non_quadratic or low == .quadratic) return .non_quadratic;
    if (take) spent.* = .non_quadratic;
    switch (low) {
        .number => |value| switch (high) {
            .number => |other| return .{ .number = field.add(value, other) },
            .signal => |signal| {
                var map = try initialized(gpa);
                errdefer map.deinit(gpa);
                try addTerm(gpa, &map, constant, value);
                try addTerm(gpa, &map, signal, 1);
                return .{ .linear = map };
            },
            .linear => |coefficients| {
                var map = try copied(gpa, coefficients, take);
                errdefer map.deinit(gpa);
                try addTerm(gpa, &map, constant, value);
                return .{ .linear = map };
            },
            .quadratic => |q| {
                var c = try copied(gpa, q.c, take);
                errdefer c.deinit(gpa);
                errdefer if (take) dropFactors(gpa, q);
                try addTerm(gpa, &c, constant, value);
                return withC(gpa, q, c, take);
            },
            .non_quadratic => unreachable,
        },
        .signal => |signal| switch (high) {
            .linear => |coefficients| {
                var map = try copied(gpa, coefficients, take);
                errdefer map.deinit(gpa);
                try addTerm(gpa, &map, signal, 1);
                return .{ .linear = map };
            },
            .quadratic => |q| {
                var c = try copied(gpa, q.c, take);
                errdefer c.deinit(gpa);
                errdefer if (take) dropFactors(gpa, q);
                try addTerm(gpa, &c, signal, 1);
                return withC(gpa, q, c, take);
            },
            else => unreachable,
        },
        .linear => |coefficients| switch (high) {
            .quadratic => |q| {
                var c = try copied(gpa, q.c, take);
                errdefer c.deinit(gpa);
                errdefer if (take) dropFactors(gpa, q);
                try addInto(gpa, coefficients, &c);
                return withC(gpa, q, c, take);
            },
            else => unreachable,
        },
        .quadratic, .non_quadratic => unreachable,
    }
}

/// Signal-by-linear products put the linear factor in A whichever side it came from; signal-by-signal
/// and linear-by-linear products keep the left factor in A.
pub fn mul(gpa: std.mem.Allocator, left: Expression, right: Expression) Error!Expression {
    if (left == .signal and right == .signal) return product(gpa, try single(gpa, left.signal, 1), single(gpa, right.signal, 1));
    if (left == .linear and right == .linear) return product(gpa, try left.linear.clone(gpa), right.linear.clone(gpa));
    const low, const high = if (rank(left) <= rank(right)) .{ left, right } else .{ right, left };
    if (high == .non_quadratic or (high == .quadratic and low != .number)) return .non_quadratic;
    switch (low) {
        .number => |value| switch (high) {
            .number => |other| return .{ .number = try field.mul(value, other) },
            .signal => |signal| return .{ .linear = try single(gpa, signal, value) },
            .linear => |coefficients| return .{ .linear = try scaledClone(gpa, coefficients, value) },
            .quadratic => |q| return .{ .quadratic = try cloneQuadratic(gpa, q, value, value) },
            .non_quadratic => unreachable,
        },
        .signal => |signal| switch (high) {
            .linear => |coefficients| return product(gpa, try coefficients.clone(gpa), single(gpa, signal, 1)),
            else => unreachable,
        },
        .linear, .quadratic, .non_quadratic => unreachable,
    }
}

fn product(gpa: std.mem.Allocator, a: Map, b_result: Error!Map) Error!Expression {
    var owned_a = a;
    errdefer owned_a.deinit(gpa);
    var b = try b_result;
    errdefer b.deinit(gpa);
    const c = try initialized(gpa);
    return .{ .quadratic = .{ .a = owned_a, .b = b, .c = c } };
}

/// `left + (-1)*right`, so the subtrahend is scaled before the addition.
pub fn sub(gpa: std.mem.Allocator, left: Expression, right: Expression) Error!Expression {
    return combine(gpa, left, try mul(gpa, .{ .number = minusOne() }, right), true);
}

pub fn negate(gpa: std.mem.Allocator, value: Expression) Error!Expression {
    return mul(gpa, value, .{ .number = minusOne() });
}

/// Field division; only a known divisor keeps the expression quadratic.
pub fn div(gpa: std.mem.Allocator, left: Expression, right: Expression) Error!Expression {
    if (right != .number) return .non_quadratic;
    const divisor = right.number;
    switch (left) {
        .number => |value| return .{ .number = try field.div(value, divisor) },
        .signal => |signal| {
            var map = try single(gpa, signal, 1);
            errdefer map.deinit(gpa);
            try divide(&map, divisor);
            return .{ .linear = map };
        },
        .linear => |coefficients| {
            var map = try coefficients.clone(gpa);
            errdefer map.deinit(gpa);
            try divide(&map, divisor);
            return .{ .linear = map };
        },
        .quadratic => |q| {
            const inverse = try field.div(1, divisor);
            return .{ .quadratic = try cloneQuadratic(gpa, q, inverse, inverse) };
        },
        .non_quadratic => return .non_quadratic,
    }
}

/// Only known powers and the exact exponent two of a signal or linear base stay quadratic.
pub fn pow(gpa: std.mem.Allocator, left: Expression, right: Expression) Error!Expression {
    if (right != .number) return .non_quadratic;
    return switch (left) {
        .number => |value| .{ .number = try field.pow(value, right.number) },
        .signal, .linear => if (right.number == 2) mul(gpa, left, left) else .non_quadratic,
        .quadratic, .non_quadratic => .non_quadratic,
    };
}

/// Dispatches an infix operator. Language-only operators need two known operands, otherwise the
/// result is non-quadratic without evaluating (an unknown divisor never reports division by zero).
pub fn binary(gpa: std.mem.Allocator, op: api.Operator, left: Expression, right: Expression) api.Failure!Expression {
    return switch (op) {
        .add => add(gpa, left, right),
        .sub => sub(gpa, left, right),
        .mul => mul(gpa, left, right),
        .field_div => div(gpa, left, right),
        .power => pow(gpa, left, right),
        .bit_not, .logical_not, .negate => error.UnsupportedFeature,
        else => if (left == .number and right == .number)
            .{ .number = residue(try field.binary(op, element(left.number), element(right.number))) }
        else
            .non_quadratic,
    };
}

pub fn unary(gpa: std.mem.Allocator, op: api.Operator, value: Expression) api.Failure!Expression {
    return switch (op) {
        .negate => negate(gpa, value),
        .bit_not, .logical_not => if (value == .number)
            .{ .number = residue(try field.unary(op, element(value.number))) }
        else
            .non_quadratic,
        else => error.UnsupportedFeature,
    };
}

pub inline fn element(value: u256) api.FieldElement {
    std.debug.assert(value < api.modulus());
    var bytes: [32]u8 = undefined;
    api.writeLittle(&bytes, value);
    return .{ .little_endian = bytes };
}

pub inline fn residue(value: api.FieldElement) u256 {
    return api.readLittle(&value.little_endian);
}

// Substitutions.

/// `raw_substitution`: materializes the constant entry, then replaces `from` by `to` scaled by its
/// coefficient, `to` with a constant entry; no zero cleanup.
pub fn substituteRaw(gpa: std.mem.Allocator, map: *Map, substitution: Substitution) Error!void {
    try ensureConstant(gpa, map);
    const removed = map.fetchOrderedRemove(substitution.from) orelse return;
    const prepared = try field.prepare(removed.value);
    for (substitution.to.keys(), substitution.to.values()) |signal, coefficient| {
        try addTerm(gpa, map, signal, try field.mulPrepared(coefficient, prepared));
    }
    if (!substitution.to.contains(constant)) try ensureConstant(gpa, map);
}

pub const Substitution = struct {
    from: api.SignalId,
    to: Map,

    /// `Substitution::new`: null for quadratic/non-quadratic targets or a linear target mentioning
    /// `from`, even with a zero coefficient. Number and signal targets get no extra constant entry.
    pub fn init(gpa: std.mem.Allocator, from: api.SignalId, to: Expression) Error!?Substitution {
        var map: Map = .empty;
        errdefer map.deinit(gpa);
        switch (to) {
            .number => |value| try map.put(gpa, constant, value),
            .signal => |signal| try map.put(gpa, signal, 1),
            .linear => |coefficients| {
                if (coefficients.contains(from)) return null;
                map = try coefficients.clone(gpa);
            },
            .quadratic, .non_quadratic => return null,
        }
        return .{ .from = from, .to = map };
    }

    pub fn deinit(self: *Substitution, gpa: std.mem.Allocator) void {
        self.to.deinit(gpa);
        self.* = undefined;
    }

    pub fn clone(self: Substitution, gpa: std.mem.Allocator) Error!Substitution {
        return .{ .from = self.from, .to = try self.to.clone(gpa) };
    }

    /// `Substitution::apply_substitution`: raw, so zero entries survive until `removeZeroes`.
    pub fn compose(self: *Substitution, gpa: std.mem.Allocator, change: Substitution) Error!void {
        try substituteRaw(gpa, &self.to, change);
    }

    pub fn pruneZeroes(self: *Substitution, gpa: std.mem.Allocator) Error!void {
        try removeZeroes(gpa, &self.to);
    }

    /// `map_into_arith_expr`: `to - from` after reclassifying `to`.
    pub fn toExpression(self: Substitution, gpa: std.mem.Allocator) Error!Expression {
        var right = try fromMap(gpa, try self.to.clone(gpa));
        defer right.deinit(gpa);
        return sub(gpa, right, .{ .signal = self.from });
    }
};

/// `apply_substitutions` on an expression. Linear and quadratic maps are always cleaned of zero
/// entries, even when `from` is absent; a matching signal becomes `to` verbatim, without cleanup.
pub fn substitute(gpa: std.mem.Allocator, expression: *Expression, substitution: Substitution) Error!void {
    switch (expression.*) {
        .linear => |*map| {
            try substituteRaw(gpa, map, substitution);
            try removeZeroes(gpa, map);
        },
        .signal => |signal| if (signal == substitution.from) {
            expression.* = .{ .linear = try substitution.to.clone(gpa) };
        },
        .quadratic => |*q| for ([_]*Map{ &q.a, &q.b, &q.c }) |map| {
            try substituteRaw(gpa, map, substitution);
            try removeZeroes(gpa, map);
        },
        .number, .non_quadratic => {},
    }
}

/// `hashmap_into_arith`: takes ownership of `map`. A lone constant is a number, a lone unit
/// coefficient is a signal, anything else is linear with a materialized constant entry.
pub fn fromMap(gpa: std.mem.Allocator, map: Map) Error!Expression {
    var owned = map;
    errdefer owned.deinit(gpa);
    if (owned.count() == 1) {
        const signal = owned.keys()[0];
        const value = owned.values()[0];
        if (signal == constant or value == 1) {
            owned.deinit(gpa);
            return if (signal == constant) .{ .number = value } else .{ .signal = signal };
        }
    }
    try ensureConstant(gpa, &owned);
    return .{ .linear = owned };
}
