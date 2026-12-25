//! B16 elaboration handler: `while`, `for`, function calls and `return`, following
//! constraint_generation/src/execute.rs at the pinned revision (`While`, `Return`,
//! `execute_conditional_statement`, `execute_call`, `execute_function_call`).
//!
//! Known loops unroll into the enclosing witness code. A loop whose condition is unknown runs its body
//! twice in unknown mode, as the reference does; the second pass, with every variable the body writes now
//! unknown, becomes a witness `loop`. A function call runs the body symbolically in its own frame; when
//! a result is not a known number the frame's code becomes a `witness.Function` reached by `call`. A known
//! result over stale cells (`Frame.stale`, the arrays lane's) is also called at run time, and the arrays
//! lane turns the call back into the constant when every execution computed the same scalar.
//!
//! The reference runs the body `handle_function_constants` expanded (constants.zig): a read of a constant
//! variable evaluates its initializer where the read is.
//!
//! The reference stops a function at its first `return`, even one under an unknown condition, and never
//! evaluates a call in an arm of an inline switch with an unknown condition. Witness code still needs that
//! code, so it runs speculatively (`unreached`): its warnings are dropped, a known division by zero is left
//! to run time, and a false `assert` or an index out of bounds fails when the witness reaches it.
//!
//! Returns may differ in length (type checking compares dimension counts only): constraint generation takes
//! the one the reference stops at, and the witness function returns as many values as the longest, a shorter
//! `return` ending with the cells its caller's destination held (`Call.uneven`, `Sink`).
const std = @import("std");
const api = @import("api");
const elaborate = @import("elaborate");
const field = @import("field");
const algebra = @import("algebra");
const constants = @import("constants.zig");
const hoist = @import("hoist.zig");

const execute = elaborate.execute;
const Executor = elaborate.Executor;
const Frame = elaborate.Frame;
const Value = elaborate.Value;
const ir = api.witness;
const Data = @FieldType(api.Node, "data");

/// Iterations one loop may run before elaboration fails with `CapacityExceeded`; the reference has no
/// bound and runs a nonterminating loop until it is killed.
pub const max_iterations: usize = 1 << 24;

/// The bound in force on this thread; tests lower it.
pub threadlocal var iteration_limit: usize = max_iterations;

/// The share of `iteration_limit` a known loop of function code constraint generation never runs unrolls
/// before the witness runs it as a run-time `loop` instead (`trap`): the reference never runs it at compile
/// time. 2^16 iterations by default.
const unreached_shift = 8;

/// A function call under execution, found by its frame.
const Call = struct {
    frame: *Frame,
    previous: ?*Call,
    function: api.NodeId,
    /// Argument cells, the witness function's parameters.
    parameters: usize,
    /// Run with every argument unknown, so a recursive call can reach the same witness function.
    generalized: bool = false,
    /// The witness function's index once a recursive call refers to it before it is finished.
    reserved: ?ir.FunctionId = null,
    /// The reference's result while a `return` under an unknown condition ends its execution: set when the
    /// statement holding it ends, until an enclosing unknown `if` runs its other branch.
    settled: ?Value = null,
    /// A statement handed back to the core once.
    bypass: ?api.NodeId = null,
    /// Values the first `return` of the witness function yields, and their dimensions.
    results: ?usize = null,
    dims: []const usize = &.{},
    /// Values the longest `return` yields, which every `return` of the witness function yields: a shorter one
    /// (`uneven`) ends with the cells its caller's destination held, passed as extra arguments, as the
    /// reference's code copies only the returned cells into the destination.
    widest: usize = 0,
    uneven: bool = false,
    /// The dimensions of the longest `return`'s values, when known.
    shape: []const usize = &.{},
    /// The values a recursive call yields and the destination cells it passes, `widest` and the tail of the
    /// returns before it, which must be the function's own when it ends; `mixed` when two calls differ.
    recursed: ?struct { width: usize, tail: usize, mixed: bool = false } = null,
    /// The reference ran a `log`, or an `assert` over an unknown value, in this body: it then keeps the call
    /// whatever it computed (`can_be_simplified`).
    direct: bool = false,
    /// The witness code logs or asserts, here or in a function it calls.
    effects: bool = false,
    /// What `remember` files the call's outcome under, set by `recall`.
    memo: ?*const Memo = null,

    /// A `log` or an unknown `assert` of the body; one the reference never reaches is only witness code.
    fn effect(self: *Call, frame: *const Frame) void {
        self.effects = true;
        if (self.settled == null and frame.speculative == 0) self.direct = true;
    }
};

/// Calls under execution on this thread, innermost first.
threadlocal var active: ?*Call = null;

pub const handler: elaborate.Handler = .{ .definition = definition, .statement = statement, .expression = expression, .finish = finish };

fn callOf(frame: *Frame) ?*Call {
    var current = active;
    while (current) |call| : (current = call.previous) {
        if (call.frame == frame) return call;
    }
    return null;
}

/// Per-elaboration lane state: the expansions of every function and the calls each statement moves before
/// it, found before any body runs so the state never grows inside a call frame.
const State = struct {
    expansions: constants.Expansions = .empty,
    plans: hoist.Plans = .empty,
    sink: ?Sink = null,
    /// The condition of a known loop of unreached code past its bound (`unreached_shift`), for `trap`.
    overrun: ?api.NodeId = null,
    /// Without the witness plan, the outcomes of calls by key (`recall`), in `Executor.codeless`, which outlives
    /// every frame: the one part of the state that grows inside a call.
    memo: std.StringHashMapUnmanaged(Recalled) = .empty,
    /// Bytes `memo` holds, at most `memo_limit`.
    remembered: usize = 0,
};

/// Bounds `State.memo`, which calls whose arguments never repeat would grow for nothing.
const memo_limit: usize = 256 << 20;

/// A call's key in `State.memo` and the reports before its body ran.
const Memo = struct { key: []const u8, before: Reports };

/// What a body may add to the reports, or leave for a later statement; a call that changed any of it is not
/// remembered.
const Reports = struct { warnings: usize, logs: usize, lengths: usize, refused: bool, invalid: bool, overrun: bool };

/// What `invoke` reads of a remembered call past its body.
const Recalled = struct { value: Value, shape: []const usize, widest: usize, uneven: bool };

/// The call a statement stores or returns whole, the one place a call of a function whose returns differ in
/// length (`Call.uneven`, or yielding more values at run time than constraint generation's result) may stand:
/// the reference's code copies the returned cells into the destination, whose other cells keep their values.
const Sink = struct {
    frame: *const Frame,
    call: api.NodeId,
    target: Target,
    /// The call's run-time values, when there are more than its result's cells.
    widened: ?[]const ir.Register = null,
    /// The row a variable assignment at indexes unknown at compile time stores into (`rowOf`).
    row: ?Row = null,
    /// Where a variable assignment stores, found when the call runs (`locate`).
    destination: ?Destination = null,
    /// Where a store into a signal of the frame stores, found when the call runs (`locate`).
    cells: ?Cells = null,
    /// The cells of `widened` the statement's own store writes: the result's.
    stored: usize = 0,
    /// The dimensions of `widened` when a body run over whole arguments computed them (`witnessed`).
    shape: []const usize = &.{},
    /// The variable a moved call is assigned to (hoist.zig), which holds every run-time value.
    moved: bool = false,

    const Target = union(enum) {
        /// A `return`, a moved call's variable or a component's input: a fresh destination of zeros.
        fresh,
        /// The access a store into a signal of the frame stores into: zeros, the signal's cells.
        signal: api.NodeId,
        /// A variable being declared, by name: zeros until the call.
        declared: api.NameId,
        /// The access a variable assignment stores into.
        assigned: api.NodeId,
    };
};

/// The cells of a variable from the run-time cell `start` on, `length` of them: the row of a store at indexes
/// unknown at compile time.
const Row = struct { variable: *execute.Variable, start: ir.Register, length: usize };

/// The cells of a signal a sink's call stores into, `length` of them with dimensions `rest`: from `offset`
/// on, or from the run-time cell `start` on when an index is unknown at compile time.
const Cells = struct { signal: u32, offset: usize, start: ?ir.Register, rest: []const usize, length: usize, indexed: bool };

/// Cells of a variable a sink's call stores into, from `offset` on.
const Destination = struct { variable: *execute.Variable, offset: usize, rest: []const usize, length: usize, fresh: bool };

/// Where the sink's call stores, when a variable at indexes known at compile time.
fn destinationOf(executor: *Executor, frame: *Frame, sink: Sink) api.Failure!?Destination {
    switch (sink.target) {
        .fresh, .signal => return null,
        .declared => |name| {
            const symbol = frame.find(name) orelse return null;
            if (symbol.data != .variable) return null;
            const variable = symbol.data.variable;
            return .{ .variable = variable, .offset = 0, .rest = variable.dims, .length = variable.cells.len, .fresh = true };
        },
        .assigned => |target| {
            const access = try executor.path(target);
            const symbol = frame.find(access.name) orelse return null;
            if (symbol.data != .variable or access.member != null) return null;
            const variable = symbol.data.variable;
            const at = try executor.scratch.alloc(usize, access.before.len);
            for (access.before, at) |index, *slot| {
                const rewound = try Rewound.take(executor, frame, index) orelse return null;
                defer rewound.restore();
                const number = probeNumber(executor, frame, index) catch |err| switch (err) {
                    error.InvalidSource => return null,
                    else => return err,
                } orelse return null;
                slot.* = std.math.cast(usize, number) orelse return null;
            }
            const offset, const rest = execute.locate(variable.dims, at) orelse return null;
            var length: usize = 1;
            for (rest) |dimension| length *= dimension;
            return .{ .variable = variable, .offset = offset, .rest = rest, .length = length, .fresh = false };
        },
    }
}

/// The calls moved out of an index of a sink's destination (hoist.zig), each read again as unread, so that
/// evaluating the index again takes the values they computed rather than calling again; null when a call of
/// the index was not moved.
const Rewound = struct {
    entries: []const *Moved.Entry,
    hits: []const u32,

    fn take(executor: *Executor, frame: *Frame, index: api.NodeId) api.Failure!?Rewound {
        var entries: std.ArrayList(*Moved.Entry) = .empty;
        if (!try movedIn(executor, frame, index, &entries)) return null;
        const hits = try executor.scratch.alloc(u32, entries.items.len);
        for (entries.items, hits) |entry, *slot| {
            slot.* = entry.hits;
            entry.hits = 0;
        }
        return .{ .entries = entries.items, .hits = hits };
    }

    fn restore(self: Rewound) void {
        for (self.entries, self.hits) |entry, hits| entry.hits = hits;
    }
};

/// Collects the moved calls expression `id` reads, false when one of its calls was not moved.
fn movedIn(executor: *Executor, frame: *Frame, id: api.NodeId, out: *std.ArrayList(*Moved.Entry)) api.Failure!bool {
    const item = try executor.get(id);
    return switch (item.data) {
        .call => {
            const entry = movedEntry(frame, id) orelse return false;
            try out.append(executor.scratch, entry);
            return true;
        },
        .anonymous_component => false,
        .unary => |unary| movedIn(executor, frame, unary.operand, out),
        .parallel => |operand| movedIn(executor, frame, operand, out),
        .binary => |binary| try movedIn(executor, frame, binary.left, out) and try movedIn(executor, frame, binary.right, out),
        .conditional => |choice| try movedIn(executor, frame, choice.condition, out) and try movedIn(executor, frame, choice.yes, out) and try movedIn(executor, frame, choice.no, out),
        .index => |index| try movedIn(executor, frame, index.base, out) and try movedIn(executor, frame, index.index, out),
        .member => |member| movedIn(executor, frame, member.base, out),
        .array_literal, .tuple => |elements| for (elements) |element| {
            if (!try movedIn(executor, frame, element, out)) break false;
        } else true,
        else => !try callsIn(executor, id),
    };
}

/// The row a variable assignment of a sink's call stores into when its indexes are unknown at compile time,
/// computed once: the reference copies the call's values from the row's first cell at run time. The arrays
/// lane evaluated the indexes already, so evaluating them again only emits their code (`Rewound`).
fn rowOf(executor: *Executor, frame: *Frame, sink: *Sink) api.Failure!?Row {
    if (sink.row) |row| return row;
    const target = switch (sink.target) {
        .assigned => |target| target,
        .fresh, .signal, .declared => return null,
    };
    const access = try executor.path(target);
    const symbol = frame.find(access.name) orelse return null;
    if (symbol.data != .variable or access.member != null) return null;
    const variable = symbol.data.variable;
    if (access.before.len > variable.dims.len) return null;
    const start = try rowStart(executor, frame, access.before, variable.dims) orelse return null;
    var length: usize = 1;
    for (variable.dims[access.before.len..]) |dimension| length *= dimension;
    sink.row = .{ .variable = variable, .start = start, .length = length };
    return sink.row;
}

/// The run-time cell the row at `indexes` of an array of `dims` starts at; null when a call of an index was
/// not moved.
fn rowStart(executor: *Executor, frame: *Frame, indexes: []const api.NodeId, dims: []const usize) api.Failure!?ir.Register {
    var start: ?ir.Register = null;
    for (indexes, 0..) |index, position| {
        const span = (try executor.get(index)).span;
        const rewound = try Rewound.take(executor, frame, index) orelse return null;
        defer rewound.restore();
        const cell = try executor.single(try executor.eval(frame, index), span);
        var stride: usize = 1;
        for (dims[position + 1 ..]) |rest| stride *= rest;
        const term = if (stride == 1) cell.register else try operation(executor, frame, .mul, cell.register, try executor.constant(frame, stride), span);
        start = if (start) |sum| try operation(executor, frame, .add, sum, term, span) else term;
    }
    return start orelse try executor.constant(frame, 0);
}

