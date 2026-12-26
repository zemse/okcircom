//! Circom v2.2.3 constraint generation (constraint_generation/src/execute.rs) over the core subset: scalar
//! template parameters, signal, variable and component arrays with known indexes, known and unknown `if`,
//! `assert` and `log`. Each executed template specialization becomes one DAG node
//! (execution_data/executed_template.rs `insert_in_dag`) carrying its own rows and witness body.
const std = @import("std");
const api = @import("api");
const algebra = @import("algebra");
const field = @import("field");
const ir = api.witness;
pub const Stack = @import("stack.zig").Stack;

const Expression = algebra.Expression;
const Map = algebra.Map;
const Row = algebra.Constraint;
const expression = algebra.expression;
const constraint = algebra.constraint;

const Data = @FieldType(api.Node, "data");
const DiagnosticKind = @FieldType(api.Diagnostic, "kind");

/// Elaboration failures. Every rejection the reference raises while generating constraints is its
/// `RuntimeError` report, code T3001; the message names the reference report. `remainder_by_zero` is a
/// reference crash (an unchecked big-integer remainder panics), rejected here instead.
pub const Code = enum {
    unsupported_feature,
    capacity,
    malformed_program,
    non_quadratic,
    constraint_in_unknown,
    declaration_in_unknown,
    out_of_bounds,
    mismatched_dimensions,
    signal_assigned_twice,
    component_assigned_twice,
    assignment_input,
    assignment_output,
    uninitialized_signal,
    uninitialized_component,
    uninitialized_component_assignment,
    missing_inputs,
    unassigned_component_inputs,
    unknown_dimension,
    array_size_too_big,
    unknown_template,
    false_assert,
    division_by_zero,
    remainder_by_zero,
    // Tags (B20) and buses (B21); lanes may replace the message with the reference's formatted one.
    tag_assignment_in_unknown,
    non_valid_tag_assignment,
    missing_tags,
    tag_after_init,
    tag_twice,
    tag_input_twice,
    tag_input,
    tag_not_initialized,
    multiple_sizes_inline_buses,
    different_buses_inline,
    /// T2033 of `compute_vct`, after constraint generation; `Report.lengths` holds the reports.
    invalid_array_size,

    pub const Stage = enum { none, constraint_generation };

    /// The reference report code, or "" when the reference has no matching report.
    pub fn reference(self: Code) []const u8 {
        return switch (self) {
            .unsupported_feature, .capacity, .malformed_program, .remainder_by_zero, .invalid_array_size => "",
            else => "T3001",
        };
    }

    pub fn stage(self: Code) Stage {
        return switch (self) {
            .unsupported_feature, .capacity, .malformed_program => .none,
            else => .constraint_generation,
        };
    }

    /// The reference report message, without its formatted details.
    pub fn message(self: Code) []const u8 {
        return switch (self) {
            .unsupported_feature => "unsupported feature",
            .capacity => "capacity exceeded",
            .malformed_program => "malformed program",
            .non_quadratic => "Non quadratic constraints are not allowed!",
            .constraint_in_unknown => "There are constraints depending on the value of a condition that can be unknown during the constraint generation phase",
            .declaration_in_unknown => "There are signal or component declarations depending on the value of a condition that can be unknown during the constraint generation phase",
            .out_of_bounds => "Out of bounds exception",
            .mismatched_dimensions => "Typing error found: mismatched dimensions.",
            .signal_assigned_twice => "Exception caused by invalid assignment\n Signal has been already assigned",
            .component_assigned_twice => "Exception caused by invalid assignment\n The component has been assigned previously",
            .assignment_input => "Invalid assignment: input signals of a template already have a value when the template is executed and cannot be re-assigned.",
            .assignment_output => "Exception caused by invalid assignment: trying to assign a value to an output signal of a component",
            .uninitialized_signal => "Exception caused by invalid access: trying to access to a signal that is not initialized",
            .uninitialized_component => "Exception caused by invalid access: trying to access to a component that is not initialized",
            .uninitialized_component_assignment => "Exception caused by invalid assignment: trying to assign a value to a signal of a component that has not been initialized",
            .missing_inputs => "Exception caused by invalid access: trying to access to an output signal of a component with not all its inputs initialized.",
            .unassigned_component_inputs => "Component is created but not all its inputs are initialized",
            .unknown_dimension => "Array dimension with unknown size",
            .array_size_too_big => "The size of the array is expected to be a usize",
            .unknown_template => "Every component instantiation must be resolved during the constraint generation phase.",
            .false_assert => "False assert reached",
            .division_by_zero => "Division by zero",
            .remainder_by_zero => "remainder by zero; the reference panics",
            .tag_assignment_in_unknown => "There are tag assignments depending on the value of a condition that can be unknown during the constraint generation phase",
            .non_valid_tag_assignment => "Tags cannot be assigned to values that can be unknown during the constraint generation phase",
            .missing_tags => "Invalid assignment: missing tags required by input signal.",
            .tag_after_init => "Invalid assignment: tags cannot be assigned to a signal already initialized",
            .tag_twice => "Invalid assignment: this tag already got a value",
            .tag_input_twice => "Invalid assignment: tags required by the input signal always have to have the same value.",
            .tag_input => "Invalid assignment: this tag belongs to an input which already got a value",
            .tag_not_initialized => "Tag value has not been previously initialized",
            .multiple_sizes_inline_buses => "Arrays inlines of buses must have the same dimensions. Unexpected mistmached dimensions.",
            .different_buses_inline => "Arrays inlines of buses must have the same bus instance.",
            .invalid_array_size => "Invalid array size",
        };
    }
};

/// A rejection's code and diagnostic. With `arena`, the diagnostic also carries circom's report and `warnings`
/// collects the constraint generation warnings in order, all allocated there (B41).
pub const Report = struct {
    code: Code,
    diagnostic: api.Diagnostic,
    arena: ?std.mem.Allocator = null,
    warnings: std.ArrayList(api.Reference) = .empty,
    /// `--verbose`: `logs` receives what circom prints for each `log` it runs at constraint generation, a
    /// value unknown then as `Unknown` (execute.rs `LogCall`).
    verbose: bool = false,
    logs: std.ArrayList(u8) = .empty,
    /// `--inspect`: T3002 warnings for `<--` assignments that fit R1CS, and the CA01/CA02 signal analysis.
    inspect: bool = false,
    /// `--wasm`/`--wat` (B39): sees every template body circom's `Analysis` records.
    observer: ?Observer = null,
    /// With `arena`, the T2033 errors `compute_vct` reports once constraint generation succeeded, in node order.
    lengths: std.ArrayList(api.Reference) = .empty,
    /// The first construct okcircom refuses where the reference panics in `export`, reported once constraint
    /// generation succeeded, after `template instances`.
    refused: ?Refused = null,
};

/// What `Report.refused` names, and where.
pub const Refused = struct { construct: []const u8, span: api.Span };

/// What circom's `Analysis` records while it executes a template body (execute.rs `Analysis::reached` and
/// `Analysis::computed`): `begin` and `finish` bracket the body of each new node, `statement` sees every
/// statement run and `expression` every value computed, in any frame; the observer keeps the frames it began.
pub const Observer = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque, *Executor, *Frame) error{OutOfMemory}!void,
    finish: *const fn (*anyopaque, *Executor, *Frame, u32) error{OutOfMemory}!void,
    statement: *const fn (*anyopaque, *Frame, api.NodeId) error{OutOfMemory}!void,
    /// Before an expression is evaluated; `expression` follows unless evaluation fails.
    enter: *const fn (*anyopaque, *Frame, api.NodeId) error{OutOfMemory}!void,
    expression: *const fn (*anyopaque, *Frame, api.NodeId, Value) error{OutOfMemory}!void,
};

/// What circom formats into a T3001 report beyond the code's message: a signal or component name, the expected
/// and given lengths, and the span of a previous assignment.
pub const Detail = struct {
    name: []const u8 = "",
    lengths: ?[2]u64 = null,
    previous: ?api.Span = null,
    /// Replaces the code's message.
    message: ?[]const u8 = null,
};

/// Nesting limit for expressions, statements and component instantiation.
pub const max_depth = 1024;

fn signalId(key: u32) api.SignalId {
    return @fromBackingInt(key);
}

fn element(value: u256) api.FieldElement {
    return expression.element(value);
}

/// Body-local signal of a finished node, in DAG local order (outputs, public inputs, private inputs,
/// intermediates; `build_wires`).
pub const Local = struct { name: []const u8, kind: ir.SignalKind, public: bool };

/// A declared signal of a finished node: its cells are contiguous locals from `first`.
pub const Declared = struct { name: api.NameId, kind: ir.SignalKind, dims: []const usize, first: u32 };

/// `Edge` of dag/src/lib.rs: a subcomponent subtree at `in_number` past the node's first signal.
pub const Edge = struct { label: []const u8, child: u32, in_number: u32 };

/// One executed template specialization: an `ExecutedTemplate` with its DAG node and witness body.
pub const Node = struct {
    template: u32,
    /// The template's name, its original's for a lowering's copy.
    name: []const u8,
    params: []const u256,
    /// Per parameter in declaration order, its value's cells (`args_to_values`), main's inline arrays
    /// included; empty when the instance key is in no known form.
    arguments: []const []const u256 = &.{},
    /// Per tag of the inputs in declaration order, an input's tags by spelling, its value if it has one
    /// (`tag_values` of `execute_template_call`), for `--inspect`.
    tags: []const ?u256 = &.{},
    locals: []const Local,
    declared: []const Declared,
    outputs: u32,
    inputs: u32,
    public_inputs: u32,
    /// `number_of_signals`: locals plus every subtree, constant one excluded.
    total: u32,
    edges: []const Edge,
    /// Cleaned rows over node-local signal IDs (1-based locals, subtrees at their `in_number`).
    rows: []const Row,
    spans: []const ?api.Span,
    body: ir.Body,
    /// Edge index of each witness slot.
    slot_edges: []const u32,
    /// Node-local IDs of the signals `_ <== value` uses (`underscored_signals`), for `--inspect`.
    underscored: []const u32 = &.{},
    /// Set for a custom template's node (B42).
    custom: ?Custom = null,

    pub fn find(self: Node, name: api.NameId) ?Declared {
        for (self.declared) |declared| if (declared.name == name) return declared;
        return null;
    }
};

/// A node's template and parameters, the key `execute_template_call` reuses an instance by.
pub const Instance = struct {
    template: u32,
    params: []const u256,

    pub const Context = struct {
        pub fn hash(_: Context, key: Instance) u64 {
            return std.hash.Wyhash.hash(key.template, std.mem.sliceAsBytes(key.params));
        }
        pub fn eql(_: Context, left: Instance, right: Instance) bool {
            return left.template == right.template and std.mem.eql(u256, left.params, right.params);
        }
    };
};

pub const Condition = struct { counter: u32, branch: bool };

/// `AssignmentState` of a signal cell.
pub const Assignment = union(enum) {
    none,
    assigned: ?api.Span,
    might: struct { conditions: []const Condition, span: ?api.Span },
};

pub const Cell = struct { value: Expression, register: ir.Register };

/// An `AExpressionSlice`: row-major cells under `dims`.
pub const Value = struct {
    dims: []const usize,
    cells: []Cell,
};

pub const Variable = struct {
    dims: []const usize,
    cells: []Expression,
    first_local: u32,
};

pub const OwnSignal = struct {
    name: api.NameId,
    kind: ir.SignalKind,
    dims: []const usize,
    /// Explicit cell name suffixes, for a signal the buses lane (B21) flattens: cell `i` is named `name`
    /// followed by `layout[i]` (such as `.x[1].y`) and the signal has `layout.len` cells, whatever `dims`.
    /// Null for an ordinary signal, whose cells are named by their indexes under `dims`.
    layout: ?[]const []const u8 = null,
    /// Temporary key of cell zero; the cells use consecutive keys.
    first_key: u32,
    states: []Assignment,
};

pub const ComponentCell = struct {
    node: ?u32 = null,
    slot: u32 = 0,
    span: ?api.Span = null,
    /// Per child local: input assignment states and temporary keys (zero when unused).
    inputs: []Assignment = &.{},
    keys: []u32 = &.{},
    remaining: usize = 0,
    /// The first input a folded store marked whole while counting one cell (`update_unassigned_inputs`).
    short: ?api.NameId = null,
};

pub const Component = struct {
    name: api.NameId,
    dims: []const usize,
    cells: []ComponentCell,
    /// An anonymous component array created in a loop: one dimension that grows with each creation.
    anonymous: bool = false,
    /// For an anonymous array, the allocation `cells` grows within and the one length `dims` names.
    spare: []ComponentCell = &.{},
    length: [1]usize = .{0},
    /// `Executor.memberFacts` of the members asked so far, valid while `stamp` equals `Executor.binds`.
    facts: std.ArrayList(MemberFacts) = .empty,
    stamp: u64 = std.math.maxInt(u64),
    /// The rank of the name among the frame's component names while `Executor.linkOrder` runs.
    rank: u32 = unranked,

    pub const unranked = std.math.maxInt(u32);
};

/// How the created cells of a component declare one member, folded over their nodes in any order.
pub const MemberFacts = struct {
    member: api.NameId,
    /// Some created cell declares it, some does not.
    declared: bool = false,
    missing: bool = false,
    /// Every declaration is an input; some is an intermediate.
    inputs: bool = true,
    intermediate: bool = false,
    /// The first declaration's dimensions and whether every other has them, its dimension count and the least one.
    dims: ?[]const usize = null,
    uniform: bool = true,
    rank: usize = 0,
    ranks: bool = true,
    least: usize = 0,

    pub fn add(self: *MemberFacts, node: Node) void {
        const declared = node.find(self.member) orelse {
            self.missing = true;
            return;
        };
        if (declared.kind != .input) self.inputs = false;
        if (declared.kind == .intermediate) self.intermediate = true;
        if (self.dims) |seen| {
            if (!std.mem.eql(usize, seen, declared.dims)) self.uniform = false;
            if (self.rank != declared.dims.len) self.ranks = false;
            self.least = @min(self.least, declared.dims.len);
        } else {
            self.dims = declared.dims;
            self.rank = declared.dims.len;
            self.least = declared.dims.len;
        }
        self.declared = true;
    }
};

pub const Symbol = struct {
    name: api.NameId,
    data: union(enum) {
        variable: *Variable,
        signal: u32,
        component: *Component,
    },
};

/// A signal of a component cell not created yet, read in an arm of an inline switch with an unknown condition:
/// its loads, one per cell of `dims`, name slot `marker` until the cell is created (`Executor.resolveReads`).
/// With `fit`, a signal of other length fills as many first cells of the row its loads are stored to as both have.
/// `first` is its first load's register, by which an inline switch knows the read that is its arm, `group` then
/// that switch, one more than its index in `Frame.groups`; `cells` is the signal's cell count once resolved.
/// With `unsized`, its lengths were not known where it was read, so it is one load, and okcircom refuses it
/// when it would resolve: constraint generation, which sees the switch as one cell, may fail first.
pub const PendingRead = struct {
    cell: *ComponentCell,
    signal: Lookup,
    dims: []const usize,
    span: api.Span,
    marker: u32,
    fit: bool = false,
    first: ?ir.Register = null,
    group: u32 = 0,
    cells: usize = 0,
    unsized: bool = false,
    resolved: bool = false,
};

/// An inline switch over arrays that the reference's code moves into a variable as long as its first arm, each
/// arm and then whatever reads the variable copying as many cells as both sides have: `local` and `width` are
/// the variable as emitted, a first arm read from a component created later taken as long as the store's row
/// until `Executor.resolveReads` knows its length. `parent` is the switch it is an arm of, one more than its
/// index in `Frame.groups`, and `row` the cells of the row it is stored to when it is the arm of a stored
/// switch (the arrays lane's `storeFolded`); a switch that is neither takes its reads at their emitted lengths
/// alone.
pub const Group = struct {
    parent: u32 = 0,
    row: ?usize = null,
    local: u32,
    width: usize,
    /// The register of the variable's first cell as the switch's value reads it.
    loaded: ?ir.Register,
    arms: [2]Arm,
    blocks: [2]ir.BlockId,
    settled: bool = false,
};

/// An arm of a `Group`: a value of `cells` cells, the `PendingRead` at `read` of `Frame.reads`, or the `Group`
/// at `group` of `Frame.groups`.
pub const Arm = union(enum) { cells: usize, read: usize, group: usize };

/// How a `PendingRead` finds its signal once the cell is created: a member at known indexes, or a lane's
/// `offset`, which gives the child local of the first cell and the number of cells.
pub const Lookup = union(enum) {
    member: struct { name: api.NameId, after: []const usize },
    lane: struct { context: *const anyopaque, offset: *const fn (*const anyopaque, *Executor, *Frame, *ComponentCell, api.Span) api.Failure!struct { u32, usize } },
};

/// An array length `Frame.lengths` records: its value, null once runs differ, the declaration's span, and
/// whether `split_declaration_into_single_nodes` also zeroes the variable with a uniform array of that length.
pub const Length = struct { value: ?u256, span: api.Span, uniform: bool };

/// What `Executor.laterWire` finds of a wire declaration: its dimension nodes, and whether it is a bus.
pub const LaterWire = struct { dimensions: []const api.NodeId, bus: bool };

/// `Connexion`: one initialized component cell.
pub const Link = struct { component: *Component, name: []const u8, indexes: []const usize, cell: u32 };

/// `original` is the canonical name of the template a lowering copied this one from.
/// `Executor.named`'s entry of a name: the indexes of its template and function root, `none` for neither.
pub const Named = struct {
    template: u32 = none,
    function: u32 = none,

    pub const none = std.math.maxInt(u32);
};

pub const Template = struct { node: api.NodeId, name: api.NameId, parameters: []const api.NameId, body: api.NodeId, custom: bool = false, original: ?api.NameId = null };

/// B42: what the `.r1cs` custom gates sections need of a custom template's node.
pub const Custom = struct {
    /// Per parameter in declaration order, its value's cells (`args_to_values` at the call).
    arguments: []const []const u256,
    /// Every argument's cells, parameters in name order (the custom gates used section).
    parameters: []const u256,
    /// The instance key past the first lane marker (input tag values), part of the reference's report name.
    tags: []const u256,
    /// Node-local IDs of the signals in declaration order (`ordered_signals`).
    ordered: []const u32,
};

/// A `constant` kept out of the blocks until an instruction reads it. Its register is virtual until then:
/// a known value takes a register only once it is placed.
pub const Deferred = struct {
    virtual: ir.Register,
    value: api.FieldElement,
    /// The block it belongs to, and its register and position there once placed.
    block: usize,
    real: ?ir.Register = null,
    placed: usize = 0,
};

