//! The backend-neutral lowered witness program every native backend emits from. It is a validated
//! `api.witness.Plan` with control flow nested into statement trees, signal references resolved to a
//! per-instance contiguous storage layout, constants pooled and every fault site numbered. Code stays
//! per body (one template specialization); instances only carry their storage base and children.
const api = @import("api");
const ir = api.witness;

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

/// A body-relative signal address: `base(owner) + offset + index`, with `index < extent` checked at
/// run time. `slot` null addresses the running instance; otherwise the child bound to that slot,
/// whose body is `Body.slots[slot].body`.
pub const Address = struct {
    slot: ?u32,
    offset: u32,
    index: ?u32,
    extent: u32,
};

pub const LogArgument = union(enum) {
    value: u32,
    text: []const u8,
};

/// Registers and locals are `u32` positions in the enclosing body's or function's frame.
pub const Statement = union(enum) {
    constant: struct { result: u32, constant: u32 },
    load_local: struct { result: u32, local: u32 },
    store_local: struct { local: u32, value: u32 },
    load_signal: struct { result: u32, address: Address, site: u32 },
    /// A store to a child (`address.slot` set) carries its trigger: decrement the child's input
    /// counter, check it as the reference sanity checks do, and run the child when it reaches zero.
    store_signal: struct { address: Address, value: u32, trigger: Trigger, site: u32 },
    unary: struct { result: u32, opcode: Opcode, operand: u32 },
    binary: struct { result: u32, opcode: Opcode, left: u32, right: u32, site: u32 },
    check_constraint: struct { left: u32, right: u32, site: u32 },
    assert: struct { condition: u32, site: u32 },
    branch: struct { condition: u32, then: Block, otherwise: Block },
    /// Runs `header`, then `body` while `condition` (written by `header`) is nonzero.
    loop: struct { header: Block, condition: u32, body: Block },
    /// Binds the slot's child; a child without inputs runs immediately.
    create_component: struct { slot: u32, site: u32 },
    log: struct { arguments: []const LogArgument, site: u32 },
    /// Copies `arguments` into the callee's first locals and its returned values into `results`.
    call: struct { function: u32, arguments: []const u32, results: []const u32, site: u32 },
    @"return": struct { values: []const u32, site: u32 },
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
};

pub const Function = struct {
    name: []const u8,
    parameters: u32,
    results: u32,
    registers: u32,
    locals: u32,
    code: Block,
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