/// Where the sink's call stores, when a signal of the frame that is no bus. The arrays lane evaluated unknown
/// indexes already, so evaluating them again only emits their code (`Rewound`).
fn cellsOf(executor: *Executor, frame: *Frame, sink: Sink) api.Failure!?Cells {
    const target = switch (sink.target) {
        .signal => |target| target,
        .fresh, .declared, .assigned => return null,
    };
    const access = try executor.path(target);
    const symbol = frame.find(access.name) orelse return null;
    if (symbol.data != .signal or access.member != null) return null;
    const signal = frame.signals.items[symbol.data.signal];
    if (signal.layout != null or access.before.len > signal.dims.len) return null;
    const rest = signal.dims[access.before.len..];
    var length: usize = 1;
    for (rest) |dimension| length *= dimension;
    const at = try executor.scratch.alloc(usize, access.before.len);
    const known = for (access.before, at) |index, *slot| {
        const rewound = try Rewound.take(executor, frame, index) orelse return null;
        defer rewound.restore();
        const number = probeNumber(executor, frame, index) catch |err| switch (err) {
            error.InvalidSource => return null,
            else => return err,
        } orelse break false;
        slot.* = std.math.cast(usize, number) orelse return null;
    } else true;
    if (known) {
        const offset, _ = execute.locate(signal.dims, at) orelse return null;
        return .{ .signal = symbol.data.signal, .offset = offset, .start = null, .rest = rest, .length = length, .indexed = at.len > 0 };
    }
    const start = try rowStart(executor, frame, access.before, signal.dims) orelse return null;
    return .{ .signal = symbol.data.signal, .offset = 0, .start = start, .rest = rest, .length = length, .indexed = true };
}

/// Finds where a variable assignment's call stores when the call runs, before the statement's moved calls,
/// which its indexes may read, are gone.
fn locate(executor: *Executor, frame: *Frame, sink: *Sink) api.Failure!void {
    if (sink.target == .signal and sink.cells == null) sink.cells = try cellsOf(executor, frame, sink.*);
    if (sink.target != .assigned or sink.destination != null or sink.row != null) return;
    sink.destination = try destinationOf(executor, frame, sink.*);
    if (sink.destination == null) _ = try rowOf(executor, frame, sink);
}

fn operation(executor: *Executor, frame: *Frame, opcode: ir.Opcode, left: ir.Register, right: ir.Register, span: api.Span) api.Failure!ir.Register {
    const out = try frame.emitter.register();
    try frame.emitter.emit(executor.scratch, .{ .binary = .{ .result = out, .opcode = opcode, .left = left, .right = right, .span = span } });
    return out;
}

/// Opens a block run when run-time cell `start`, where a row starts, is cell `first`, returning the block to
/// make current again after it.
fn openRow(executor: *Executor, frame: *Frame, start: ir.Register, first: usize, span: api.Span) api.Failure!usize {
    const condition = try operation(executor, frame, .eq, start, try executor.constant(frame, first), span);
    const parent = frame.emitter.current;
    const block = try frame.emitter.block(executor.scratch);
    try frame.emitter.emit(executor.scratch, .{ .branch = .{ .condition = condition, .then = block } });
    frame.emitter.current = block.index();
    return parent;
}

fn stateOf(executor: *Executor) ?*State {
    return @ptrCast(@alignCast(executor.lanes.get(.functions) orelse return null));
}

fn definition(_: ?*anyopaque, executor: *Executor, id: api.NodeId) api.Failure!bool {
    if ((try executor.get(id)).data != .function) return false;
    const state = stateOf(executor) orelse blk: {
        const created = try executor.scratch.create(State);
        created.* = .{};
        executor.lanes.set(.functions, created);
        for (executor.program.roots) |root| {
            const node = try executor.get(root);
            if (node.data == .template) try hoist.plan(executor, &created.expansions, node.data.template.body, &created.plans);
        }
        break :blk created;
    };
    try constants.expand(executor.scratch, executor.program, id, &state.expansions);
    try hoist.plan(executor, &state.expansions, (try executor.get(id)).data.function.body, &state.plans);
    return true;
}

/// The function root named `name` (canonical), if any.
fn functionNamed(executor: *Executor, name: api.NameId) api.Failure!?api.NodeId {
    for (executor.program.roots) |root| {
        const node = try executor.get(root);
        if (node.data != .function) continue;
        if (try executor.canon(node.data.function.name, node.span) == name) return root;
    }
    return null;
}

// ------------------------------------------------------------------ statements

fn statement(_: ?*anyopaque, executor: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const item = try executor.get(id);
    const call = callOf(frame);
    if (call) |current| {
        if (current.bypass == id) {
            current.bypass = null;
            return false;
        }
    }
    // A statement storing a call whole runs again with its sink set, for the call to find.
    if (stateOf(executor)) |state| if (try sinkOf(executor, frame, item)) |sink| if (!sinking(state, frame, sink.call)) {
        const previous = state.sink;
        state.sink = sink;
        defer state.sink = previous;
        try executor.statement(frame, id);
        if (state.sink.?.widened) |results| try spread(executor, frame, &state.sink.?, results, item);
        return true;
    };
    if (call) |current| if (current.settled != null or frame.speculative != 0) return unreached(executor, frame, current, id, item);
    if (try hoisted(executor, frame, id)) return true;
    return dispatch(executor, frame, call, id, item, false);
}

/// The call statement `item` stores whole, if it calls a function.
fn sinkOf(executor: *Executor, frame: *Frame, item: api.Node) api.Failure!?Sink {
    switch (item.data) {
        .declaration => |declaration| {
            const value = declaration.initializer orelse return null;
            if (declaration.kind != .variable or !try callsFunction(executor, value)) return null;
            return .{ .frame = frame, .call = value, .target = .{ .declared = try executor.canon(declaration.name, item.span) } };
        },
        .assignment => |assignment| {
            if (!try callsFunction(executor, assignment.value)) return null;
            if (assignment.kind != .variable) return .{ .frame = frame, .call = assignment.value, .target = try signalTarget(executor, frame, assignment.target) };
            return switch ((try executor.get(assignment.target)).data) {
                .name, .index => .{ .frame = frame, .call = assignment.value, .target = .{ .assigned = assignment.target } },
                else => null,
            };
        },
        else => return null,
    }
}

/// The sink target of a signal store into `target`: a signal of the frame, or a component's input.
fn signalTarget(executor: *Executor, frame: *Frame, target: api.NodeId) api.Failure!Sink.Target {
    switch ((try executor.get(target)).data) {
        .name, .index => {},
        else => return .fresh,
    }
    const symbol = frame.find((try executor.path(target)).name) orelse return .fresh;
    return if (symbol.data == .signal) .{ .signal = target } else .fresh;
}

/// Whether `frame`'s statement storing call `id` runs with its sink set.
fn sinking(state: *const State, frame: *const Frame, id: api.NodeId) bool {
    const sink = state.sink orelse return false;
    return sink.frame == frame and sink.call == id;
}

/// Whether expression `id` is a call of a function.
fn callsFunction(executor: *Executor, id: api.NodeId) api.Failure!bool {
    const node = try executor.get(id);
    if (node.data != .call) return false;
    const callee = try executor.get(node.data.call.callee);
    if (callee.data != .name) return false;
    return try functionNamed(executor, try executor.canon(callee.data.name, callee.span)) != null;
}

/// A statement of a function body the reference never runs at constraint generation: after a `return` under
/// an unknown condition, or in a call it never evaluates. It only feeds the witness, so it runs speculatively
/// without warnings, and a statement failing with an index out of bounds becomes a failing `assert`: the
/// reference's witness reads adjacent memory there, okcircom's fails as for an index out of range at run time.
fn unreached(executor: *Executor, frame: *Frame, call: *Call, id: api.NodeId, item: api.Node) api.Failure!bool {
    frame.speculative += 1;
    defer frame.speculative -= 1;
    const warnings = if (executor.report) |out| out.warnings.items.len else 0;
    defer if (executor.report) |out| out.warnings.shrinkRetainingCapacity(warnings);
    const mark = try Mark.take(executor, frame);
    defer mark.release(frame);
    const moved = hoisted(executor, frame, id) catch |err| return trap(executor, frame, call, mark, err, item);
    if (!moved) _ = dispatch(executor, frame, call, id, item, true) catch |err| return trap(executor, frame, call, mark, err, item);
    return true;
}

/// Where a statement started, to drop the code of one that failed.
const Mark = struct {
    blocks: usize,
    block: usize,
    emitted: usize,
    virtuals: u32,
    /// The emitter's journal from here on puts its pending stores back.
    stores: usize,
    last: usize,
    unknown: bool,
    /// A known loop pops the condition states of the statements around it, so the states are copied whole.
    conditions: @FieldType(Frame, "conditions"),
    symbols: usize,
    marks: usize,
    report: ?execute.Report,

    fn take(executor: *Executor, frame: *Frame) api.Failure!Mark {
        const emitter = &frame.emitter;
        const conditions = try frame.conditions.clone(executor.scratch);
        return .{
            .blocks = emitter.blocks.items.len,
            .block = emitter.current,
            .emitted = emitter.blocks.items[emitter.current].items.len,
            .virtuals = emitter.virtuals,
            .stores = emitter.markStores(executor.scratch),
            .last = emitter.last,
            .unknown = frame.unknown,
            .conditions = conditions,
            .symbols = frame.symbols.items.len,
            .marks = frame.marks.items.len,
            .report = if (executor.report) |out| out.* else null,
        };
    }

    fn release(_: Mark, frame: *Frame) void {
        frame.emitter.releaseStores();
    }

    fn restore(self: Mark, executor: *Executor, frame: *Frame) error{OutOfMemory}!void {
        const emitter = &frame.emitter;
        emitter.blocks.shrinkRetainingCapacity(self.blocks);
        try emitter.discard(self.blocks);
        emitter.current = self.block;
        emitter.blocks.items[self.block].shrinkRetainingCapacity(self.emitted);
        emitter.forget(self.virtuals);
        try emitter.restoreStores(self.stores);
        emitter.last = self.last;
        frame.unknown = self.unknown;
        frame.conditions = self.conditions;
        frame.truncate(self.symbols);
        frame.marks.shrinkRetainingCapacity(self.marks);
        frame.returned = null;
        if (executor.report) |out| if (self.report) |saved| {
            out.code = saved.code;
            out.diagnostic = saved.diagnostic;
        };
    }
};

/// An unreached statement failed: an index out of bounds becomes a failing `assert` at the failure, which
/// keeps the call; a `return` then returns unknown values. A known loop past its bound (`unreached_shift`) runs
/// at run time instead. Other failures are refused.
fn trap(executor: *Executor, frame: *Frame, call: *Call, mark: Mark, err: api.Failure, item: api.Node) api.Failure!bool {
    if (err == error.CapacityExceeded) if (stateOf(executor)) |state| if (state.overrun) |condition| {
        state.overrun = null;
        if (loopCondition(item) == condition) {
            try mark.restore(executor, frame);
            const again = try Mark.take(executor, frame);
            defer again.release(frame);
            loopStatement(executor, frame, call, item, .runtime) catch |failure| {
                if (failure == error.OutOfMemory) return failure;
                try again.restore(executor, frame);
                const retry = try Mark.take(executor, frame);
                defer retry.release(frame);
                loopStatement(executor, frame, call, item, .unbounded) catch |late| return trap(executor, frame, call, retry, late, item);
            };
            return true;
        }
    };
    if (err != error.InvalidSource or executor.failed != .out_of_bounds) return continued(executor, call, err, item.span);
    const at = if (executor.report) |out| out.diagnostic.span orelse item.span else item.span;
    // A variable whose initializer failed stays declared for the code after it, which the `assert` guards.
    const declared = if (item.data == .declaration and frame.symbols.items.len > mark.symbols) frame.symbols.items[mark.symbols] else null;
    try mark.restore(executor, frame);
    const scratch = executor.scratch;
    if (declared) |symbol| if (symbol.data == .variable) {
        const variable = symbol.data.variable;
        @memset(variable.cells, .non_quadratic);
        try frame.declare(scratch, symbol);
        const zero = try executor.constant(frame, 0);
        for (0..variable.cells.len) |index| try frame.emitter.emit(scratch, .{ .store_local = .{ .local = @fromBackingInt(variable.first_local + @as(u32, @intCast(index))), .value = zero } });
    };
    const zero = try executor.constant(frame, 0);
    try frame.emitter.emit(scratch, .{ .assert = .{ .condition = zero, .span = at } });
    call.effect(frame);
    if (item.data == .return_statement) {
        const count = if (call.widest != 0) call.widest else 1;
        yields(call, count, call.dims);
        const cells = try scratch.alloc(execute.Cell, count);
        const registers = try scratch.alloc(ir.Register, count);
        for (cells, registers) |*cell, *register| {
            register.* = try executor.constant(frame, 0);
            cell.* = .{ .value = .non_quadratic, .register = register.* };
        }
        try frame.emitter.emit(scratch, .{ .@"return" = registers });
        frame.returned = .{ .dims = call.dims, .cells = cells };
    }
    return true;
}

// ------------------------------------------------------------------ moved calls

/// The calls a frame ran before the statement under execution moved them there (hoist.zig).
const Moved = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// The statement run again once its calls ran.
    bypass: ?api.NodeId = null,
    /// The moved call being run, which must not find itself.
    running: ?api.NodeId = null,
    /// Calls of a template run where constraint generation does not reach them, each in its own block, which
    /// `finish` empties where the reference drops the call.
    drops: std.ArrayList(Drop) = .empty,
    /// Set when a later read of a call moved out of a loop body computes another value than the moved call.
    diverged: bool = false,
    /// Set while a template loop runs again as the witness runs it: its reads take the moved values.
    witness: bool = false,

    /// `hits` counts the reads: a loop reads the one value its call computed before the loop. `looped`: the
    /// call moved out of a `while` body.
    const Entry = struct { call: api.NodeId, value: Value, hits: u32 = 0, looped: bool = false, wide: ?Wide = null };
    /// The run-time values of a moved call whose body, run over whole arguments, computed more than the
    /// result's cells: the reference's code assigns them all to the call's variable, which a call reading
    /// that variable as an argument passes whole (`wholeArguments`).
    const Wide = struct { dims: []const usize, registers: []const ir.Register };
    /// `arguments`: the known scalar values the call ran with; `first`: the locals of its `results` cells.
    const Drop = struct { block: usize, item: hoist.Item, function: api.NodeId, arguments: []const ?u256, first: u32, results: usize };
};