/// A `store_local` kept out of its block until the local is loaded or emission leaves the block; for a
/// virtual register, its constant, in case the constant's statement has ended by then.
pub const Store = struct { register: ir.Register, value: ?api.FieldElement };

/// The bit that marks a register `Emitter.constant` returns while deferring.
const virtual_bit: u32 = 1 << 31;

fn isVirtual(register: ir.Register) bool {
    return @backingInt(register) & virtual_bit != 0;
}

pub const Emitter = struct {
    blocks: std.ArrayList(std.ArrayList(ir.Instruction)) = .empty,
    current: usize = 0,
    registers: u32 = 0,
    locals: u32 = 0,
    slots: u32 = 0,
    /// Virtual registers handed out.
    virtuals: u32 = 0,
    /// Constants of the statements under execution, in virtual register order. Elaboration emits one for
    /// every known value and few are read, so a constant reaches a block only before an instruction there
    /// reads it or when emission leaves its block, and `forget` drops the rest when their statement ends.
    deferred: std.ArrayList(Deferred) = .empty,
    /// Entries from here on are unplaced and belong to block `last`.
    flushed: usize = 0,
    /// Stores to locals not loaded since, all in block `last`. A store replaces the one before it, so an
    /// unrolled loop leaves one store per local and block rather than one per iteration.
    stores: std.AutoArrayHashMapUnmanaged(ir.Local, Store) = .empty,
    /// The block emission was last in.
    last: usize = 0,
    /// Whether constants and stores wait as above; `Executor.deferring` for the frames it builds.
    deferring: bool = false,
    /// What undoes each change of `stores` while a mark is held (`markStores`), so a lane can put the stores of
    /// a mark back without copying them at every mark.
    journal: Journal = .{},
    /// When set, allocates the blocks' instructions in place of the allocator emission is given: a template
    /// body's, which `Executor.finish` copies out.
    lists: ?std.mem.Allocator = null,

    pub const Journal = struct {
        gpa: ?std.mem.Allocator = null,
        undo: std.ArrayList(Undo) = .empty,
        /// Marks held; nothing is recorded while there is none.
        marks: u32 = 0,
    };

    const Undo = union(enum) {
        /// A store to a local with none pending, appended last.
        added,
        /// A store replacing the one pending at `index`.
        replaced: struct { index: usize, previous: Store },
        /// The store pending at `index` placed, the last one moved there.
        removed: struct { index: usize, local: ir.Local, pending: Store },
        /// Every store placed or dropped: the stores as they were.
        cleared: std.AutoArrayHashMapUnmanaged(ir.Local, Store),
    };

    /// Starts recording the changes of `stores`, returning where `restoreStores` puts them back to.
    pub fn markStores(self: *Emitter, gpa: std.mem.Allocator) usize {
        if (self.journal.marks == 0) self.journal.gpa = gpa;
        self.journal.marks += 1;
        return self.journal.undo.items.len;
    }

    /// Ends a mark; the changes are forgotten once no mark is held.
    pub fn releaseStores(self: *Emitter) void {
        self.journal.marks -= 1;
        if (self.journal.marks == 0) self.journal.undo.clearRetainingCapacity();
    }

    /// Puts `stores` back as they were at mark `at`, which is still held.
    pub fn restoreStores(self: *Emitter, at: usize) error{OutOfMemory}!void {
        const gpa = self.journal.gpa.?;
        const undo = &self.journal.undo;
        if (undo.items.len == at) return;
        while (undo.items.len > at) switch (undo.pop().?) {
            .added => self.stores.entries.len -= 1,
            .replaced => |change| self.stores.values()[change.index] = change.previous,
            .removed => |change| {
                // The entry moved into its place goes back last.
                const end = try self.stores.entries.addOne(gpa);
                const keys = self.stores.keys();
                const values = self.stores.values();
                keys[end] = keys[change.index];
                values[end] = values[change.index];
                keys[change.index] = change.local;
                values[change.index] = change.pending;
            },
            .cleared => |stores| self.stores = stores,
        };
        try self.stores.reIndex(gpa);
    }

    fn record(self: *Emitter, change: Undo) error{OutOfMemory}!void {
        if (self.journal.marks != 0) try self.journal.undo.append(self.journal.gpa.?, change);
    }

    /// Empties `stores`, keeping them for `restoreStores` while a mark is held.
    fn clearStores(self: *Emitter) error{OutOfMemory}!void {
        if (self.journal.marks == 0 or self.stores.count() == 0) return self.stores.clearRetainingCapacity();
        try self.record(.{ .cleared = self.stores });
        self.stores = .empty;
    }

    /// Emits `instruction`, replacing each virtual register it reads with its constant's register.
    pub fn emit(self: *Emitter, gpa: std.mem.Allocator, instruction: ir.Instruction) error{ OutOfMemory, CapacityExceeded }!void {
        // A branch or loop runs its blocks' code here, and that code may load any local.
        const barrier = instruction == .branch or instruction == .loop;
        if (self.last != self.current or barrier) {
            try self.flush(gpa);
            self.last = self.current;
        }
        var copy = instruction;
        switch (copy) {
            .constant => {},
            .load_local => |op| if (self.stores.getIndex(op.local)) |index| {
                const pending = self.stores.values()[index];
                try self.record(.{ .removed = .{ .index = index, .local = op.local, .pending = pending } });
                self.stores.swapRemoveAt(index);
                try self.store(gpa, self.current, op.local, pending);
            },
            .load_signal, .create_component => {},
            .store_local => |*op| if (self.deferring) {
                const entry = try self.stores.getOrPut(gpa, op.local);
                try self.record(if (entry.found_existing) .{ .replaced = .{ .index = entry.index, .previous = entry.value_ptr.* } } else .added);
                const pending = self.find(op.value);
                entry.value_ptr.* = if (pending) |known| if (self.isPlaced(known.*))
                    .{ .register = known.real.?, .value = null }
                else
                    .{ .register = op.value, .value = known.value } else .{ .register = op.value, .value = null };
                return;
            } else try self.need(gpa, &op.value, self.current),
            .store_signal => |*op| try self.need(gpa, &op.value, self.current),
            .unary => |*op| try self.need(gpa, &op.operand, self.current),
            .binary => |*op| {
                try self.need(gpa, &op.left, self.current);
                try self.need(gpa, &op.right, self.current);
            },
            .check_constraint => |*op| {
                try self.need(gpa, &op.left, self.current);
                try self.need(gpa, &op.right, self.current);
            },
            .assert => |*op| try self.need(gpa, &op.condition, self.current),
            .branch => |*op| try self.need(gpa, &op.condition, self.current),
            .loop => |*op| try self.need(gpa, &op.condition, self.current),
            // The register lists of these are the emitting code's own.
            .log => |arguments| for (@constCast(arguments)) |*argument| switch (argument.*) {
                .value => |*value| try self.need(gpa, value, self.current),
                .text => {},
            },
            .call => |op| for (@constCast(op.arguments)) |*argument| try self.need(gpa, argument, self.current),
            .@"return" => |values| for (@constCast(values)) |*value| try self.need(gpa, value, self.current),
        }
        try self.blocks.items[self.current].append(self.lists orelse gpa, copy);
    }

    /// The register of a constant of `value` that no block holds yet.
    pub fn constant(self: *Emitter, gpa: std.mem.Allocator, value: api.FieldElement) error{ OutOfMemory, CapacityExceeded }!ir.Register {
        if (!self.deferring) {
            const result = try self.register();
            try self.emit(gpa, .{ .constant = .{ .result = result, .value = value } });
            return result;
        }
        if (self.virtuals == virtual_bit - 1) return error.CapacityExceeded;
        const result: ir.Register = @fromBackingInt(virtual_bit | self.virtuals);
        self.virtuals += 1;
        try self.deferred.append(gpa, .{ .virtual = result, .value = value, .block = self.current });
        return result;
    }

    fn find(self: *Emitter, read: ir.Register) ?*Deferred {
        if (!isVirtual(read)) return null;
        const index = std.sort.binarySearch(Deferred, self.deferred.items, read, struct {
            fn order(wanted: ir.Register, entry: Deferred) std.math.Order {
                return std.math.order(@backingInt(wanted), @backingInt(entry.virtual));
            }
        }.order) orelse return null;
        return &self.deferred.items[index];
    }

    /// Places the constant of a virtual `read` at the end of block `into` unless it is placed, and replaces
    /// `read` with its register.
    fn need(self: *Emitter, gpa: std.mem.Allocator, read: *ir.Register, into: usize) error{ OutOfMemory, CapacityExceeded }!void {
        if (!isVirtual(read.*)) return;
        // A virtual register outlives its statement only in a pending store, which keeps its value.
        const entry = self.find(read.*) orelse unreachable;
        if (!self.isPlaced(entry.*)) try self.place(gpa, entry, into);
        read.* = entry.real.?;
    }

    fn place(self: *Emitter, gpa: std.mem.Allocator, entry: *Deferred, into: usize) error{ OutOfMemory, CapacityExceeded }!void {
        const real = entry.real orelse try self.register();
        const list = &self.blocks.items[into];
        entry.* = .{ .virtual = entry.virtual, .value = entry.value, .block = into, .real = real, .placed = list.items.len };
        try list.append(self.lists orelse gpa, .{ .constant = .{ .result = real, .value = entry.value } });
    }

    /// Whether `entry`'s constant is still at its place; a lane may have cut its block since.
    fn isPlaced(self: *const Emitter, entry: Deferred) bool {
        const real = entry.real orelse return false;
        if (entry.block >= self.blocks.items.len) return false;
        const list = self.blocks.items[entry.block].items;
        if (entry.placed >= list.len) return false;
        return switch (list[entry.placed]) {
            .constant => |op| op.result == real,
            else => false,
        };
    }

    fn store(self: *Emitter, gpa: std.mem.Allocator, into: usize, target: ir.Local, pending: Store) error{ OutOfMemory, CapacityExceeded }!void {
        var value = pending.register;
        if (pending.value) |known| {
            if (self.find(value) != null) {
                try self.need(gpa, &value, into);
            } else {
                value = try self.register();
                try self.blocks.items[into].append(self.lists orelse gpa, .{ .constant = .{ .result = value, .value = known } });
            }
        }
        try self.blocks.items[into].append(self.lists orelse gpa, .{ .store_local = .{ .local = target, .value = value } });
    }

    /// Places the unplaced constants and the stores at the end of block `last`, which emission is leaving.
    fn flush(self: *Emitter, gpa: std.mem.Allocator) error{ OutOfMemory, CapacityExceeded }!void {
        for (self.deferred.items[self.flushed..]) |*entry| {
            if (entry.real != null or entry.block >= self.blocks.items.len) continue;
            try self.place(gpa, entry, entry.block);
        }
        self.flushed = self.deferred.items.len;
        if (self.last < self.blocks.items.len) {
            for (self.stores.keys(), self.stores.values()) |target, pending| try self.store(gpa, self.last, target, pending);
        }
        try self.clearStores();
    }

    /// Drops the deferred constants of virtual registers from `first` on: their statement has ended, so
    /// nothing emitted later reads them.
    pub fn forget(self: *Emitter, first: u32) void {
        var length = self.deferred.items.len;
        while (length > 0 and @backingInt(self.deferred.items[length - 1].virtual) & ~virtual_bit >= first) length -= 1;
        self.deferred.shrinkRetainingCapacity(length);
        self.flushed = @min(self.flushed, length);
    }

    /// Drops what is pending for blocks from `first` on, which the caller removes.
    pub fn discard(self: *Emitter, first: usize) error{OutOfMemory}!void {
        for (self.deferred.items[self.flushed..]) |*entry| {
            if (entry.block >= first) entry.block = std.math.maxInt(usize);
        }
        if (self.last >= first) {
            try self.clearStores();
            self.last = self.current;
        }
    }

    pub fn register(self: *Emitter) error{CapacityExceeded}!ir.Register {
        const result = try ir.Register.fromIndex(self.registers);
        if (self.registers == virtual_bit) return error.CapacityExceeded;
        self.registers += 1;
        return result;
    }

    pub fn local(self: *Emitter, count: usize) error{CapacityExceeded}!u32 {
        const first = self.locals;
        const count32 = std.math.cast(u32, count) orelse return error.CapacityExceeded;
        self.locals = std.math.add(u32, self.locals, count32) catch return error.CapacityExceeded;
        return first;
    }

    pub fn block(self: *Emitter, gpa: std.mem.Allocator) api.Failure!ir.BlockId {
        const id = try ir.BlockId.fromIndex(self.blocks.items.len);
        try self.blocks.append(gpa, .empty);
        return id;
    }
};

/// One feature lane's elaboration handler. Every hook is optional; a null hook declines.
pub const Handler = struct {
    context: ?*anyopaque = null,
    /// A `function` or `bus_definition` root, offered once by `prepare`. True accepts it.
    definition: ?*const fn (?*anyopaque, *Executor, api.NodeId) api.Failure!bool = null,
    /// Offered every statement before the core executes it. True means handled.
    statement: ?*const fn (?*anyopaque, *Executor, *Frame, api.NodeId) api.Failure!bool = null,
    /// Offered every expression before the core evaluates it. A value means handled.
    expression: ?*const fn (?*anyopaque, *Executor, *Frame, api.NodeId) api.Failure!?Value = null,
    /// Offered every template body `Executor.execute` ran, after its last statement and before the core's
    /// check of its components' inputs. Every lane's hook runs, in lane order.
    finish: ?*const fn (?*anyopaque, *Executor, *Frame) api.Failure!void = null,
};

/// Known values of a frame whose witness value may differ (the arrays lane's stale cells after a folded
/// store), offered by the lane that keeps them to the others.
pub const Stale = struct {
    context: *anyopaque,
    /// Whether `register` holds the witness value of such a known value.
    holds: *const fn (*anyopaque, ir.Register) bool,
    /// Records an execution of expression `id` computing `values`; `writes` are the current block's
    /// instructions writing them from stale values, one per value, which become constants when every
    /// execution of `id` computed the same values.
    record: *const fn (*anyopaque, *Executor, *Frame, api.NodeId, []const Expression, []const Write) api.Failure!void,
    /// Whether the frame has computed a known value from such cells.
    used: *const fn (*anyopaque) bool,
    /// Records an execution of call `id` the reference keeps although it computed the known `values` (its body
    /// ran a `log` or an `assert` over an unknown value); `writes` are the `call`'s results. The call stays
    /// unless an expression enclosing `id` computed one value every time.
    keep: *const fn (*anyopaque, *Executor, *Frame, api.NodeId, []const Expression, []const Write) api.Failure!void,
    /// What the recorded executions of expression `id` computed so far.
    computed: *const fn (*anyopaque, api.NodeId) Computed,
    /// Holds the known cell of `local` stale: its witness value, which code stored there, may differ.
    mark: *const fn (*anyopaque, *Executor, u32) api.Failure!void,

    /// An instruction of the current block, by position, and the register it writes.
    pub const Write = struct { index: usize, register: ir.Register };
    /// No execution recorded, executions computing different or unknown values, or the values every one
    /// computed.
    pub const Computed = union(enum) { missing, varies, values: []const u256 };
};

/// Handlers by lane, offered in lane order; the first to accept wins.
pub const Extensions = std.EnumArray(api.features.Lane, Handler);

/// No feature support: every feature construct fails as `UnsupportedFeature`.
pub const no_extensions: Extensions = .initFill(.{});

/// One template under execution.
pub const Frame = struct {
    template: u32,
    params: []const u256,
    public: []const api.NameId,
    is_main: bool,
    /// Added with `declare` and removed with `truncate`, which keep `latest` and `shadows`.
    symbols: std.ArrayList(Symbol) = .empty,
    /// Each indexed symbol's innermost position; `declare` indexes once more than 32 symbols are not.
    latest: std.AutoHashMapUnmanaged(api.NameId, u32) = .empty,
    /// One past the position each indexed symbol shadows, zero if none; its length is how many are indexed.
    shadows: std.ArrayList(u32) = .empty,
    marks: std.ArrayList(usize) = .empty,
    signals: std.ArrayList(OwnSignal) = .empty,
    components: std.ArrayList(*Component) = .empty,
    links: std.ArrayList(Link) = .empty,
    rows: std.ArrayList(Row) = .empty,
    spans: std.ArrayList(?api.Span) = .empty,
    /// Slot to link index.
    slots: std.ArrayList(u32) = .empty,
    next_key: u32 = 1,
    emitter: Emitter = .{},
    unknown: bool = false,
    conditions: std.ArrayList(Condition) = .empty,
    /// Nonzero while compiling the arms of a ternary with an unknown condition, which the reference
    /// folds to `NonQuadratic` without evaluating.
    speculative: u32 = 0,
    /// Nonzero while compiling those arms alone, not the other code `speculative` covers (a probed condition).
    arms: u32 = 0,
    /// Set by a feature handler's `return`; blocks stop executing statements while it is set.
    returned: ?Value = null,
    /// Per-frame state of each feature lane, null until its handler sets it; allocate it from `Executor.scratch`.
    lanes: std.EnumArray(api.features.Lane, ?*anyopaque) = .initFill(null),
    /// Set by the lane that keeps stale values once the frame has them.
    stale: ?Stale = null,
    /// Temporary keys of the signals each `_ <== value` uses.
    underscored: std.ArrayList(u32) = .empty,
    /// A function body run only for its witness code: lanes leave unknown the cells whose witness value may
    /// differ from their known one (`Stale`), so the code branches on the run-time values.
    runtime: bool = false,
    /// A call argument whose witness value is wanted whole: an inline switch with an unknown condition, or a
    /// read leaving dimensions through an unknown index, gives the array its witness selects, not one cell.
    whole: ?api.NodeId = null,
    /// Main's arguments per parameter of the original template, for the arrays lane's copy of main's template
    /// once the declarations of its array parameters ran.
    arguments: ?[]const []const u256 = null,
    /// Reads of components created later, in arms of inline switches with an unknown condition.
    reads: std.ArrayList(PendingRead) = .empty,
    /// The dimensions the value of such an arm takes where its store gives them, for a `PendingRead` of an
    /// array whose lengths the template call shows only once it runs.
    shape: ?[]const usize = null,
    /// Whether `shape` is a row the arm's value is stored to, which a value of other length fills in part.
    fit: bool = false,
    /// The inline switches over arrays evaluated so far with a `PendingRead` under them, each moved into a
    /// variable.
    groups: std.ArrayList(Group) = .empty,
    /// A template body's frame (`Executor.adopt`), not a function's or a bus's.
    body: bool = false,
    /// Per array length of a declaration run in this template body, the value every run computed, or null
    /// when runs differ (`Executor.recordLength`).
    lengths: std.AutoArrayHashMapUnmanaged(api.NodeId, Length) = .empty,
    /// Where this template's first allocation from `Executor.rows` went, which `finish` frees back to.
    raw: ?Stack.Mark = null,

    pub fn find(self: *Frame, name: api.NameId) ?*Symbol {
        var index = self.symbols.items.len;
        while (index > self.shadows.items.len) {
            index -= 1;
            if (self.symbols.items[index].name == name) return &self.symbols.items[index];
        }
        return &self.symbols.items[self.latest.get(name) orelse return null];
    }

    pub fn declare(self: *Frame, gpa: std.mem.Allocator, symbol: Symbol) error{OutOfMemory}!void {
        try self.symbols.append(gpa, symbol);
        if (self.symbols.items.len - self.shadows.items.len <= 32) return;
        try self.shadows.ensureTotalCapacity(gpa, self.symbols.items.len);
        for (self.symbols.items[self.shadows.items.len..], self.shadows.items.len..) |indexed, position| {
            const slot = try self.latest.getOrPut(gpa, indexed.name);
            self.shadows.appendAssumeCapacity(if (slot.found_existing) slot.value_ptr.* + 1 else 0);
            slot.value_ptr.* = @intCast(position);
        }
    }

    pub fn truncate(self: *Frame, len: usize) void {
        while (self.shadows.items.len > len) {
            const name = self.symbols.items[self.shadows.items.len - 1].name;
            const shadowed = self.shadows.pop().?;
            if (shadowed == 0) _ = self.latest.remove(name) else self.latest.getPtr(name).?.* = shadowed - 1;
        }
        self.symbols.shrinkRetainingCapacity(len);
    }

    pub fn key(self: *Frame, count: usize) error{CapacityExceeded}!u32 {
        const first = self.next_key;
        const count32 = std.math.cast(u32, count) orelse return error.CapacityExceeded;
        self.next_key = std.math.add(u32, self.next_key, count32) catch return error.CapacityExceeded;
        return first;
    }
};

