//! B23: the witness-plan interpreter. Runs a validated `api.witness.Plan` over original signal storage
//! as the Circom v2.2.3 generated witness code does: main once its inputs are set, every other instance
//! when its creation or input counter triggers it, functions through `call`/`return`. Arithmetic uses
//! `field`'s language operations. Faults carry locations and signal IDs, never runtime values.
const std = @import("std");
const api = @import("api");
const witness_plan = @import("witness_plan");
const machine = @import("machine.zig");

const ir = api.witness;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Resource bounds; exceeding one fails with `CapacityExceeded` and the matching `Reason`.
pub const Limits = struct {
    /// Executed instructions plus loop-condition tests.
    max_steps: u64 = 1 << 32,
    /// Live frames: running components and active function calls.
    max_depth: u32 = 1 << 16,
    /// Bytes of signal storage, component state, frames, registers, locals and control stacks.
    max_memory: usize = 1 << 31,
};

pub const Options = struct {
    limits: Limits = .{},
    /// Off, signals behave as in the reference's `--wasm` runtime: a read before any store gives zero, a
    /// second store overwrites and a signal never assigned stays zero. On, they fail as
    /// `uninitialized_signal`, `signal_reassigned` and `signal_unassigned`.
    strict: bool = false,
    /// Receives `log` output in the reference's format; null discards it. Logged values are runtime data.
    log: ?*std.Io.Writer = null,
};

pub const Reason = enum {
    /// `rejection` holds the validator's first failure.
    invalid_plan,
    input_out_of_range,
    /// The signal is not one of the plan's `input_signals`.
    input_not_main_input,
    input_duplicate,
    input_missing,
    input_noncanonical,
    uninitialized_signal,
    uninitialized_register,
    uninitialized_local,
    signal_reassigned,
    /// A signal no instruction assigned by the end of the run.
    signal_unassigned,
    index_out_of_range,
    component_not_created,
    component_recreated,
    component_rerun,
    /// A store disagrees with the child's input counter (the reference's sanity-check asserts).
    input_counter,
    assert_failed,
    constraint_failed,
    division_by_zero,
    missing_return,
    step_limit,
    depth_limit,
    memory_limit,
    log_failed,
};

/// Where execution stopped. Unset fields do not apply.
pub const Fault = struct {
    reason: Reason,
    span: ?api.Span = null,
    instance: ?api.InstanceId = null,
    function: ?ir.FunctionId = null,
    block: ?ir.BlockId = null,
    instruction: ?u32 = null,
    signal: ?api.SignalId = null,
    rejection: ?ir.Rejection = null,
};

/// `executeWith` under default options.
pub fn execute(allocator: std.mem.Allocator, plan: api.witness.Plan, inputs: []const api.SignalValue) api.Failure!api.Owned([]const api.FieldElement) {
    return executeWith(allocator, plan, inputs, .{}, null);
}

/// Validates `plan`, sets `inputs` and runs it. The result is indexed by original signal ID, constant one
/// at zero, and every signal is assigned when `options.strict` is set. Failures are `InvalidCircuit` (plan, input or runtime check),
/// `DivisionByZero` or `CapacityExceeded`; `fault` receives the first one.
pub fn executeWith(allocator: std.mem.Allocator, plan: api.witness.Plan, inputs: []const api.SignalValue, options: Options, fault: ?*Fault) api.Failure!api.Owned([]const api.FieldElement) {
    var rejection: ir.Rejection = undefined;
    witness_plan.validate(allocator, plan, &rejection) catch |err| {
        if (err == error.InvalidCircuit) if (fault) |out| {
            out.* = .{ .reason = .invalid_plan, .rejection = rejection };
        };
        return err;
    };
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    var state = try machine.Machine.init(scratch_state.allocator(), plan, options, fault);
    try setInputs(&state, inputs);
    try state.run();
    if (options.strict) for (state.assigned, 0..) |assigned, index| {
        if (!assigned) return failWith(fault, .signal_unassigned, try api.SignalId.fromIndex(index));
    };
    var owned = try api.Owned([]const api.FieldElement).init(allocator);
    errdefer owned.deinit();
    owned.value = try owned.arena.allocator().dupe(api.FieldElement, state.signals);
    return owned;
}

fn failWith(fault: ?*Fault, reason: Reason, signal: ?api.SignalId) api.Failure {
    if (fault) |out| out.* = .{ .reason = reason, .signal = signal };
    return error.InvalidCircuit;
}

fn setInputs(state: *machine.Machine, inputs: []const api.SignalValue) api.Failure!void {
    const plan = state.plan;
    const fault = state.fault;
    for (inputs) |input| {
        const id = input.signal.index();
        if (id >= plan.signal_count) return failWith(fault, .input_out_of_range, null);
        if (std.mem.indexOfScalar(api.SignalId, plan.input_signals, input.signal) == null) return failWith(fault, .input_not_main_input, input.signal);
        if (state.assigned[id]) return failWith(fault, .input_duplicate, input.signal);
        _ = api.FieldElement.fromCanonical(input.value.little_endian) catch return failWith(fault, .input_noncanonical, input.signal);
        state.signals[id] = input.value;
        state.assigned[id] = true;
    }
    for (plan.input_signals) |signal| {
        if (!state.assigned[signal.index()]) return failWith(fault, .input_missing, signal);
    }
}

/// Final-wire witness vector: entry `w` is the value of original signal `wire_signals[w]`, as
/// `witness_plan.wireSignals` or `numbering.extraction` map it. Wire zero must be constant one.
pub fn wires(allocator: std.mem.Allocator, values: []const api.FieldElement, wire_signals: []const api.SignalId) api.Failure!api.Owned([]const api.FieldElement) {
    if (wire_signals.len == 0 or wire_signals[0].index() != 0) return error.InvalidCircuit;
    var owned = try api.Owned([]const api.FieldElement).init(allocator);
    errdefer owned.deinit();
    const out = try owned.arena.allocator().alloc(api.FieldElement, wire_signals.len);
    for (out, wire_signals) |*value, signal| {
        if (signal.index() >= values.len) return error.InvalidCircuit;
        value.* = values[signal.index()];
    }
    owned.value = out;
    return owned;
}

test {
    _ = machine;
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