fn movedOf(executor: *Executor, frame: *Frame) api.Failure!*Moved {
    if (frame.lanes.get(.functions)) |slot| return @ptrCast(@alignCast(slot));
    const created = try executor.scratch.create(Moved);
    created.* = .{};
    frame.lanes.set(.functions, created);
    return created;
}

/// What a moved call's guards make of it. `dropped`: run where constraint generation does not, the reference
/// keeping it unless it drops the call (`finish`).
const Run = enum { skip, normal, speculative, dropped };

/// Runs the calls `clean_sugar` moves before statement `id`, then the statement, which reads them. In a
/// template the reference's code is what constraint generation ran, an `if` whose condition computed one value
/// every time replaced by its branch and an expression that did by that value: a call runs before the
/// statement whatever its conditions, unless such an `if` or expression drops it, which `finish` decides
/// once every execution ran. A function body is witness code over any arguments, so its moved calls run
/// whatever the conditions, those constraint generation does not reach speculatively.
fn hoisted(executor: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const state = stateOf(executor) orelse return false;
    const items = state.plans.get(id) orelse return false;
    const moved = try movedOf(executor, frame);
    if (moved.bypass == id) {
        moved.bypass = null;
        return false;
    }
    const start = moved.entries.items.len;
    defer moved.entries.shrinkRetainingCapacity(start);
    const in_function = callOf(frame) != null;
    var ran = false;
    for (items) |item| {
        // An enclosing statement moved it already.
        const earlier = for (moved.entries.items[0..start]) |entry| {
            if (entry.call == item.call) break true;
        } else false;
        if (earlier) continue;
        const run = try decide(executor, frame, item.guards, in_function);
        if (run == .skip) continue;
        const looped = for (item.guards) |guard| {
            if (guard.kind == .loop) break true;
        } else false;
        ran = true;
        if (run == .dropped) {
            const ran_call = try dropped(executor, frame, state, moved, item);
            try moved.entries.append(executor.scratch, .{ .call = item.call, .value = ran_call.value, .hits = 1, .looped = looped, .wide = ran_call.wide });
            continue;
        }
        if (run == .speculative) frame.speculative += 1;
        defer if (run == .speculative) {
            frame.speculative -= 1;
        };
        const previous = moved.running;
        moved.running = item.call;
        defer moved.running = previous;
        // The call is the whole value of its variable.
        const outer = state.sink;
        state.sink = .{ .frame = frame, .call = item.call, .target = .fresh, .moved = true };
        defer state.sink = outer;
        const value = try executor.eval(frame, item.call);
        try moved.entries.append(executor.scratch, .{ .call = item.call, .value = value, .looped = looped, .wide = wideOf(state.sink.?, value) });
    }
    // A `while` body's calls, here or moved by an enclosing statement, feed every iteration.
    const loop = !in_function and (try executor.get(id)).data == .while_statement and for (moved.entries.items) |entry| {
        if (entry.looped) break true;
    } else false;
    if (!ran and !loop) return false;
    moved.bypass = id;
    defer moved.bypass = null;
    if (loop) try rerunLoop(executor, frame, moved, id, items) else try executor.statement(frame, id);
    return true;
}

/// The run-time values a moved call left in its variable's `sink`, when more than its `value`'s cells.
fn wideOf(sink: Sink, value: Value) ?Moved.Wide {
    const results = sink.widened orelse return null;
    if (sink.shape.len <= value.dims.len) return null;
    return .{ .dims = sink.shape, .registers = results };
}

fn decide(executor: *Executor, frame: *Frame, guards: []const hoist.Guard, in_function: bool) api.Failure!Run {
    var run: Run = .normal;
    for (guards) |guard| {
        // A condition calling a function is left unevaluated here. In a template the call runs before an `if`
        // whatever the condition, and `finish` drops it where the condition computed one value every time.
        if (try callsIn(executor, guard.condition)) {
            if (!in_function) return if (guard.kind == .loop) .skip else .dropped;
            run = .speculative;
            continue;
        }
        const known = try probe(executor, frame, guard.condition) orelse {
            // Constraint generation runs both branches of an unknown `if` and neither arm of an unknown inline
            // switch.
            if (guard.arm) run = .speculative;
            continue;
        };
        const live = switch (guard.kind) {
            .yes, .loop => known,
            .no => !known,
        };
        if (!live) return if (in_function) .speculative else .dropped;
    }
    return run;
}

/// Runs moved call `item` where constraint generation does not reach it, in a block of its own that `finish`
/// may empty or run again; its value reaches the code after the block through locals, zero when dropped.
fn dropped(executor: *Executor, frame: *Frame, state: *State, moved: *Moved, item: hoist.Item) api.Failure!struct { value: Value, wide: ?Moved.Wide } {
    const scratch = executor.scratch;
    const node = try executor.get(item.call);
    const callee = try executor.get(node.data.call.callee);
    const function = try functionNamed(executor, try executor.canon(callee.data.name, callee.span)) orelse return executor.malformed(node.span);
    const emitter = &frame.emitter;
    const parent = emitter.current;
    const block = try emitter.block(scratch);
    emitter.current = block.index();
    frame.speculative += 1;
    const previous = moved.running;
    moved.running = item.call;
    // The call is the whole value of its variable.
    const outer = state.sink;
    state.sink = .{ .frame = frame, .call = item.call, .target = .fresh, .moved = true };
    const arguments = try scratch.alloc(Value, node.data.call.arguments.len);
    // Constraint generation's result where the witness's call runs over whole arguments.
    var narrow: ?struct { dims: []const usize, cells: usize } = null;
    const value: api.Failure!Value = blk: {
        var wides: ?[]?Moved.Wide = null;
        var replay: Replay = .{ .frame = frame, .previous = replaying };
        replaying = &replay;
        defer replaying = replay.previous;
        for (node.data.call.arguments, arguments, 0..) |argument, *slot, position| {
            noteWide(executor, frame, argument, position, arguments.len, &wides) catch |err| break :blk err;
            replay.operands(executor, frame, argument) catch |err| break :blk err;
            slot.* = executor.eval(frame, argument) catch |err| break :blk err;
        }
        const whole = (wholeArguments(executor, frame, node.data.call.arguments, arguments, wides) catch |err| break :blk err) orelse
            break :blk callOver(executor, frame, item.call, function, arguments, node.span);
        const folded = (quiet(executor, frame, function, arguments, node.span) catch |err| break :blk err).value;
        narrow = .{ .dims = scratch.dupe(usize, folded.dims) catch |err| break :blk err, .cells = folded.cells.len };
        break :blk callOver(executor, frame, item.call, function, whole, node.span);
    };
    const sink = state.sink.?;
    state.sink = outer;
    moved.running = previous;
    frame.speculative -= 1;
    emitter.current = parent;
    var result = try value;
    var wide = wideOf(sink, result);
    if (wide == null) if (narrow) |folded| if (folded.cells < result.cells.len and folded.dims.len < result.dims.len) {
        const all = try scratch.alloc(ir.Register, result.cells.len);
        for (all, result.cells) |*register, cell| register.* = cell.register;
        wide = .{ .dims = result.dims, .registers = all };
        result = .{ .dims = folded.dims, .cells = result.cells[0..folded.cells] };
    };
    const registers = try scratch.alloc(ir.Register, result.cells.len);
    for (registers, result.cells) |*register, cell| register.* = cell.register;
    const first = try stash(executor, frame, block.index(), registers);
    const wide_first = if (wide) |values| try stash(executor, frame, block.index(), values.registers) else 0;
    try emitter.emit(scratch, .{ .branch = .{ .condition = try executor.constant(frame, 1), .then = block } });
    try reload(executor, frame, first, registers);
    const cells = try scratch.alloc(execute.Cell, result.cells.len);
    for (cells, result.cells, registers) |*cell, source, register| cell.* = .{ .value = source.value, .register = register };
    if (wide) |*values| {
        const out = try scratch.alloc(ir.Register, values.registers.len);
        try reload(executor, frame, wide_first, out);
        values.registers = out;
    }
    const known = try scratch.alloc(?u256, arguments.len);
    for (known, arguments) |*slot, argument| slot.* = if (argument.dims.len == 0 and argument.cells[0].value == .number) argument.cells[0].value.number else null;
    try moved.drops.append(scratch, .{ .block = block.index(), .item = item, .function = function, .arguments = known, .first = first, .results = result.cells.len });
    return .{ .value = .{ .dims = result.dims, .cells = cells }, .wide = wide };
}

/// Stores `values`, computed in `block`, into fresh locals there, which hold zeros where the block does not
/// run; returns the first local.
fn stash(executor: *Executor, frame: *Frame, block: usize, values: []const ir.Register) api.Failure!u32 {
    const emitter = &frame.emitter;
    const first = try emitter.local(values.len);
    const zero = try executor.constant(frame, 0);
    for (0..values.len) |index| try emitter.emit(executor.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(index))), .value = zero } });
    const parent = emitter.current;
    emitter.current = block;
    for (values, 0..) |value, index| try emitter.emit(executor.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(index))), .value = value } });
    emitter.current = parent;
    return first;
}

/// Reads the locals from `first` on into fresh registers, `out`.
fn reload(executor: *Executor, frame: *Frame, first: u32, out: []ir.Register) api.Failure!void {
    for (out, 0..) |*register, index| {
        register.* = try frame.emitter.register();
        try frame.emitter.emit(executor.scratch, .{ .load_local = .{ .result = register.*, .local = @fromBackingInt(first + @as(u32, @intCast(index))) } });
    }
}

/// Empties the block of each call `dropped` ran that the reference drops: under an `if` whose condition
/// computed one value every time, one that skips the branch, or inside an expression that computed one value
/// every time, which the reference replaces by that value.
fn finish(_: ?*anyopaque, executor: *Executor, frame: *Frame) api.Failure!void {
    const slot = frame.lanes.get(.functions) orelse return;
    const moved: *Moved = @ptrCast(@alignCast(slot));
    const stale = frame.stale orelse return;
    for (moved.drops.items) |drop| {
        if (try droppedBy(executor, frame, stale, drop.item)) {
            frame.emitter.blocks.items[drop.block].clearRetainingCapacity();
        } else try foldArguments(executor, frame, stale, drop);
    }
}

/// `apply_computed` on the arguments of a call `dropped` ran: an argument that computed one value every time
/// constraint generation ran it is that value, not what it computes where the call was run, so the call runs
/// again with it. Only calls over known scalars are run again.
fn foldArguments(executor: *Executor, frame: *Frame, stale: execute.Stale, drop: Moved.Drop) api.Failure!void {
    const node = try executor.get(drop.item.call);
    const scratch = executor.scratch;
    const values = try scratch.alloc(u256, drop.arguments.len);
    var changed = false;
    for (values, drop.arguments, node.data.call.arguments) |*slot, ran, argument| {
        const value = ran orelse return;
        slot.* = switch (stale.computed(stale.context, argument)) {
            .values => |computed_values| if (computed_values.len == 1) computed_values[0] else value,
            else => value,
        };
        changed = changed or slot.* != value;
    }
    if (!changed) return;
    const emitter = &frame.emitter;
    const parent = emitter.current;
    const deferring = emitter.deferring;
    emitter.blocks.items[drop.block].clearRetainingCapacity();
    emitter.current = drop.block;
    emitter.deferring = false;
    frame.speculative += 1;
    defer {
        frame.speculative -= 1;
        emitter.deferring = deferring;
        emitter.current = parent;
    }
    const arguments = try scratch.alloc(Value, values.len);
    for (arguments, values) |*slot, value| slot.* = try executor.scalar(.{ .number = value }, try executor.constant(frame, value));
    const result = try callOver(executor, frame, drop.item.call, drop.function, arguments, node.span);
    if (result.cells.len != drop.results) return executor.unsupported(node.span, "returns of different sizes in one function are not supported");
    for (result.cells, 0..) |cell, index| try emitter.emit(scratch, .{ .store_local = .{ .local = @fromBackingInt(drop.first + @as(u32, @intCast(index))), .value = cell.register } });
}

fn droppedBy(executor: *Executor, frame: *Frame, stale: execute.Stale, item: hoist.Item) api.Failure!bool {
    for (item.guards) |guard| {
        if (guard.kind == .loop or guard.arm) continue;
        const truth = switch (stale.computed(stale.context, guard.condition)) {
            .values => |values| if (values.len == 1) field.language.truth(values[0]) else continue,
            .varies => continue,
            .missing => switch ((try executor.get(guard.condition)).data) {
                .number, .literal => try probe(executor, frame, guard.condition) orelse continue,
                else => continue,
            },
        };
        if (truth != (guard.kind == .yes)) return true;
    }
    for (item.enclosing) |id| if (stale.computed(stale.context, id) == .values) return true;
    return false;
}