/// A variable access `name ([index])* (.member ([index])*)?`, indexes in source order.
pub const Path = struct {
    name: api.NameId,
    span: api.Span,
    before: []const api.NodeId,
    member: ?api.NameId,
    after: []const api.NodeId,
};

/// The access path of a node of the program, which only its syntax decides: `Path` without the span.
pub const Walk = struct {
    name: api.NameId,
    before: []const api.NodeId,
    member: ?api.NameId,
    after: []const api.NodeId,
};

/// Evaluated indexes; `null` when one is not a known number (`undefined` access).
pub const Indexes = ?[]const usize;

pub const Executor = struct {
    scratch: std.mem.Allocator,
    /// Cells of the values a statement computes and consumes, freed when it ends; null allocates them
    /// from `scratch`.
    stack: ?*Stack = null,
    /// Frames of function calls under execution, freed when a call leaves nothing behind but known values.
    frames: ?*Stack = null,
    /// Raw rows of the templates under execution, with their spans and the differences they come from, and
    /// their witness instructions, freed once `finish` renamed and copied them; null allocates them from
    /// `scratch`.
    rows: ?*Stack = null,
    /// Whether emitters defer constants and stores, as `run` sets it. The tags and buses lanes append to
    /// blocks directly and count the stores there, so a program using them runs without.
    deferring: bool = false,
    /// Whether statements free their values' cells and function calls their frames, as `run` sets it. The
    /// buses lane keeps values past their statement, so a program using it runs without.
    freeing: bool = false,
    program: api.Program,
    report: ?*Report,
    extensions: *const Extensions = &no_extensions,
    /// Templates, functions and buses under execution, outermost first: circom's `call_trace`. Each entry
    /// follows an `enter`, so `max_depth` bounds it.
    trace: [max_depth]api.NameId = undefined,
    trace_len: usize = 0,
    /// Witness code of functions, appended by feature handlers; published as `Plan.functions`.
    functions: std.ArrayList(ir.Function) = .empty,
    /// Without the witness plan, the allocator `functions` grows from, whose entries then have no blocks: a
    /// call frees its frame once its value is copied out. Null keeps every function's code.
    codeless: ?std.mem.Allocator = null,
    canonical: []api.NameId = &.{},
    /// Per canonical name, the first template so named and the first function root, as `prepare` finds them.
    named: []Named = &.{},
    /// Per node, one past the position in `walks` of its access path once one was walked, zero before; both
    /// grow from `scratch` as `prepare` found it, which a function call's frame never replaces.
    walk_index: []u32 = &.{},
    walks: std.ArrayList(Walk) = .empty,
    lasting: ?std.mem.Allocator = null,
    templates: std.ArrayList(Template) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    /// The first node of each template and parameters (`instance`).
    instances: std.HashMapUnmanaged(Instance, u32, Instance.Context, std.hash_map.default_max_load_percentage) = .empty,
    unknown_counter: u32 = 0,
    depth: u32 = 0,
    /// Per-elaboration state of each feature lane, null until its handler sets it; allocate it from `scratch`.
    lanes: std.EnumArray(api.features.Lane, ?*anyopaque) = .initFill(null),
    /// Condition states lent to the next template body, see `lend`.
    inherited: std.ArrayList(Condition) = .empty,
    /// The main component's file has `pragma custom_templates`, so `.r1cs` gets the custom gates sections (B42).
    custom_gates: bool = false,
    /// The code of the last `fail`, for a lane that turns the failure into run-time code.
    failed: Code = .malformed_program,
    /// The first declaration `invalidLengths` reports.
    invalid_length: ?api.Span = null,
    /// Cells a lane bound to their nodes so far (`resolveReads`), the stamp of `Component.facts`.
    binds: u64 = 0,
    /// The template each template's body last assigns to each component name (`assignedTemplates`), for
    /// the bodies `laterWire` asked about, which `walked` holds.
    assigned: std.AutoHashMapUnmanaged(Assigned, u32) = .empty,
    walked: std.AutoHashMapUnmanaged(u32, void) = .empty,

    // ------------------------------------------------------------------ support

    pub fn fail(self: *Executor, code: Code, span: ?api.Span) api.Failure {
        return self.failDetail(code, span, .{});
    }

    /// `fail` with circom's T3001 report (`add_report_to_runtime`): the message with `detail`, `found here`
    /// at `span`, the previous assignment and the call trace.
    pub fn failDetail(self: *Executor, code: Code, span: ?api.Span, detail: Detail) api.Failure {
        self.failed = code;
        const kind: DiagnosticKind, const err: api.Failure = switch (code) {
            .unsupported_feature => .{ .unsupported, error.UnsupportedFeature },
            .capacity => .{ .capacity, error.CapacityExceeded },
            else => .{ .invalid_source, error.InvalidSource },
        };
        if (self.report) |out| {
            out.code = code;
            out.diagnostic = .{ .kind = kind, .span = span, .message = detail.message orelse code.message() };
            if (out.arena) |arena| if (span) |at| if (code.reference().len > 0) {
                out.diagnostic.reference = self.runtimeReport(arena, .@"error", code, at, detail) catch return error.OutOfMemory;
            };
        }
        return err;
    }

    /// A T3002 or T3001 warning, appended to the report's warnings.
    pub fn warn(self: *Executor, code: []const u8, message: []const u8, span: api.Span) api.Failure!void {
        const out = self.report orelse return;
        const arena = out.arena orelse return;
        var reference = try self.runtimeReport(arena, .warning, .malformed_program, span, .{ .message = message });
        reference.code = code;
        try out.warnings.append(arena, reference);
    }

    fn runtimeReport(self: *Executor, arena: std.mem.Allocator, severity: api.Reference.Severity, code: Code, span: api.Span, detail: Detail) error{OutOfMemory}!api.Reference {
        var message: []const u8 = detail.message orelse code.message();
        if (detail.message == null) switch (code) {
            .missing_inputs => message = try std.fmt.allocPrint(arena, "{s}\n Missing input: {s}", .{ message, detail.name }),
            .assignment_input => message = try std.fmt.allocPrint(arena, "{s} \n Problematic input signal: {s}", .{ message, detail.name }),
            .unassigned_component_inputs => message = try std.fmt.allocPrint(arena, "Component {s} is created but not all its inputs are initialized", .{detail.name}),
            .unknown_template => message = "Every component instantiation must be resolved during the constraint generation phase. This component declaration uses a value that can be unknown during the constraint generation phase.",
            .mismatched_dimensions => if (detail.lengths) |lengths| {
                message = try std.fmt.allocPrint(arena, "{s}\n Expected length: {d}, given {d}", .{ message, lengths[0], lengths[1] });
            },
            else => {},
        };
        const labels = try arena.alloc(api.Reference.Label, if (detail.previous != null) 2 else 1);
        labels[0] = .{ .span = span, .message = "found here" };
        if (detail.previous) |previous| labels[1] = .{ .primary = false, .span = previous, .message = "This is the previous assignment to the variable" };
        var trace: std.ArrayList(u8) = .empty;
        try trace.appendSlice(arena, "call trace:\n");
        for (self.trace[0..self.trace_len], 0..) |name, depth| {
            try trace.appendNTimes(arena, ' ', depth);
            try trace.print(arena, "->{s}\n", .{self.program.names[name.index()]});
        }
        const notes = try arena.alloc([]const u8, 1);
        notes[0] = trace.items;
        return .{ .severity = severity, .code = "T3001", .message = message, .labels = labels, .notes = notes };
    }

    pub fn unsupported(self: *Executor, span: ?api.Span, text: []const u8) api.Failure {
        if (self.report) |out| {
            out.code = .unsupported_feature;
            out.diagnostic = .{ .kind = .unsupported, .span = span, .message = text };
        }
        return error.UnsupportedFeature;
    }

    pub fn malformed(self: *Executor, span: ?api.Span) api.Failure {
        return self.fail(.malformed_program, span);
    }

    /// A node no handler and no core case accepts: unsupported when a feature lane owns it.
    pub fn unhandled(self: *Executor, node: api.Node) api.Failure {
        if (api.features.owner(node.data)) |lane| return self.unsupported(node.span, api.features.unsupported(lane));
        return self.malformed(node.span);
    }

    pub fn offerStatement(self: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
        if (self.extensions == &no_extensions) return false;
        for (&self.extensions.values) |*handler| {
            const hook = handler.statement orelse continue;
            if (try hook(handler.context, self, frame, id)) return true;
        }
        return false;
    }

    pub fn offerExpression(self: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?Value {
        if (self.extensions == &no_extensions) return null;
        for (&self.extensions.values) |*handler| {
            const hook = handler.expression orelse continue;
            if (try hook(handler.context, self, frame, id)) |value| return value;
        }
        return null;
    }

    pub fn offerFinish(self: *Executor, frame: *Frame) api.Failure!void {
        if (self.extensions == &no_extensions) return;
        for (&self.extensions.values) |*handler| {
            const hook = handler.finish orelse continue;
            try hook(handler.context, self, frame);
        }
    }

    /// The allocator of cells a statement computes and consumes. A value kept past its statement needs
    /// its cells copied to `scratch`.
    pub fn transient(self: *Executor) std.mem.Allocator {
        const stack = self.stack orelse return self.scratch;
        return if (self.freeing) stack.allocator() else self.scratch;
    }

    /// A point `freeTransient` frees transient cells back to.
    pub fn transientMark(self: *Executor) ?Stack.Mark {
        const stack = self.stack orelse return null;
        return if (self.freeing) stack.mark() else null;
    }

    pub fn freeTransient(self: *Executor, mark: ?Stack.Mark) void {
        if (mark) |at| self.stack.?.restore(at);
    }

    pub fn offerDefinition(self: *Executor, id: api.NodeId) api.Failure!bool {
        for (&self.extensions.values) |*handler| {
            const hook = handler.definition orelse continue;
            if (try hook(handler.context, self, id)) return true;
        }
        return false;
    }

    /// Runs statements in order until one of them returns.
    pub fn statements(self: *Executor, frame: *Frame, items: []const api.NodeId) api.Failure!void {
        for (items) |item| {
            if (frame.returned != null) return;
            try self.statement(frame, item);
        }
    }

    pub fn get(self: *Executor, id: api.NodeId) api.Failure!api.Node {
        if (id.index() >= self.program.nodes.len) return self.malformed(null);
        return self.program.nodes[id.index()];
    }

    pub fn canon(self: *Executor, id: api.NameId, span: ?api.Span) api.Failure!api.NameId {
        if (id.index() >= self.canonical.len) return self.malformed(span);
        return self.canonical[id.index()];
    }

    pub fn nameText(self: *Executor, id: api.NameId) []const u8 {
        return self.program.names[id.index()];
    }

    pub fn enter(self: *Executor, span: ?api.Span) api.Failure!void {
        if (self.depth >= max_depth) return self.fail(.capacity, span);
        self.depth += 1;
    }

    pub fn leave(self: *Executor) void {
        self.depth -= 1;
    }

    /// The name of an input of `child` that `cell` has not assigned, for a MissingInputs report: circom takes
    /// any entry of a hash map, which is this one when only one input is missing.
    pub fn missingInput(self: *Executor, child: Node, cell: ComponentCell) []const u8 {
        for (child.declared) |declared| {
            if (declared.kind != .input) continue;
            if (cell.short == declared.name) return self.program.names[declared.name.index()];
            const count = cellCount(declared.dims) catch continue;
            for (cell.inputs[declared.first..][0..count]) |state| {
                if (state == .none) return self.program.names[declared.name.index()];
            }
        }
        return "";
    }

    /// Where a `log` run in `frame` prints under `--verbose`: null without it, and for a witness-only rerun or
    /// a speculative evaluation, which circom never executes.
    pub fn logSink(self: *Executor, frame: *const Frame) ?struct { list: *std.ArrayList(u8), arena: std.mem.Allocator } {
        const out = self.report orelse return null;
        if (!out.verbose or frame.runtime or frame.speculative != 0) return null;
        return .{ .list = &out.logs, .arena = out.arena orelse return null };
    }

    /// `--inspect` on `target <-- value` (execute.rs, `AssignSignal`): circom's T3002 warning when every cell,
    /// or some of them, could be a `<==` constraint.
    fn inspectWitness(self: *Executor, frame: *Frame, access: Path, data: @FieldType(Symbol, "data"), before: []const usize, after: []const usize, value: Value, span: api.Span) api.Failure!void {
        const out = self.report orelse return;
        const arena = out.arena orelse return;
        if (!out.inspect or frame.speculative != 0 or frame.runtime or self.templates.items[frame.template].custom) return;
        var fitting: std.ArrayList([]const u8) = .empty;
        for (value.cells, 0..) |cell, position| {
            if (cell.value == .non_quadratic) continue;
            const name: []const u8 = switch (data) {
                .signal => |index| blk: {
                    const signal = frame.signals.items[index];
                    const offset, _ = locate(signal.dims, before).?;
                    break :blk try self.cellName(self.nameText(access.name), signal.dims, offset + position);
                },
                .component => |component| blk: {
                    const cell_at = try self.componentCell(component, before, span);
                    const declared = self.nodes.items[cell_at.node.?].find(access.member.?).?;
                    const offset, _ = locate(declared.dims, after).?;
                    const at, _ = locate(component.dims, before) orelse return;
                    const prefix = try self.cellName(self.nameText(access.name), component.dims, at);
                    break :blk try std.fmt.allocPrint(self.scratch, "{s}.{s}", .{ prefix, try self.cellName(self.nameText(access.member.?), declared.dims, offset + position) });
                },
                else => continue,
            };
            try fitting.append(self.scratch, name);
        }
        if (fitting.items.len == 0) return;
        const message = if (fitting.items.len == value.cells.len)
            "Consider using <== instead of <-- to add the corresponding constraint.\n The constraint representing the assignment satisfies the R1CS format and can be added to the constraint system."
        else
            try std.fmt.allocPrint(arena, "Consider using <== instead of <-- for some of positions of the array of signals being assigned.\n The constraints representing the assignment of the positions {s} satisfy the R1CS format and can be added to the constraint system.", .{try std.mem.join(arena, ", ", fitting.items)});
        return self.warn("T3002", message, span);
    }

    /// Records a template, function or bus call for circom's call trace, after an `enter`; the caller pops
    /// it by decrementing `trace_len`.
    pub fn pushTrace(self: *Executor, name: api.NameId) void {
        self.trace[self.trace_len] = name;
        self.trace_len += 1;
    }

    /// Maps B03/B09 arithmetic failures to the reference's runtime reports.
    pub fn arithmetic(self: *Executor, err: api.Failure, span: api.Span) api.Failure {
        return switch (err) {
            error.DivisionByZero => self.fail(.division_by_zero, span),
            error.UnsupportedFeature => self.unsupported(span, "operator is not supported"),
            else => err,
        };
    }

    // ------------------------------------------------------------------ program

    /// Indexes templates by canonical name and returns the main declaration.
    pub fn prepare(self: *Executor) api.Failure!@FieldType(Data, "main") {
        const canonical = try self.scratch.alloc(api.NameId, self.program.names.len);
        var first: std.StringHashMapUnmanaged(api.NameId) = .empty;
        for (self.program.names, canonical, 0..) |name, *slot, index| {
            const entry = try first.getOrPut(self.scratch, name);
            if (!entry.found_existing) entry.value_ptr.* = try api.NameId.fromIndex(index);
            slot.* = entry.value_ptr.*;
        }
        self.canonical = canonical;
        var main: ?@FieldType(Data, "main") = null;
        var main_source: ?api.SourceId = null;
        for (self.program.roots) |root| {
            const node = try self.get(root);
            switch (node.data) {
                .template => |template| try self.templates.append(self.scratch, .{
                    .node = root,
                    .name = try self.canon(template.name, node.span),
                    .parameters = template.parameters,
                    .body = template.body,
                    .custom = template.custom,
                    .original = if (template.original) |original| try self.canon(original, node.span) else null,
                }),
                .main => |declaration| {
                    main = declaration;
                    main_source = node.span.source;
                },
                .function, .bus_definition => if (!try self.offerDefinition(root)) return self.unhandled(node),
                .include, .pragma => {},
                else => return self.malformed(node.span),
            }
        }
        self.lasting = self.scratch;
        self.named = try self.scratch.alloc(Named, canonical.len);
        @memset(self.named, .{});
        for (self.templates.items, 0..) |template, index| {
            const slot = &self.named[template.name.index()].template;
            if (slot.* == Named.none) slot.* = @intCast(index);
        }
        for (self.program.roots) |root| {
            const node = try self.get(root);
            if (node.data != .function) continue;
            const slot = &self.named[(try self.canon(node.data.function.name, node.span)).index()].function;
            if (slot.* == Named.none) slot.* = @intCast(root.index());
        }
        // `program_archive.custom_gates`: the main component's file has `pragma custom_templates`.
        if (main_source) |main_file| for (self.program.roots) |root| {
            const node = try self.get(root);
            if (node.data != .pragma or node.span.source != main_file) continue;
            const src = self.sourceOf(node.data.pragma) orelse return self.malformed(node.span);
            const text = node.data.pragma.bytes(src) catch return self.malformed(node.span);
            if (std.mem.eql(u8, text, "custom_templates")) self.custom_gates = true;
        };
        return main orelse self.malformed(null);
    }

    /// The reference keeps one `conditions_state` across template calls, saving it only around function
    /// calls: a child template starts with its creator's condition states and its loops may push and pop
    /// them. `lend` hands the caller's list to the next template body, which `adopt`s it and `release`s it
    /// when the body ends; `reclaim` takes it back.
    pub fn lend(self: *Executor, caller: *Frame) void {
        self.inherited = caller.conditions;
        caller.conditions = .empty;
    }

    pub fn reclaim(self: *Executor, caller: *Frame) void {
        caller.conditions = self.inherited;
        self.inherited = .empty;
    }

    pub fn adopt(self: *Executor, frame: *Frame) void {
        frame.body = true;
        frame.conditions = self.inherited;
        self.inherited = .empty;
    }

    pub fn release(self: *Executor, frame: *Frame) void {
        self.inherited = frame.conditions;
        frame.conditions = .empty;
    }

    pub fn templateNamed(self: *Executor, name: api.NameId) ?u32 {
        if (name.index() >= self.named.len) return null;
        const index = self.named[name.index()].template;
        return if (index == Named.none) null else index;
    }

    /// The function root named `name` (canonical), if any.
    pub fn functionNamed(self: *Executor, name: api.NameId) ?api.NodeId {
        if (name.index() >= self.named.len) return null;
        const root = self.named[name.index()].function;
        return if (root == Named.none) null else @fromBackingInt(root);
    }

    /// Executes `component main = T(args)`; returns the main node.
    pub fn run(self: *Executor, main: @FieldType(Data, "main")) api.Failure!u32 {
        var tags = false;
        var buses = false;
        for (self.program.nodes) |node| {
            const lane = api.features.owner(node.data) orelse continue;
            tags = tags or lane == .tags;
            buses = buses or lane == .buses;
        }
        self.deferring = !tags and !buses;
        self.freeing = !buses;
        const call_node = try self.get(main.initializer);
        if (call_node.data != .call) return self.malformed(call_node.span);
        var frame: Frame = .{ .template = 0, .params = &.{}, .public = &.{}, .is_main = false };
        frame.emitter.deferring = self.deferring;
        _ = try frame.emitter.block(self.scratch);
        const call = call_node.data.call;
        const template, const params = try self.callee(&frame, call, call_node.span);
        const public = try self.scratch.alloc(api.NameId, main.public_inputs.len);
        for (main.public_inputs, public) |name, *slot| slot.* = try self.canon(name, call_node.span);
        return self.execute(template, params, public, true, call_node.span);
    }

    /// Resolves a template call and its scalar arguments, which must be known.
    pub fn callee(self: *Executor, frame: *Frame, call: @FieldType(Data, "call"), span: api.Span) api.Failure!struct { u32, []const u256 } {
        const target = try self.get(call.callee);
        if (target.data != .name) return self.malformed(target.span);
        const template = self.templateNamed(try self.canon(target.data.name, target.span)) orelse
            return self.unsupported(target.span, "only template calls are supported");
        if (call.arguments.len != self.templates.items[template].parameters.len) return self.malformed(span);
        const params = try self.scratch.alloc(u256, call.arguments.len);
        for (call.arguments, params) |argument, *param| {
            const value = try self.eval(frame, argument);
            if (value.dims.len != 0) return self.unsupported(span, "array template arguments are not supported");
            const cell = value.cells[0].value;
            if (cell != .number) return self.fail(.unknown_template, span);
            param.* = cell.number;
        }
        return .{ template, params };
    }

    /// The first executed node of `template` with parameters equal to `params`.
    pub fn instance(self: *const Executor, template: u32, params: []const u256) ?u32 {
        return self.instances.get(.{ .template = template, .params = params });
    }

    /// `execute_template_call`: reuses an executed node with equal template and parameters.
    pub fn execute(self: *Executor, template: u32, params: []const u256, public: []const api.NameId, is_main: bool, span: api.Span) api.Failure!u32 {
        if (self.instance(template, params)) |index| return index;
        try self.enter(span);
        defer self.leave();
        const definition = self.templates.items[template];
        // The arrays lane runs a main with inline-array arguments as a copy of its template, traced as that.
        self.pushTrace(definition.original orelse definition.name);
        defer self.trace_len -= 1;
        var frame: Frame = .{ .template = template, .params = params, .public = public, .is_main = is_main };
        frame.emitter.deferring = self.deferring;
        if (self.rows != null) frame.emitter.lists = self.rowAllocator(&frame);
        self.adopt(&frame);
        defer self.release(&frame);
        if (self.observer()) |o| try o.begin(o.context, self, &frame);
        _ = try frame.emitter.block(self.scratch);
        try frame.marks.append(self.scratch, 0);
        for (definition.parameters, params) |name, value| {
            const variable = try self.scratch.create(Variable);
            const cells = try self.scratch.alloc(Expression, 1);
            cells[0] = .{ .number = value };
            variable.* = .{ .dims = &.{}, .cells = cells, .first_local = try frame.emitter.local(1) };
            const register = try frame.emitter.constant(self.scratch, element(value));
            try frame.emitter.emit(self.scratch, .{ .store_local = .{ .local = @fromBackingInt(variable.first_local), .value = register } });
            try frame.declare(self.scratch, .{ .name = try self.canon(name, span), .data = .{ .variable = variable } });
        }
        const body = try self.get(definition.body);
        if (body.data != .block) return self.malformed(body.span);
        var items = body.data.block;
        if (definition.original) |original| {
            // The copy's body starts with one declaration per array parameter; the body may reassign them.
            const source = self.templates.items[self.templateNamed(original) orelse return self.malformed(body.span)];
            const declared = std.math.sub(usize, source.parameters.len, definition.parameters.len) catch return self.malformed(body.span);
            if (items.len < declared) return self.malformed(body.span);
            try self.statements(&frame, items[0..declared]);
            frame.arguments = try self.mainArguments(&frame, source.parameters);
            items = items[declared..];
        }
        try self.statements(&frame, items);
        try self.offerFinish(&frame);
        for (frame.reads.items) |pending| if (!pending.resolved) return if (pending.unsized) self.unsupported(pending.span, arm_arrays) else self.fail(.uninitialized_component, pending.span);
        // `environment_check_all_components_assigned`, in declaration order.
        for (frame.components.items) |component| {
            for (component.cells) |cell| {
                if (cell.node != null and cell.remaining != 0) return self.failDetail(.unassigned_component_inputs, cell.span, .{ .name = self.program.names[component.name.index()] });
            }
        }
        const index = try self.finish(&frame);
        if (self.observer()) |o| try o.finish(o.context, self, &frame, index);
        return index;
    }

    pub fn observer(self: *const Executor) ?Observer {
        const report = self.report orelse return null;
        return report.observer;
    }

    // ------------------------------------------------------------------ statements

    pub fn statement(self: *Executor, frame: *Frame, id: api.NodeId) api.Failure!void {
        if (api.phases.enabled) api.phases.statements += 1;
        if (self.observer()) |o| try o.statement(o.context, frame, id);
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        const first = frame.emitter.virtuals;
        const mark = self.transientMark();
        try self.dispatchStatement(frame, id, node);
        frame.emitter.forget(first);
        self.freeTransient(mark);
    }

    fn dispatchStatement(self: *Executor, frame: *Frame, id: api.NodeId, node: api.Node) api.Failure!void {
        if (try self.offerStatement(frame, id)) return;
        switch (node.data) {
            .declaration => |declaration| try self.declare(frame, declaration, node.span),
            .assignment => |assignment| switch (assignment.kind) {
                .variable => try self.assignVariable(frame, assignment.target, assignment.value, node.span),
                .witness_left, .witness_right => try self.assignSignal(frame, assignment.target, assignment.value, .witness, node.span),
                .constrain_left, .constrain_right => try self.assignSignal(frame, assignment.target, assignment.value, .constrained, node.span),
            },
            .constraint => |equality| try self.constrainEqual(frame, equality.left, equality.right, node.span),
            .block => |items| {
                try frame.marks.append(self.scratch, frame.symbols.items.len);
                try self.statements(frame, items);
                frame.truncate(frame.marks.pop().?);
            },
            .initialization => |items| try self.statements(frame, items),
            .if_statement => |branch| try self.conditional(frame, branch.condition, branch.yes, branch.no),
            .assert_statement => |argument| {
                const value = try self.eval(frame, argument);
                const cell = try self.single(value, node.span);
                if (cell.value == .number and !field.language.truth(cell.value.number)) return self.fail(.false_assert, node.span);
                try frame.emitter.emit(self.scratch, .{ .assert = .{ .condition = cell.register, .span = node.span } });
            },
            .log_statement => |arguments| {
                const registers = try self.scratch.alloc(ir.LogArgument, arguments.len);
                const logs = self.logSink(frame);
                for (arguments, registers, 0..) |argument, *slot, index| {
                    defer if (logs) |sink| if (index + 1 < arguments.len) sink.list.append(sink.arena, ' ') catch {};
                    const item = try self.get(argument);
                    if (item.data == .string) {
                        // `build_log_string`: the text between the quotes.
                        const text = item.data.string.bytes(self.sourceOf(item.data.string) orelse return self.malformed(item.span)) catch return self.malformed(item.span);
                        if (text.len < 2) return self.malformed(item.span);
                        slot.* = .{ .text = text[1 .. text.len - 1] };
                        if (logs) |sink| try sink.list.appendSlice(sink.arena, slot.text);
                        continue;
                    }
                    const value = try self.eval(frame, argument);
                    const cell = try self.single(value, node.span);
                    slot.* = .{ .value = cell.register };
                    if (logs) |sink| switch (cell.value) {
                        .number => |number| try sink.list.print(sink.arena, "{d}", .{number}),
                        else => try sink.list.appendSlice(sink.arena, "Unknown"),
                    };
                }
                if (logs) |sink| try sink.list.append(sink.arena, '\n');
                try frame.emitter.emit(self.scratch, .{ .log = registers });
            },
            else => return self.unhandled(node),
        }
    }

    pub fn dimensions(self: *Executor, frame: *Frame, nodes: []const api.NodeId, span: api.Span) api.Failure![]const usize {
        const dims = try self.scratch.alloc(usize, nodes.len);
        for (nodes, dims) |dimension, *slot| {
            const value = try self.eval(frame, dimension);
            const cell = try self.single(value, span);
            if (cell.value != .number) return self.fail(.unknown_dimension, span);
            slot.* = std.math.cast(usize, cell.value.number) orelse return self.fail(.array_size_too_big, span);
        }
        _ = try cellCount(dims);
        return dims;
    }

    /// Records the lengths `dims` of `declaration` in a template body's `Frame.lengths`. A length that is not a
    /// number literal becomes one in the instance's code when every run computed it alike (`apply_computed`);
    /// one that runs computed differently stays an expression, which `compute_vct` reports (`invalidLengths`).
    pub fn recordLengths(self: *Executor, frame: *Frame, declaration: @FieldType(Data, "declaration"), dims: []const usize, span: api.Span) api.Failure!void {
        if (!frame.body) return;
        for (declaration.dimensions, dims) |dimension, value| {
            if ((try self.get(dimension)).data == .number) continue;
            const entry = try frame.lengths.getOrPut(self.scratch, dimension);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .value = value, .span = span, .uniform = declaration.kind == .variable and declaration.zeroed };
            } else if (entry.value_ptr.value != value) entry.value_ptr.value = null;
        }
    }

    /// `compute_vct` (compute_constants.rs): a T2033 report per length `recordLengths` saw vary, at its
    /// declaration, in the template's code order, and again for the uniform array zeroing a variable. Reports
    /// go to `Report.lengths`, the first span to `invalid_length` without an arena.
    fn invalidLengths(self: *Executor, frame: *Frame) api.Failure!void {
        var varied: std.ArrayList(Length) = .empty;
        for (frame.lengths.values()) |length| if (length.value == null) try varied.append(self.scratch, length);
        if (varied.items.len == 0) return;
        std.mem.sort(Length, varied.items, {}, struct {
            fn less(_: void, a: Length, b: Length) bool {
                return a.span.start < b.span.start;
            }
        }.less);
        if (self.invalid_length == null) self.invalid_length = varied.items[0].span;
        const out = self.report orelse return;
        const arena = out.arena orelse return;
        for (varied.items) |length| for (0..@as(usize, if (length.uniform) 2 else 1)) |_| {
            try out.lengths.append(arena, .{ .code = "T2033", .message = "Invalid array size", .first = .{ .span = length.span, .message = "This expression can not be used as an array size" } });
        };
    }

    pub fn declare(self: *Executor, frame: *Frame, declaration: @FieldType(Data, "declaration"), span: api.Span) api.Failure!void {
        const name = try self.canon(declaration.name, span);
        if (declaration.anonymous) {
            // `execute_anonymous_component_declaration`: the dimension is not evaluated here.
            if (declaration.kind != .component or declaration.dimensions.len != 1 or declaration.initializer != null) return self.malformed(span);
            if (frame.unknown) return self.fail(.declaration_in_unknown, span);
            const component = try self.scratch.create(Component);
            component.* = .{ .name = name, .dims = &.{}, .cells = &.{}, .anonymous = true };
            component.dims = &component.length;
            try frame.components.append(self.scratch, component);
            try frame.declare(self.scratch, .{ .name = name, .data = .{ .component = component } });
            return;
        }
        const dims = try self.dimensions(frame, declaration.dimensions, span);
        try self.recordLengths(frame, declaration, dims, span);
        const count = try cellCount(dims);
        switch (declaration.kind) {
            .variable => {
                const variable = try self.scratch.create(Variable);
                const cells = try self.scratch.alloc(Expression, count);
                @memset(cells, .non_quadratic);
                variable.* = .{ .dims = dims, .cells = cells, .first_local = try frame.emitter.local(count) };
                try frame.declare(self.scratch, .{ .name = name, .data = .{ .variable = variable } });
                if (declaration.initializer) |initializer| {
                    try self.storeVariable(frame, variable, &.{}, initializer, span);
                } else {
                    // `split_declaration_into_single_nodes` adds `x = 0`, so the cells are zero unless the
                    // store happens in an unknown block. Under `--no_init` they stay `NonQuadratic` and the
                    // witness reads zero.
                    if (!frame.unknown and declaration.zeroed) @memset(cells, .{ .number = 0 });
                    const zero = try frame.emitter.constant(self.scratch, element(0));
                    for (0..count) |index| try frame.emitter.emit(self.scratch, .{ .store_local = .{ .local = @fromBackingInt(variable.first_local + @as(u32, @intCast(index))), .value = zero } });
                }
            },
            .signal_input, .signal_output, .signal_internal => {
                if (frame.unknown) return self.fail(.declaration_in_unknown, span);
                const kind: ir.SignalKind = switch (declaration.kind) {
                    .signal_input => .input,
                    .signal_output => .output,
                    else => .intermediate,
                };
                const states = try self.scratch.alloc(Assignment, count);
                @memset(states, if (kind == .input) Assignment{ .assigned = null } else .none);
                const index: u32 = @intCast(frame.signals.items.len);
                try frame.signals.append(self.scratch, .{ .name = name, .kind = kind, .dims = dims, .first_key = try frame.key(count), .states = states });
                try frame.declare(self.scratch, .{ .name = name, .data = .{ .signal = index } });
            },
            .component => {
                if (frame.unknown) return self.fail(.declaration_in_unknown, span);
                const component = try self.scratch.create(Component);
                const cells = try self.scratch.alloc(ComponentCell, count);
                @memset(cells, .{});
                component.* = .{ .name = name, .dims = dims, .cells = cells };
                try frame.components.append(self.scratch, component);
                try frame.declare(self.scratch, .{ .name = name, .data = .{ .component = component } });
                if (declaration.initializer) |initializer| try self.createComponent(frame, component, &.{}, initializer, span);
            },
        }
    }

    /// The access path of node `id` walked before, if any.
    pub fn walkOf(self: *const Executor, id: api.NodeId) ?Walk {
        if (id.index() >= self.walk_index.len) return null;
        const position = self.walk_index[id.index()];
        return if (position == 0) null else self.walks.items[position - 1];
    }

    /// Keeps the access path `walk` of node `id` for `walkOf`, its indexes copied out of the statement's cells.
    pub fn remember(self: *Executor, id: api.NodeId, walk: Walk) error{OutOfMemory}!Walk {
        const lasting = self.lasting orelse return walk;
        if (self.walk_index.len == 0) {
            self.walk_index = try lasting.alloc(u32, self.program.nodes.len);
            @memset(self.walk_index, 0);
        }
        const nodes = try lasting.alloc(api.NodeId, walk.before.len + walk.after.len);
        @memcpy(nodes[0..walk.before.len], walk.before);
        @memcpy(nodes[walk.before.len..], walk.after);
        const kept: Walk = .{ .name = walk.name, .before = nodes[0..walk.before.len], .member = walk.member, .after = nodes[walk.before.len..] };
        try self.walks.append(lasting, kept);
        self.walk_index[id.index()] = @intCast(self.walks.items.len);
        return kept;
    }

    pub fn path(self: *Executor, id: api.NodeId) api.Failure!Path {
        if (self.walkOf(id)) |walk| return .{ .name = walk.name, .span = (try self.get(id)).span, .before = walk.before, .member = walk.member, .after = walk.after };
        var accesses: std.ArrayList(api.NodeId) = .empty;
        var member: ?api.NameId = null;
        var split: usize = 0;
        var current = id;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            const node = try self.get(current);
            if (steps >= max_depth) return self.fail(.capacity, node.span);
            switch (node.data) {
                .name => |name| {
                    std.mem.reverse(api.NodeId, accesses.items);
                    const before = if (member == null) accesses.items.len else accesses.items.len - split;
                    const walk = try self.remember(id, .{
                        .name = try self.canon(name, node.span),
                        .before = accesses.items[0..before],
                        .member = member,
                        .after = accesses.items[before..],
                    });
                    return .{ .name = walk.name, .span = (try self.get(id)).span, .before = walk.before, .member = walk.member, .after = walk.after };
                },
                .index => |index| {
                    try accesses.append(self.transient(), index.index);
                    current = index.base;
                },
                .member => |access| {
                    if (member != null) return self.unsupported(node.span, "tag and bus field accesses are not supported");
                    member = try self.canon(access.name, node.span);
                    split = accesses.items.len;
                    current = access.base;
                },
                else => return self.malformed(node.span),
            }
        }
    }

    /// `treat_accessing`: indexes must be known numbers to address a cell; one past the host range is
    /// out of bounds (`valid_indexing`).
    pub fn indexes(self: *Executor, frame: *Frame, nodes: []const api.NodeId, span: api.Span) api.Failure!Indexes {
        const result = try self.transient().alloc(usize, nodes.len);
        var known = true;
        for (nodes, result) |node, *slot| {
            const value = try self.eval(frame, node);
            const cell = try self.single(value, span);
            if (cell.value != .number) {
                known = false;
                continue;
            }
            slot.* = std.math.cast(usize, cell.value.number) orelse return self.fail(.out_of_bounds, span);
        }
        return if (known) result else null;
    }

    pub fn requireKnown(self: *Executor, access: Indexes, span: api.Span) api.Failure![]const usize {
        return access orelse self.unsupported(span, "array indexes unknown at constraint generation are not supported");
    }

    pub fn storeVariable(self: *Executor, frame: *Frame, variable: *Variable, at: []const usize, value_node: api.NodeId, span: api.Span) api.Failure!void {
        const value = try self.eval(frame, value_node);
        const offset, const rest = locate(variable.dims, at) orelse return self.fail(.out_of_bounds, span);
        if (!std.mem.eql(usize, rest, value.dims)) {
            if (value.dims.len > rest.len) return self.fail(.out_of_bounds, span);
            return self.unsupported(span, "variable assignments of a different shape are not supported");
        }
        for (value.cells, 0..) |cell, index| {
            variable.cells[offset + index] = if (frame.unknown) .non_quadratic else cell.value;
            try frame.emitter.emit(self.scratch, .{ .store_local = .{ .local = @fromBackingInt(variable.first_local + @as(u32, @intCast(offset + index))), .value = cell.register } });
        }
    }

    pub fn assignVariable(self: *Executor, frame: *Frame, target: api.NodeId, value: api.NodeId, span: api.Span) api.Failure!void {
        const access = try self.path(target);
        const symbol = frame.find(access.name) orelse return self.malformed(span);
        switch (symbol.data) {
            .variable => |variable| {
                if (access.member != null) return self.malformed(span);
                const at = try self.requireKnown(try self.indexes(frame, access.before, span), span);
                try self.storeVariable(frame, variable, at, value, span);
            },
            .component => |component| {
                if (access.member != null) return self.malformed(span);
                const at = try self.requireKnown(try self.indexes(frame, access.before, span), span);
                try self.createComponent(frame, component, at, value, span);
            },
            .signal => return self.malformed(span),
        }
    }

    /// `c = T(args)`: with no tagged inputs the child runs at once (`is_ready_initialize`), then the
    /// connexion is recorded under the full symbol (`add_arrow`).
    pub fn createComponent(self: *Executor, frame: *Frame, component: *Component, at: []const usize, value_node: api.NodeId, span: api.Span) api.Failure!void {
        const call_node = try self.get(value_node);
        if (call_node.data != .call) return self.unsupported(call_node.span, "only template calls initialize components");
        const template, const params = try self.callee(frame, call_node.data.call, call_node.span);
        if (frame.unknown) return self.unsupported(span, "components created under unknown conditions are not supported");
        if (at.len != component.dims.len) return self.unsupported(span, "partial component array assignments are not supported");
        try self.reserveAnonymous(component, at);
        const offset, _ = locate(component.dims, at) orelse return self.fail(.out_of_bounds, span);
        const cell = &component.cells[offset];
        if (cell.node != null) return self.fail(.component_assigned_twice, span);
        self.lend(frame);
        const executed = self.execute(template, params, &.{}, false, span);
        self.reclaim(frame);
        const child_index = try executed;
        const child = self.nodes.items[child_index];
        const inputs = try self.scratch.alloc(Assignment, child.locals.len);
        for (inputs, child.locals) |*state, local| state.* = if (local.kind == .input) .none else .{ .assigned = null };
        const keys = try self.scratch.alloc(u32, child.locals.len);
        @memset(keys, 0);
        const slot = frame.emitter.slots;
        frame.emitter.slots += 1;
        cell.* = .{ .node = child_index, .slot = slot, .span = span, .inputs = inputs, .keys = keys, .remaining = child.inputs };
        self.created(component, child);
        try self.resolvePending(frame, cell);
        try frame.slots.append(self.scratch, @intCast(frame.links.items.len));
        try frame.links.append(self.scratch, .{ .component = component, .name = self.nameText(component.name), .indexes = try self.scratch.dupe(usize, at), .cell = @intCast(offset) });
        try frame.emitter.emit(self.scratch, .{ .create_component = .{ .slot = @fromBackingInt(slot), .span = span } });
    }

    /// Grows an anonymous component array so `at` addresses a cell. The reference keeps one cell and only
    /// names each creation by the counter, which never repeats an index, so the cells are those names.
    pub fn reserveAnonymous(self: *Executor, component: *Component, at: []const usize) api.Failure!void {
        if (!component.anonymous or at.len != 1 or at[0] < component.cells.len) return;
        const length = std.math.add(usize, at[0], 1) catch return error.CapacityExceeded;
        _ = try cellCount(&.{length});
        if (length > component.spare.len) {
            const spare = try self.scratch.alloc(ComponentCell, @max(length, component.spare.len *| 2, 8));
            @memcpy(spare[0..component.cells.len], component.cells);
            component.spare = spare;
        }
        @memset(component.spare[component.cells.len..length], .{});
        component.cells = component.spare[0..length];
        component.length = .{length};
    }

    /// Adds a cell `createComponent` bound to `child` to the facts of `component`.
    pub fn created(self: *Executor, component: *Component, child: Node) void {
        if (component.stamp == self.binds) for (component.facts.items) |*facts| facts.add(child);
    }

    /// How the created cells of `component` declare `member`, kept on the component across creations
    /// (`createComponent`) and folded again over every cell once a lane binds a cell.
    pub fn memberFacts(self: *Executor, component: *Component, member: api.NameId) error{OutOfMemory}!*const MemberFacts {
        if (component.stamp != self.binds) {
            for (component.facts.items) |*facts| facts.* = fold(self, component, facts.member);
            component.stamp = self.binds;
        }
        for (component.facts.items) |*facts| if (facts.member == member) return facts;
        try component.facts.append(self.scratch, fold(self, component, member));
        return &component.facts.items[component.facts.items.len - 1];
    }

    fn fold(self: *Executor, component: *Component, member: api.NameId) MemberFacts {
        var facts: MemberFacts = .{ .member = member };
        for (component.cells) |cell| facts.add(self.nodes.items[cell.node orelse continue]);
        return facts;
    }

    pub fn currentState(self: *Executor, frame: *Frame, span: api.Span) api.Failure!Assignment {
        if (frame.conditions.items.len == 0) return .{ .assigned = span };
        return .{ .might = .{ .conditions = try self.scratch.dupe(Condition, frame.conditions.items), .span = span } };
    }

    /// `perform_signal_assignment` on the cells of one target.
    pub fn markAssigned(self: *Executor, states: []Assignment, state: Assignment, span: api.Span) api.Failure!void {
        for (states) |*previous| {
            switch (previous.*) {
                .none => previous.* = state,
                .assigned => |earlier| return self.failDetail(.signal_assigned_twice, span, .{ .previous = earlier }),
                .might => |old| switch (state) {
                    .assigned => return self.failDetail(.signal_assigned_twice, span, .{ .previous = old.span }),
                    .might => |new| {
                        const shared = @min(old.conditions.len, new.conditions.len);
                        var subset = true;
                        var until_last = false;
                        var branches = false;
                        for (0..shared) |i| {
                            if (std.meta.eql(old.conditions[i], new.conditions[i])) continue;
                            subset = false;
                            if (old.conditions[i].counter == new.conditions[i].counter) {
                                branches = true;
                                if (i == shared - 1 and old.conditions.len == new.conditions.len) until_last = true;
                            }
                            break;
                        }
                        if (subset) return self.failDetail(.signal_assigned_twice, span, .{ .previous = old.span });
                        if (until_last) {
                            previous.* = if (new.conditions.len == 1)
                                .{ .assigned = new.span }
                            else
                                .{ .might = .{ .conditions = new.conditions[0 .. shared - 1], .span = new.span } };
                        } else if (branches) {
                            previous.* = state;
                        } else return self.failDetail(.signal_assigned_twice, span, .{ .previous = old.span });
                    },
                    .none => unreachable,
                },
            }
        }
    }

    /// `check_correct_dims` with `is_strict`: the value must fill the addressed cells exactly.
    pub fn checkDims(self: *Executor, target: []const usize, at: []const usize, given: []const usize, span: api.Span) api.Failure![]const usize {
        if (at.len + given.len > target.len) return self.fail(.out_of_bounds, span);
        for (at, target[0..at.len]) |index, length| if (index >= length) return self.fail(.out_of_bounds, span);
        const rest = target[at.len..];
        for (given, rest[0..given.len]) |a, b| if (a != b) return self.failDetail(.mismatched_dimensions, span, .{ .lengths = .{ b, a } });
        if (given.len != rest.len) return self.unsupported(span, "assigning a value to a larger signal array is not supported");
        return rest;
    }

    /// `check_correct_dims` as `perform_signal_assignment` runs it: only the value's own dimensions are
    /// compared, so a value the reference folded to fewer dimensions (a call over one `NonQuadratic` cell of
    /// an array read through an unknown index) passes, and every addressed cell, counted here, is assigned.
    fn coveredCells(self: *Executor, target: []const usize, at: []const usize, given: []const usize, span: api.Span) api.Failure!usize {
        if (at.len + given.len > target.len) return self.fail(.out_of_bounds, span);
        for (at, target[0..at.len]) |index, length| if (index >= length) return self.fail(.out_of_bounds, span);
        const rest = target[at.len..];
        for (given, rest[0..given.len]) |a, b| if (a != b) return self.failDetail(.mismatched_dimensions, span, .{ .lengths = .{ b, a } });
        return cellCount(rest);
    }

    pub fn assignSignal(self: *Executor, frame: *Frame, target: api.NodeId, value_node: api.NodeId, origin: ir.Origin, span: api.Span) api.Failure!void {
        const access = try self.path(target);
        const symbol = frame.find(access.name) orelse return self.malformed(span);
        const before = try self.requireKnown(try self.indexes(frame, access.before, span), span);
        const after = if (access.member != null) try self.requireKnown(try self.indexes(frame, access.after, span), span) else &.{};
        return self.assignValue(frame, access, symbol, before, after, try self.eval(frame, value_node), origin, span);
    }

    /// `assignSignal` once the target's known indexes and the value are evaluated, in that order.
    pub fn assignValue(self: *Executor, frame: *Frame, access: Path, symbol: *Symbol, before: []const usize, after: []const usize, value: Value, origin: ir.Origin, span: api.Span) api.Failure!void {
        const state = try self.currentState(frame, span);
        // Keys of the assigned cells, then the witness stores.
        var keys: []u32 = undefined;
        switch (symbol.data) {
            .signal => |index| {
                if (access.member != null) return self.malformed(span);
                const signal = &frame.signals.items[index];
                if (signal.kind == .input) return self.failDetail(.assignment_input, span, .{ .name = self.program.names[access.name.index()] });
                const covered = try self.coveredCells(signal.dims, before, value.dims, span);
                const offset, _ = locate(signal.dims, before).?;
                try self.markAssigned(signal.states[offset .. offset + covered], state, span);
                keys = try self.scratch.alloc(u32, value.cells.len);
                for (keys, value.cells, 0..) |*slot, cell, position| {
                    slot.* = signal.first_key + @as(u32, @intCast(offset + position));
                    try frame.emitter.emit(self.scratch, .{ .store_signal = .{ .signal = .{ .offset = slot.* }, .value = cell.register, .origin = origin, .span = span } });
                }
            },
            .component => |component| {
                const member = access.member orelse return self.malformed(span);
                const cell = try self.componentCell(component, before, span);
                if (cell.node == null) return self.fail(.uninitialized_component_assignment, span);
                const child = self.nodes.items[cell.node.?];
                const declared = child.find(member) orelse return self.malformed(span);
                if (declared.kind != .input) return self.fail(.assignment_output, span);
                const covered = try self.coveredCells(declared.dims, after, value.dims, span);
                const offset, _ = locate(declared.dims, after).?;
                const first = declared.first + @as(u32, @intCast(offset));
                try self.markAssigned(cell.inputs[first .. first + covered], state, span);
                // The input's count of cells left drops by the value's cells alone (`update_unassigned_inputs`).
                if (covered > value.cells.len and cell.short == null) cell.short = declared.name;
                keys = try self.scratch.alloc(u32, value.cells.len);
                for (keys, value.cells, 0..) |*slot, item, position| {
                    const local = first + @as(u32, @intCast(position));
                    slot.* = try componentKey(frame, cell, local);
                    cell.remaining -|= 1;
                    const trigger: ir.Trigger = if (frame.unknown) .unknown else if (cell.remaining == 0) .last else .not_last;
                    try frame.emitter.emit(self.scratch, .{ .store_signal = .{
                        .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = local },
                        .value = item.register,
                        .origin = origin,
                        .trigger = trigger,
                        .span = span,
                    } });
                }
            },
            .variable => return self.malformed(span),
        }
        if (origin != .constrained) return self.inspectWitness(frame, access, symbol.data, before, after, value, span);
        if (frame.unknown) return self.fail(.constraint_in_unknown, span);
        for (value.cells, keys) |cell, key| {
            if (cell.value == .non_quadratic) return self.fail(.non_quadratic, span);
            try self.addSignalRow(frame, key, cell.value, span);
        }
    }

    /// `addRow` of the difference of the signal of `key` and a quadratic `value`, built without the difference.
    pub fn addSignalRow(self: *Executor, frame: *Frame, key: u32, value: Expression, span: api.Span) api.Failure!void {
        const gpa = self.rowAllocator(frame);
        const row = signalRow(gpa, signalId(key), value) catch |err| return self.arithmetic(err, span);
        try frame.rows.append(gpa, row);
        try frame.spans.append(gpa, span);
    }

    pub fn addRow(self: *Executor, frame: *Frame, difference: Expression, span: api.Span) api.Failure!void {
        const gpa = self.rowAllocator(frame);
        const row = (constraint.fromExpression(gpa, difference) catch |err| return self.arithmetic(err, span)) orelse
            return self.fail(.non_quadratic, span);
        try frame.rows.append(gpa, row);
        try frame.spans.append(gpa, span);
    }

    /// The allocator of `frame`'s raw rows and witness instructions, which `finish` frees once it renamed and
    /// copied them.
    pub fn rowAllocator(self: *Executor, frame: *Frame) std.mem.Allocator {
        const rows = self.rows orelse return self.scratch;
        if (frame.raw == null) frame.raw = rows.mark();
        return rows.allocator();
    }

    pub fn constrainEqual(self: *Executor, frame: *Frame, left_node: api.NodeId, right_node: api.NodeId, span: api.Span) api.Failure!void {
        if (frame.unknown) return self.fail(.constraint_in_unknown, span);
        const left = try self.eval(frame, left_node);
        const right = try self.eval(frame, right_node);
        if (left.dims.len != right.dims.len) return self.fail(.out_of_bounds, span);
        for (left.dims, right.dims) |a, b| if (a != b) return self.failDetail(.mismatched_dimensions, span, .{ .lengths = .{ a, b } });
        for (left.cells, right.cells) |l, r| {
            const difference = expression.sub(self.rowAllocator(frame), l.value, r.value) catch |err| return self.arithmetic(err, span);
            if (difference == .non_quadratic) return self.fail(.non_quadratic, span);
            try self.addRow(frame, difference, span);
            try frame.emitter.emit(self.scratch, .{ .check_constraint = .{ .left = l.register, .right = r.register, .span = span } });
        }
    }

    /// `execute_conditional_statement`: a known condition runs one branch; an unknown one runs both
    /// under `BlockType::Unknown`, each into its own witness block.
    pub fn conditional(self: *Executor, frame: *Frame, condition_node: api.NodeId, yes: api.NodeId, no: ?api.NodeId) api.Failure!void {
        const span = (try self.get(condition_node)).span;
        const condition = try self.single(try self.eval(frame, condition_node), span);
        if (condition.value == .number) {
            if (field.language.truth(condition.value.number)) return self.statement(frame, yes);
            if (no) |other| return self.statement(frame, other);
            return;
        }
        const previous_unknown = frame.unknown;
        frame.unknown = true;
        defer frame.unknown = previous_unknown;
        try frame.conditions.append(self.scratch, .{ .counter = self.unknown_counter, .branch = true });
        self.unknown_counter += 1;
        defer _ = frame.conditions.pop();
        const parent = frame.emitter.current;
        const then_block = try frame.emitter.block(self.scratch);
        frame.emitter.current = then_block.index();
        try self.statement(frame, yes);
        var else_block: ?ir.BlockId = null;
        if (no) |other| {
            frame.conditions.items[frame.conditions.items.len - 1].branch = false;
            else_block = try frame.emitter.block(self.scratch);
            frame.emitter.current = else_block.?.index();
            try self.statement(frame, other);
        }
        frame.emitter.current = parent;
        try frame.emitter.emit(self.scratch, .{ .branch = .{ .condition = condition.register, .then = then_block, .otherwise = else_block } });
    }

    // ------------------------------------------------------------------ expressions

    pub fn single(self: *Executor, value: Value, span: api.Span) api.Failure!Cell {
        if (value.dims.len != 0) return self.malformed(span);
        return value.cells[0];
    }

    /// The first cell of `value`, a zero for an array of no cells.
    fn firstCell(self: *Executor, frame: *Frame, value: Value) api.Failure!Cell {
        if (value.cells.len > 0) return value.cells[0];
        return .{ .value = .{ .number = 0 }, .register = try self.constant(frame, 0) };
    }

    pub fn scalar(self: *Executor, value: Expression, register: ir.Register) api.Failure!Value {
        const cells = try self.transient().alloc(Cell, 1);
        cells[0] = .{ .value = value, .register = register };
        return .{ .dims = &.{}, .cells = cells };
    }

    pub fn constant(self: *Executor, frame: *Frame, value: u256) api.Failure!ir.Register {
        return frame.emitter.constant(self.scratch, element(value));
    }

    pub fn componentCell(self: *Executor, component: *Component, at: []const usize, span: api.Span) api.Failure!*ComponentCell {
        if (at.len != component.dims.len) return self.unsupported(span, "partial component array accesses are not supported");
        const offset, _ = locate(component.dims, at) orelse return self.fail(.out_of_bounds, span);
        return &component.cells[offset];
    }

    /// A signal of `cell`, not created yet, read in an arm the reference never evaluates: one load per cell of
    /// `dims`, naming a marker slot until `resolveReads` gives them the cell's slot and the signal's offsets.
    pub fn pendingRead(self: *Executor, frame: *Frame, cell: *ComponentCell, signal: Lookup, dims: []const usize, span: api.Span) api.Failure!Value {
        const marker = std.math.sub(u32, std.math.maxInt(u32), std.math.cast(u32, frame.reads.items.len) orelse return error.CapacityExceeded) catch return error.CapacityExceeded;
        const shape = try self.scratch.dupe(usize, dims);
        try frame.reads.append(self.scratch, .{ .cell = cell, .signal = signal, .dims = shape, .span = span, .marker = marker, .fit = frame.fit });
        const cells = try self.transient().alloc(Cell, try cellCount(shape));
        for (cells, 0..) |*item, position| {
            const out = try frame.emitter.register();
            if (position == 0) frame.reads.items[frame.reads.items.len - 1].first = out;
            try frame.emitter.emit(self.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .owner = .{ .component = @fromBackingInt(marker) }, .offset = @intCast(position) }, .span = span } });
            item.* = .{ .value = .non_quadratic, .register = out };
        }
        return .{ .dims = shape, .cells = cells };
    }

    /// A `pendingRead` of signal `member` at known indexes `after` of `cell` of `component`, its dimensions the
    /// ones `laterWire` and `laterDims` find.
    pub fn laterRead(self: *Executor, frame: *Frame, component: *Component, cell: *ComponentCell, member: api.NameId, after: []const usize, span: api.Span) api.Failure!Value {
        const dims: ?[]const usize = dims: {
            const wire = try self.laterWire(frame, component.name, &.{member}) orelse break :dims &.{};
            break :dims try self.laterDims(frame, wire, after.len);
        };
        const value = try self.pendingRead(frame, cell, .{ .member = .{ .name = member, .after = try self.scratch.dupe(usize, after) } }, dims orelse &.{}, span);
        if (dims == null) frame.reads.items[frame.reads.items.len - 1].unsized = true;
        return value;
    }

    /// The arm of an inline switch `value` is, given the lengths of `Frame.reads` and `Frame.groups` before its
    /// evaluation: the read or the switch whose first cell it holds, or else a value of its own cells.
    pub fn armOf(frame: *Frame, value: Value, reads: usize, groups: usize) Arm {
        if (value.cells.len == 0) return .{ .cells = 0 };
        const register = value.cells[0].register;
        for (frame.reads.items[reads..], reads..) |pending, index| {
            if (pending.first == register and pending.group == 0) return .{ .read = index };
        }
        for (frame.groups.items[groups..], groups..) |found, index| {
            if (found.loaded == register and found.parent == 0 and found.row == null) return .{ .group = index };
        }
        return .{ .cells = value.cells.len };
    }

    /// Records an inline switch moved into the variable of `width` cells at `local`, its arms `arms` in `blocks`
    /// and `loaded` the first cell of its value.
    pub fn addGroup(self: *Executor, frame: *Frame, local: u32, width: usize, loaded: ?ir.Register, arms: [2]Arm, blocks: [2]ir.BlockId) api.Failure!void {
        try frame.groups.append(self.scratch, .{ .local = local, .width = width, .loaded = loaded, .arms = arms, .blocks = blocks });
        const id = std.math.cast(u32, frame.groups.items.len) orelse return error.CapacityExceeded;
        for (arms) |arm| switch (arm) {
            .cells => {},
            .read => |index| frame.reads.items[index].group = id,
            .group => |index| frame.groups.items[index].parent = id,
        };
    }

    /// Marks the switch whose value `value` is, among those evaluated since `Frame.groups` had `groups`, as
    /// stored to a row of `row` cells.
    pub fn storedGroup(frame: *Frame, value: Value, groups: usize, row: usize) void {
        switch (armOf(frame, value, frame.reads.items.len, groups)) {
            .group => |index| frame.groups.items[index].row = row,
            .cells, .read => {},
        }
    }

    /// The switch stored to a row that the switch numbered `id` is an arm of, at any depth, or is.
    fn storedOver(frame: *Frame, id: u32) ?usize {
        var at = id;
        while (at != 0) {
            const found = frame.groups.items[at - 1];
            if (found.parent == 0) return if (found.row != null) at - 1 else null;
            at = found.parent;
        }
        return null;
    }

    /// The cells `arm` holds in the reference's code: a switch's variable is as long as its first arm.
    fn armLength(frame: *Frame, arm: Arm) usize {
        var at = arm;
        while (true) switch (at) {
            .cells => |cells| return cells,
            .read => |index| return frame.reads.items[index].cells,
            .group => |index| at = frame.groups.items[index].arms[0],
        };
    }

    /// The cells `arm` was emitted with.
    fn armWidth(frame: *Frame, arm: Arm) api.Failure!usize {
        return switch (arm) {
            .cells => |cells| cells,
            .read => |index| cellCount(frame.reads.items[index].dims),
            .group => |index| frame.groups.items[index].width,
        };
    }

    /// Whether every read under `arm` is resolved.
    fn armResolved(frame: *Frame, arm: Arm) bool {
        return switch (arm) {
            .cells => true,
            .read => |index| frame.reads.items[index].resolved,
            .group => |index| armResolved(frame, frame.groups.items[index].arms[0]) and armResolved(frame, frame.groups.items[index].arms[1]),
        };
    }

    /// The span of the read that gives `arm` its length, if one does.
    fn armSpan(frame: *Frame, arm: Arm) ?api.Span {
        var at = arm;
        while (true) switch (at) {
            .cells => return null,
            .read => |index| return frame.reads.items[index].span,
            .group => |index| at = frame.groups.items[index].arms[0],
        };
    }

    /// Gives the loads `pendingRead` emitted for `cell`, now created, its slot and their signals' offsets. A
    /// signal of fewer cells than the loads, stored to a row (`PendingRead.fit`), fills its first cells: the
    /// reference's code copies the signal's length, so a load past it reads back the cell its store writes, or
    /// zero for a signal row. One of more cells fills the row, the code copying what both hold. Indexes out of
    /// bounds fail when the witness reaches the loads, as in `speculate`. A read under a switch stored to a row
    /// (`Group`) takes any length, the switches' variables deciding what the store copies (`settle`).
    pub fn resolveReads(self: *Executor, frame: *Frame, cell: *ComponentCell) api.Failure!void {
        self.binds += 1;
        return self.resolvePending(frame, cell);
    }

    /// `resolveReads` of a cell `createComponent` bound, which keeps its component's facts.
    fn resolvePending(self: *Executor, frame: *Frame, cell: *ComponentCell) api.Failure!void {
        var found = false;
        for (frame.reads.items) |*pending| {
            if (pending.cell != cell or pending.resolved) continue;
            if (pending.unsized) return self.unsupported(pending.span, arm_arrays);
            // The stores taking the loads are in their blocks before any is read back.
            if (!found) try frame.emitter.flush(self.scratch);
            found = true;
            pending.resolved = true;
            const marker: ir.Slot = @fromBackingInt(pending.marker);
            const wanted = try cellCount(pending.dims);
            const stored = storedOver(frame, pending.group) != null;
            const local: u32, const cells: usize = switch (pending.signal) {
                .member => |member| local: {
                    const child = self.nodes.items[cell.node orelse return self.malformed(pending.span)];
                    const declared = child.find(member.name) orelse return self.malformed(pending.span);
                    if (declared.kind == .intermediate) return self.malformed(pending.span);
                    const offset, const rest = locate(declared.dims, member.after) orelse {
                        try self.failReads(frame, marker);
                        pending.cells = wanted;
                        continue;
                    };
                    const cells = try cellCount(rest);
                    if (!std.mem.eql(usize, rest, pending.dims) and !pending.fit and !(stored and alignedRows(pending, rest))) return self.unsupported(pending.span, arm_arrays);
                    break :local .{ declared.first + @as(u32, @intCast(offset)), cells };
                },
                .lane => |lane| local: {
                    const first, const cells = try lane.offset(lane.context, self, frame, cell, pending.span);
                    if (cells != wanted and !pending.fit and !(stored and pending.dims.len == 1)) return self.unsupported(pending.span, arm_arrays);
                    break :local .{ first, cells };
                },
            };
            for (frame.emitter.blocks.items) |*list| for (list.items, 0..) |*instruction, index| switch (instruction.*) {
                .load_signal => |*op| if (op.signal.owner == .component and op.signal.owner.component == marker) {
                    if (op.signal.offset < cells) {
                        op.signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = local + op.signal.offset };
                        continue;
                    }
                    // Under a stored switch its store writes a cell of a switch's variable that no store reads
                    // (a first arm, the variable being as long as it) or that `settle` fails before reading.
                    instruction.* = if (stored)
                        .{ .constant = .{ .result = op.result, .value = element(0) } }
                    else
                        readBack(list.items[index + 1 ..], op.result) orelse return self.unsupported(pending.span, arm_arrays);
                },
                else => {},
            };
            pending.cells = cells;
        }
        if (!found) return;
        for (frame.groups.items, 0..) |*stored, index| {
            if (stored.row == null or stored.settled or !armResolved(frame, .{ .group = index })) continue;
            stored.settled = true;
            try self.settle(frame, index);
        }
    }

    /// Once every read under the switch at `index` of `Frame.groups`, stored to a row, is resolved: the store
    /// copies as many cells as the row and the switch's variable both have, so a load of that variable past
    /// its length reads back the cell its store writes, or zero for a signal row. A second arm, at any depth,
    /// that is shorter than that count leaves cells of its switch's variable unset that the copies up to the
    /// store then read, so the witness fails when it reaches that arm.
    fn settle(self: *Executor, frame: *Frame, index: usize) api.Failure!void {
        const stored = frame.groups.items[index];
        const length = armLength(frame, .{ .group = index });
        if (length < stored.width) {
            const span = armSpan(frame, .{ .group = index }) orelse return;
            for (frame.emitter.blocks.items) |*list| for (list.items, 0..) |*instruction, position| switch (instruction.*) {
                .load_local => |op| {
                    const local = @backingInt(op.local);
                    if (local < stored.local + length or local >= stored.local + stored.width) continue;
                    instruction.* = readBack(list.items[position + 1 ..], op.result) orelse return self.unsupported(span, arm_arrays);
                },
                else => {},
            };
        }
        try self.failShort(frame, index, @min(stored.row.?, length));
    }

    /// `settle` for the arms of the switch at `index`, the store copying `copied` cells.
    fn failShort(self: *Executor, frame: *Frame, index: usize, copied: usize) api.Failure!void {
        const found = frame.groups.items[index];
        if (found.arms[0] == .group) try self.failShort(frame, found.arms[0].group, copied);
        const second = found.arms[1];
        if (armLength(frame, second) < @min(copied, try armWidth(frame, second))) {
            const span = armSpan(frame, second) orelse return;
            const list = &frame.emitter.blocks.items[found.blocks[1].index()];
            const zero = try frame.emitter.register();
            return list.appendSlice(self.scratch, &.{
                .{ .constant = .{ .result = zero, .value = element(0) } },
                .{ .assert = .{ .condition = zero, .span = span } },
            });
        }
        if (second == .group) try self.failShort(frame, second.group, copied);
    }

    /// Whether a `pending` read of a signal of lengths `rest` fills its loads row by row: both have the same
    /// lengths past the first.
    fn alignedRows(pending: *const PendingRead, rest: []const usize) bool {
        if (rest.len != pending.dims.len or rest.len == 0) return false;
        return std.mem.eql(usize, rest[1..], pending.dims[1..]);
    }

    /// What a load whose register `result` the store among `after` takes becomes when that store copies no
    /// cell: a read of the variable cell it stores, which keeps its value, or zero for a signal, as no other
    /// store reaches it. Null when no store takes it.
    fn readBack(after: []const ir.Instruction, result: ir.Register) ?ir.Instruction {
        for (after) |later| {
            if (later == .store_local and later.store_local.value == result) return .{ .load_local = .{ .result = result, .local = later.store_local.local } };
            if (later == .store_signal and later.store_signal.value == result) return .{ .constant = .{ .result = result, .value = element(0) } };
        }
        return null;
    }

    /// Turns the loads naming `marker` into a zero and a failing `assert`, for a `pendingRead` whose indexes turn
    /// out to be out of bounds.
    fn failReads(self: *Executor, frame: *Frame, marker: ir.Slot) api.Failure!void {
        for (frame.emitter.blocks.items) |*list| {
            var index: usize = 0;
            while (index < list.items.len) : (index += 1) {
                const instruction = list.items[index];
                if (instruction != .load_signal) continue;
                const op = instruction.load_signal;
                if (op.signal.owner != .component or op.signal.owner.component != marker) continue;
                list.items[index] = .{ .constant = .{ .result = op.result, .value = element(0) } };
                index += 1;
                try list.insert(self.scratch, index, .{ .assert = .{ .condition = op.result, .span = op.span } });
            }
        }
    }

    /// The declaration of the wire at `members` (a signal or bus, then bus fields) of the template the running
    /// template assigns to component `name` (`component_type_inference`: its last template call), which types
    /// an arm read of that component before it is created. Null when no call or declaration is found.
    pub fn laterWire(self: *Executor, frame: *Frame, name: api.NameId, members: []const api.NameId) api.Failure!?LaterWire {
        if (members.len == 0) return null;
        if (!(try self.walked.getOrPut(self.scratch, frame.template)).found_existing)
            try self.assignedTemplates(self.templates.items[frame.template].body, frame.template, 0);
        const template = self.assigned.get(.{ .template = frame.template, .name = name }) orelse return null;
        var declaration = try self.wireNamed(self.templates.items[template].body, members[0], 0) orelse return null;
        for (members[1..]) |member| {
            const body = try self.busBody(declaration.bus orelse return null) orelse return null;
            declaration = try self.wireNamed(body, member, 0) orelse return null;
        }
        return .{ .dimensions = declaration.dimensions, .bus = declaration.bus != null };
    }

    /// The lengths a read of `wire` indexed by `indexed` indexes leaves: the declaration's when they are
    /// number literals, else `Frame.shape` when it has as many dimensions. Null when neither gives them.
    pub fn laterDims(self: *Executor, frame: *Frame, wire: LaterWire, indexed: usize) api.Failure!?[]const usize {
        if (indexed > wire.dimensions.len) return null;
        const dims = try self.scratch.alloc(usize, wire.dimensions.len - indexed);
        literal: {
            for (wire.dimensions[indexed..], dims) |dimension, *slot| {
                const item = try self.get(dimension);
                if (item.data != .number) break :literal;
                const bytes = item.data.number.bytes(self.sourceOf(item.data.number) orelse return self.malformed(item.span)) catch return self.malformed(item.span);
                const hex = std.mem.startsWith(u8, bytes, "0x") or std.mem.startsWith(u8, bytes, "0X");
                const parsed = field.parse(if (hex) bytes[2..] else bytes, if (hex) 16 else 10) catch break :literal;
                slot.* = std.math.cast(usize, expression.residue(parsed)) orelse break :literal;
            }
            return dims;
        }
        const shape = frame.shape orelse return null;
        return if (shape.len == dims.len) shape else null;
    }

    /// A component `name` the body of template `template` assigns, the key of `Executor.assigned`.
    const Assigned = struct { template: u32, name: api.NameId };

    /// Records in `assigned` the template each template call statement `id` assigns to a component name,
    /// later statements replacing earlier ones.
    fn assignedTemplates(self: *Executor, id: api.NodeId, template: u32, depth: usize) api.Failure!void {
        if (depth >= max_depth) return self.fail(.capacity, null);
        const item = try self.get(id);
        switch (item.data) {
            .block, .initialization => |items| for (items) |inner| try self.assignedTemplates(inner, template, depth + 1),
            .if_statement => |branch| {
                try self.assignedTemplates(branch.yes, template, depth + 1);
                if (branch.no) |no| try self.assignedTemplates(no, template, depth + 1);
            },
            .while_statement => |branch| try self.assignedTemplates(branch.body, template, depth + 1),
            .for_statement => |branch| try self.assignedTemplates(branch.body, template, depth + 1),
            .assignment => |assignment| if (assignment.kind == .variable) if (try self.rootName(assignment.target)) |name| {
                if (try self.calledTemplate(assignment.value, depth + 1)) |called| try self.assigned.put(self.scratch, .{ .template = template, .name = name }, called);
            },
            .declaration => |declaration| if (declaration.kind == .component) if (declaration.initializer) |value| {
                const name = try self.canon(declaration.name, item.span);
                if (try self.calledTemplate(value, depth + 1)) |called| try self.assigned.put(self.scratch, .{ .template = template, .name = name }, called);
            },
            else => {},
        }
    }

    /// The template a component's value `id` calls, the first arm's of an inline switch (`infer_component_types`).
    fn calledTemplate(self: *Executor, id: api.NodeId, depth: usize) api.Failure!?u32 {
        if (depth >= max_depth) return self.fail(.capacity, null);
        const item = try self.get(id);
        switch (item.data) {
            .call => |call| {
                const target = try self.get(call.callee);
                if (target.data != .name) return null;
                return self.templateNamed(try self.canon(target.data.name, target.span));
            },
            .conditional => |choice| return try self.calledTemplate(choice.yes, depth + 1) orelse try self.calledTemplate(choice.no, depth + 1),
            .parallel => |inner| return try self.calledTemplate(inner, depth + 1),
            else => return null,
        }
    }

    /// The name an access chain starts from.
    fn rootName(self: *Executor, id: api.NodeId) api.Failure!?api.NameId {
        var current = id;
        for (0..max_depth) |_| {
            const item = try self.get(current);
            switch (item.data) {
                .name => |name| return try self.canon(name, item.span),
                .index => |index| current = index.base,
                .member => |access| current = access.base,
                else => return null,
            }
        }
        return self.fail(.capacity, null);
    }

    /// The signal or bus declaration named `name` under statement `id`.
    fn wireNamed(self: *Executor, id: api.NodeId, name: api.NameId, depth: usize) api.Failure!?@FieldType(Data, "declaration") {
        if (depth >= max_depth) return self.fail(.capacity, null);
        const item = try self.get(id);
        switch (item.data) {
            .block, .initialization => |items| for (items) |inner| {
                if (try self.wireNamed(inner, name, depth + 1)) |found| return found;
            },
            .if_statement => |branch| {
                if (try self.wireNamed(branch.yes, name, depth + 1)) |found| return found;
                if (branch.no) |no| return try self.wireNamed(no, name, depth + 1);
            },
            .declaration => |declaration| if (declaration.kind != .variable and declaration.kind != .component and try self.canon(declaration.name, item.span) == name) return declaration,
            else => {},
        }
        return null;
    }

    /// The body of the bus that type node `id` (a name or a call) names.
    fn busBody(self: *Executor, id: api.NodeId) api.Failure!?api.NodeId {
        const item = try self.get(id);
        const named = try self.get(switch (item.data) {
            .name => id,
            .call => |call| call.callee,
            else => return null,
        });
        if (named.data != .name) return null;
        const name = try self.canon(named.data.name, named.span);
        for (self.program.roots) |root| {
            const node = try self.get(root);
            if (node.data == .bus_definition and try self.canon(node.data.bus_definition.name, node.span) == name) return node.data.bus_definition.body;
        }
        return null;
    }

    /// The refusal of a `pendingRead` whose signal turns out to have several cells.
    pub const arm_arrays = "arrays of a component created later read in an inline switch with an unknown condition are not supported";

    pub fn componentKey(frame: *Frame, cell: *ComponentCell, local: u32) api.Failure!u32 {
        if (cell.keys[local] == 0) cell.keys[local] = try frame.key(1);
        return cell.keys[local];
    }

    pub fn eval(self: *Executor, frame: *Frame, id: api.NodeId) api.Failure!Value {
        if (api.phases.enabled) api.phases.expressions += 1;
        if (self.observer()) |o| if (frame.speculative == 0) try o.enter(o.context, frame, id);
        const value = try self.evalNode(frame, id);
        if (self.observer()) |o| if (frame.speculative == 0) try o.expression(o.context, frame, id, value);
        return value;
    }

    fn evalNode(self: *Executor, frame: *Frame, id: api.NodeId) api.Failure!Value {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offerExpression(frame, id)) |value| return value;
        switch (node.data) {
            .number => |spelling| {
                const bytes = spelling.bytes(self.sourceOf(spelling) orelse return self.malformed(node.span)) catch return self.malformed(node.span);
                const hex = std.mem.startsWith(u8, bytes, "0x") or std.mem.startsWith(u8, bytes, "0X");
                const parsed = field.parse(if (hex) bytes[2..] else bytes, if (hex) 16 else 10) catch return self.malformed(node.span);
                const value = expression.residue(parsed);
                return self.scalar(.{ .number = value }, try self.constant(frame, value));
            },
            .literal => |literal| {
                const value = expression.residue(literal);
                return self.scalar(.{ .number = value }, try self.constant(frame, value));
            },
            .name, .index, .member => return self.read(frame, id, node.span),
            .unary => |unary| {
                const operand = try self.single(try self.eval(frame, unary.operand), node.span);
                const result = try self.operate(frame, expression.unary(self.scratch, unary.op, operand.value), node.span);
                const register = if (result == .number) try self.constant(frame, result.number) else blk: {
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(self.scratch, .{ .unary = .{ .result = out, .opcode = ir.Opcode.fromOperator(unary.op), .operand = operand.register } });
                    break :blk out;
                };
                return self.scalar(result, register);
            },
            .binary => |binary| {
                const left = try self.single(try self.eval(frame, binary.left), node.span);
                const right = try self.single(try self.eval(frame, binary.right), node.span);
                const outcome = expression.binary(self.scratch, binary.op, left.value, right.value);
                if (binary.op == .remainder and outcome == error.DivisionByZero and frame.speculative == 0) return self.fail(.remainder_by_zero, node.span);
                const result = try self.operate(frame, outcome, node.span);
                const register = if (result == .number) try self.constant(frame, result.number) else blk: {
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(self.scratch, .{ .binary = .{ .result = out, .opcode = ir.Opcode.fromOperator(binary.op), .left = left.register, .right = right.register, .span = node.span } });
                    break :blk out;
                };
                return self.scalar(result, register);
            },
            .conditional => |choice| {
                const condition = try self.single(try self.eval(frame, choice.condition), node.span);
                if (condition.value == .number) {
                    const chosen = if (field.language.truth(condition.value.number)) choice.yes else choice.no;
                    const whole_id = frame.whole;
                    if (whole_id == id) frame.whole = chosen;
                    const value = blk: {
                        defer frame.whole = whole_id;
                        break :blk try self.eval(frame, chosen);
                    };
                    // `apply_computed` replaces a switch that computed one value every time by it, the calls of
                    // its arms with it.
                    if (frame.stale) |stale| if (value.dims.len == 0 and value.cells.len == 1)
                        try stale.record(stale.context, self, frame, id, &.{value.cells[0].value}, &.{});
                    return value;
                }
                // `InlineSwitchOp` with an unknown condition is one `NonQuadratic` cell, also over arrays; the arms
                // only feed the witness, here their first cells. Function code run only for the witness reads
                // the whole array its witness selects.
                if (frame.stale) |stale| try stale.record(stale.context, self, frame, id, &.{.non_quadratic}, &.{});
                const local = try frame.emitter.local(1);
                const parent = frame.emitter.current;
                frame.speculative += 1;
                defer frame.speculative -= 1;
                frame.arms += 1;
                defer frame.arms -= 1;
                var arms: [2]ir.BlockId = undefined;
                var folded = false;
                var whole: ?struct { first: u32, dims: []const usize, cells: usize, stored: usize } = null;
                const keep = frame.runtime or frame.whole == id;
                const whole_id = frame.whole;
                defer frame.whole = whole_id;
                for ([_]api.NodeId{ choice.yes, choice.no }, &arms, 0..) |arm, *slot, index| {
                    slot.* = try frame.emitter.block(self.scratch);
                    frame.emitter.current = slot.index();
                    if (keep) frame.whole = arm;
                    const value = try self.speculate(frame, arm, slot.*);
                    folded = folded or value.dims.len != 0;
                    if (index == 0 and keep and value.dims.len != 0)
                        whole = .{ .first = try frame.emitter.local(value.cells.len), .dims = value.dims, .cells = value.cells.len, .stored = value.cells.len };
                    if (whole) |*array| {
                        array.stored = @min(array.stored, value.cells.len);
                        for (value.cells[0..@min(value.cells.len, array.cells)], 0..) |cell, position| {
                            try frame.emitter.emit(self.scratch, .{ .store_local = .{ .local = @fromBackingInt(array.first + @as(u32, @intCast(position))), .value = cell.register } });
                        }
                    } else {
                        const cell = try self.firstCell(frame, value);
                        try frame.emitter.emit(self.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = cell.register } });
                    }
                }
                frame.emitter.current = parent;
                if (whole) |array| if (array.stored < array.cells) {
                    const zero = try self.constant(frame, 0);
                    for (array.stored..array.cells) |position| try frame.emitter.emit(self.scratch, .{ .store_local = .{ .local = @fromBackingInt(array.first + @as(u32, @intCast(position))), .value = zero } });
                };
                try frame.emitter.emit(self.scratch, .{ .branch = .{ .condition = condition.register, .then = arms[0], .otherwise = arms[1] } });
                const array = whole orelse {
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(self.scratch, .{ .load_local = .{ .result = out, .local = @fromBackingInt(local) } });
                    // The cells after the first keep their known values where the witness stores the whole
                    // array, so a function body runs again at run time.
                    if (folded) if (frame.stale) |stale| {
                        const index = frame.emitter.blocks.items[frame.emitter.current].items.len - 1;
                        try stale.record(stale.context, self, frame, id, &.{.non_quadratic}, &.{.{ .index = index, .register = out }});
                    };
                    return self.scalar(.non_quadratic, out);
                };
                const cells = try self.transient().alloc(Cell, array.cells);
                for (cells, 0..) |*cell, position| {
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(self.scratch, .{ .load_local = .{ .result = out, .local = @fromBackingInt(array.first + @as(u32, @intCast(position))) } });
                    cell.* = .{ .value = .non_quadratic, .register = out };
                }
                return .{ .dims = array.dims, .cells = cells };
            },
            .call => return self.unsupported(node.span, "calls outside component initialization are not supported"),
            else => return self.unhandled(node),
        }
    }

    /// An arm of an inline switch with an unknown condition, whose code starts block `arm`. The reference never
    /// evaluates it at compile time, so an index out of bounds there becomes a failing `assert` when the witness
    /// reaches it, where the reference's witness reads adjacent memory.
    fn speculate(self: *Executor, frame: *Frame, id: api.NodeId, arm: ir.BlockId) api.Failure!Value {
        const saved = if (self.report) |out| .{ out.code, out.diagnostic } else null;
        const virtuals = frame.emitter.virtuals;
        return self.eval(frame, id) catch |err| {
            if (err != error.InvalidSource or self.failed != .out_of_bounds) return err;
            const span = if (self.report) |out| out.diagnostic.span orelse (try self.get(id)).span else (try self.get(id)).span;
            if (self.report) |out| if (saved) |restored| {
                out.code, out.diagnostic = restored;
            };
            const emitter = &frame.emitter;
            const first = arm.index() + 1;
            emitter.blocks.shrinkRetainingCapacity(first);
            emitter.current = arm.index();
            try emitter.discard(arm.index());
            emitter.blocks.items[arm.index()].clearRetainingCapacity();
            emitter.forget(virtuals);
            const zero = try self.constant(frame, 0);
            try emitter.emit(self.scratch, .{ .assert = .{ .condition = zero, .span = span } });
            return self.scalar(.non_quadratic, zero);
        };
    }

    /// Arithmetic results; under a speculative arm a failing known operation is left to run time.
    pub fn operate(self: *Executor, frame: *Frame, result: api.Failure!Expression, span: api.Span) api.Failure!Expression {
        return result catch |err| {
            if (frame.speculative != 0 and err == error.DivisionByZero) return .non_quadratic;
            return self.arithmetic(err, span);
        };
    }

    pub fn sourceOf(self: *Executor, span: api.Span) ?api.Source {
        if (span.source.index() >= self.program.sources.len) return null;
        return self.program.sources[span.source.index()];
    }

    pub fn read(self: *Executor, frame: *Frame, id: api.NodeId, span: api.Span) api.Failure!Value {
        const access = try self.path(id);
        const symbol = frame.find(access.name) orelse return self.malformed(span);
        switch (symbol.data) {
            .variable => |variable| {
                if (access.member != null) return self.malformed(span);
                const at = try self.requireKnown(try self.indexes(frame, access.before, span), span);
                const offset, const rest = locate(variable.dims, at) orelse return self.fail(.out_of_bounds, span);
                const count = try cellCount(rest);
                const cells = try self.transient().alloc(Cell, count);
                for (cells, 0..) |*cell, index| {
                    const value = variable.cells[offset + index];
                    cell.* = .{ .value = value, .register = if (value == .number) try self.constant(frame, value.number) else blk: {
                        const out = try frame.emitter.register();
                        try frame.emitter.emit(self.scratch, .{ .load_local = .{ .result = out, .local = @fromBackingInt(variable.first_local + @as(u32, @intCast(offset + index))) } });
                        break :blk out;
                    } };
                }
                return .{ .dims = rest, .cells = cells };
            },
            .signal => |index| {
                if (access.member != null) return self.malformed(span);
                const at = try self.requireKnown(try self.indexes(frame, access.before, span), span);
                const signal = frame.signals.items[index];
                const offset, const rest = locate(signal.dims, at) orelse return self.fail(.out_of_bounds, span);
                const count = try cellCount(rest);
                const cells = try self.transient().alloc(Cell, count);
                for (cells, 0..) |*cell, position| {
                    if (signal.states[offset + position] == .none and frame.speculative == 0) return self.fail(.uninitialized_signal, span);
                    const key = signal.first_key + @as(u32, @intCast(offset + position));
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(self.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .offset = key }, .span = span } });
                    cell.* = .{ .value = .{ .signal = signalId(key) }, .register = out };
                }
                return .{ .dims = rest, .cells = cells };
            },
            .component => |component| {
                const member = access.member orelse return self.unsupported(span, "component values are not supported here");
                const at = try self.requireKnown(try self.indexes(frame, access.before, span), span);
                const after = try self.requireKnown(try self.indexes(frame, access.after, span), span);
                const cell = try self.componentCell(component, at, span);
                const child_index = cell.node orelse {
                    if (frame.speculative == 0) return self.fail(.uninitialized_component, span);
                    return self.laterRead(frame, component, cell, member, after, span);
                };
                const child = self.nodes.items[child_index];
                const declared = child.find(member) orelse return self.malformed(span);
                if (declared.kind == .intermediate) return self.malformed(span);
                if (declared.kind == .output and cell.remaining != 0 and frame.speculative == 0) return self.failDetail(.missing_inputs, span, .{ .name = self.missingInput(child, cell.*) });
                const offset, const rest = locate(declared.dims, after) orelse return self.fail(.out_of_bounds, span);
                const count = try cellCount(rest);
                const cells = try self.transient().alloc(Cell, count);
                for (cells, 0..) |*item, position| {
                    const local = declared.first + @as(u32, @intCast(offset + position));
                    if (cell.inputs[local] == .none and frame.speculative == 0) return self.fail(.uninitialized_signal, span);
                    const key = try componentKey(frame, cell, local);
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(self.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = local }, .span = span } });
                    item.* = .{ .value = .{ .signal = signalId(key) }, .register = out };
                }
                return .{ .dims = rest, .cells = cells };
            },
        }
    }

    // ------------------------------------------------------------------ finishing

    /// `insert_in_dag`: lays out the locals, sorts the connexions, rewrites rows to node-local IDs and
    /// applies `clean_constraints` (dag/src/constraint_correctness_analysis.rs): zero entries go, then
    /// empty rows.
    pub fn finish(self: *Executor, frame: *Frame) api.Failure!u32 {
        try self.invalidLengths(frame);
        const definition = self.templates.items[frame.template];
        // Temporary key to node-local ID (constant one stays zero).
        const correspondence = try self.scratch.alloc(u32, frame.next_key);
        @memset(correspondence, 0);
        var locals: std.ArrayList(Local) = .empty;
        var declared: std.ArrayList(Declared) = .empty;
        var counts: [3]u32 = .{ 0, 0, 0 };
        const passes = [_]struct { kind: ir.SignalKind, public: ?bool }{
            .{ .kind = .output, .public = null },
            .{ .kind = .input, .public = true },
            .{ .kind = .input, .public = false },
            .{ .kind = .intermediate, .public = null },
        };
        for (passes) |pass| {
            for (frame.signals.items) |signal| {
                if (signal.kind != pass.kind) continue;
                const public = frame.is_main and signal.kind == .input and std.mem.indexOfScalar(api.NameId, frame.public, signal.name) != null;
                if (pass.public) |wanted| if (wanted != public) continue;
                const first: u32 = @intCast(locals.items.len);
                try declared.append(self.scratch, .{ .name = signal.name, .kind = signal.kind, .dims = signal.dims, .first = first });
                const count = if (signal.layout) |layout| layout.len else try cellCount(signal.dims);
                for (0..count) |index| {
                    correspondence[signal.first_key + index] = @intCast(locals.items.len + 1);
                    const name = if (signal.layout) |layout|
                        try std.mem.concat(self.scratch, u8, &.{ self.nameText(signal.name), layout[index] })
                    else
                        try self.cellName(self.nameText(signal.name), signal.dims, index);
                    try locals.append(self.scratch, .{ .name = name, .kind = signal.kind, .public = public });
                }
                counts[@backingInt(signal.kind)] += @intCast(count);
            }
        }
        const public_inputs: u32 = blk: {
            var total: u32 = 0;
            for (locals.items) |local| total += @intFromBool(local.public);
            break :blk total;
        };
        // `build_connexions`: sort by component name, then by index vector, equal ones in creation order.
        const order = try self.linkOrder(frame.links.items);
        var total: u32 = @intCast(locals.items.len);
        const edges = try self.scratch.alloc(Edge, order.len);
        const link_edge = try self.scratch.alloc(u32, order.len);
        for (order, edges, 0..) |link_index, *edge, position| {
            const link = frame.links.items[link_index];
            const cell = link.component.cells[link.cell];
            const child = self.nodes.items[cell.node.?];
            var label: std.ArrayList(u8) = .empty;
            try label.appendSlice(self.scratch, link.name);
            for (link.indexes) |index| try appendIndex(&label, self.scratch, index);
            edge.* = .{ .label = label.items, .child = cell.node.?, .in_number = total };
            for (cell.keys, 0..) |key, local| {
                if (key != 0) correspondence[key] = total + @as(u32, @intCast(local)) + 1;
            }
            total = std.math.add(u32, total, child.total) catch return error.CapacityExceeded;
            link_edge[link_index] = @intCast(position);
        }
        // Rows, renamed then cleaned.
        var rows: std.ArrayList(Row) = try .initCapacity(self.scratch, frame.rows.items.len);
        var spans: std.ArrayList(?api.Span) = try .initCapacity(self.scratch, frame.rows.items.len);
        for (frame.rows.items, frame.spans.items) |row, span| {
            var renamed: Row = .{
                .a = try rename(self.scratch, row.a, correspondence),
                .b = try rename(self.scratch, row.b, correspondence),
                .c = try rename(self.scratch, row.c, correspondence),
            };
            constraint.removeZeroes(self.scratch, &renamed) catch return error.OutOfMemory;
            if (renamed.isEmpty()) continue;
            rows.appendAssumeCapacity(renamed);
            spans.appendAssumeCapacity(span);
        }
        // Witness body: own signal references move from temporary keys to layout offsets. Without the witness
        // plan nothing reads it.
        const blocks = try self.scratch.alloc([]const ir.Instruction, if (self.codeless == null) frame.emitter.blocks.items.len else 0);
        if (blocks.len != 0) try prune(self.scratch, frame.emitter.blocks.items, frame.emitter.locals, frame.emitter.registers);
        for (frame.emitter.blocks.items[0..blocks.len], blocks) |list, *out| {
            for (list.items) |*instruction| switch (instruction.*) {
                .load_signal => |*op| if (op.signal.owner == .self) {
                    op.signal.offset = correspondence[op.signal.offset] - 1;
                },
                .store_signal => |*op| if (op.signal.owner == .self) {
                    op.signal.offset = correspondence[op.signal.offset] - 1;
                },
                else => {},
            };
            out.* = if (frame.emitter.lists != null) try self.scratch.dupe(ir.Instruction, list.items) else list.items;
        }
        const kinds = try self.scratch.alloc(ir.SignalKind, locals.items.len);
        for (kinds, locals.items) |*kind, local| kind.* = local.kind;
        const components = try self.scratch.alloc(ir.BodyId, frame.slots.items.len);
        const slot_edges = try self.scratch.alloc(u32, frame.slots.items.len);
        for (frame.slots.items, components, slot_edges) |link_index, *body, *edge| {
            edge.* = link_edge[link_index];
            body.* = try ir.BodyId.fromIndex(edges[edge.*].child);
        }
        const index: u32 = @intCast(self.nodes.items.len);
        const arguments = try self.instanceArguments(frame);
        try self.nodes.append(self.scratch, .{
            .template = frame.template,
            .name = self.nameText(definition.original orelse definition.name),
            .params = frame.params,
            .arguments = arguments orelse &.{},
            .tags = try self.instanceTags(frame),
            .locals = locals.items,
            .declared = declared.items,
            .outputs = counts[@backingInt(ir.SignalKind.output)],
            .inputs = counts[@backingInt(ir.SignalKind.input)],
            .public_inputs = public_inputs,
            .total = total,
            .edges = edges,
            .rows = rows.items,
            .spans = spans.items,
            .body = .{
                .name = self.nameText(definition.name),
                .template = try api.TemplateId.fromIndex(frame.template),
                .signals = kinds,
                .components = components,
                .registers = frame.emitter.registers,
                .locals = frame.emitter.locals,
                .blocks = blocks,
            },
            .slot_edges = slot_edges,
            .underscored = underscored: {
                const ids = try self.scratch.alloc(u32, frame.underscored.items.len);
                for (ids, frame.underscored.items) |*id, key| id.* = correspondence[key];
                break :underscored ids;
            },
            .custom = if (definition.custom) try self.customNode(frame, arguments orelse return self.malformed(null), correspondence) else null,
        });
        api.progress.completeOne();
        const entry = try self.instances.getOrPut(self.scratch, .{ .template = frame.template, .params = frame.params });
        if (!entry.found_existing) entry.value_ptr.* = index;
        if (frame.raw) |at| self.rows.?.restore(at);
        return index;
    }

    /// The positions of `links` sorted by name, then by index vector, then by position. Names compare by
    /// their rank among the distinct names.
    fn linkOrder(self: *Executor, links: []const Link) error{OutOfMemory}![]u32 {
        var components: std.ArrayList(*Component) = .empty;
        for (links) |link| if (link.component.rank == Component.unranked) {
            link.component.rank = 0;
            try components.append(self.scratch, link.component);
        };
        std.sort.pdq(*Component, components.items, self, struct {
            fn less(executor: *Executor, left: *Component, right: *Component) bool {
                return std.mem.order(u8, executor.nameText(left.name), executor.nameText(right.name)) == .lt;
            }
        }.less);
        var rank: u32 = 0;
        for (components.items, 0..) |component, index| {
            if (index > 0 and !std.mem.eql(u8, self.nameText(component.name), self.nameText(components.items[index - 1].name))) rank += 1;
            component.rank = rank;
        }
        const Key = struct { rank: u32, link: u32, indexes: []const usize };
        const keys = try self.scratch.alloc(Key, links.len);
        for (keys, links, 0..) |*key, link, index| key.* = .{ .rank = link.component.rank, .link = @intCast(index), .indexes = link.indexes };
        for (components.items) |component| component.rank = Component.unranked;
        std.sort.pdq(Key, keys, {}, struct {
            fn less(_: void, left: Key, right: Key) bool {
                if (left.rank != right.rank) return left.rank < right.rank;
                return switch (std.mem.order(usize, left.indexes, right.indexes)) {
                    .lt => true,
                    .gt => false,
                    .eq => left.link < right.link,
                };
            }
        }.less);
        const order = try self.scratch.alloc(u32, links.len);
        for (order, keys) |*slot, key| slot.* = key.link;
        return order;
    }

    /// The frame's arguments per parameter in declaration order: main's for the arrays lane's copy of main's
    /// template, else from the instance key, whose prefix before the first lane marker is the core's (one scalar
    /// per parameter) or the arrays lane's (per parameter its dimension count, lengths and cells). Null for a key
    /// in no such form.
    fn instanceArguments(self: *Executor, frame: *Frame) api.Failure!?[]const []const u256 {
        const definition = self.templates.items[frame.template];
        if (definition.original != null) return frame.arguments orelse self.malformed(null);
        const count = definition.parameters.len;
        const marker = std.mem.indexOfScalar(u256, frame.params, std.math.maxInt(u256)) orelse frame.params.len;
        const key = frame.params[0..marker];
        const arguments = try self.scratch.alloc([]const u256, count);
        if (key.len == count) {
            for (arguments, key) |*argument, *value| argument.* = value[0..1];
        } else {
            var at: usize = 0;
            for (arguments) |*argument| {
                if (at >= key.len) return null;
                const dims = std.math.cast(usize, key[at]) orelse return null;
                if (key.len - at - 1 < dims) return null;
                var cells: usize = 1;
                for (key[at + 1 ..][0..dims]) |length| cells = std.math.mul(usize, cells, std.math.cast(usize, length) orelse return null) catch return null;
                at += 1 + dims;
                if (key.len - at < cells) return null;
                argument.* = key[at..][0..cells];
                at += cells;
            }
            if (at != key.len) return null;
        }
        return arguments;
    }

    /// The tag values of the frame's inputs from the instance key, where the tags lane writes after its marker,
    /// per input in declaration order, each tag by spelling (zero for no value, else one and the value) and
    /// then those of a bus input's fields, which the reference's name leaves out. Empty for a key in no such
    /// form.
    fn instanceTags(self: *Executor, frame: *Frame) api.Failure![]const ?u256 {
        const marker = std.mem.indexOfScalar(u256, frame.params, std.math.maxInt(u256)) orelse return &.{};
        if (frame.params.len - marker < 2 or frame.params[marker + 1] != @backingInt(api.features.Lane.tags)) return &.{};
        var wires: std.ArrayList(TagCount) = .empty;
        try self.inputTags(self.templates.items[frame.template].body, &wires);
        var tags: std.ArrayList(?u256) = .empty;
        var rest = frame.params[marker + 2 ..];
        for (wires.items) |wire| {
            for (0..wire.own + wire.fields) |index| {
                if (rest.len == 0 or rest[0] > 1 or rest.len <= rest[0]) return &.{};
                if (index < wire.own) try tags.append(self.scratch, if (rest[0] == 1) rest[1] else null);
                rest = rest[@intCast(1 + rest[0])..];
            }
        }
        return if (rest.len == 0) tags.items else &.{};
    }

    /// The tags an input declares and those of its bus's fields at any depth.
    const TagCount = struct { own: usize, fields: usize };

    /// The inputs declared under `id` (`fill_inputs_and_outputs`: blocks and branches), in order.
    fn inputTags(self: *Executor, id: api.NodeId, out: *std.ArrayList(TagCount)) api.Failure!void {
        const item = try self.get(id);
        switch (item.data) {
            .block, .initialization => |items| for (items) |inner| try self.inputTags(inner, out),
            .if_statement => |branch| {
                try self.inputTags(branch.yes, out);
                if (branch.no) |no| try self.inputTags(no, out);
            },
            .declaration => |declaration| if (declaration.kind == .signal_input) {
                try out.append(self.scratch, .{ .own = declaration.tags.len, .fields = if (declaration.bus) |bus| try self.busTags(bus, 0) else 0 });
            },
            else => {},
        }
    }

    /// The tags the fields of the bus that type node `id` names declare, at any depth.
    fn busTags(self: *Executor, id: api.NodeId, depth: usize) api.Failure!usize {
        if (depth >= max_depth) return self.malformed(null);
        const item = try self.get(id);
        const named = try self.get(switch (item.data) {
            .name => id,
            .call => |call| call.callee,
            else => return 0,
        });
        if (named.data != .name) return 0;
        const name = try self.canon(named.data.name, named.span);
        for (self.program.roots) |root| {
            const node = try self.get(root);
            if (node.data != .bus_definition or try self.canon(node.data.bus_definition.name, node.span) != name) continue;
            return self.fieldTags(node.data.bus_definition.body, depth);
        }
        return 0;
    }

    /// The tags the fields declared under `id` declare, their buses' included.
    fn fieldTags(self: *Executor, id: api.NodeId, depth: usize) api.Failure!usize {
        const item = try self.get(id);
        switch (item.data) {
            .block, .initialization => |items| {
                var total: usize = 0;
                for (items) |inner| total += try self.fieldTags(inner, depth);
                return total;
            },
            .declaration => |declaration| return declaration.tags.len + if (declaration.bus) |bus| try self.busTags(bus, depth + 1) else 0,
            else => return 0,
        }
    }

    /// Main's arguments of the arrays lane's copy of main's template, per parameter of the original in
    /// declaration order: a scalar from the key, an inline array from the variable the copy declares in its place.
    fn mainArguments(self: *Executor, frame: *Frame, parameters: []const api.NameId) api.Failure![]const []const u256 {
        const definition = self.templates.items[frame.template];
        const arguments = try self.scratch.alloc([]const u256, parameters.len);
        var next: usize = 0;
        for (parameters, arguments) |name, *argument| {
            if (next < definition.parameters.len and definition.parameters[next] == name) {
                if (next >= frame.params.len) return self.malformed(null);
                argument.* = frame.params[next..][0..1];
                next += 1;
                continue;
            }
            const symbol = frame.find(try self.canon(name, null)) orelse return self.malformed(null);
            if (symbol.data != .variable) return self.malformed(null);
            const cells = try self.scratch.alloc(u256, symbol.data.variable.cells.len);
            for (cells, symbol.data.variable.cells) |*cell, value| {
                if (value != .number) return self.malformed(null);
                cell.* = value.number;
            }
            argument.* = cells;
        }
        return arguments;
    }

    /// `Custom` of the frame of a custom template, whose `arguments` are `instanceArguments`.
    fn customNode(self: *Executor, frame: *Frame, arguments: []const []const u256, correspondence: []const u32) api.Failure!Custom {
        const marker = std.mem.indexOfScalar(u256, frame.params, std.math.maxInt(u256)) orelse frame.params.len;
        // `parameter_instances` is a `BTreeMap` by parameter name.
        const definition = self.templates.items[frame.template];
        const names = if (definition.original) |original| self.templates.items[self.templateNamed(original) orelse return self.malformed(null)].parameters else definition.parameters;
        if (names.len != arguments.len) return self.malformed(null);
        const count = arguments.len;
        const order = try self.scratch.alloc(u32, count);
        for (order, 0..) |*slot, index| slot.* = @intCast(index);
        const Less = struct {
            executor: *Executor,
            names: []const api.NameId,
            fn less(context: @This(), left: u32, right: u32) bool {
                return std.mem.lessThan(u8, context.executor.nameText(context.names[left]), context.executor.nameText(context.names[right]));
            }
        };
        std.mem.sort(u32, order, Less{ .executor = self, .names = names }, Less.less);
        var parameters: std.ArrayList(u256) = .empty;
        for (order) |index| try parameters.appendSlice(self.scratch, arguments[index]);
        var ordered: std.ArrayList(u32) = .empty;
        for (frame.signals.items) |signal| {
            const cells = if (signal.layout) |layout| layout.len else try cellCount(signal.dims);
            for (0..cells) |index| try ordered.append(self.scratch, correspondence[signal.first_key + index]);
        }
        return .{ .arguments = arguments, .parameters = parameters.items, .tags = frame.params[marker..], .ordered = ordered.items };
    }

    pub fn cellName(self: *Executor, base: []const u8, dims: []const usize, index: usize) api.Failure![]const u8 {
        var name: std.ArrayList(u8) = .empty;
        try name.appendSlice(self.scratch, base);
        var stride: usize = 1;
        for (dims) |length| stride *= length;
        var rest = index;
        for (dims) |length| {
            stride /= length;
            try appendIndex(&name, self.scratch, rest / stride);
            rest %= stride;
        }
        return name.items;
    }
};

