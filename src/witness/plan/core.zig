//! Allocation-free validation of the straight-line core `api.WitnessPlan`.
//! Signal checks scan earlier instructions, so they are quadratic in plan length.
const std = @import("std");
const api = @import("api");

fn unary(op: api.Operator) bool {
    return op == .negate or op == .bit_not or op == .logical_not;
}

fn contains(signals: []const api.SignalId, signal: api.SignalId) bool {
    return std.mem.indexOfScalar(api.SignalId, signals, signal) != null;
}

fn storedBefore(instructions: []const api.WitnessInstruction, signal: api.SignalId) bool {
    for (instructions) |instruction| switch (instruction) {
        .store_signal => |op| if (op.signal == signal) return true,
        else => {},
    };
    return false;
}

const Values = struct {
    defined: u32 = 0,

    /// Values are defined once each, densely and in increasing order, so a use only compares IDs.
    fn define(self: *Values, value: api.ValueId) error{InvalidCircuit}!void {
        if (value.index() != self.defined) return error.InvalidCircuit;
        self.defined += 1;
    }

    fn use(self: Values, value: api.ValueId) error{InvalidCircuit}!void {
        if (value.index() >= self.defined) return error.InvalidCircuit;
    }
};

/// Rejects with `InvalidCircuit`: an empty signal table, inputs that are out of range, constant one
/// or repeated, values not defined densely before use, operator arity mismatches, signal reads before
/// an input or earlier store provides them, and stores to constant one, inputs or a stored signal.
/// Noncanonical constants return `NonCanonical`.
pub fn validate(plan: api.WitnessPlan) api.Failure!void {
    if (plan.signal_count == 0) return error.InvalidCircuit;
    for (plan.input_signals, 0..) |signal, index| {
        if (signal.index() == 0 or signal.index() >= plan.signal_count) return error.InvalidCircuit;
        if (contains(plan.input_signals[0..index], signal)) return error.InvalidCircuit;
    }
    var values: Values = .{};
    for (plan.instructions, 0..) |instruction, index| switch (instruction) {
        .constant => |op| {
            _ = try api.FieldElement.fromCanonical(op.value.little_endian);
            try values.define(op.result);
        },
        .load_signal => |op| {
            if (op.signal.index() >= plan.signal_count) return error.InvalidCircuit;
            if (op.signal.index() != 0 and !contains(plan.input_signals, op.signal) and !storedBefore(plan.instructions[0..index], op.signal))
                return error.InvalidCircuit;
            try values.define(op.result);
        },
        .unary => |op| {
            if (!unary(op.op)) return error.InvalidCircuit;
            try values.use(op.operand);
            try values.define(op.result);
        },
        .binary => |op| {
            if (unary(op.op)) return error.InvalidCircuit;
            try values.use(op.left);
            try values.use(op.right);
            try values.define(op.result);
        },
        .store_signal => |op| {
            if (op.signal.index() == 0 or op.signal.index() >= plan.signal_count) return error.InvalidCircuit;
            if (contains(plan.input_signals, op.signal) or storedBefore(plan.instructions[0..index], op.signal))
                return error.InvalidCircuit;
            try values.use(op.value);
        },
        .assert_value => |value| try values.use(value),
    };
    if (values.defined != plan.value_count) return error.InvalidCircuit;
}