/// A template `while` whose body's calls moved before it: constraint generation unrolls it, reading a fresh
/// value of each call every iteration, where the witness reads the moved values. When one differs, the
/// unrolled code is dropped and the loop runs again as the witness runs it, a run-time `loop` over the moved
/// values; the cells it writes keep constraint generation's values and hold the witness's stale.
fn rerunLoop(executor: *Executor, frame: *Frame, moved: *Moved, id: api.NodeId, items: []const hoist.Item) api.Failure!void {
    const item = try executor.get(id);
    const loop = item.data.while_statement;
    const emitter = &frame.emitter;
    const blocks = emitter.blocks.items.len;
    const block = emitter.current;
    const emitted = emitter.blocks.items[block].items.len;
    const virtuals = emitter.virtuals;
    const stores = emitter.markStores(executor.scratch);
    defer emitter.releaseStores();
    const last = emitter.last;
    const drops = moved.drops.items.len;
    const before = try snapshot(executor, frame);
    // Inside another loop's witness run every moved value is already unknown.
    if (moved.witness) return executor.statement(frame, id);
    const outer = moved.diverged;
    moved.diverged = false;
    defer moved.diverged = outer or moved.diverged;
    try executor.statement(frame, id);
    if (!moved.diverged) return;
    if (!try plain(executor, frame, loop.body)) return executor.unsupported(item.span, "a loop whose moved calls compute other values in later iterations is supported only when it writes variables alone");
    for (items) |planned| if (!for (moved.entries.items) |entry| {
        if (entry.call == planned.call) break true;
    } else false) return executor.unsupported(item.span, "a loop whose moved calls compute other values in later iterations is not supported here");
    const stale = frame.stale orelse return executor.unsupported(item.span, "a loop whose moved calls compute other values in later iterations is not supported here");
    const after = try snapshot(executor, frame);
    emitter.blocks.shrinkRetainingCapacity(blocks);
    try emitter.discard(blocks);
    moved.drops.shrinkRetainingCapacity(drops);
    emitter.current = block;
    emitter.blocks.items[block].shrinkRetainingCapacity(emitted);
    emitter.forget(virtuals);
    try emitter.restoreStores(stores);
    emitter.last = last;
    restore(before);
    {
        frame.speculative += 1;
        defer frame.speculative -= 1;
        moved.witness = true;
        defer moved.witness = false;
        try unknownLoop(executor, frame, null, .{ .condition = loop.condition, .body = loop.body, .step = null }, false);
    }
    for (after) |saved| for (saved.cells, saved.variable.cells, 0..) |known, witness, index| {
        if (known == .number and witness != .number) try stale.mark(stale.context, executor, saved.variable.first_local + @as(u32, @intCast(index)));
    };
    restore(after);
}

const Saved = struct { variable: *execute.Variable, cells: []const algebra.Expression };

/// The cells of every variable in scope.
fn snapshot(executor: *Executor, frame: *Frame) api.Failure![]const Saved {
    var out: std.ArrayList(Saved) = .empty;
    for (frame.symbols.items) |symbol| switch (symbol.data) {
        .variable => |variable| try out.append(executor.scratch, .{ .variable = variable, .cells = try executor.scratch.dupe(algebra.Expression, variable.cells) }),
        else => {},
    };
    return out.items;
}

fn restore(saved: []const Saved) void {
    for (saved) |entry| @memcpy(entry.variable.cells, entry.cells);
}

/// Whether statement `id` writes variables alone, which a loop of the witness may run without constraint
/// generation.
fn plain(executor: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const item = try executor.get(id);
    return switch (item.data) {
        .assignment => |assignment| blk: {
            if (assignment.kind != .variable) break :blk false;
            const symbol = frame.find((try executor.path(assignment.target)).name) orelse break :blk false;
            break :blk symbol.data == .variable;
        },
        .if_statement => |branch| try plain(executor, frame, branch.yes) and (if (branch.no) |no| try plain(executor, frame, no) else true),
        .while_statement => |inner| plain(executor, frame, inner.body),
        .block => |statements| for (statements) |statement_id| {
            if (!try plain(executor, frame, statement_id)) break false;
        } else true,
        .log_statement => true,
        else => false,
    };
}

/// The truth of call-free `condition` when it is known; its code is dropped. Speculative, so the lanes do not
/// count it as an execution.
fn probe(executor: *Executor, frame: *Frame, condition: api.NodeId) api.Failure!?bool {
    const number = try probeNumber(executor, frame, condition) orelse return null;
    return field.language.truth(number);
}

/// The value of call-free scalar expression `id` when it is known; its code is dropped.
fn probeNumber(executor: *Executor, frame: *Frame, condition: api.NodeId) api.Failure!?u256 {
    frame.speculative += 1;
    defer frame.speculative -= 1;
    const emitter = &frame.emitter;
    const blocks = emitter.blocks.items.len;
    const block = emitter.current;
    const emitted = emitter.blocks.items[block].items.len;
    const virtuals = emitter.virtuals;
    const stores = emitter.stores.count();
    const mark = executor.transientMark();
    const span = (try executor.get(condition)).span;
    const cell = try executor.single(try executor.eval(frame, condition), span);
    if (emitter.blocks.items.len == blocks and emitter.current == block and emitter.stores.count() == stores)
        emitter.blocks.items[block].shrinkRetainingCapacity(emitted);
    emitter.forget(virtuals);
    executor.freeTransient(mark);
    if (cell.value != .number) return null;
    return cell.value.number;
}

/// Whether expression `id` holds a call.
fn callsIn(executor: *Executor, id: api.NodeId) api.Failure!bool {
    const item = try executor.get(id);
    return switch (item.data) {
        .call, .anonymous_component => true,
        .unary => |unary| callsIn(executor, unary.operand),
        .parallel => |operand| callsIn(executor, operand),
        .binary => |binary| try callsIn(executor, binary.left) or try callsIn(executor, binary.right),
        .conditional => |choice| try callsIn(executor, choice.condition) or try callsIn(executor, choice.yes) or try callsIn(executor, choice.no),
        .index => |index| try callsIn(executor, index.base) or try callsIn(executor, index.index),
        .member => |member| callsIn(executor, member.base),
        .array_literal, .tuple => |elements| for (elements) |element| {
            if (try callsIn(executor, element)) break true;
        } else false,
        .name => if (stateOf(executor)) |state| if (state.expansions.get(id)) |expansion| switch (expansion) {
            .zero => false,
            .node => |value| callsIn(executor, value),
        } else false else false,
        else => false,
    };
}

/// The moved call a read of call `id` takes, the least read one of its occurrences.
fn movedEntry(frame: *Frame, id: api.NodeId) ?*Moved.Entry {
    const slot = frame.lanes.get(.functions) orelse return null;
    const moved: *Moved = @ptrCast(@alignCast(slot));
    if (moved.running == id) return null;
    var found: ?*Moved.Entry = null;
    for (moved.entries.items) |*entry| {
        if (entry.call != id) continue;
        if (found == null or entry.hits < found.?.hits) found = entry;
    }
    return found;
}

/// A later read of a moved call, a loop's: the value the call computes here, which constraint generation
/// takes and a known value keeps in the witness too, and otherwise the moved call's run-time value. Where the
/// known value differs from the moved call's, the witness reads another value than constraint generation: a
/// template loop runs again (`rerunLoop`), and a function body runs again at run time (`Frame.runtime`).
fn reread(executor: *Executor, frame: *Frame, id: api.NodeId, entry: *const Moved.Entry, function: api.NodeId, arguments: []const Value, span: api.Span) api.Failure!Value {
    const fresh = (try quiet(executor, frame, function, arguments, span)).value;
    if (fresh.cells.len != entry.value.cells.len) return executor.unsupported(span, "returns of different sizes in one function are not supported");
    const cells = try executor.transient().alloc(execute.Cell, fresh.cells.len);
    var diverged = false;
    for (cells, fresh.cells, entry.value.cells) |*cell, now, moved| {
        const register = if (now.value == .number) try executor.constant(frame, now.value.number) else moved.register;
        cell.* = .{ .value = now.value, .register = register };
        if (now.value == .number and !(moved.value == .number and moved.value.number == now.value.number)) diverged = true;
    }
    if (diverged and entry.looped) if (callOf(frame) == null) {
        (try movedOf(executor, frame)).diverged = true;
    } else if (frame.stale) |stale| {
        // A stale register makes the call run the body again at run time.
        const local = try frame.emitter.local(1);
        try frame.emitter.emit(executor.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = entry.value.cells[0].register } });
        const out = try frame.emitter.register();
        try frame.emitter.emit(executor.scratch, .{ .load_local = .{ .result = out, .local = @fromBackingInt(local) } });
        const index = frame.emitter.blocks.items[frame.emitter.current].items.len - 1;
        try stale.record(stale.context, executor, frame, id, &.{.non_quadratic}, &.{.{ .index = index, .register = out }});
    };
    return .{ .dims = fresh.dims, .cells = cells };
}

/// Whether reads of moved calls take their run-time values: in a template loop's witness run, or a function
/// body run again at run time.
fn witnessing(frame: *Frame) bool {
    if (frame.runtime) return true;
    const slot = frame.lanes.get(.functions) orelse return false;
    const moved: *Moved = @ptrCast(@alignCast(slot));
    return moved.witness;
}

/// `value`'s registers with every cell unknown.
fn unknownOf(executor: *Executor, value: Value) api.Failure!Value {
    const cells = try executor.transient().alloc(execute.Cell, value.cells.len);
    for (cells, value.cells) |*cell, source| cell.* = .{ .value = .non_quadratic, .register = source.register };
    return .{ .dims = value.dims, .cells = cells };
}

/// `invoke` for the values alone, with whatever code it emits dropped.
fn quiet(executor: *Executor, frame: *Frame, function: api.NodeId, arguments: []const Value, span: api.Span) api.Failure!Called {
    const emitter = &frame.emitter;
    const blocks = emitter.blocks.items.len;
    const block = emitter.current;
    const emitted = emitter.blocks.items[block].items.len;
    const stores = emitter.stores.count();
    const called = try invoke(executor, frame, null, function, arguments, span, .values, false);
    if (emitter.blocks.items.len == blocks and emitter.current == block and emitter.stores.count() == stores)
        emitter.blocks.items[block].shrinkRetainingCapacity(emitted);
    return called;
}

fn continued(executor: *Executor, call: *const Call, err: api.Failure, span: api.Span) api.Failure {
    if (err != error.InvalidSource) return err;
    if (call.settled == null) return executor.unsupported(span, "a function call the reference never evaluates fails");
    return executor.unsupported(span, "a function fails after returning under a condition unknown at compile time, where the reference stops");
}

/// Runs `item` if this lane owns it; with `force`, hands any other statement to the core.
fn dispatch(executor: *Executor, frame: *Frame, call: ?*Call, id: api.NodeId, item: api.Node, force: bool) api.Failure!bool {
    switch (item.data) {
        .while_statement, .for_statement => try loopStatement(executor, frame, call, item, .unrolled),
        .return_statement => |value| try returnStatement(executor, frame, call orelse return executor.malformed(item.span), value, item.span),
        .if_statement => |branch| {
            const current = call orelse return false;
            try conditional(executor, frame, current, branch, item.span);
        },
        .assert_statement => |argument| {
            const current = call orelse return false;
            try assertion(executor, frame, current, argument, item.span);
        },
        .log_statement => {
            const current = call orelse return false;
            current.effect(frame);
            if (!force) return false;
            current.bypass = id;
            try executor.statement(frame, id);
        },
        else => {
            if (!force) return false;
            call.?.bypass = id;
            try executor.statement(frame, id);
        },
    }
    return true;
}

/// The core's `assert`, noting a condition unknown at compile time.
fn assertion(executor: *Executor, frame: *Frame, call: *Call, argument: api.NodeId, span: api.Span) api.Failure!void {
    const cell = try executor.single(try executor.eval(frame, argument), span);
    // An unreached false `assert` fails when the witness reaches it.
    const false_known = cell.value == .number and !field.language.truth(cell.value.number);
    if (false_known and frame.speculative == 0) return executor.fail(.false_assert, span);
    try frame.emitter.emit(executor.scratch, .{ .assert = .{ .condition = cell.register, .span = span } });
    if (cell.value != .number or false_known) call.effect(frame);
}

/// What a branch of an unknown `if` returned to the reference, `reached` when the reference runs it: its own
/// `return`, or a nested one that ended its execution. The witness runs on past both.
fn branchResult(frame: *Frame, call: *Call, reached: bool) ?Value {
    const direct = frame.returned;
    frame.returned = null;
    if (!reached) return null;
    const nested = call.settled;
    call.settled = null;
    return nested orelse direct;
}

/// `Return`: under an unknown condition every returned cell is non-quadratic.
fn returnStatement(executor: *Executor, frame: *Frame, call: *Call, value_node: ?api.NodeId, span: api.Span) api.Failure!void {
    const node = value_node orelse return executor.malformed(span);
    // `map_returns` stores a returned call into a fresh variable first, which takes all its run-time values.
    const state = stateOf(executor);
    const previous = if (state) |lane| lane.sink else null;
    if (state) |lane| lane.sink = if (try callsFunction(executor, node)) .{ .frame = frame, .call = node, .target = .fresh } else null;
    defer if (state) |lane| {
        lane.sink = previous;
    };
    // A returned read the reference folds to one `NonQuadratic` cell (an array read through an unknown index,
    // an inline switch over arrays with an unknown condition): its code returns the whole array.
    const value, const whole = blk: {
        var replay: Replay = .{ .frame = frame, .previous = replaying };
        replaying = &replay;
        defer replaying = replay.previous;
        try replay.operands(executor, frame, node);
        const value = try executor.eval(frame, node);
        break :blk .{ value, try wholeArguments(executor, frame, &.{node}, &.{value}, null) };
    };
    const cells = try executor.scratch.alloc(execute.Cell, value.cells.len);
    var registers = try executor.scratch.alloc(ir.Register, value.cells.len);
    for (cells, registers, value.cells) |*cell, *register, source| {
        cell.* = .{ .value = if (frame.unknown) .non_quadratic else source.value, .register = source.register };
        register.* = source.register;
    }
    var shape = value.dims;
    if (whole) |arrays| {
        registers = try executor.scratch.alloc(ir.Register, arrays[0].cells.len);
        for (registers, arrays[0].cells) |*register, cell| register.* = cell.register;
        shape = arrays[0].dims;
    }
    if (state) |lane| if (lane.sink) |sink| if (sink.widened) |widened| {
        registers = try executor.scratch.dupe(ir.Register, widened);
        shape = sink.shape;
    };
    if (registers.len > call.widest) call.shape = shape;
    yields(call, registers.len, value.dims);
    try frame.emitter.emit(executor.scratch, .{ .@"return" = registers });
    frame.returned = .{ .dims = value.dims, .cells = cells };
}