/// Drops witness code nothing observes: stores to locals no instruction loads, then constants and local
/// loads whose register no kept instruction reads, until none is left. Elaboration emits a constant for
/// every known value and a store for every variable write, so unrolled known loops leave most of it dead.
/// Operations that can fail at run time stay.
fn prune(gpa: std.mem.Allocator, blocks: []std.ArrayList(ir.Instruction), locals: u32, registers: u32) error{OutOfMemory}!void {
    const loaded = try gpa.alloc(bool, locals);
    const read = try gpa.alloc(bool, registers);
    while (true) {
        @memset(loaded, false);
        @memset(read, false);
        for (blocks) |list| for (list.items) |instruction| {
            const mark = struct {
                fn one(flags: []bool, register: ir.Register) void {
                    flags[register.index()] = true;
                }
            }.one;
            switch (instruction) {
                .constant, .load_signal, .create_component => {},
                .load_local => |op| loaded[op.local.index()] = true,
                .store_local => |op| mark(read, op.value),
                .store_signal => |op| mark(read, op.value),
                .unary => |op| mark(read, op.operand),
                .binary => |op| {
                    mark(read, op.left);
                    mark(read, op.right);
                },
                .check_constraint => |op| {
                    mark(read, op.left);
                    mark(read, op.right);
                },
                .assert => |op| mark(read, op.condition),
                .branch => |op| mark(read, op.condition),
                .loop => |op| mark(read, op.condition),
                .log => |arguments| for (arguments) |argument| switch (argument) {
                    .value => |register| mark(read, register),
                    .text => {},
                },
                .call => |op| for (op.arguments) |register| mark(read, register),
                .@"return" => |results| for (results) |register| mark(read, register),
            }
        };
        var changed = false;
        for (blocks) |*list| {
            var kept: usize = 0;
            for (list.items) |instruction| {
                const dead = switch (instruction) {
                    .constant => |op| !read[op.result.index()],
                    .load_local => |op| !read[op.result.index()],
                    .store_local => |op| !loaded[op.local.index()],
                    else => false,
                };
                if (dead) {
                    changed = true;
                    continue;
                }
                list.items[kept] = instruction;
                kept += 1;
            }
            list.shrinkRetainingCapacity(kept);
        }
        if (!changed) return;
    }
}

