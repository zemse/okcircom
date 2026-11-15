//! The backend-neutral lowered witness program every native backend emits from. It is a validated
//! `api.witness.Plan` with control flow nested into statement trees, signal references resolved to a
//! per-instance contiguous storage layout, constants pooled and every fault site numbered. Code stays
//! per body (one template specialization); instances only carry their storage base and children.
//! Runs of statements that differ only in their numbers (unrolled known loops) are re-rolled into
//! `repeat` statements whose numbers come per iteration from affine expressions or tables.
const api = @import("api");
const ir = api.witness;
const field = @import("runtime/field.zig");

pub const Opcode = ir.Opcode;
pub const Trigger = ir.Trigger;

/// Position of a statement that can fail, for fault reports: the plan block and instruction it came
/// from, the function whose code holds it (null in body code) and its source span, if any.
pub const Site = struct {
    function: ?u32,
    block: u32,
    instruction: u32,
    span: ?api.Span,
};

/// A number of a statement: a register, local, signal offset, slot, extent, constant or site. It is
/// fixed, or the value of `variable`, which an enclosing `repeat` sets per iteration.
pub const Number = struct {
    /// The value, or in a `repeat`, its value in the first iteration of every enclosing one.
    first: u32,
    /// A `Variable.id` of an enclosing `repeat`.
    variable: ?u32 = null,

    pub fn fixed(value: u32) Number {
        return .{ .first = value };
    }
};

/// A number a `repeat` sets per iteration `i`: `base + stride * i`, or with `table`, `table[base + stride * i]`.
/// `base` is fixed or a variable of an enclosing `repeat`.
pub const Variable = struct {
    /// Unique in its body or function.
    id: u32,
    base: Number,
    stride: i32,
    table: ?[]const u32 = null,
};

/// A body-relative signal address: `base(owner) + offset + index`, with `index < extent` checked at
/// run time. `slot` null addresses the running instance; otherwise the child bound to that slot,
/// whose body is `Body.slots[slot].body`.
pub const Address = struct {
    slot: ?Number,
    offset: Number,
    index: ?Number,
    extent: Number,
};

pub const LogArgument = union(enum) {
    value: Number,
    text: []const u8,
};

/// Registers and locals are positions in the enclosing body's or function's frame. A varying one
/// (`Number.variable` set) addresses the frame as an array; see `Body.indexed`.
pub const Statement = union(enum) {
    constant: struct { result: Number, constant: Number },
    load_local: struct { result: Number, local: Number },
    store_local: struct { local: Number, value: Number },
    load_signal: struct { result: Number, address: Address, site: Number },
    /// A store to a child (`address.slot` set) carries its trigger: decrement the child's input
    /// counter, check it as the reference sanity checks do, and run the child when it reaches zero.
    store_signal: struct { address: Address, value: Number, trigger: Trigger, site: Number },
    unary: struct { result: Number, opcode: Opcode, operand: Number },
    binary: struct { result: Number, opcode: Opcode, left: Number, right: Number, site: Number },
    check_constraint: struct { left: Number, right: Number, site: Number },
    assert: struct { condition: Number, site: Number },
    branch: struct { condition: Number, then: Block, otherwise: Block },
    /// Runs `header`, then `body` while `condition` (written by `header`) is nonzero.
    loop: struct { header: Block, condition: Number, body: Block },
    /// Binds the slot's child; a child without inputs runs immediately. Children of one varying slot
    /// share their body and input count.
    create_component: struct { slot: Number, site: Number },
    log: struct { arguments: []const LogArgument, site: Number },
    /// Copies `arguments` into the callee's first locals and its returned values into `results`.
    call: struct { function: u32, arguments: []const Number, results: []const Number, site: Number },
    @"return": struct { values: []const Number, site: Number },
    /// Runs `body` `count` times (at least twice), iteration `i` with every variable set from `i`.
    /// Registers and locals the body owns are reused by every iteration, which writes them before
    /// reading them. It is the run of statements it replaced, in the same order.
    repeat: struct { id: u32, count: u32, variables: []const Variable, body: Block },
};

/// Statements in order. Statements after one that always returns are dropped: they never run.
pub const Block = []const Statement;

pub const Slot = struct { body: u32, inputs: u32 };

pub const Body = struct {
    name: []const u8,
    /// Layout length; instances of this body own `signals` consecutive storage cells.
    signals: u32,
    /// Input-counter start value.
    inputs: u32,
    slots: []const Slot,
    registers: u32,
    locals: u32,
    code: Block,
    /// Some register or local is varying, so the frame is an array: registers first, then locals.
    indexed: bool,
};

pub const Function = struct {
    name: []const u8,
    parameters: u32,
    results: u32,
    registers: u32,
    locals: u32,
    code: Block,
    /// As `Body.indexed`.
    indexed: bool,
    /// The code can fall off its end, which faults as `missing_return`.
    falls_through: bool,
    /// Site reported for `missing_return`.
    end_site: u32,
};

pub const Instance = struct {
    body: u32,
    /// First storage cell.
    base: u32,
    /// First entry of this instance's children in `Program.children`, one per slot.
    children: u32,
};

/// A main input, in label order (the input protocol's order).
pub const Input = struct {
    name: []const u8,
    label: u64,
    signal: u32,
    cell: u32,
    public: bool,
};

pub const Program = struct {
    /// The prime the plan computes in; the generated field takes its modulus.
    prime: api.Prime = .bn128,
    /// Constant pool: canonical residues, in first-use order.
    constants: []const u256,
    /// Storage cells; cell zero is constant one and belongs to no instance.
    cells: u32,
    /// Storage cell to original signal ID.
    original: []const u32,
    /// Original signal ID to storage cell.
    cell_of: []const u32,
    instances: []const Instance,
    children: []const u32,
    main: u32,
    inputs: []const Input,
    /// Final wire to storage cell; wire zero is cell zero.
    wires: []const u32,
    bodies: []const Body,
    functions: []const Function,
    sites: []const Site,
    constraint_checks: bool,
};

/// A canonical residue in the generated field's Montgomery form for `prime`.
pub fn montgomery(prime: api.Prime, value: u256) u256 {
    return switch (prime) {
        inline else => |known| field.Field(known.modulus()).toMont(value),
    };
}