/// A `return` of `count` values.
fn yields(call: *Call, count: usize, dims: []const usize) void {
    if (call.results == null) {
        call.results = count;
        call.dims = dims;
    }
    if (call.widest != 0 and count != call.widest) call.uneven = true;
    call.widest = @max(call.widest, count);
}

/// `execute_conditional_statement` inside a function: an unknown condition runs both branches, and a
/// branch that returns ends the function's result there (the larger of two returned values wins).
fn conditional(executor: *Executor, frame: *Frame, call: *Call, branch: @FieldType(Data, "if_statement"), span: api.Span) api.Failure!void {
    const condition_span = (try executor.get(branch.condition)).span;
    const condition = try executor.single(try executor.eval(frame, branch.condition), condition_span);
    if (condition.value == .number) {
        if (field.language.truth(condition.value.number)) return executor.statement(frame, branch.yes);
        if (branch.no) |no| return executor.statement(frame, no);
        return;
    }
    const scratch = executor.scratch;
    const reached = call.settled == null;
    const previous_unknown = frame.unknown;
    frame.unknown = true;
    defer frame.unknown = previous_unknown;
    try frame.conditions.append(scratch, .{ .counter = executor.unknown_counter, .branch = true });
    executor.unknown_counter += 1;
    const emitter = &frame.emitter;
    const parent = emitter.current;
    const then_block = try emitter.block(scratch);
    emitter.current = then_block.index();
    try executor.statement(frame, branch.yes);
    var returned = branchResult(frame, call, reached);
    var else_block: ?ir.BlockId = null;
    if (branch.no) |no| {
        // A loop in the first branch can pop this condition and more; the reference then indexes an
        // empty list and panics.
        if (frame.conditions.items.len == 0) return executor.unsupported(span, "the reference panics on this loop inside a branch with an unknown condition");
        frame.conditions.items[frame.conditions.items.len - 1].branch = false;
        else_block = try emitter.block(scratch);
        emitter.current = else_block.?.index();
        try executor.statement(frame, no);
        if (branchResult(frame, call, reached)) |other| {
            if (returned == null or other.cells.len > returned.?.cells.len) returned = other;
        }
    }
    emitter.current = parent;
    _ = frame.conditions.pop();
    try emitter.emit(scratch, .{ .branch = .{ .condition = condition.register, .then = then_block, .otherwise = else_block } });
    if (reached) call.settled = returned;
}

// ------------------------------------------------------------------ loops

const Loop = struct { condition: api.NodeId, body: api.NodeId, step: ?api.NodeId };

/// The `While` case: the loop pushes one condition state on entry and pops one after every completed
/// known iteration, its own first and then its enclosing ones, as the reference does. Assignment states
/// of signals in later iterations and after the loop depend on it.
fn whileLoop(executor: *Executor, frame: *Frame, call: ?*Call, loop: Loop, span: api.Span, unbounded: bool) api.Failure!void {
    try frame.conditions.append(executor.scratch, .{ .counter = executor.unknown_counter, .branch = true });
    executor.unknown_counter += 1;
    const condition_span = (try executor.get(loop.condition)).span;
    // Unreached function code runs in `unreached`, whose `trap` runs a loop past its bound at run time.
    const unreached_loop = call != null and frame.speculative != 0 and !unbounded;
    const limit = if (unreached_loop) iteration_limit >> unreached_shift else iteration_limit;
    var iterations: usize = 0;
    // A `return` under an unknown condition in an iteration settles the call: the iterations after it only
    // feed the witness, which runs them as a run-time `loop` once they pass the unreached bound, as `trap`
    // does for a loop of unreached code (an endless `while (1)` the reference leaves to the witness).
    var settled: ?struct { iteration: usize, mark: Mark, cells: []const Saved } = null;
    defer if (settled) |from| from.mark.release(frame);
    var runtime_failed = false;
    while (true) : (iterations += 1) {
        if (!unreached_loop and !runtime_failed) if (call) |current| if (current.settled != null) {
            if (settled) |*from| {
                if (iterations - from.iteration >= iteration_limit >> unreached_shift) {
                    try from.mark.restore(executor, frame);
                    restore(from.cells);
                    from.mark.release(frame);
                    from.mark = try Mark.take(executor, frame);
                    if (try runtimeRest(executor, frame, current, loop)) return;
                    // The witness cannot run it so: unroll the rest again, up to `iteration_limit`.
                    try from.mark.restore(executor, frame);
                    restore(from.cells);
                    runtime_failed = true;
                    iterations = from.iteration;
                }
            } else settled = .{ .iteration = iterations, .mark = try Mark.take(executor, frame), .cells = try snapshot(executor, frame) };
        };
        if (iterations >= limit) {
            if (unreached_loop) if (stateOf(executor)) |state| {
                state.overrun = loop.condition;
            };
            return executor.fail(.capacity, span);
        }
        const emitter = &frame.emitter;
        const blocks = emitter.blocks.items.len;
        const block = emitter.current;
        const emitted = emitter.blocks.items[block].items.len;
        const virtuals = emitter.virtuals;
        const stores = emitter.stores.count();
        const mark = executor.transientMark();
        // An iteration after a `return` under an unknown condition only feeds the witness.
        const unreached_condition = if (call) |current| current.settled != null else false;
        if (unreached_condition) frame.speculative += 1;
        const evaluated = executor.eval(frame, loop.condition);
        if (unreached_condition) frame.speculative -= 1;
        const condition = try executor.single(try evaluated, condition_span);
        if (condition.value != .number) return unknownLoop(executor, frame, call, loop, false);
        // A known condition's witness code computes a value nothing reads; dropping it keeps an unrolled
        // loop's code linear in its body alone. Code that opened blocks or placed a pending store stays, and
        // so do the first evaluation's calls, which may log: the reference evaluates a call in a loop
        // condition once, before the loop (`extend_while`).
        if (emitter.blocks.items.len == blocks and emitter.current == block and emitter.stores.count() == stores and
            (iterations > 0 or !calls(emitter.blocks.items[block].items[emitted..])))
            emitter.blocks.items[block].shrinkRetainingCapacity(emitted);
        emitter.forget(virtuals);
        executor.freeTransient(mark);
        if (!field.language.truth(condition.value.number)) return;
        try body(executor, frame, loop);
        if (frame.returned != null) return;
        // The core's unknown `if` reads its own condition state back after its first branch.
        if (call == null and frame.unknown and frame.conditions.items.len == 1)
            return executor.unsupported(span, "a known loop inside a branch with an unknown condition empties the reference's condition states");
        _ = frame.conditions.pop();
    }
}

/// The iterations of a known loop after its call settled, as a run-time `loop` of unreached code, with the
/// condition state `whileLoop` pushes on entry; false when the witness cannot run them so.
fn runtimeRest(executor: *Executor, frame: *Frame, call: *Call, loop: Loop) api.Failure!bool {
    frame.speculative += 1;
    defer frame.speculative -= 1;
    const warnings = if (executor.report) |out| out.warnings.items.len else 0;
    defer if (executor.report) |out| out.warnings.shrinkRetainingCapacity(warnings);
    try frame.conditions.append(executor.scratch, .{ .counter = executor.unknown_counter, .branch = true });
    executor.unknown_counter += 1;
    unknownLoop(executor, frame, call, loop, true) catch |err| {
        if (err == error.OutOfMemory) return err;
        return false;
    };
    return true;
}

fn calls(code: []const ir.Instruction) bool {
    for (code) |instruction| if (instruction == .call) return true;
    return false;
}

/// One iteration: a `for` body and its step share a block.
fn body(executor: *Executor, frame: *Frame, loop: Loop) api.Failure!void {
    const step = loop.step orelse return executor.statement(frame, loop.body);
    try frame.marks.append(executor.scratch, frame.symbols.items.len);
    try executor.statement(frame, loop.body);
    if (frame.returned == null) try executor.statement(frame, step);
    frame.truncate(frame.marks.pop().?);
}

/// An unknown condition: the reference runs the body in unknown mode, then evaluates the condition and
/// runs it once more, unless the first pass returned. The first pass's witness code reads values from
/// before the loop, so it is discarded; the second becomes the `loop` body, with the condition in its
/// header. With `constant`, a condition known after the first pass is the header's too.
fn unknownLoop(executor: *Executor, frame: *Frame, call: ?*Call, loop: Loop, constant: bool) api.Failure!void {
    const scratch = executor.scratch;
    const emitter = &frame.emitter;
    const parent = emitter.current;
    const mark = emitter.blocks.items.len;
    emitter.current = (try emitter.block(scratch)).index();
    // The reference stops at a `return` of the first pass; the second pass then only feeds the witness.
    const reached = if (call) |current| current.settled == null else true;
    try unknownPass(executor, frame, call, loop, reached);
    emitter.blocks.shrinkRetainingCapacity(mark);
    emitter.current = parent;
    try emitter.discard(mark);

    const header = try emitter.block(scratch);
    emitter.current = header.index();
    const condition_span = (try executor.get(loop.condition)).span;
    const stopped = if (call) |current| current.settled != null else false;
    if (stopped) frame.speculative += 1;
    const evaluated = executor.eval(frame, loop.condition);
    if (stopped) frame.speculative -= 1;
    const condition = try executor.single(try evaluated, condition_span);
    // Every variable the condition reads that the body writes is unknown after the first pass.
    if (condition.value == .number and !constant) return executor.malformed(condition_span);
    const body_block = try emitter.block(scratch);
    emitter.current = body_block.index();
    try unknownPass(executor, frame, call, loop, reached and !stopped);
    emitter.current = parent;
    try emitter.emit(scratch, .{ .loop = .{ .header = header, .condition = condition.register, .body = body_block } });
}

/// How `loopStatement` runs a known loop. `runtime`: a loop of unreached code past its bound
/// (`unreached_shift`), which the witness runs as a run-time `loop` from its first iteration, an infinite one
/// failing `step_limit` where the reference's witness never ends. `unbounded`: such a loop the witness cannot
/// run so, unrolled up to `iteration_limit` as reached code is: a call of a function whose returns differ in
/// length passed as an argument, which the unrolled loop computes (CLI golden `f0638a`).
const Unrolling = enum { unrolled, runtime, unbounded };

/// The `while` or `for` statement `item`.
fn loopStatement(executor: *Executor, frame: *Frame, call: ?*Call, item: api.Node, unrolling: Unrolling) api.Failure!void {
    switch (item.data) {
        .while_statement => |loop| try loopOver(executor, frame, call, .{ .condition = loop.condition, .body = loop.body, .step = null }, item.span, unrolling),
        .for_statement => |loop| {
            // `for_into_while`: Block[init, While(cond, Block[body, step])].
            try frame.marks.append(executor.scratch, frame.symbols.items.len);
            try executor.statement(frame, loop.initializer);
            try loopOver(executor, frame, call, .{ .condition = loop.condition, .body = loop.body, .step = loop.step }, item.span, unrolling);
            frame.truncate(frame.marks.pop().?);
        },
        else => return executor.malformed(item.span),
    }
}

fn loopOver(executor: *Executor, frame: *Frame, call: ?*Call, loop: Loop, span: api.Span, unrolling: Unrolling) api.Failure!void {
    if (unrolling != .runtime) return whileLoop(executor, frame, call, loop, span, unrolling == .unbounded);
    // The condition state `whileLoop` pushes on entry.
    try frame.conditions.append(executor.scratch, .{ .counter = executor.unknown_counter, .branch = true });
    executor.unknown_counter += 1;
    try unknownLoop(executor, frame, call, loop, true);
}

/// The condition of loop statement `item`.
fn loopCondition(item: api.Node) ?api.NodeId {
    return switch (item.data) {
        .while_statement => |loop| loop.condition,
        .for_statement => |loop| loop.condition,
        else => null,
    };
}

/// `execute_conditional_statement` with an unknown condition and no else branch; a `return` the reference
/// reaches ends its execution there (`Call.settled`).
fn unknownPass(executor: *Executor, frame: *Frame, call: ?*Call, loop: Loop, reached: bool) api.Failure!void {
    const previous_unknown = frame.unknown;
    frame.unknown = true;
    defer frame.unknown = previous_unknown;
    try frame.conditions.append(executor.scratch, .{ .counter = executor.unknown_counter, .branch = true });
    executor.unknown_counter += 1;
    defer _ = frame.conditions.pop();
    try body(executor, frame, loop);
    const current = call orelse {
        if (frame.returned != null) return executor.malformed(null);
        return;
    };
    if (branchResult(frame, current, reached)) |value| current.settled = value;
}

// ------------------------------------------------------------------ calls