fn rename(gpa: std.mem.Allocator, map: Map, correspondence: []const u32) error{OutOfMemory}!Map {
    var result: Map = .empty;
    try result.entries.ensureTotalCapacity(gpa, map.count());
    // Keys other than zero rename one to one, so the entries copy in order unless two keys become zero.
    result.entries.len = map.count();
    var zeroes: usize = 0;
    for (map.keys(), map.values(), result.keys(), result.values()) |key, value, *renamed, *slot| {
        renamed.* = signalId(correspondence[key.index()]);
        slot.* = value;
        zeroes += @intFromBool(renamed.index() == 0);
    }
    if (zeroes <= 1) {
        try result.reIndex(gpa);
        return result;
    }
    result.entries.len = 0;
    try result.reIndex(gpa);
    for (map.keys(), map.values()) |key, value| result.putAssumeCapacity(signalId(correspondence[key.index()]), value);
    return result;
}

/// `constraint.fromExpression(expression.sub(gpa, .{ .signal = signal }, value))` for a quadratic `value`:
/// A is `value`'s negated, B `value`'s, and C `value`'s plus `signal` times -1, as negating C twice leaves it.
fn signalRow(gpa: std.mem.Allocator, signal: api.SignalId, value: Expression) expression.Error!Row {
    const minus_one = expression.minusOne();
    switch (value) {
        .number => |number| {
            const a = try expression.initialized(gpa);
            const b = try expression.initialized(gpa);
            var c = try expression.initialized(gpa);
            try expression.addTerm(gpa, &c, expression.constant, number);
            try expression.addTerm(gpa, &c, signal, minus_one);
            return .{ .a = a, .b = b, .c = c };
        },
        .signal => |other| {
            const a = try expression.initialized(gpa);
            const b = try expression.initialized(gpa);
            var c = try expression.initialized(gpa);
            try expression.addTerm(gpa, &c, other, 1);
            try expression.addTerm(gpa, &c, signal, minus_one);
            return .{ .a = a, .b = b, .c = c };
        },
        .linear => |map| {
            const a = try expression.initialized(gpa);
            const b = try expression.initialized(gpa);
            var c = try map.clone(gpa);
            try expression.addTerm(gpa, &c, signal, minus_one);
            return .{ .a = a, .b = b, .c = c };
        },
        .quadratic => |q| {
            var a = try q.a.clone(gpa);
            try expression.scale(&a, minus_one);
            const b = try q.b.clone(gpa);
            var c = try q.c.clone(gpa);
            try expression.addTerm(gpa, &c, signal, minus_one);
            return .{ .a = a, .b = b, .c = c };
        },
        .non_quadratic => unreachable,
    }
}

