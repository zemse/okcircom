//! Witness-plan records modelled on the Circom v2.2.3 witness generator
//! (compiler/src/intermediate_representation): per-template code, per-instance signal layouts and
//! input-counter-triggered subcomponent runs. Every slice is a borrowed view.
const std = @import("std");
const api = @import("root.zig");

fn Index(comptime Tag: type) type {
    return enum(u32) {
        _,

        pub const tag = Tag;

        pub fn fromIndex(value: usize) error{CapacityExceeded}!@This() {
            return @fromBackingInt(@intCast(std.math.cast(u32, value) orelse return error.CapacityExceeded));
        }

        pub fn index(self: @This()) usize {
            return @backingInt(self);
        }
    };
}

/// Body-local temporary; reassignable, scoped to the block that writes it and its nested blocks.
pub const Register = Index(enum { register });
/// Body-local Circom `var`; it has no implicit initial value.
pub const Local = Index(enum { local });
pub const BodyId = Index(enum { body });
/// Block zero of a body is its entry; every other block is the child of exactly one instruction.
pub const BlockId = Index(enum { block });
/// Subcomponent position in a body; an instance binds each slot to one child instance.
pub const Slot = Index(enum { slot });
/// Position in `Plan.functions`.
pub const FunctionId = Index(enum { function });

/// Distinct opcodes for field arithmetic and Circom's integer operations on residues.
/// B03 `field.unary`/`field.binary` define each operator's pinned semantics.
pub const Opcode = enum {
    add,
    sub,
    mul,
    /// `/`: multiplication by the field inverse.
    div,
    pow,
    neg,
    /// `\`: integer quotient of residues.
    int_div,
    mod,
    shl,
    shr,
    bit_and,
    bit_or,
    bit_xor,
    /// `~`, against the mask of the modulus bit length (254 bits for BN128).
    complement,
    eq,
    ne,
    /// Signed: residues above `p / 2` are negative.
    lt,
    le,
    gt,
    ge,
    bool_and,
    bool_or,
    bool_not,

    pub const Domain = enum { field, integer, comparison, logical };

    pub fn operator(self: Opcode) api.Operator {
        return switch (self) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .field_div,
            .pow => .power,
            .neg => .negate,
            .int_div => .integer_div,
            .mod => .remainder,
            .shl => .shift_left,
            .shr => .shift_right,
            .bit_and => .bit_and,
            .bit_or => .bit_or,
            .bit_xor => .bit_xor,
            .complement => .bit_not,
            .eq => .equal,
            .ne => .not_equal,
            .lt => .less,
            .le => .less_equal,
            .gt => .greater,
            .ge => .greater_equal,
            .bool_and => .logical_and,
            .bool_or => .logical_or,
            .bool_not => .logical_not,
        };
    }

    pub fn fromOperator(op: api.Operator) Opcode {
        inline for (comptime std.meta.tags(Opcode)) |opcode| {
            if (opcode.operator() == op) return opcode;
        }
        unreachable;
    }

    pub fn unary(self: Opcode) bool {
        return self == .neg or self == .complement or self == .bool_not;
    }

    pub fn domain(self: Opcode) Domain {
        return switch (self) {
            .add, .sub, .mul, .div, .pow, .neg => .field,
            .int_div, .mod, .shl, .shr, .bit_and, .bit_or, .bit_xor, .complement => .integer,
            .eq, .ne, .lt, .le, .gt, .ge => .comparison,
            .bool_and, .bool_or, .bool_not => .logical,
        };
    }

    /// Division by zero, and shift amounts the reference converts to a host integer.
    pub fn canFail(self: Opcode) bool {
        return switch (self) {
            .div, .int_div, .mod, .shl, .shr => true,
            else => false,
        };
    }
};

pub const SignalKind = enum { output, input, intermediate };

pub const Owner = union(enum) {
    self,
    component: Slot,
};

/// Body-local signal address `offset + index`, with `index < extent` checked at run time.
/// Without an index the extent is one.
pub const SignalRef = struct {
    owner: Owner = .self,
    offset: u32,
    index: ?Register = null,
    extent: u32 = 1,
};

/// `<--` stores only; `<==` also has a constraint, which the plan never re-derives.
pub const Origin = enum { witness, constrained };

/// The reference `InputInformation` for a store: `none` targets the body's own signals.
/// `unknown` decrements the child's remaining-input counter and runs it at zero, `last` decrements
/// and runs, `not_last` only decrements.
pub const Trigger = enum { none, unknown, last, not_last };

pub const LogArgument = union(enum) {
    value: Register,
    text: []const u8,
};