fn expression(_: ?*anyopaque, executor: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?Value {
    if (replaying) |replay| if (replay.find(frame, id)) |value| return value;
    const item = try executor.get(id);
    if (item.data == .name) {
        const state = stateOf(executor) orelse return null;
        return switch (state.expansions.get(id) orelse return null) {
            .zero => try executor.scalar(.{ .number = 0 }, try executor.constant(frame, 0)),
            .node => |value| executor.eval(frame, value) catch |err| {
                try relocate(executor, (try executor.get(value)).span, item.span);
                return err;
            },
        };
    }
    if (item.data != .call) return null;
    const call = item.data.call;
    const callee = try executor.get(call.callee);
    if (callee.data != .name) return null;
    const name = try executor.canon(callee.data.name, callee.span);
    if (executor.templateNamed(name) != null) return null;
    const function = try functionNamed(executor, name) orelse return null;
    const moved = movedEntry(frame, id);
    if (moved) |entry| if (entry.hits == 0) {
        entry.hits = 1;
        return entry.value;
    };
    if (moved) |entry| if (entry.looped and witnessing(frame)) return try unknownOf(executor, entry.value);
    const arguments = try executor.scratch.alloc(Value, call.arguments.len);
    var wides: ?[]?Moved.Wide = null;
    const whole = blk: {
        var replay: Replay = .{ .frame = frame, .previous = replaying };
        replaying = &replay;
        defer replaying = replay.previous;
        for (call.arguments, arguments, 0..) |argument, *slot, position| {
            try noteWide(executor, frame, argument, position, arguments.len, &wides);
            try replay.operands(executor, frame, argument);
            slot.* = try executor.eval(frame, argument);
        }
        if (moved) |entry| {
            entry.hits += 1;
            return try reread(executor, frame, id, entry, function, arguments, item.span);
        }
        break :blk try wholeArguments(executor, frame, call.arguments, arguments, wides);
    } orelse return try callOver(executor, frame, id, function, arguments, item.span);
    if (frame.runtime or witnessOnly(frame)) return try callOver(executor, frame, id, function, whole, item.span);
    const known = try invoke(executor, frame, id, function, arguments, item.span, .values, false);
    const shaped = try invoke(executor, frame, id, function, whole, item.span, .runtime, false);
    if (shaped.value.cells.len != known.value.cells.len) {
        // A body whose result takes its length from such an argument: stored whole, the witness copies the
        // longer run-time result into the destination (`widen`); elsewhere the call keeps the single cells.
        if (shaped.value.cells.len < known.value.cells.len or storedAt(executor, frame, id) == null) return try callOver(executor, frame, id, function, arguments, item.span);
    }
    return try witnessed(executor, frame, id, function, whole, item.span, known);
}

/// Notes in `wides` the run-time values of the moved call argument `id`, the one at `position` of `count`,
/// reads, when it holds more than its result's cells; found before the read counts.
fn noteWide(executor: *Executor, frame: *Frame, id: api.NodeId, position: usize, count: usize, wides: *?[]?Moved.Wide) api.Failure!void {
    const entry = movedEntry(frame, id) orelse return;
    const wide = entry.wide orelse return;
    if (wides.* == null) {
        wides.* = try executor.scratch.alloc(?Moved.Wide, count);
        @memset(wides.*.?, null);
    }
    wides.*.?[position] = wide;
}

/// The values of the index operands of call arguments read from arrays (`leavesDims`), each evaluated once
/// before its argument: `wholeArguments` evaluates such an argument again, and its indexes then read these
/// values rather than emitting their code again.
const Replay = struct {
    frame: *const Frame,
    previous: ?*Replay,
    entries: std.ArrayList(struct { node: api.NodeId, value: Value }) = .empty,

    fn find(self: *const Replay, frame: *const Frame, id: api.NodeId) ?Value {
        var current: ?*const Replay = self;
        while (current) |replay| : (current = replay.previous) {
            if (replay.frame != frame) continue;
            for (replay.entries.items) |entry| if (entry.node == id) return entry.value;
        }
        return null;
    }

    /// Evaluates the index operands of argument `id`, in the order the read evaluates them: the condition of
    /// an inline switch, or the indexes of an access, before a member's first.
    fn operands(self: *Replay, executor: *Executor, frame: *Frame, id: api.NodeId) api.Failure!void {
        if (!try leavesDims(executor, frame, id)) return;
        var nodes: std.ArrayList(api.NodeId) = .empty;
        var current = id;
        while (true) {
            const item = try executor.get(current);
            switch (item.data) {
                .conditional => |choice| {
                    try nodes.append(executor.scratch, choice.condition);
                    break;
                },
                .index => |index| {
                    try nodes.append(executor.scratch, index.index);
                    current = index.base;
                },
                .member => |access| current = access.base,
                else => break,
            }
        }
        std.mem.reverse(api.NodeId, nodes.items);
        for (nodes.items) |node| {
            const value = try executor.eval(frame, node);
            const cells = try executor.scratch.dupe(execute.Cell, value.cells);
            try self.entries.append(executor.scratch, .{ .node = node, .value = .{ .dims = value.dims, .cells = cells } });
        }
    }
};

/// The replays of the arguments under evaluation on this thread, innermost first.
threadlocal var replaying: ?*Replay = null;

/// The arguments a call's witness runs with, where one of `values` is the single `NonQuadratic` cell of a
/// folded array: a read leaving dimensions through an unknown index, or an inline switch over arrays with an
/// unknown condition. Constraint generation passes that cell, the reference's witness code the whole array it
/// selects at run time, and for a moved call that computed more values over such an argument (`wides`) all of
/// them. Null when no argument is folded so.
fn wholeArguments(executor: *Executor, frame: *Frame, nodes: []const api.NodeId, values: []const Value, wides: ?[]const ?Moved.Wide) api.Failure!?[]const Value {
    var out: ?[]Value = null;
    for (nodes, values, 0..) |node, value, position| {
        if (value.dims.len != 0 or value.cells.len != 1 or value.cells[0].value != .non_quadratic) continue;
        const wide = if (wides) |found| found[position] else null;
        const array: Value = if (wide) |moved| blk: {
            const cells = try executor.scratch.alloc(execute.Cell, moved.registers.len);
            for (cells, moved.registers) |*cell, register| cell.* = .{ .value = .non_quadratic, .register = register };
            break :blk .{ .dims = moved.dims, .cells = cells };
        } else blk: {
            if (!try leavesDims(executor, frame, node)) continue;
            const previous = frame.whole;
            frame.whole = node;
            defer frame.whole = previous;
            break :blk try executor.eval(frame, node);
        };
        if (array.dims.len == 0) continue;
        const arguments = out orelse blk: {
            const copy = try executor.scratch.dupe(Value, values);
            out = copy;
            break :blk copy;
        };
        arguments[position] = array;
    }
    return out;
}

/// Whether expression `id` is by its form an array: an access leaving dimensions of a variable, signal or
/// component signal, or an inline switch with such an arm.
fn leavesDims(executor: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    var before: usize = 0;
    var after: usize = 0;
    var member: ?api.NameId = null;
    var current = id;
    while (true) {
        const item = try executor.get(current);
        switch (item.data) {
            .conditional => |choice| return current == id and (try leavesDims(executor, frame, choice.yes) or try leavesDims(executor, frame, choice.no)),
            .index => |index| {
                if (member == null) after += 1 else before += 1;
                current = index.base;
            },
            .member => |access| {
                // A bus field path: a read the buses lane folds.
                if (member != null) return true;
                member = try executor.canon(access.name, item.span);
                current = access.base;
            },
            .name => |name| {
                // Indexes seen before any member belong to the base.
                if (member == null) {
                    before = after;
                    after = 0;
                }
                const symbol = frame.find(try executor.canon(name, item.span)) orelse return false;
                return switch (symbol.data) {
                    .variable => |variable| member == null and before < variable.dims.len,
                    .signal => |index| member != null or before < frame.signals.items[index].dims.len,
                    .component => |component| for (component.cells) |cell| {
                        const node = cell.node orelse continue;
                        const declared = executor.nodes.items[node].find(member orelse return false) orelse continue;
                        if (after < declared.dims.len) break true;
                    } else false,
                };
            },
            else => return false,
        }
    }
}

/// Call `id` of `function` over evaluated `arguments`.
fn callOver(executor: *Executor, frame: *Frame, id: api.NodeId, function: api.NodeId, arguments: []const Value, span: api.Span) api.Failure!Value {
    // Recursion the reference never runs (after a `return` under an unknown condition, or in a ternary
    // arm it does not evaluate) would unroll forever: run one specialization with unknown arguments
    // and let deeper calls reach it.
    if (witnessOnly(frame)) {
        var current = active;
        while (current) |other| : (current = other.previous) {
            if (other.function != function) continue;
            if (!other.generalized) {
                const first = try invoke(executor, frame, id, function, arguments, span, .generalized, true);
                const shape = first.retry orelse return first.value;
                // A recursive call ran before a longer return: run the body again with the shape it ended with.
                preset = .{ .function = function, .shape = shape };
                defer preset = null;
                return (try invoke(executor, frame, id, function, arguments, span, .generalized, true)).value;
            }
            return try recursive(executor, frame, other, id, arguments, span);
        }
    }
    var reads = false;
    if (frame.stale) |stale| for (arguments) |argument| for (argument.cells) |cell| {
        reads = reads or (cell.value == .number and stale.holds(stale.context, cell.register));
    };
    if (!reads) {
        const result = try invoke(executor, frame, id, function, arguments, span, .values, true);
        if (result.rerun) return try witnessed(executor, frame, id, function, arguments, span, result);
        if (frame.stale) |stale| {
            if (result.kept) {
                try stale.keep(stale.context, executor, frame, id, try computed(executor, result.value), result.writes);
            } else try stale.record(stale.context, executor, frame, id, try observed(executor, result.value), result.writes);
        }
        return result.value;
    }
    // An argument read from stale cells: the reference runs the call at run time unless every execution
    // computed the same scalar.
    return try witnessed(executor, frame, id, function, arguments, span, try invoke(executor, frame, id, function, arguments, span, .values, false));
}

/// `expand_variable` gives the expanded initializer the read's location (`change_location`, its outermost
/// expression only), so a failure there reports at the read.
fn relocate(executor: *Executor, from: api.Span, to: api.Span) error{OutOfMemory}!void {
    const out = executor.report orelse return;
    const span = out.diagnostic.span orelse return;
    if (!std.meta.eql(span, from)) return;
    out.diagnostic.span = to;
    const arena = out.arena orelse return;
    if (out.diagnostic.reference) |*reference| {
        const labels = try arena.dupe(api.Reference.Label, reference.labels);
        for (labels) |*label| if (label.primary and std.meta.eql(label.span, from)) {
            label.span = to;
        };
        reference.labels = labels;
    }
}

/// A call whose witness value may differ from its `known` one, from stale arguments or stale cells of its
/// body: constraint generation takes the known result, the witness a call of code with those cells unknown.
fn witnessed(executor: *Executor, frame: *Frame, id: api.NodeId, function: api.NodeId, arguments: []const Value, span: api.Span, known: Called) api.Failure!Value {
    const runtime = try invoke(executor, frame, id, function, arguments, span, .runtime, true);
    var shaped: ?Value = null;
    if (runtime.value.cells.len != known.value.cells.len) {
        // Stored whole, a longer run-time result goes to the destination, as the reference's code copies the
        // returned cells into it (arguments passed whole, `wholeArguments`).
        const sink = (if (runtime.value.cells.len > known.value.cells.len) storedAt(executor, frame, id) else null) orelse
            return executor.unsupported(span, "returns of different sizes in one function are not supported");
        try locate(executor, frame, sink);
        const results = try executor.scratch.alloc(ir.Register, runtime.value.cells.len);
        for (results, runtime.value.cells) |*register, cell| register.* = cell.register;
        widen(sink, results, known.value.cells.len);
        sink.shape = try executor.scratch.dupe(usize, runtime.value.dims);
        if (try rowValue(executor, frame, sink, known.value, results)) |row| shaped = row;
    } else if (known.value.dims.len < runtime.value.dims.len) {
        const results = try executor.scratch.alloc(ir.Register, runtime.value.cells.len);
        for (results, runtime.value.cells) |*register, cell| register.* = cell.register;
        shaped = try sameRow(executor, frame, id, known.value, results);
    }
    const cells = try executor.scratch.alloc(execute.Cell, known.value.cells.len);
    for (cells, known.value.cells, runtime.value.cells[0..cells.len]) |*cell, value, witness| cell.* = .{ .value = value.value, .register = witness.register };
    const result: Value = .{ .dims = known.value.dims, .cells = cells };
    const writes = runtime.writes[0..@min(runtime.writes.len, cells.len)];
    if (frame.stale) |stale| {
        if (known.direct and !runtimeSite(frame)) {
            try stale.keep(stale.context, executor, frame, id, try computed(executor, result), writes);
        } else try stale.record(stale.context, executor, frame, id, try observed(executor, result), writes);
    }
    return shaped orelse result;
}

/// The value a store into a signal of the frame at indexes known at compile time takes where the reference
/// folded the call's result to fewer dimensions than the addressed cells have: `perform_signal_assignment`
/// counts each of them assigned, and the reference's code copies as many run-time values, the cells past
/// them keeping their zeros. Null when the store has no index or an unknown one: it then writes the result's
/// cells and `spread` the others.
fn rowValue(executor: *Executor, frame: *Frame, sink: *Sink, known: Value, results: []const ir.Register) api.Failure!?Value {
    const into = sink.cells orelse return null;
    if (!into.indexed or into.start != null or known.dims.len >= into.rest.len) return null;
    for (known.dims, into.rest[0..known.dims.len]) |given, length| if (given != length) return null;
    const cells = try executor.scratch.alloc(execute.Cell, into.length);
    for (cells, 0..) |*cell, position| {
        const register = if (position < results.len) results[position] else try executor.constant(frame, 0);
        cell.* = .{ .value = .non_quadratic, .register = register };
    }
    sink.stored = cells.len;
    return .{ .dims = into.rest, .cells = cells };
}

/// `rowValue` for call `id` whose run-time values are as many as its result's cells, in more dimensions.
fn sameRow(executor: *Executor, frame: *Frame, id: api.NodeId, known: Value, results: []const ir.Register) api.Failure!?Value {
    const sink = storedAt(executor, frame, id) orelse return null;
    if (sink.target != .signal) return null;
    try locate(executor, frame, sink);
    return rowValue(executor, frame, sink, known, results);
}

/// The sink of a statement storing call `id` of `frame` whole.
fn storedAt(executor: *Executor, frame: *const Frame, id: api.NodeId) ?*Sink {
    const state = stateOf(executor) orelse return null;
    if (state.sink) |*sink| if (sink.call == id and sink.frame == frame) return sink;
    return null;
}

/// What a call's execution computed, for `Stale.record`. The reference replaces a call by its value only
/// when that is a scalar; an array-valued call always runs.
fn observed(executor: *Executor, value: Value) api.Failure![]const algebra.Expression {
    const out = try executor.transient().alloc(algebra.Expression, value.cells.len);
    for (out, value.cells) |*slot, cell| slot.* = if (value.dims.len == 0) cell.value else .non_quadratic;
    return out;
}

/// The values of `value`'s cells.
fn computed(executor: *Executor, value: Value) api.Failure![]const algebra.Expression {
    const out = try executor.transient().alloc(algebra.Expression, value.cells.len);
    for (out, value.cells) |*slot, cell| slot.* = cell.value;
    return out;
}

/// Whether a call in `frame` is run-time code as the reference compiles it: in a function body, or in an
/// arm of a ternary with an unknown condition, which constraint generation never evaluates. Elsewhere the
/// reference replaces a call by the value it computed (`apply_computed`).
fn runtimeSite(frame: *Frame) bool {
    return callOf(frame) != null or frame.speculative != 0;
}

/// Whether code emitted for `frame` now only feeds the witness: no reference execution reaches it.
fn witnessOnly(frame: *Frame) bool {
    if (frame.speculative != 0) return true;
    var current = active;
    while (current) |call| : (current = call.previous) {
        if (call.settled != null) return true;
    }
    return false;
}

/// The registers of `arguments`' cells, then `count` less those for the caller to fill.
fn argumentRegisters(executor: *Executor, arguments: []const Value, count: usize) api.Failure![]ir.Register {
    const registers = try executor.scratch.alloc(ir.Register, count);
    var position: usize = 0;
    for (arguments) |argument| for (argument.cells) |cell| {
        registers[position] = cell.register;
        position += 1;
    };
    return registers;
}

/// Declares the parameters of function `root` in `frame` over `arguments` in `mode`, returning their cells. Its
/// own function, as `freeFrame`, keeps `invoke`'s frame small, which recursion repeats.
fn bind(executor: *Executor, caller: *const Frame, frame: *Frame, root: api.Node, arguments: []const Value, mode: Mode) api.Failure!usize {
    const local = executor.scratch;
    var parameters: usize = 0;
    for (root.data.function.parameters, arguments) |parameter, argument| {
        const variable = try local.create(execute.Variable);
        const cells = try local.alloc(algebra.Expression, argument.cells.len);
        for (cells, argument.cells) |*cell, source| cell.* = switch (mode) {
            .values => source.value,
            .generalized => .non_quadratic,
            .runtime => if (source.value == .number and if (caller.stale) |stale| stale.holds(stale.context, source.register) else false) .non_quadratic else source.value,
        };
        variable.* = .{ .dims = argument.dims, .cells = cells, .first_local = try frame.emitter.local(cells.len) };
        try frame.declare(local, .{ .name = try executor.canon(parameter, root.span), .data = .{ .variable = variable } });
        parameters += cells.len;
    }
    return parameters;
}

/// A `call` of a generalized specialization still being emitted; its value is unknown.
fn recursive(executor: *Executor, caller: *Frame, target: *Call, site: api.NodeId, arguments: []const Value, span: api.Span) api.Failure!Value {
    var parameters: usize = 0;
    for (arguments) |argument| parameters += argument.cells.len;
    // Before the function's first return its result is taken to be one value; a later return of
    // another size then fails as unsupported.
    const count = target.results orelse 1;
    target.results = count;
    if (target.widest == 0) target.widest = count;
    if (parameters != target.parameters) return executor.unsupported(span, "recursive calls with arguments of another size are not supported");
    // Returns of different lengths so far: the call passes its destination's cells and yields the longest
    // return's values, which the function must keep to its end (`Call.recursed`).
    const width = target.widest;
    const tail: usize = if (target.uneven) width else 0;
    const mixed = if (target.recursed) |seen| seen.mixed or seen.width != width or seen.tail != tail else false;
    target.recursed = .{ .width = width, .tail = tail, .mixed = mixed };
    const index = target.reserved orelse blk: {
        const reserved = try ir.FunctionId.fromIndex(executor.functions.items.len);
        try executor.functions.append(executor.codeless orelse executor.scratch, undefined);
        target.reserved = reserved;
        break :blk reserved;
    };
    const cells = try executor.scratch.alloc(execute.Cell, count);
    const results = try executor.scratch.alloc(ir.Register, width);
    for (results) |*register| register.* = try caller.emitter.register();
    for (cells, results[0..count]) |*cell, register| cell.* = .{ .value = .non_quadratic, .register = register };
    const sink = if (width != count or tail > 0) try sinkFor(executor, caller, site, span, true) else null;
    if (sink) |found| try locate(executor, caller, found);
    const passed = try argumentRegisters(executor, arguments, parameters + tail);
    if (tail > 0) try tailArguments(executor, caller, sink, passed[parameters..]);
    try caller.emitter.emit(executor.scratch, .{ .call = .{ .function = index, .arguments = passed, .results = results, .span = span } });
    if (sink) |found| widen(found, results, count);
    return .{ .dims = target.dims, .cells = cells };
}

/// The arguments a function body runs with.
const Mode = enum {
    /// As they are.
    values,
    /// Every argument unknown, of the same shape.
    generalized,
    /// The cells the caller holds stale (`Frame.stale`) unknown: the reference runs such a call at run
    /// time, with the run-time values.
    runtime,
};

/// A call's value, and the `call` writing its cells when they may be known values of stale cells.
const Called = struct {
    value: Value,
    writes: []const execute.Stale.Write = &.{},
    /// The body computed known values from stale cells of its own: only `value`'s values are set, and the
    /// witness needs a `.runtime` run.
    rerun: bool = false,
    /// `Call.direct`.
    direct: bool = false,
    /// A known result the reference keeps the call for (`Stale.keep`), `writes` its results.
    kept: bool = false,
    /// A generalized run whose recursive calls ran before a longer return, to run again with this shape; it
    /// emitted nothing.
    retry: ?Shape = null,
};

/// The values a function's `return`s yield (`Call.widest`) and whether they differ in length.
const Shape = struct { width: usize, uneven: bool };

/// The shape a generalized run of `function` starts with, from a run its recursive calls preceded.
threadlocal var preset: ?struct { function: api.NodeId, shape: Shape } = null;

/// `execute_function_call`: a fresh known frame without condition states over the argument values in
/// `mode`. Without `emit` only the result's values are wanted, and no `call` is emitted.
fn invoke(executor: *Executor, caller: *Frame, site: ?api.NodeId, function_id: api.NodeId, arguments: []const Value, span: api.Span, mode: Mode, emit: bool) api.Failure!Called {
    const scratch = executor.scratch;
    const root = try executor.get(function_id);
    const function = root.data.function;
    if (function.parameters.len != arguments.len) return executor.malformed(span);
    try executor.enter(span);
    defer executor.leave();
    executor.pushTrace(function.name);
    defer executor.trace_len -= 1;
    // The body allocates from `frames`, freed below when the call leaves only known values behind, or without
    // the witness plan values holding nothing the body allocated: no witness function and no lane state a
    // handler created on first use.
    const frames = if (executor.freeing) executor.frames else null;
    const mark = if (frames) |stack| stack.mark() else undefined;
    const functions = executor.functions.items.len;
    const lanes = executor.lanes;
    if (frames) |stack| executor.scratch = stack.allocator();
    defer executor.scratch = scratch;
    const local = executor.scratch;
    var frame: Frame = .{ .template = caller.template, .params = &.{}, .public = &.{}, .is_main = false, .speculative = caller.speculative, .runtime = mode == .runtime or caller.runtime };
    frame.emitter.deferring = executor.deferring;
    _ = try frame.emitter.block(local);
    const parameters = try bind(executor, caller, &frame, root, arguments, mode);
    var call: Call = .{ .frame = &frame, .previous = active, .function = function_id, .parameters = parameters, .generalized = mode == .generalized };
    const retried = if (preset) |given| mode == .generalized and given.function == function_id else false;
    if (retried) {
        call.widest = preset.?.shape.width;
        call.uneven = preset.?.shape.uneven;
        preset = null;
    }
    active = &call;
    defer active = call.previous;
    const body_node = try executor.get(function.body);
    if (body_node.data != .block) return executor.malformed(body_node.span);
    // Lane state never grows inside a call (features-v1): `frames` may free what the body allocated.
    const expansions = if (stateOf(executor)) |state| state.expansions.capacity() else 0;
    if (!emit or !try recall(executor, caller, &call, &frame, arguments, mode)) executor.statements(&frame, body_node.data.block) catch |err| {
        // A call in a ternary arm with an unknown condition, which the reference never evaluates.
        if (caller.speculative != 0 and err == error.InvalidSource) return executor.unsupported(span, "a function call the reference never evaluates fails");
        return err;
    };
    if (stateOf(executor)) |state| std.debug.assert(state.expansions.capacity() == expansions);
    executor.scratch = scratch;
    var result = call.settled orelse frame.returned orelse return executor.malformed(span);
    var known = true;
    for (result.cells) |cell| known = known and cell.value == .number;
    // Values computed from the body's own stale cells (`r = m[i]` with `i` unknown), in its result or in
    // the branches and loops leading to it, differ at run time: the witness runs the body again with those
    // cells unknown, unless every execution of the call computed the same value.
    const rerun = emit and mode == .values and !frame.runtime and call.reserved == null and
        if (frame.stale) |inner| inner.used(inner.context) else false;
    const stale = mode == .runtime;
    // The reference keeps a call whose body logs: at a site it folds, when the body itself ran the `log`;
    // in run-time code, whenever the code it runs logs.
    const keep = emit and !rerun and (if (runtimeSite(caller)) call.effects else call.direct);
    if ((known and call.reserved == null and !stale and !keep) or rerun) {
        // Copied out of the frame before it is freed, then given the caller's constants.
        const cells = try executor.transient().alloc(execute.Cell, result.cells.len);
        for (cells, result.cells) |*cell, source| cell.value = source.value;
        const dims = try executor.transient().dupe(usize, result.dims);
        if (frames) |stack| if (unchanged(executor, functions, &lanes)) {
            stack.restore(mark);
            if (!rerun) try remember(executor, &call, .{ .dims = dims, .cells = cells });
        };
        if (rerun) return .{ .value = .{ .dims = dims, .cells = cells }, .rerun = true, .direct = call.direct };
        for (cells) |*cell| cell.register = try executor.constant(caller, cell.value.number);
        return .{ .value = .{ .dims = dims, .cells = cells }, .direct = call.direct };
    }
    var cells = try scratch.alloc(execute.Cell, result.cells.len);
    // Run-time values beyond the result's cells: a sink's destination takes them (`widen`).
    const wide = call.uneven or call.widest != result.cells.len;
    const tail: usize = if (call.uneven) call.widest else 0;
    if (call.recursed) |seen| if (seen.mixed or seen.width != call.widest or seen.tail != tail) {
        if (retried or mode != .generalized) return executor.unsupported(span, "recursive calls of a function before a longer return of it are not supported");
        executor.functions.shrinkRetainingCapacity(functions);
        return .{ .value = result, .retry = .{ .width = call.widest, .uneven = call.uneven } };
    };
    if (call.uneven) try padReturns(&frame, local, parameters, call.widest);
    const code: ir.Function = .{
        .name = executor.nameText(function.name),
        .parameters = std.math.cast(u32, parameters + tail) orelse return error.CapacityExceeded,
        .results = std.math.cast(u32, call.widest) orelse return error.CapacityExceeded,
        .registers = frame.emitter.registers,
        .locals = frame.emitter.locals,
        .blocks = try bodyBlocks(executor, scratch, &frame),
    };
    if (!emit) {
        // A recursive call may refer to the reserved function already.
        if (call.reserved) |index| executor.functions.items[index.index()] = code;
        for (cells, result.cells) |*cell, source| cell.* = .{ .value = source.value, .register = source.register };
        return .{ .value = .{ .dims = result.dims, .cells = cells }, .direct = call.direct };
    }
    if (frames) |stack| try freeFrame(executor, scratch, stack, mark, &lanes, &call, &result, &cells);
    const index = call.reserved orelse try ir.FunctionId.fromIndex(executor.functions.items.len);
    if (call.reserved == null) try executor.functions.append(executor.codeless orelse scratch, code) else executor.functions.items[index.index()] = code;
    const results = try scratch.alloc(ir.Register, call.widest);
    for (results) |*register| register.* = try caller.emitter.register();
    for (cells, result.cells, results[0..cells.len]) |*cell, source, register| cell.* = .{ .value = source.value, .register = register };
    const sink = if (wide) try sinkFor(executor, caller, site, span, call.uneven) else null;
    const passed = try argumentRegisters(executor, arguments, parameters + tail);
    if (sink) |found| {
        // The destination's indexes are the caller's code.
        active = call.previous;
        defer active = &call;
        try locate(executor, caller, found);
        if (tail > 0) try tailArguments(executor, caller, sink, passed[parameters..]);
    }
    try caller.emitter.emit(scratch, .{ .call = .{ .function = index, .arguments = passed, .results = results, .span = span } });
    var value: Value = .{ .dims = result.dims, .cells = cells };
    if (sink) |found| {
        widen(found, results, cells.len);
        found.shape = try scratch.dupe(usize, call.shape);
        if (try rowValue(executor, caller, found, value, results)) |row| value = row;
    } else if (call.shape.len > result.dims.len) if (site) |id| {
        // The destination's indexes are the caller's code.
        active = call.previous;
        defer active = &call;
        if (try sameRow(executor, caller, id, value, results)) |row| value = row;
    };
    if (call.effects) if (callOf(caller)) |outer| {
        outer.effects = true;
    };
    const kept = known and keep and !runtimeSite(caller);
    const writes = try scratch.alloc(execute.Stale.Write, if (stale or kept) cells.len else 0);
    const position = caller.emitter.blocks.items[caller.emitter.current].items.len - 1;
    for (writes, results[0..writes.len]) |*write, register| write.* = .{ .index = position, .register = register };
    return .{ .value = value, .writes = writes, .direct = call.direct, .kept = kept };
}

/// The blocks of a function's code; none without the witness plan, which alone reads them.
fn bodyBlocks(executor: *Executor, scratch: std.mem.Allocator, frame: *const Frame) api.Failure![]const []const ir.Instruction {
    if (executor.codeless != null) return &.{};
    const blocks = try scratch.alloc([]const ir.Instruction, frame.emitter.blocks.items.len);
    for (frame.emitter.blocks.items, blocks) |list, *out| out.* = list.items;
    return blocks;
}

/// Whether a call may free its frame: it created no lane state, and without the witness plan, which reads
/// the functions' code, no function either. Its own function, as `freeFrame`, keeps `invoke`'s frame small,
/// which recursion repeats.
fn unchanged(executor: *Executor, functions: usize, lanes: *const @FieldType(Executor, "lanes")) bool {
    return (executor.codeless != null or executor.functions.items.len == functions) and std.meta.eql(executor.lanes.values, lanes.values);
}

/// Without the witness plan nothing reads a body's code: frees its frame back to `mark` once `result` and
/// the call's shape are copied out, the result's dimensions and the shape into `scratch` beside new `cells`,
/// unless the call created lane state or the result holds an expression the frame allocated; then files the
/// call for `recall`.
fn freeFrame(executor: *Executor, scratch: std.mem.Allocator, stack: *execute.Stack, mark: execute.Stack.Mark, lanes: *const @FieldType(Executor, "lanes"), call: *Call, result: *Value, cells: *[]execute.Cell) api.Failure!void {
    if (executor.codeless == null or !unchanged(executor, 0, lanes) or !flat(result.*)) return;
    const shape = &call.shape;
    const transient = executor.transient();
    const dims = try transient.dupe(usize, result.dims);
    const values = try transient.dupe(execute.Cell, result.cells);
    const copied = try transient.dupe(usize, shape.*);
    stack.restore(mark);
    result.* = .{ .dims = try scratch.dupe(usize, dims), .cells = values };
    shape.* = try scratch.dupe(usize, copied);
    cells.* = try scratch.alloc(execute.Cell, result.cells.len);
    try remember(executor, call, result.*);
}

/// Without the witness plan a call's body runs once per function, flags and parameter values, which decide all
/// it computes: a call like a remembered one takes that one's outcome and runs nothing, the reference's code
/// for both being one function instance. Otherwise sets `call.memo` for `remember`. True when it took one.
fn recall(executor: *Executor, caller: *const Frame, call: *Call, frame: *Frame, arguments: []const Value, mode: Mode) api.Failure!bool {
    if (executor.codeless == null or !executor.freeing or mode == .generalized or preset != null) return false;
    const state = stateOf(executor) orelse return false;
    const gpa = executor.transient();
    var key: std.ArrayList(u8) = .empty;
    const head = [_]u64{ call.function.index(), @backingInt(mode), frame.speculative, @intFromBool(frame.runtime), @intFromBool(witnessOnly(@constCast(caller))), executor.depth };
    try key.appendSlice(gpa, std.mem.sliceAsBytes(&head));
    for (arguments) |argument| {
        try key.appendSlice(gpa, std.mem.asBytes(&argument.dims.len));
        try key.appendSlice(gpa, std.mem.sliceAsBytes(argument.dims));
        for (argument.cells) |cell| {
            const value = if (mode == .runtime and cell.value == .number and if (caller.stale) |stale| stale.holds(stale.context, cell.register) else false) .non_quadratic else cell.value;
            switch (value) {
                .number => |number| {
                    try key.append(gpa, 1);
                    try key.appendSlice(gpa, std.mem.asBytes(&number));
                },
                .non_quadratic => try key.append(gpa, 0),
                .signal, .linear, .quadratic => return false,
            }
        }
    }
    const found = state.memo.get(key.items) orelse {
        const memo = try gpa.create(Memo);
        memo.* = .{ .key = key.items, .before = reports(executor) };
        call.memo = memo;
        return false;
    };
    frame.returned = found.value;
    call.shape = found.shape;
    call.widest = found.widest;
    call.uneven = found.uneven;
    return true;
}

/// Files a call `recall` keyed, whose frame is freed, unless its body changed the reports, ran a recursive
/// call or has effects: the observer sees a `log` or an unknown `assert` of the body a template calls.
fn remember(executor: *Executor, call: *const Call, result: Value) api.Failure!void {
    const memo = call.memo orelse return;
    if (call.effects or call.reserved != null or call.recursed != null or !std.meta.eql(memo.before, reports(executor))) return;
    const state = stateOf(executor) orelse return;
    const size = memo.key.len + (result.dims.len + call.shape.len) * @sizeOf(usize) + result.cells.len * @sizeOf(execute.Cell);
    if (state.remembered + size > memo_limit) return;
    const arena = executor.codeless.?;
    const entry = try state.memo.getOrPut(arena, memo.key);
    if (entry.found_existing) return;
    state.remembered += size;
    entry.key_ptr.* = try arena.dupe(u8, memo.key);
    entry.value_ptr.* = .{
        .value = .{ .dims = try arena.dupe(usize, result.dims), .cells = try arena.dupe(execute.Cell, result.cells) },
        .shape = try arena.dupe(usize, call.shape),
        .widest = call.widest,
        .uneven = call.uneven,
    };
}

fn reports(executor: *Executor) Reports {
    const out = executor.report;
    return .{
        .warnings = if (out) |report| report.warnings.items.len else 0,
        .logs = if (out) |report| report.logs.items.len else 0,
        .lengths = if (out) |report| report.lengths.items.len else 0,
        .refused = if (out) |report| report.refused != null else false,
        .invalid = executor.invalid_length != null,
        .overrun = if (stateOf(executor)) |state| state.overrun != null else false,
    };
}

/// Whether `value`'s cells hold no expression a frame allocated.
fn flat(value: Value) bool {
    for (value.cells) |cell| switch (cell.value) {
        .number, .signal, .non_quadratic => {},
        .linear, .quadratic => return false,
    };
    return true;
}

/// The statement's sink when it is call `site`: a call of a function whose returns differ in length stands
/// nowhere else. A moved call's variable takes the values of a longer run-time result, but not those of
/// `uneven` returns.
fn sinkFor(executor: *Executor, caller: *const Frame, site: ?api.NodeId, span: api.Span, uneven: bool) api.Failure!*Sink {
    const state = stateOf(executor) orelse return executor.malformed(span);
    if (state.sink) |*sink| if (site != null and sink.call == site.? and sink.frame == caller and !(sink.moved and uneven)) return sink;
    return executor.unsupported(span, "a function whose returns differ in length is supported only called as the whole value of a variable or signal store or of a return");
}

/// The cells of the sink's destination before the call, which a shorter `return` leaves there: those of a
/// variable assigned at known indexes, otherwise zeros.
fn tailArguments(executor: *Executor, caller: *Frame, sink: ?*Sink, out: []ir.Register) api.Failure!void {
    const found = sink orelse return executor.malformed(null);
    const destination = found.destination orelse try destinationOf(executor, caller, found.*);
    if (destination == null) if (try rowOf(executor, caller, found)) |row| {
        // The row's cells before the call, read through temporaries each row's branch fills.
        const zero = try executor.constant(caller, 0);
        const shown = @min(out.len, row.length);
        const first = try caller.emitter.local(shown);
        for (0..shown) |position| try caller.emitter.emit(executor.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(position))), .value = zero } });
        var cell: usize = 0;
        while (row.length > 0 and cell < row.variable.cells.len) : (cell += row.length) {
            const parent = try openRow(executor, caller, row.start, cell, (try executor.get(found.call)).span);
            for (0..shown) |position| {
                const value = try caller.emitter.register();
                try caller.emitter.emit(executor.scratch, .{ .load_local = .{ .result = value, .local = @fromBackingInt(row.variable.first_local + @as(u32, @intCast(cell + position))) } });
                try caller.emitter.emit(executor.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(position))), .value = value } });
            }
            caller.emitter.current = parent;
        }
        for (out, 0..) |*register, position| {
            if (position >= shown) {
                register.* = zero;
                continue;
            }
            register.* = try caller.emitter.register();
            try caller.emitter.emit(executor.scratch, .{ .load_local = .{ .result = register.*, .local = @fromBackingInt(first + @as(u32, @intCast(position))) } });
        }
        return;
    };
    for (out, 0..) |*register, position| {
        if (destination) |into| if (!into.fresh and position < into.length) {
            register.* = try caller.emitter.register();
            const local = into.variable.first_local + @as(u32, @intCast(into.offset + position));
            try caller.emitter.emit(executor.scratch, .{ .load_local = .{ .result = register.*, .local = @fromBackingInt(local) } });
            continue;
        };
        register.* = try executor.constant(caller, 0);
    }
}