/// Appends `[index]` to `list`, as printing "[{d}]" does.
pub fn appendIndex(list: *std.ArrayList(u8), gpa: std.mem.Allocator, index: usize) error{OutOfMemory}!void {
    var buffer: [22]u8 = undefined;
    var at: usize = buffer.len - 1;
    buffer[at] = ']';
    var rest = index;
    while (true) {
        at -= 1;
        buffer[at] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) break;
    }
    at -= 1;
    buffer[at] = '[';
    try list.appendSlice(gpa, buffer[at..]);
}

pub fn cellCount(dims: []const usize) error{CapacityExceeded}!usize {
    var count: usize = 1;
    for (dims) |length| count = std.math.mul(usize, count, length) catch return error.CapacityExceeded;
    if (count > std.math.maxInt(u32)) return error.CapacityExceeded;
    return count;
}

/// Appends the temporary keys of the signals in `value` to `keys`, the constant one excluded.
pub fn collectSignals(gpa: std.mem.Allocator, value: Expression, keys: *std.ArrayList(u32)) error{OutOfMemory}!void {
    switch (value) {
        .signal => |signal| if (signal.index() != 0) try keys.append(gpa, @intCast(signal.index())),
        .linear => |map| for (map.keys()) |signal| if (signal.index() != 0) try keys.append(gpa, @intCast(signal.index())),
        .quadratic => |q| for ([_]algebra.Map{ q.a, q.b, q.c }) |map| for (map.keys()) |signal| if (signal.index() != 0) try keys.append(gpa, @intCast(signal.index())),
        .number, .non_quadratic => {},
    }
}

/// Row-major offset of the addressed cells and their remaining dimensions; null when out of bounds.
pub fn locate(dims: []const usize, at: []const usize) ?struct { usize, []const usize } {
    if (at.len > dims.len) return null;
    var offset: usize = 0;
    for (at, dims[0..at.len]) |index, length| {
        if (index >= length) return null;
        offset = offset * length + index;
    }
    const rest = dims[at.len..];
    for (rest) |length| offset *= length;
    return .{ offset, rest };
}