pub const Instruction = union(enum) {
    constant: struct { result: Register, value: api.FieldElement },
    load_local: struct { result: Register, local: Local },
    store_local: struct { local: Local, value: Register },
    load_signal: struct { result: Register, signal: SignalRef, span: api.Span },
    store_signal: struct { signal: SignalRef, value: Register, origin: Origin, trigger: Trigger = .none, span: api.Span },
    unary: struct { result: Register, opcode: Opcode, operand: Register },
    binary: struct { result: Register, opcode: Opcode, left: Register, right: Register, span: api.Span },
    /// `===`: a runtime equality check under `Policy.constraint_checks`; it adds no constraint.
    check_constraint: struct { left: Register, right: Register, span: api.Span },
    /// `assert`: always checked.
    assert: struct { condition: Register, span: api.Span },
    branch: struct { condition: Register, then: BlockId, otherwise: ?BlockId = null },
    /// Runs `header`, then `body` while `condition` (written by `header`) is nonzero.
    loop: struct { header: BlockId, condition: Register, body: BlockId },
    /// The reference `CreateCmp`: binds the slot's child and resets its input counter.
    /// A child without inputs runs immediately.
    create_component: struct { slot: Slot, span: api.Span },
    log: []const LogArgument,
    /// Runs `function` with `arguments` copied into its first locals, then writes its returned values to
    /// `results` in order. Array arguments and results are flattened row-major.
    call: struct { function: FunctionId, arguments: []const Register, results: []const Register, span: api.Span },
    /// Ends the enclosing function body, returning one register per result. Only valid in `Function` code.
    @"return": []const Register,
};

/// Code shared by every instance of one template specialization.
pub const Body = struct {
    name: []const u8,
    template: api.TemplateId,
    signals: []const SignalKind,
    components: []const BodyId,
    registers: u32,
    locals: u32,
    blocks: []const []const Instruction,

    pub fn inputCount(self: Body) u32 {
        var count: u32 = 0;
        for (self.signals) |kind| count += @intFromBool(kind == .input);
        return count;
    }
};

/// Code of one Circom function specialization. Its first `parameters` locals hold the arguments on entry;
/// it touches no signal or component and ends with `return`. Block zero is the entry.
pub const Function = struct {
    name: []const u8,
    parameters: u32,
    results: u32,
    registers: u32,
    locals: u32,
    blocks: []const []const Instruction,
};

/// One component: maps body-local signal offsets to original signal IDs and slots to children.
pub const Instance = struct {
    body: BodyId,
    signals: []const api.SignalId,
    components: []const api.InstanceId,
};

/// `===` checks are generated unconditionally; the reference WASM producer always evaluates them,
/// the C producer only with sanity checks enabled.
pub const Policy = struct {
    constraint_checks: enum { enforce, skip } = .enforce,
};

/// Witness computation over original signal storage. Signal zero is constant one and belongs to no
/// instance; every other original signal belongs to exactly one instance.
pub const Plan = struct {
    bodies: []const Body,
    instances: []const Instance,
    main: api.InstanceId,
    signal_count: u32,
    /// The main instance's inputs, in its layout order.
    input_signals: []const api.SignalId,
    policy: Policy = .{},
    /// Function code reached by `call`; empty until B16 lowers functions.
    functions: []const Function = &.{},
};

pub const Reason = enum {
    empty_signal_table,
    main_out_of_range,
    body_out_of_range,
    instance_out_of_range,
    layout_mismatch,
    child_body_mismatch,
    component_tree,
    signal_out_of_range,
    signal_constant_owned,
    signal_owned_twice,
    signal_unowned,
    input_signals_mismatch,
    missing_entry_block,
    block_out_of_range,
    block_order,
    block_shared,
    block_unreferenced,
    register_out_of_range,
    local_out_of_range,
    slot_out_of_range,
    undefined_register,
    undefined_local,
    opcode_arity,
    noncanonical_constant,
    signal_offset,
    signal_kind_mixed,
    unknown_index,
    store_own_input,
    store_component_target,
    load_component_intermediate,
    trigger_mismatch,
    constrained_under_unknown_control,
    component_under_unknown_control,
    invalid_span,
    function_out_of_range,
    call_arity,
    return_outside_function,
    return_arity,
    signal_in_function,
};

/// Where validation stopped. Unset fields do not apply to the reason.
pub const Rejection = struct {
    reason: Reason,
    body: ?BodyId = null,
    block: ?BlockId = null,
    instruction: ?u32 = null,
    instance: ?api.InstanceId = null,
    function: ?FunctionId = null,
};

test "opcodes map one to one onto shared operators" {
    for (std.meta.tags(api.Operator)) |op| {
        const opcode = Opcode.fromOperator(op);
        try std.testing.expectEqual(op, opcode.operator());
        try std.testing.expectEqual(op == .negate or op == .bit_not or op == .logical_not, opcode.unary());
    }
    try std.testing.expectEqual(std.meta.tags(api.Operator).len, std.meta.tags(Opcode).len);
}