/// A sink's call whose run-time values outnumber its result's cells, or whose shorter returns end with its
/// destination's cells: a `return` returns them all, a variable or a signal of the frame takes them once the
/// store ran (`spread`), a component's input as many as the result has, `stored` of them.
fn widen(sink: *Sink, results: []const ir.Register, stored: usize) void {
    sink.widened = results;
    sink.stored = stored;
}

/// After a variable store of a sink's call: the reference copies the run-time values flat into the
/// destination, where the store filled the result's cells row by row. Cells known at compile time that the
/// witness writes keep their values there but are stale (`Stale.mark`).
fn spread(executor: *Executor, frame: *Frame, sink: *Sink, results: []const ir.Register, item: api.Node) api.Failure!void {
    const span = item.span;
    switch (sink.target) {
        .fresh => return,
        .signal => return spreadSignal(executor, frame, sink, results, item),
        .declared, .assigned => {},
    }
    const into = sink.destination orelse try destinationOf(executor, frame, sink.*) orelse {
        // Indexes unknown at compile time: the arrays lane left every cell unknown, and the witness copies the
        // values into the row its run-time indexes select.
        const row = try rowOf(executor, frame, sink) orelse return executor.unsupported(span, "a function whose returns differ in length is supported only stored into a variable whose indexes hold no call or calls run before the statement");
        var cell: usize = 0;
        while (row.length > 0 and cell < row.variable.cells.len) : (cell += row.length) {
            const parent = try openRow(executor, frame, row.start, cell, span);
            for (0..@min(results.len, row.length)) |position| {
                const local = row.variable.first_local + @as(u32, @intCast(cell + position));
                try frame.emitter.emit(executor.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = results[position] } });
            }
            frame.emitter.current = parent;
        }
        return;
    };
    const stale = frame.stale orelse return executor.unsupported(span, "a function whose returns differ in length is not supported here");
    for (0..@min(results.len, into.length)) |position| {
        const target = into.offset + position;
        const local = into.variable.first_local + @as(u32, @intCast(target));
        try frame.emitter.emit(executor.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = results[position] } });
        if (into.variable.cells[target] == .number) try stale.mark(stale.context, executor, local);
    }
}

/// After a store of a sink's call into a signal of the frame: the reference's code copies the run-time values
/// into the addressed cells, as many as both have, where the store wrote the result's cells. Through an index
/// unknown at compile time the values go to the row it selects at run time.
fn spreadSignal(executor: *Executor, frame: *Frame, sink: *Sink, results: []const ir.Register, item: api.Node) api.Failure!void {
    const into = sink.cells orelse return;
    const last = @min(results.len, into.length);
    if (sink.stored >= last or item.data != .assignment) return;
    const origin: ir.Origin = switch (item.data.assignment.kind) {
        .witness_left, .witness_right => .witness,
        .constrain_left, .constrain_right => .constrained,
        .variable => return,
    };
    const signal = frame.signals.items[into.signal];
    const start = into.start orelse {
        for (sink.stored..last) |position| {
            const key = signal.first_key + @as(u32, @intCast(into.offset + position));
            try frame.emitter.emit(executor.scratch, .{ .store_signal = .{ .signal = .{ .offset = key }, .value = results[position], .origin = origin, .span = item.span } });
        }
        return;
    };
    var cell: usize = 0;
    while (cell < signal.states.len) : (cell += into.length) {
        const parent = try openRow(executor, frame, start, cell, item.span);
        for (sink.stored..last) |position| {
            const key = signal.first_key + @as(u32, @intCast(cell + position));
            try frame.emitter.emit(executor.scratch, .{ .store_signal = .{ .signal = .{ .offset = key }, .value = results[position], .origin = origin, .span = item.span } });
        }
        frame.emitter.current = parent;
    }
}

/// Gives a function whose returns differ in length `widest` parameters after its own, the cells of its
/// caller's destination, and makes every shorter `return` end with those it does not return.
fn padReturns(frame: *Frame, allocator: std.mem.Allocator, parameters: usize, widest: usize) api.Failure!void {
    const shift: u32 = std.math.cast(u32, widest) orelse return error.CapacityExceeded;
    const first: u32 = std.math.cast(u32, parameters) orelse return error.CapacityExceeded;
    for (frame.emitter.blocks.items) |*list| {
        var position: usize = 0;
        while (position < list.items.len) : (position += 1) switch (list.items[position]) {
            .load_local => |*op| if (@backingInt(op.local) >= first) {
                op.local = @fromBackingInt(@backingInt(op.local) + shift);
            },
            .store_local => |*op| if (@backingInt(op.local) >= first) {
                op.local = @fromBackingInt(@backingInt(op.local) + shift);
            },
            .@"return" => |values| if (values.len < widest) {
                const registers = try allocator.alloc(ir.Register, widest);
                @memcpy(registers[0..values.len], values);
                for (values.len..widest) |slot| {
                    registers[slot] = try frame.emitter.register();
                    try list.insert(allocator, position, .{ .load_local = .{ .result = registers[slot], .local = @fromBackingInt(first + @as(u32, @intCast(slot))) } });
                    position += 1;
                }
                list.items[position] = .{ .@"return" = registers };
            },
            else => {},
        };
    }
    frame.emitter.locals = std.math.add(u32, frame.emitter.locals, shift) catch return error.CapacityExceeded;
}
