//! B17 elaboration after constraint_generation/src/execute.rs and program_structure memory_slice.rs: inline
//! arrays, array declarations (zero initialization and `usize` sizes), weak variable stores, unknown indexes
//! and template calls with array arguments. Known accesses keep the core's evaluation and emission order.
const std = @import("std");
const api = @import("api");
const algebra = @import("algebra");
const field = @import("field");
const elaborate = @import("elaborate");

const execute = elaborate.execute;
const Executor = execute.Executor;
const Frame = execute.Frame;
const Value = execute.Value;
const Cell = execute.Cell;
const Variable = execute.Variable;
const Component = execute.Component;
const Assignment = execute.Assignment;
const Expression = algebra.Expression;
const ir = api.witness;
const Data = @FieldType(api.Node, "data");
const Declaration = @FieldType(Data, "declaration");

/// An access `name ([index])* (.member ([index])*)?` with no tag, bus or other lane form.
const Access = struct {
    name: api.NameId,
    before: []const api.NodeId,
    member: ?api.NameId,
    after: []const api.NodeId,
};

/// An evaluated index: its number when known, and its witness register.
const Index = struct { value: ?usize, register: ir.Register };

/// Stale cells of one frame: known cells whose witness value may differ. A folded store into a variable
/// leaves the cells after the first known (a weak store) while the witness stores the whole value. The
/// reference's code generation replaces an expression by its value only when every execution of it computed
/// that one value, and otherwise reads the run-time values. Once a frame has stale cells, their reads and
/// arithmetic over them emit code, each scalar read or operation records what it computed, and `finish`
/// turns the code of the expressions that always computed one value back into that constant.
const Fold = struct {
    /// Whether reads record and keep stale cells; set at the frame's first folded store, or from its start
    /// by `prepare`.
    active: bool = false,
    /// Locals of the stale cells.
    locals: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Registers holding the witness value of a known value computed from stale cells.
    registers: std.AutoHashMapUnmanaged(ir.Register, void) = .empty,
    sites: std.AutoArrayHashMapUnmanaged(api.NodeId, Site) = .empty,
    /// Calls the reference keeps for their `log` or `assert` (`Stale.keep`).
    kept: std.ArrayList(Kept) = .empty,

    /// One expression: its values while every execution computed the same known ones, and the instructions
    /// computing them from stale cells.
    const Site = struct { values: ?[]const u256, pending: std.ArrayList(Pending) = .empty };
    /// An instruction, by block and position, the register it writes and the value it stands for.
    const Pending = struct { block: usize, index: usize, result: ir.Register, cell: usize };
    /// A kept call by expression, block and position, its one result register and known value.
    const Kept = struct { id: api.NodeId, block: usize, index: usize, result: ir.Register, value: u256 };

    /// Records an execution of expression `id` computing `values`; `writes` are the instructions just emitted
    /// for them from stale cells. The reference never runs an arm of an inline switch with an unknown
    /// condition, so that code is left as it is.
    fn record(self: *Fold, ex: *Executor, frame: *Frame, id: api.NodeId, values: []const Expression, writes: []const execute.Stale.Write) api.Failure!void {
        for (writes) |write| try self.registers.put(ex.scratch, write.register, {});
        if (frame.speculative != 0) return;
        const entry = try self.sites.getOrPut(ex.scratch, id);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .values = try numbers256(ex, values) };
        } else if (entry.value_ptr.values) |earlier| {
            if (!same(earlier, values)) entry.value_ptr.values = null;
        }
        if (entry.value_ptr.values == null) return;
        for (writes, 0..) |write, cell| {
            try entry.value_ptr.pending.append(ex.scratch, .{ .block = frame.emitter.current, .index = write.index, .result = write.register, .cell = cell });
        }
    }

    /// Records a scalar execution; `stale` is the register of the instruction just emitted for a known value
    /// from stale cells.
    fn recordOne(self: *Fold, ex: *Executor, frame: *Frame, id: api.NodeId, value: Expression, stale: ?ir.Register) api.Failure!void {
        const register = stale orelse return self.record(ex, frame, id, &.{value}, &.{});
        const index = frame.emitter.blocks.items[frame.emitter.current].items.len - 1;
        return self.record(ex, frame, id, &.{value}, &.{.{ .index = index, .register = register }});
    }

    fn numbers256(ex: *Executor, values: []const Expression) api.Failure!?[]const u256 {
        const out = try ex.scratch.alloc(u256, values.len);
        for (out, values) |*slot, value| slot.* = if (value == .number) value.number else return null;
        return out;
    }

    fn same(earlier: []const u256, values: []const Expression) bool {
        if (earlier.len != values.len) return false;
        for (earlier, values) |number, value| if (value != .number or value.number != number) return false;
        return true;
    }

    fn holds(context: *anyopaque, register: ir.Register) bool {
        const self: *Fold = @ptrCast(@alignCast(context));
        return self.registers.contains(register);
    }

    /// Another lane's record; values it writes from stale cells make the frame keep stale cells from there on.
    fn recordHook(context: *anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId, values: []const Expression, writes: []const execute.Stale.Write) api.Failure!void {
        const self: *Fold = @ptrCast(@alignCast(context));
        if (writes.len > 0) self.active = true;
        return self.record(ex, frame, id, values, writes);
    }

    fn used(context: *anyopaque) bool {
        const self: *Fold = @ptrCast(@alignCast(context));
        return self.registers.count() > 0;
    }

    /// A call kept for its effects: never replaced itself, its result counts as stale so the expressions over
    /// it record what they computed, and `finish` drops it under one of them that always computed one value.
    fn keepHook(context: *anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId, values: []const Expression, writes: []const execute.Stale.Write) api.Failure!void {
        const self: *Fold = @ptrCast(@alignCast(context));
        self.active = true;
        const unknown = try ex.transient().alloc(Expression, values.len);
        @memset(unknown, .non_quadratic);
        try self.record(ex, frame, id, unknown, writes);
        if (frame.speculative != 0 or writes.len != 1 or values.len != 1 or values[0] != .number) return;
        try self.kept.append(ex.scratch, .{ .id = id, .block = frame.emitter.current, .index = writes[0].index, .result = writes[0].register, .value = values[0].number });
    }

    fn computedHook(context: *anyopaque, id: api.NodeId) execute.Stale.Computed {
        const self: *Fold = @ptrCast(@alignCast(context));
        const site = self.sites.get(id) orelse return .missing;
        return if (site.values) |values| .{ .values = values } else .varies;
    }

    fn markHook(context: *anyopaque, ex: *Executor, local: u32) api.Failure!void {
        const self: *Fold = @ptrCast(@alignCast(context));
        self.active = true;
        try self.locals.put(ex.scratch, local, {});
    }

    /// Offers the frame's stale values to the other lanes (`Frame.stale`), from the frame's start so they
    /// record every execution.
    fn share(self: *Fold, frame: *Frame) void {
        frame.stale = .{ .context = self, .holds = holds, .record = recordHook, .used = used, .keep = keepHook, .computed = computedHook, .mark = markHook };
    }
};

fn foldOf(frame: *Frame) ?*Fold {
    const state = frame.lanes.get(.arrays) orelse return null;
    const fold: *Fold = @ptrCast(@alignCast(state));
    return if (fold.active) fold else null;
}

fn foldFor(ex: *Executor, frame: *Frame) api.Failure!*Fold {
    if (frame.lanes.get(.arrays)) |state| {
        const fold: *Fold = @ptrCast(@alignCast(state));
        fold.active = true;
        return fold;
    }
    const fold = try ex.scratch.create(Fold);
    fold.* = .{ .active = true };
    frame.lanes.set(.arrays, fold);
    fold.share(frame);
    return fold;
}

/// Per elaboration: whether each template's loops may fold a store (`loopFolds`), by template index, null
/// until a frame of it starts, and whether a function body logs or asserts (`effects`). Sized when created:
/// a function frame may be the first to reach it, and what it grew there would be freed with the frame.
const Templates = struct { loops: []?bool, effects: bool = false };

/// Starts the frame's `Fold` before its first statement when a loop of its template stores a form
/// `storeFolded` may fold into a variable. A read the loop runs before that store then records what it
/// computed before the cells went stale, as the reference's code generation counts every execution. Where a
/// function logs or asserts, every frame starts it: a call kept for its `log` (`Stale.keep`) may be the
/// first operand of an expression that must record what it computed.
fn prepare(ex: *Executor, frame: *Frame) api.Failure!void {
    const templates: *Templates = if (ex.lanes.get(.arrays)) |slot| @ptrCast(@alignCast(slot)) else blk: {
        const created = try ex.scratch.create(Templates);
        created.* = .{ .loops = try ex.scratch.alloc(?bool, ex.templates.items.len) };
        @memset(created.loops, null);
        for (ex.program.roots) |root| {
            const node = try ex.get(root);
            if (node.data == .function and try effects(ex, node.data.function.body)) created.effects = true;
        }
        ex.lanes.set(.arrays, created);
        break :blk created;
    };
    const loops = if (frame.template < templates.loops.len) &templates.loops[frame.template] else null;
    if (loops) |slot| if (slot.* == null) {
        var dims: std.AutoHashMapUnmanaged(api.NameId, usize) = .empty;
        const body = ex.templates.items[frame.template].body;
        try declaredDims(ex, body, &dims);
        slot.* = try loopFolds(ex, body, false, &dims) or try bareLoop(ex, body);
    };
    const fold = try ex.scratch.create(Fold);
    fold.* = .{ .active = (if (loops) |slot| slot.*.? else false) or templates.effects };
    frame.lanes.set(.arrays, fold);
    fold.share(frame);
}

/// Whether statement `id` holds a `log` or an `assert`.
fn effects(ex: *Executor, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    switch (item.data) {
        .log_statement, .assert_statement => return true,
        .if_statement => |choice| return try effects(ex, choice.yes) or (if (choice.no) |no| try effects(ex, no) else false),
        .while_statement => |loop| return effects(ex, loop.body),
        .for_statement => |loop| return effects(ex, loop.body),
        else => for (children(item)) |child| if (try effects(ex, child)) return true,
    }
    return false;
}

/// Statements a scan of a body descends into.
fn children(item: api.Node) []const api.NodeId {
    return switch (item.data) {
        .block, .initialization => |inner| inner,
        else => &.{},
    };
}

/// The largest dimension count each variable name is declared with in `id`.
fn declaredDims(ex: *Executor, id: api.NodeId, dims: *std.AutoHashMapUnmanaged(api.NameId, usize)) api.Failure!void {
    const item = try ex.get(id);
    switch (item.data) {
        .declaration => |declaration| if (declaration.kind == .variable) {
            const entry = try dims.getOrPut(ex.scratch, try ex.canon(declaration.name, item.span));
            entry.value_ptr.* = if (entry.found_existing) @max(entry.value_ptr.*, declaration.dimensions.len) else declaration.dimensions.len;
        },
        .if_statement => |choice| {
            try declaredDims(ex, choice.yes, dims);
            if (choice.no) |no| try declaredDims(ex, no, dims);
        },
        .while_statement => |loop| try declaredDims(ex, loop.body, dims),
        .for_statement => |loop| {
            try declaredDims(ex, loop.initializer, dims);
            try declaredDims(ex, loop.body, dims);
        },
        else => for (children(item)) |child| try declaredDims(ex, child, dims),
    }
}

/// Whether a loop in `id` stores into a variable a value whose shape `storeFolded` may fold.
fn loopFolds(ex: *Executor, id: api.NodeId, in_loop: bool, dims: *const std.AutoHashMapUnmanaged(api.NameId, usize)) api.Failure!bool {
    const item = try ex.get(id);
    switch (item.data) {
        .declaration => |declaration| if (in_loop and declaration.kind == .variable) if (declaration.initializer) |value| return mayFold(ex, value, dims),
        .assignment => |assignment| if (in_loop and assignment.kind == .variable) return mayFold(ex, assignment.value, dims),
        .if_statement => |choice| return try loopFolds(ex, choice.yes, in_loop, dims) or (if (choice.no) |no| try loopFolds(ex, no, in_loop, dims) else false),
        .while_statement => |loop| return loopFolds(ex, loop.body, true, dims),
        .for_statement => |loop| return loopFolds(ex, loop.body, true, dims),
        else => for (children(item)) |child| if (try loopFolds(ex, child, in_loop, dims)) return true,
    }
    return false;
}

/// Whether `id` holds a `while` whose body is not a block: the witness may run such a loop again with the
/// value of a call moved before it (functions lane), leaving the cells it writes stale.
fn bareLoop(ex: *Executor, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    switch (item.data) {
        .if_statement => |choice| return try bareLoop(ex, choice.yes) or (if (choice.no) |no| try bareLoop(ex, no) else false),
        .while_statement => |loop| return (try ex.get(loop.body)).data != .block or try bareLoop(ex, loop.body),
        .for_statement => |loop| return bareLoop(ex, loop.body),
        else => for (children(item)) |child| if (try bareLoop(ex, child)) return true,
    }
    return false;
}

/// `foldable` by shape alone: an inline switch, a variable read with fewer indexes than any declaration of
/// its name has dimensions, a component signal read, or an inline array with one of these.
fn mayFold(ex: *Executor, id: api.NodeId, dims: *const std.AutoHashMapUnmanaged(api.NameId, usize)) api.Failure!bool {
    const item = try ex.get(id);
    switch (item.data) {
        .conditional => return true,
        .member => return true,
        .index => {
            const access = try accessOf(ex, id) orelse return false;
            if (access.member != null) return true;
            return access.before.len < dims.get(access.name) orelse return false;
        },
        .array_literal => |elements| {
            for (elements) |element_node| if (try mayFold(ex, element_node, dims)) return true;
            return false;
        },
        else => return false,
    }
}

fn fieldElement(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

// ------------------------------------------------------------------ hooks

pub fn statement(_: ?*anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    if (frame.lanes.get(.arrays) == null) try prepare(ex, frame);
    const item = try ex.get(id);
    switch (item.data) {
        .declaration => |declaration| {
            if (declaration.tags.len > 0 or declaration.bus != null or declaration.anonymous) return false;
            const array_call = if (declaration.kind == .component and declaration.initializer != null) try arrayCall(ex, frame, declaration.initializer.?) else false;
            // A scalar variable initialized where cells are stale stores through `storeVariable`, which tracks them.
            const stale = declaration.kind == .variable and declaration.initializer != null and foldOf(frame) != null;
            if (declaration.dimensions.len == 0 and !array_call and !stale) return false;
            try declare(ex, frame, declaration, item.span);
            return true;
        },
        .assignment => |assignment| {
            const access = try accessOf(ex, assignment.target) orelse return false;
            const symbol = frame.find(access.name) orelse return false;
            switch (assignment.kind) {
                .variable => switch (symbol.data) {
                    .variable => |variable| if (access.member == null) {
                        try assignVariable(ex, frame, variable, access, assignment.value, item.span);
                        return true;
                    },
                    .component => |component| if (access.member == null and try arrayCall(ex, frame, assignment.value)) {
                        const at = try known(ex, try indexes(ex, frame, access.before, item.span), item.span);
                        try createComponent(ex, frame, component, at, assignment.value, item.span);
                        return true;
                    },
                    .signal => {},
                },
                // A bus signal (`layout` set) is the buses lane's, which stores whole bus elements by field.
                .witness_left, .witness_right, .constrain_left, .constrain_right => {
                    const origin: ir.Origin = if (assignment.kind == .witness_left or assignment.kind == .witness_right) .witness else .constrained;
                    if (symbol.data == .signal and frame.signals.items[symbol.data.signal].layout == null and access.member == null and (access.before.len > 0 or try foldable(ex, frame, assignment.value) or try rowSwitch(ex, frame.signals.items[symbol.data.signal].dims, assignment.value))) {
                        try assignSignal(ex, frame, symbol.data.signal, access, assignment.value, origin, item.span);
                        return true;
                    }
                    if (symbol.data == .component and access.member != null and try plainInput(ex, symbol.data.component, access.member.?) and try foldable(ex, frame, assignment.value)) {
                        try assignInput(ex, frame, assignment.target, assignment.value, origin, item.span);
                        return true;
                    }
                },
            }
            return false;
        },
        else => return false,
    }
}

pub fn expression(_: ?*anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?Value {
    // A body whose first statements another lane takes (a function's `return g(x)`) shares its stale values
    // from its first expression.
    if (frame.lanes.get(.arrays) == null) try prepare(ex, frame);
    const item = try ex.get(id);
    switch (item.data) {
        .array_literal => |elements| {
            const literal = try arrayLiteral(ex, frame, elements, item.span);
            if (!literal.aligned) return ex.unsupported(item.span, "inline arrays whose folded elements change their shape are not supported here");
            return literal.value;
        },
        // `InlineSwitchOp` over arrays: an unknown condition folds to one `NonQuadratic`, whose witness is the
        // first cell of the selected array. Function code run only for the witness keeps the whole array.
        .conditional => |choice| {
            if (!try arrayValued(ex, frame, choice.yes) and !try arrayValued(ex, frame, choice.no)) return null;
            const result = try element(ex, frame, id);
            return if (frame.runtime or frame.whole == id) result.witness orelse result.value else result.value;
        },
        .index, .member => {
            const access = try accessOf(ex, id) orelse return null;
            if (access.before.len == 0 and access.after.len == 0) return null;
            return read(ex, frame, id, access, item.span);
        },
        // Where cells are stale, variable reads and arithmetic keep the witness value apart (`Fold`).
        .name => {
            if (foldOf(frame) == null) return null;
            const access = try accessOf(ex, id) orelse return null;
            const symbol = frame.find(access.name) orelse return null;
            if (symbol.data != .variable) return null;
            return try readWith(ex, frame, id, symbol, access, &.{}, item.span);
        },
        .unary => |unary| {
            const fold = foldOf(frame) orelse return null;
            const operand = try ex.single(try ex.eval(frame, unary.operand), item.span);
            const result = try ex.operate(frame, algebra.expression.unary(ex.scratch, unary.op, operand.value), item.span);
            const stale = result == .number and fold.registers.contains(operand.register);
            const register = if (result == .number and !stale) try ex.constant(frame, result.number) else blk: {
                const out = try frame.emitter.register();
                try frame.emitter.emit(ex.scratch, .{ .unary = .{ .result = out, .opcode = ir.Opcode.fromOperator(unary.op), .operand = operand.register } });
                break :blk out;
            };
            try fold.recordOne(ex, frame, id, result, if (stale) register else null);
            return try ex.scalar(result, register);
        },
        .binary => |operation| {
            const fold = foldOf(frame) orelse return null;
            const left = try ex.single(try ex.eval(frame, operation.left), item.span);
            const right = try ex.single(try ex.eval(frame, operation.right), item.span);
            const outcome = algebra.expression.binary(ex.scratch, operation.op, left.value, right.value);
            if (operation.op == .remainder and outcome == error.DivisionByZero and frame.speculative == 0) return ex.fail(.remainder_by_zero, item.span);
            const result = try ex.operate(frame, outcome, item.span);
            const stale = result == .number and (fold.registers.contains(left.register) or fold.registers.contains(right.register));
            const register = if (result == .number and !stale) try ex.constant(frame, result.number) else blk: {
                const out = try frame.emitter.register();
                try frame.emitter.emit(ex.scratch, .{ .binary = .{ .result = out, .opcode = ir.Opcode.fromOperator(operation.op), .left = left.register, .right = right.register, .span = item.span } });
                break :blk out;
            };
            try fold.recordOne(ex, frame, id, result, if (stale) register else null);
            return try ex.scalar(result, register);
        },
        else => return null,
    }
}

/// Replaces the code of every `Fold` expression that computed one known value each time it ran with that
/// constant, as the reference's code generation does.
pub fn finish(_: ?*anyopaque, ex: *Executor, frame: *Frame) api.Failure!void {
    const fold = foldOf(frame) orelse return;
    // A kept call inside an expression replaced by its value is gone with it.
    if (fold.kept.items.len > 0) {
        var inside: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty;
        for (fold.sites.keys(), fold.sites.values()) |id, site| {
            if (site.values != null) try enclosed(ex, id, &inside);
        }
        for (fold.kept.items) |kept| {
            if (!inside.contains(kept.id) or kept.block >= frame.emitter.blocks.items.len) continue;
            const list = frame.emitter.blocks.items[kept.block].items;
            if (kept.index >= list.len or list[kept.index] != .call) continue;
            const call = list[kept.index].call;
            if (call.results.len != 1 or call.results[0] != kept.result) continue;
            list[kept.index] = .{ .constant = .{ .result = kept.result, .value = fieldElement(kept.value) } };
        }
    }
    for (fold.sites.values()) |site| {
        const values = site.values orelse continue;
        for (site.pending.items) |pending| {
            if (pending.block >= frame.emitter.blocks.items.len) continue;
            const list = frame.emitter.blocks.items[pending.block].items;
            if (pending.index >= list.len) continue;
            const result = switch (list[pending.index]) {
                .load_local => |op| op.result,
                .unary => |op| op.result,
                .binary => |op| op.result,
                .call => |op| if (op.results.len == 1) op.results[0] else continue,
                else => continue,
            };
            // A lane may have cut the block since.
            if (result != pending.result) continue;
            list[pending.index] = .{ .constant = .{ .result = result, .value = fieldElement(values[pending.cell]) } };
        }
    }
}

/// Adds the expressions strictly inside expression `id` to `out`.
fn enclosed(ex: *Executor, id: api.NodeId, out: *std.AutoHashMapUnmanaged(api.NodeId, void)) api.Failure!void {
    var pending: std.ArrayList(api.NodeId) = .empty;
    try pending.append(ex.scratch, id);
    var buffer: [3]api.NodeId = undefined;
    while (pending.pop()) |current| {
        const item = try ex.get(current);
        const inner: []const api.NodeId = switch (item.data) {
            .unary => |unary| blk: {
                buffer[0] = unary.operand;
                break :blk buffer[0..1];
            },
            .binary => |operation| blk: {
                buffer[0..2].* = .{ operation.left, operation.right };
                break :blk buffer[0..2];
            },
            .conditional => |choice| blk: {
                buffer = .{ choice.condition, choice.yes, choice.no };
                break :blk buffer[0..3];
            },
            .index => |index| blk: {
                buffer[0..2].* = .{ index.base, index.index };
                break :blk buffer[0..2];
            },
            .member => |access| blk: {
                buffer[0] = access.base;
                break :blk buffer[0..1];
            },
            .parallel => |operand| blk: {
                buffer[0] = operand;
                break :blk buffer[0..1];
            },
            .call => |call| call.arguments,
            .array_literal, .tuple => |elements| elements,
            else => &.{},
        };
        for (inner) |child| {
            const entry = try out.getOrPut(ex.scratch, child);
            if (!entry.found_existing) try pending.append(ex.scratch, child);
        }
    }
}

/// The access chain of `id`, or null for any other target (tuples, tag or bus chains).
fn accessOf(ex: *Executor, id: api.NodeId) api.Failure!?Access {
    if (ex.walkOf(id)) |walk| return .{ .name = walk.name, .before = walk.before, .member = walk.member, .after = walk.after };
    var accesses: std.ArrayList(api.NodeId) = .empty;
    var member: ?api.NameId = null;
    var split: usize = 0;
    var current = id;
    var steps: usize = 0;
    while (steps < execute.max_depth) : (steps += 1) {
        const item = try ex.get(current);
        switch (item.data) {
            .name => |name| {
                std.mem.reverse(api.NodeId, accesses.items);
                const before = if (member == null) accesses.items.len else accesses.items.len - split;
                const walk = try ex.remember(id, .{ .name = try ex.canon(name, item.span), .before = accesses.items[0..before], .member = member, .after = accesses.items[before..] });
                return .{ .name = walk.name, .before = walk.before, .member = walk.member, .after = walk.after };
            },
            .index => |index| {
                try accesses.append(ex.transient(), index.index);
                current = index.base;
            },
            .member => |access| {
                if (member != null) return null;
                member = try ex.canon(access.name, item.span);
                split = accesses.items.len;
                current = access.base;
            },
            else => return null,
        }
    }
    return null;
}

// ------------------------------------------------------------------ support

fn count(ex: *Executor, dims: []const usize, span: api.Span) api.Failure!usize {
    return execute.cellCount(dims) catch return ex.fail(.capacity, span);
}

fn binary(ex: *Executor, frame: *Frame, opcode: ir.Opcode, left: ir.Register, right: ir.Register, span: api.Span) api.Failure!ir.Register {
    const out = try frame.emitter.register();
    try frame.emitter.emit(ex.scratch, .{ .binary = .{ .result = out, .opcode = opcode, .left = left, .right = right, .span = span } });
    return out;
}

/// Opens a block run when `condition` holds; returns the block to restore with `close`.
fn open(ex: *Executor, frame: *Frame, condition: ir.Register) api.Failure!usize {
    const parent = frame.emitter.current;
    const block = try frame.emitter.block(ex.scratch);
    try frame.emitter.emit(ex.scratch, .{ .branch = .{ .condition = condition, .then = block } });
    frame.emitter.current = block.index();
    return parent;
}

fn close(frame: *Frame, parent: usize) void {
    frame.emitter.current = parent;
}

/// `treat_accessing`: every index is evaluated, then a known one must fit a host integer.
fn indexes(ex: *Executor, frame: *Frame, nodes: []const api.NodeId, span: api.Span) api.Failure![]Index {
    const result = try ex.transient().alloc(Index, nodes.len);
    for (nodes, result) |id, *slot| {
        const cell = try ex.single(try ex.eval(frame, id), span);
        slot.* = .{ .value = null, .register = cell.register };
        if (cell.value == .number) slot.value = std.math.cast(usize, cell.value.number) orelse return ex.fail(.out_of_bounds, span);
    }
    return result;
}

/// The numbers of fully known indexes, or null when one is unknown (`undefined` access).
fn numbers(ex: *Executor, items: []const Index) api.Failure!?[]const usize {
    const result = try ex.transient().alloc(usize, items.len);
    for (items, result) |item, *slot| slot.* = item.value orelse return null;
    return result;
}

fn known(ex: *Executor, items: []const Index, span: api.Span) api.Failure![]const usize {
    return (try numbers(ex, items)) orelse return ex.requireKnown(null, span);
}

/// Row-major cell number of an access with unknown indexes, asserting at run time that each index is in range.
fn flatIndex(ex: *Executor, frame: *Frame, dims: []const usize, items: []const Index, span: api.Span) api.Failure!ir.Register {
    if (items.len > dims.len) return ex.malformed(span);
    var total: ?ir.Register = null;
    for (items, 0..) |item, position| {
        const length = dims[position];
        if (item.value == null or item.value.? >= length) try assertInRange(ex, frame, item.register, length, span);
        var stride: usize = 1;
        for (dims[position + 1 ..]) |rest| stride = std.math.mul(usize, stride, rest) catch return ex.fail(.capacity, span);
        const term = if (stride == 1) item.register else try binary(ex, frame, .mul, item.register, try ex.constant(frame, stride), span);
        total = if (total) |sum| try binary(ex, frame, .add, sum, term, span) else term;
    }
    return total orelse return ex.constant(frame, 0);
}

/// Asserts at run time that `index` is below `length` as an unsigned residue: field comparisons read a
/// residue above p/2 as negative, so `p - 1 < length` holds and needs the `>= 0` check too.
fn assertInRange(ex: *Executor, frame: *Frame, index: ir.Register, length: usize, span: api.Span) api.Failure!void {
    const above = try binary(ex, frame, .ge, index, try ex.constant(frame, 0), span);
    try frame.emitter.emit(ex.scratch, .{ .assert = .{ .condition = above, .span = span } });
    const below = try binary(ex, frame, .lt, index, try ex.constant(frame, length), span);
    try frame.emitter.emit(ex.scratch, .{ .assert = .{ .condition = below, .span = span } });
}

/// The register equal to one exactly when `flat + shift` is `cell`.
fn selects(ex: *Executor, frame: *Frame, flat: ir.Register, shift: usize, cell: usize, span: api.Span) api.Failure!ir.Register {
    return binary(ex, frame, .eq, flat, try ex.constant(frame, cell - shift), span);
}

// ------------------------------------------------------------------ inline arrays and weak stores

/// One cell copy planned by `insertPlan`: target cell from source cell.
const Copy = struct { target: usize, source: usize };

const Fit = enum { exact, weak };

/// `MemorySlice::insert_values`: the value fills the addressed cells when its dimensions match; otherwise
/// (`MismatchedDimensionsWeak`) each leading row is inserted recursively, ignoring rows that do not fit.
fn insertPlan(gpa: std.mem.Allocator, dims: []const usize, access: []const usize, given: []const usize, base: usize, out: *std.ArrayList(Copy)) error{ OutOfBounds, OutOfMemory }!Fit {
    if (access.len + given.len > dims.len) return error.OutOfBounds;
    for (access, dims[0..access.len]) |index, length| if (index >= length) return error.OutOfBounds;
    const rest = dims[access.len..];
    if (std.mem.eql(usize, given, rest[0..given.len])) {
        const start, _ = execute.locate(dims, access).?;
        var cells: usize = 1;
        for (given) |length| cells *= length;
        for (0..cells) |offset| try out.append(gpa, .{ .target = start + offset, .source = base + offset });
        return .exact;
    }
    var row: usize = 1;
    for (given[1..]) |length| row *= length;
    const deeper = try gpa.alloc(usize, access.len + 1);
    @memcpy(deeper[0..access.len], access);
    for (0..given[0]) |index| {
        deeper[access.len] = index;
        _ = insertPlan(gpa, dims, deeper, given[1..], base + index * row, out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.OutOfBounds => continue,
        };
    }
    return .weak;
}

/// The T3001 warning `treat_result_with_memory_error_void` prints for a weak variable store, at the first
/// dimension where the value and the addressed cells differ; once per execution, not for witness reruns.
fn weakWarning(ex: *Executor, frame: *Frame, dims: []const usize, access: []const usize, given: []const usize, span: api.Span) api.Failure!void {
    if (frame.speculative != 0 or frame.runtime) return;
    const rest = dims[access.len..];
    for (given, rest[0..given.len]) |length, original| {
        if (length == original) continue;
        const out = ex.report orelse return;
        const arena = out.arena orelse return;
        const message = if (length < original)
            try std.fmt.allocPrint(arena, "Typing warning: Mismatched dimensions, assigning to an array an expression of smaller length, the remaining positions are not modified. Initially all variables are initialized to 0.\n  Expected length: {d}, given {d}", .{ original, length })
        else
            try std.fmt.allocPrint(arena, "Typing warning: Mismatched dimensions, assigning to an array an expression of greater length, the remaining positions of the expression are not assigned to the array.\n  Expected length: {d}, given {d}", .{ original, length });
        // Main's inline-array arguments, which `lowering.zig` moves into its template's copy, are evaluated
        // before circom enters the template, so their call trace is empty.
        const outside = ex.trace_len == 1 and for (ex.program.roots) |root| {
            const main = ex.program.nodes[root.index()];
            if (main.data == .main and main.span.source == span.source and main.span.start <= span.start and span.end <= main.span.end) break true;
        } else false;
        if (outside) ex.trace_len -= 1;
        defer if (outside) {
            ex.trace_len += 1;
        };
        return ex.warn("T3001", message, span);
    }
}

/// An evaluated `ArrayInLine`. `rows` are its elements. `folded` when one of them is a folded form, whose
/// witness is a whole array where `value` has one cell; `aligned` when every such array still fits its row
/// of `value`, whose cells then carry the witness (the auxiliary variable the reference's sugar removal
/// stores each element into).
const Literal = struct { value: Value, rows: []const Element, folded: bool, aligned: bool };

/// `ArrayInLine`: rows padded with zeros to the largest length in each dimension. A folded element is one
/// cell, and an element with more dimensions than the first crashes the reference (`execute.rs:1032`); where
/// every element's array has the same lengths, okcircom unfolds them instead (`unfold`).
fn arrayLiteral(ex: *Executor, frame: *Frame, elements: []const api.NodeId, span: api.Span) api.Failure!Literal {
    if (elements.len == 0) return ex.malformed(span);
    const rows = try ex.scratch.alloc(Element, elements.len);
    for (elements, rows) |id, *row| row.* = try element(ex, frame, id);
    for (rows[1..]) |row| if (row.value.dims.len > rows[0].value.dims.len) {
        try unfold(ex, rows, span);
        break;
    };
    const first = rows[0].value;
    const dims = try ex.scratch.alloc(usize, first.dims.len + 1);
    dims[0] = elements.len;
    @memcpy(dims[1..], first.dims);
    var folded = false;
    for (rows) |row| {
        if (row.witness != null) folded = true;
        if (row.value.dims.len > first.dims.len) return ex.unsupported(span, "an inline array whose element has more dimensions than its first crashes the reference");
        for (row.value.dims, dims[1..][0..row.value.dims.len]) |length, *largest| largest.* = @max(largest.*, length);
    }
    const cells = try ex.scratch.alloc(Cell, try count(ex, dims, span));
    const filled = try ex.scratch.alloc(bool, cells.len);
    @memset(filled, false);
    var copies: std.ArrayList(Copy) = .empty;
    for (rows, 0..) |row, index| {
        copies.clearRetainingCapacity();
        const fit = insertPlan(ex.scratch, dims, &.{index}, row.value.dims, 0, &copies) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.OutOfBounds => return ex.malformed(span),
        };
        // A row shorter than the largest is padded, which circom warns of at the inline array.
        if (fit == .weak) try weakWarning(ex, frame, dims, &.{index}, row.value.dims, span);
        for (copies.items) |copy| {
            cells[copy.target] = row.value.cells[copy.source];
            filled[copy.target] = true;
        }
    }
    var zero: ?ir.Register = null;
    for (cells, filled) |*cell, done| if (!done) {
        if (zero == null) zero = try ex.constant(frame, 0);
        cell.* = .{ .value = .{ .number = 0 }, .register = zero.? };
    };
    const value: Value = .{ .dims = dims, .cells = cells };
    if (!folded) return .{ .value = value, .rows = rows, .folded = false, .aligned = true };
    // The witness stores each element into its row, the cells the element has: a folded element's whole
    // array where the constraint value has its first cell.
    const width = try count(ex, dims[1..], span);
    for (rows) |row| {
        const witness = row.witness orelse continue;
        if (witness.cells.len > width) return .{ .value = value, .rows = rows, .folded = true, .aligned = false };
    }
    const fold = try foldFor(ex, frame);
    for (rows, 0..) |row, index| {
        const witness = row.witness orelse continue;
        for (witness.cells, cells[index * width ..][0..witness.cells.len]) |source, *cell| {
            cell.register = source.register;
            if (cell.value == .number) {
                if (frame.runtime) cell.value = .non_quadratic else try fold.registers.put(ex.scratch, source.register, {});
            }
        }
    }
    return .{ .value = value, .rows = rows, .folded = true, .aligned = true };
}

/// An inline array whose first element is folded to one cell, a later one having more dimensions: the
/// reference crashes building it at constraint generation. The array the source writes is clear when each
/// element's array, the witness of a folded one, has the same lengths: each folded element becomes its
/// witness, its cells unknown, the rows the witness code stores. Otherwise okcircom refuses it.
fn unfold(ex: *Executor, rows: []Element, span: api.Span) api.Failure!void {
    const refusal = "an inline array whose element has more dimensions than its first crashes the reference";
    const dims = (rows[0].witness orelse return ex.unsupported(span, refusal)).dims;
    for (rows) |row| {
        const own = if (row.witness) |witness| witness.dims else row.value.dims;
        if (row.whole or !std.mem.eql(usize, own, dims)) return ex.unsupported(span, refusal);
    }
    for (rows) |*row| {
        const witness = row.witness orelse continue;
        const cells = try ex.scratch.alloc(Cell, witness.cells.len);
        for (cells, witness.cells) |*cell, source| cell.* = .{ .value = .non_quadratic, .register = source.register };
        row.* = .{ .value = .{ .dims = witness.dims, .cells = cells } };
    }
}

/// A value as both passes of the reference see it: `value` at constraint generation, and `witness` when the
/// witness holds more: the whole array a folded form selects at run time, where `value` is one
/// `NonQuadratic` cell (its register the array's first cell).
/// With `whole`, `value` is all constraint generation holds and `witness` the cells the reference's code copies
/// of it: the variable an inline switch whose known condition takes its second arm moves into.
const Element = struct { value: Value, witness: ?Value = null, whole: bool = false };

fn oneCell(ex: *Executor, frame: *Frame, witness: Value) api.Failure!Element {
    const register = if (witness.cells.len > 0) witness.cells[0].register else try ex.constant(frame, 0);
    return .{ .value = try ex.scalar(.non_quadratic, register), .witness = witness };
}

/// Evaluates `id`, keeping the witness of a folded form: an inline switch over arrays with an unknown
/// condition, or a read that leaves dimensions through an unknown index.
fn element(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!Element {
    const item = try ex.get(id);
    switch (item.data) {
        .conditional => |choice| if (try arrayValued(ex, frame, choice.yes) or try arrayValued(ex, frame, choice.no)) {
            const condition = try ex.single(try ex.eval(frame, choice.condition), item.span);
            if (condition.value == .number) return .{ .value = try ex.eval(frame, if (field.language.truth(condition.value.number)) choice.yes else choice.no) };
            return switchArrays(ex, frame, choice.yes, choice.no, condition.register, false);
        },
        .name, .index, .member => if (try accessOf(ex, id)) |access| if (frame.find(access.name)) |symbol| {
            if (try partial(ex, frame, id, symbol, access, item.span)) |result| return result;
        },
        else => {},
    }
    return .{ .value = try ex.eval(frame, id) };
}

/// The dimensions a read of `access` leaves before evaluating it, or null when it is no array read this lane
/// selects at run time (a bus signal, or a component member it does not know).
fn leftDims(ex: *Executor, frame: *Frame, symbol: *execute.Symbol, access: Access) error{OutOfMemory}!?usize {
    switch (symbol.data) {
        .variable => |variable| return if (access.member == null and access.before.len < variable.dims.len) variable.dims.len - access.before.len else null,
        .signal => |index| {
            const signal = frame.signals.items[index];
            return if (access.member == null and signal.layout == null and access.before.len < signal.dims.len) signal.dims.len - access.before.len else null;
        },
        .component => |component| {
            const member = access.member orelse return null;
            const dims = try memberDims(ex, component, member) orelse return null;
            return if (access.after.len < dims.len) dims.len - access.after.len else null;
        },
    }
}

/// The dimensions of `member` in every created cell of `component`, or null when the cells disagree or none
/// declares it.
fn memberDims(ex: *Executor, component: *Component, member: api.NameId) error{OutOfMemory}!?[]const usize {
    const facts = try ex.memberFacts(component, member);
    return if (facts.missing or !facts.uniform) null else facts.dims;
}

/// A whole signal read of a component array whose created cells declare `member` with the same dimension
/// count but different lengths (`c[j] = S(j + 1)`), leaving dimensions in each: the reference reads it through
/// an unknown index as one `NonQuadratic` cell, and its code copies as many cells as the selected instance's
/// signal and the destination both have (`SizeOption::Multiple`).
const Mixed = struct { component: *Component, member: api.NameId, access: Access };

fn mixedAccess(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?Mixed {
    const item = try ex.get(id);
    if (item.data != .member and item.data != .index) return null;
    const access = try accessOf(ex, id) orelse return null;
    const member = access.member orelse return null;
    const symbol = frame.find(access.name) orelse return null;
    if (symbol.data != .component) return null;
    const component = symbol.data.component;
    if (try memberDims(ex, component, member) != null) return null;
    const facts = try ex.memberFacts(component, member);
    if (!facts.declared or facts.missing or facts.intermediate or facts.least <= access.after.len or !facts.ranks) return null;
    return .{ .component = component, .member = member, .access = access };
}

/// Stores a `Mixed` read into `target` at known indexes `at`: its value when every index is known, for
/// `insertPlan`; otherwise null, the witness having copied, under the cell the run-time indexes select, the
/// first cells of that instance's signal the addressed cells have room for, the others kept.
fn storeMixed(ex: *Executor, frame: *Frame, target: Target, at: []const usize, mixed: Mixed, span: api.Span) api.Failure!?Value {
    const component = mixed.component;
    const before = try indexes(ex, frame, mixed.access.before, span);
    const after = try indexes(ex, frame, mixed.access.after, span);
    if (try numbers(ex, before) != null and try numbers(ex, after) != null) return try readComponent(ex, frame, component, mixed.member, before, after, span);
    if (before.len != component.dims.len) return ex.malformed(span);
    const start, const rest = execute.locate(target.dims(), at) orelse return ex.fail(.out_of_bounds, span);
    const room = try count(ex, rest, span);
    const flat = try flatIndex(ex, frame, component.dims, before, span);
    for (component.cells, 0..) |*cell, position| {
        const child_index = cell.node orelse continue;
        const declared = ex.nodes.items[child_index].find(mixed.member) orelse return ex.malformed(span);
        const stride = try count(ex, declared.dims[after.len..], span);
        const total = try count(ex, declared.dims, span);
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, position, span));
        const inner = try flatIndex(ex, frame, declared.dims, after, span);
        var row: usize = 0;
        while (stride > 0 and row < total) : (row += stride) {
            const branch = try open(ex, frame, try selects(ex, frame, inner, 0, row, span));
            for (0..@min(stride, room)) |offset| {
                const out = try frame.emitter.register();
                try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = declared.first + @as(u32, @intCast(row + offset)) }, .span = span } });
                try target.store(ex, frame, start + offset, out, span);
            }
            close(frame, branch);
        }
        close(frame, parent);
    }
    return null;
}

/// The greatest length of each dimension of `member` over the created cells of `component`, which must all
/// declare it with one dimension count (`build_component_info` types a mixed array's signal so).
fn greatestDims(ex: *Executor, component: *Component, member: api.NameId, span: api.Span) api.Failure![]const usize {
    var dims: ?[]usize = null;
    for (component.cells) |cell| {
        const declared = ex.nodes.items[cell.node orelse continue].find(member) orelse return ex.malformed(span);
        if (dims) |seen| {
            if (seen.len != declared.dims.len) return ex.malformed(span);
            for (seen, declared.dims) |*length, other| length.* = @max(length.*, other);
        } else dims = try ex.scratch.dupe(usize, declared.dims);
    }
    return dims orelse ex.malformed(span);
}

/// A read of `access` that leaves dimensions: as the core reads it when every index is known, otherwise
/// one `NonQuadratic` cell whose witness is the selected array. Null, evaluating nothing, for any other read.
fn partial(ex: *Executor, frame: *Frame, id: api.NodeId, symbol: *execute.Symbol, access: Access, span: api.Span) api.Failure!?Element {
    if (try leftDims(ex, frame, symbol, access) == null) return null;
    switch (symbol.data) {
        .variable => |variable| {
            const items = try indexes(ex, frame, access.before, span);
            if (try numbers(ex, items) != null) return .{ .value = (try readWith(ex, frame, id, symbol, access, items, span)).? };
            return try oneCell(ex, frame, try selectRows(ex, frame, .{ .local = variable.first_local }, variable.dims, items, span));
        },
        .signal => |index| {
            const items = try indexes(ex, frame, access.before, span);
            if (try numbers(ex, items) != null) return .{ .value = (try readWith(ex, frame, id, symbol, access, items, span)).? };
            const signal = frame.signals.items[index];
            return try oneCell(ex, frame, try selectRows(ex, frame, .{ .signal = signal.first_key }, signal.dims, items, span));
        },
        .component => |component| {
            const before = try indexes(ex, frame, access.before, span);
            const after = try indexes(ex, frame, access.after, span);
            if (try numbers(ex, before) != null and try numbers(ex, after) != null) return .{ .value = try readComponent(ex, frame, component, access.member.?, before, after, span) };
            return try oneCell(ex, frame, try componentRows(ex, frame, component, access.member.?, before, after, false, span));
        },
    }
}

/// Where `selectRows` reads: variable locals or own signals from the first cell.
const Source = union(enum) { local: u32, signal: u32 };

/// Body locals set to zero, so that values selected under unknown branches are always defined.
fn zeroLocals(ex: *Executor, frame: *Frame, cells: usize) api.Failure!u32 {
    const first = try frame.emitter.local(cells);
    if (cells > 0) {
        const zero = try ex.constant(frame, 0);
        for (0..cells) |cell| try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(cell))), .value = zero } });
    }
    return first;
}

fn loadLocals(ex: *Executor, frame: *Frame, first: u32, dims: []const usize, cells: usize) api.Failure!Value {
    const out = try ex.scratch.alloc(Cell, cells);
    for (out, 0..) |*cell, position| cell.* = .{ .value = .non_quadratic, .register = try loadLocal(ex, frame, first + @as(u32, @intCast(position))) };
    return .{ .dims = dims, .cells = out };
}

/// The array of `dims` that unknown `items` select at run time, through zeroed locals.
fn selectRows(ex: *Executor, frame: *Frame, source: Source, dims: []const usize, items: []const Index, span: api.Span) api.Failure!Value {
    const rest = dims[items.len..];
    const stride = try count(ex, rest, span);
    const total = try count(ex, dims, span);
    const flat = try flatIndex(ex, frame, dims, items, span);
    const first = try zeroLocals(ex, frame, stride);
    var row: usize = 0;
    while (stride > 0 and row < total) : (row += stride) {
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, row, span));
        for (0..stride) |cell| {
            const at: u32 = @intCast(row + cell);
            const out = switch (source) {
                .local => |local| try loadLocal(ex, frame, local + at),
                .signal => |key| blk: {
                    const register = try frame.emitter.register();
                    try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = register, .signal = .{ .offset = key + at }, .span = span } });
                    break :blk register;
                },
            };
            try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(cell))), .value = out } });
        }
        close(frame, parent);
    }
    return loadLocals(ex, frame, first, rest, stride);
}

/// The array a component signal read with an unknown index leaves: of each created cell the run-time
/// indexes may select, the member array `after` selects. With `past`, a call argument's, an instance of
/// fewer cells gives the signals that follow its own up to the array's length, as circom's copy of the
/// argument reads the instance's signal memory.
fn componentRows(ex: *Executor, frame: *Frame, component: *Component, member: api.NameId, before: []const Index, after: []const Index, past: bool, span: api.Span) api.Failure!Value {
    if (before.len != component.dims.len) return ex.malformed(span);
    const dims = try memberDims(ex, component, member) orelse try greatestDims(ex, component, member, span);
    if (after.len > dims.len) return ex.malformed(span);
    const rest = dims[after.len..];
    const stride = try count(ex, rest, span);
    const flat = try flatIndex(ex, frame, component.dims, before, span);
    const first = try zeroLocals(ex, frame, stride);
    for (component.cells, 0..) |*cell, position| {
        const child_index = cell.node orelse continue;
        const declared = ex.nodes.items[child_index].find(member) orelse return ex.malformed(span);
        if (declared.kind == .intermediate) return ex.malformed(span);
        // An instance of other lengths (a mixed array) fills the first cells it has.
        const own = try count(ex, declared.dims[after.len..], span);
        const total = try count(ex, declared.dims, span);
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, position, span));
        const inner = try flatIndex(ex, frame, declared.dims, after, span);
        var row: usize = 0;
        while (own > 0 and row < total) : (row += own) {
            const branch = try open(ex, frame, try selects(ex, frame, inner, 0, row, span));
            const width = if (past) @min(stride, cell.inputs.len - @min(cell.inputs.len, declared.first + row)) else @min(own, stride);
            for (0..width) |offset| {
                const out = try frame.emitter.register();
                try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = declared.first + @as(u32, @intCast(row + offset)) }, .span = span } });
                try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(offset))), .value = out } });
            }
            close(frame, branch);
        }
        close(frame, parent);
    }
    return loadLocals(ex, frame, first, rest, stride);
}

/// An arm of an inline switch `storeFolded` stores, an inline switch there selecting an array whatever its
/// arms' forms when the store's slot is a row, as the outer one does, at any depth. One whose known condition
/// takes its first arm is that arm, the variable the reference's code moves it into being as long. One that
/// takes its second arm keeps the length of the first, which constraint generation never evaluates.
fn armElement(ex: *Executor, frame: *Frame, id: api.NodeId, row: bool) api.Failure!Element {
    const item = try ex.get(id);
    if (!row or item.data != .conditional) return element(ex, frame, id);
    const choice = item.data.conditional;
    const condition = try ex.single(try ex.eval(frame, choice.condition), item.span);
    if (condition.value != .number) return switchArrays(ex, frame, choice.yes, choice.no, condition.register, row);
    if (field.language.truth(condition.value.number)) return armElement(ex, frame, choice.yes, row);
    return switchArrays(ex, frame, choice.yes, choice.no, null, row);
}

/// The array an inline switch with an unknown condition selects at run time, the shape of its first arm.
/// The reference does not run either arm at constraint generation. With `row` the switch is under an arm
/// stored to a row (`armElement`); without `condition` its condition is known to take the second arm, which
/// constraint generation evaluates.
fn switchArrays(ex: *Executor, frame: *Frame, yes: api.NodeId, no: api.NodeId, condition: ?ir.Register, row: bool) api.Failure!Element {
    const parent = frame.emitter.current;
    var arms: [2]ir.BlockId = undefined;
    var values: [2]Value = undefined;
    var forms: [2]execute.Arm = undefined;
    var taken: Element = undefined;
    var first: u32 = 0;
    const shape = frame.shape;
    defer frame.shape = shape;
    const fit = frame.fit;
    defer frame.fit = fit;
    frame.fit = false;
    for ([_]api.NodeId{ yes, no }, &arms, &values, &forms, 0..) |arm, *slot, *value, *form, index| {
        const unreached = condition != null or index == 0;
        if (unreached) {
            frame.speculative += 1;
            frame.arms += 1;
        }
        defer if (unreached) {
            frame.speculative -= 1;
            frame.arms -= 1;
        };
        slot.* = try frame.emitter.block(ex.scratch);
        frame.emitter.current = slot.index();
        // The second arm takes the first's shape.
        if (index == 1) frame.shape = values[0].dims;
        const reads = frame.reads.items.len;
        const groups = frame.groups.items.len;
        taken = try armElement(ex, frame, arm, row);
        value.* = taken.witness orelse taken.value;
        form.* = Executor.armOf(frame, value.*, reads, groups);
        if (index == 0) first = try frame.emitter.local(value.cells.len);
        for (value.cells[0..@min(value.cells.len, values[0].cells.len)], 0..) |cell, position| {
            try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(position))), .value = cell.register } });
        }
    }
    frame.emitter.current = parent;
    if (values[1].cells.len < values[0].cells.len) {
        const zero = try ex.constant(frame, 0);
        for (values[1].cells.len..values[0].cells.len) |position| try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(position))), .value = zero } });
    }
    try frame.emitter.emit(ex.scratch, .{ .branch = .{ .condition = condition orelse try ex.constant(frame, 0), .then = arms[0], .otherwise = arms[1] } });
    const result = try loadLocals(ex, frame, first, values[0].dims, values[0].cells.len);
    // A switch over arms of lengths known here is as long as its first arm already.
    if (forms[0] != .cells or forms[1] != .cells) try ex.addGroup(frame, first, result.cells.len, if (result.cells.len > 0) result.cells[0].register else null, forms, arms);
    if (condition == null and (taken.witness == null or taken.whole)) return .{ .value = taken.value, .witness = result, .whole = true };
    return oneCell(ex, frame, result);
}

/// The value `storeFolded` returns for an arm that is `whole`: constraint generation's cells, each reading
/// the cell of `witness` the reference's code copies, or, past them, what the addressed cell holds (a
/// variable's value, zero for a signal), so that its store leaves the cell. Cells of `witness` past the
/// value's are stored here, as the code copies them too.
fn wholeValue(ex: *Executor, frame: *Frame, target: Target, at: []const usize, value: Value, witness: Value, span: api.Span) api.Failure!Value {
    var copies: std.ArrayList(Copy) = .empty;
    _ = insertPlan(ex.scratch, target.dims(), at, value.dims, 0, &copies) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The caller's store reports it.
        error.OutOfBounds => return value,
    };
    const offset, const rest = execute.locate(target.dims(), at) orelse return value;
    const cells = try ex.scratch.dupe(Cell, value.cells);
    const fold = if (target == .variable) try foldFor(ex, frame) else null;
    for (copies.items) |copy| {
        const cell = &cells[copy.source];
        cell.register = if (copy.source < witness.cells.len) witness.cells[copy.source].register else switch (target) {
            .variable => |variable| try loadLocal(ex, frame, variable.first_local + @as(u32, @intCast(copy.target))),
            .signal, .input => try ex.constant(frame, 0),
        };
        // The variable's cell may hold another value than constraint generation's.
        if (fold) |state| {
            if (frame.runtime) cell.value = .non_quadratic else if (cell.value == .number) try state.registers.put(ex.scratch, cell.register, {});
        }
    }
    const row = try count(ex, rest, span);
    for (value.cells.len..@max(value.cells.len, @min(witness.cells.len, row))) |position| {
        try target.store(ex, frame, offset + position, witness.cells[position].register, span);
        if (target != .variable) continue;
        const variable = target.variable;
        if (variable.cells[offset + position] != .number) continue;
        if (frame.runtime) variable.cells[offset + position] = .non_quadratic else try fold.?.locals.put(ex.scratch, variable.first_local + @as(u32, @intCast(offset + position)), {});
    }
    return .{ .dims = value.dims, .cells = cells };
}

/// A variable store at known indexes (`perform_assign` with `is_strict` false). Inside an unknown block every
/// stored cell is `NonQuadratic`.
fn storeVariable(ex: *Executor, frame: *Frame, variable: *Variable, at: []const usize, value: Value, span: api.Span) api.Failure!void {
    var copies: std.ArrayList(Copy) = .empty;
    const fit = insertPlan(ex.transient(), variable.dims, at, value.dims, 0, &copies) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutOfBounds => return ex.fail(.out_of_bounds, span),
    };
    if (fit == .weak) try weakWarning(ex, frame, variable.dims, at, value.dims, span);
    const fold = foldOf(frame);
    for (copies.items) |copy| {
        const cell = value.cells[copy.source];
        variable.cells[copy.target] = if (frame.unknown) .non_quadratic else cell.value;
        const local = variable.first_local + @as(u32, @intCast(copy.target));
        if (fold) |state| {
            if (variable.cells[copy.target] == .number and state.registers.contains(cell.register))
                try state.locals.put(ex.scratch, local, {})
            else
                _ = state.locals.remove(local);
        }
        try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = cell.register } });
    }
}

/// A variable store through unknown indexes: every cell of the variable becomes `NonQuadratic`, whatever
/// the value's shape. The witness stores the value into the row its run-time indexes select, as a weak
/// store when the value is smaller than the row.
fn storeUnknown(ex: *Executor, frame: *Frame, variable: *Variable, items: []const Index, value: Value, span: api.Span) api.Failure!void {
    if (items.len > variable.dims.len) return ex.malformed(span);
    const rest = variable.dims[items.len..];
    var copies: std.ArrayList(Copy) = .empty;
    _ = insertPlan(ex.scratch, rest, &.{}, value.dims, 0, &copies) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Type checking rejects a value with more dimensions than the row (T2061).
        error.OutOfBounds => return ex.malformed(span),
    };
    const flat = try flatIndex(ex, frame, variable.dims, items, span);
    const stride = try count(ex, rest, span);
    var row: usize = 0;
    while (stride > 0 and row < variable.cells.len) : (row += stride) {
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, row, span));
        for (copies.items) |copy| {
            const local = variable.first_local + @as(u32, @intCast(row + copy.target));
            try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = value.cells[copy.source].register } });
        }
        close(frame, parent);
    }
    @memset(variable.cells, .non_quadratic);
}

/// Where `storeFolded` stores: a variable, or a signal by `<--` or `<==`.
const Target = union(enum) {
    variable: *Variable,
    signal: struct { signal: *execute.OwnSignal, origin: ir.Origin },
    /// A created component's input, `first` its first local.
    input: struct { cell: *execute.ComponentCell, name: api.NameId, first: u32, dims: []const usize, origin: ir.Origin },

    fn dims(self: Target) []const usize {
        return switch (self) {
            .variable => |variable| variable.dims,
            .signal => |target| target.signal.dims,
            .input => |target| target.dims,
        };
    }

    fn constrained(self: Target) bool {
        return switch (self) {
            .variable => false,
            .signal => |target| target.origin == .constrained,
            .input => |target| target.origin == .constrained,
        };
    }

    fn store(self: Target, ex: *Executor, frame: *Frame, cell: usize, value: ir.Register, span: api.Span) api.Failure!void {
        switch (self) {
            .variable => |variable| try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(variable.first_local + @as(u32, @intCast(cell))), .value = value } }),
            .signal => |target| try frame.emitter.emit(ex.scratch, .{ .store_signal = .{ .signal = .{ .offset = target.signal.first_key + @as(u32, @intCast(cell)) }, .value = value, .origin = target.origin, .span = span } }),
            // The cells stored need not be those constraint generation counts, so the run-time counter decides.
            .input => |target| try frame.emitter.emit(ex.scratch, .{ .store_signal = .{
                .signal = .{ .owner = .{ .component = @fromBackingInt(target.cell.slot) }, .offset = target.first + @as(u32, @intCast(cell)) },
                .value = value,
                .origin = target.origin,
                .trigger = .unknown,
                .span = span,
            } }),
        }
    }
};

/// Whether `id` is an inline switch stored whole into an array signal, whatever its arms' forms (`storeFolded`).
fn rowSwitch(ex: *Executor, dims: []const usize, id: api.NodeId) api.Failure!bool {
    return dims.len > 0 and (try ex.get(id)).data == .conditional;
}

/// Whether `id` has a form `storeFolded` may fold: an array-valued inline switch, a read that may leave
/// dimensions, or an inline array with such an element.
fn foldable(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    switch (item.data) {
        .conditional => |choice| return try arrayValued(ex, frame, choice.yes) or try arrayValued(ex, frame, choice.no),
        .index, .member => {
            const access = try accessOf(ex, id) orelse return false;
            const symbol = frame.find(access.name) orelse return false;
            return try leftDims(ex, frame, symbol, access) != null or try mixedAccess(ex, frame, id) != null;
        },
        .array_literal => |elements| {
            for (elements) |element_node| if (try foldable(ex, frame, element_node)) return true;
            return false;
        },
        else => return false,
    }
}

/// The reference folds an array-valued inline switch with an unknown condition, and a read through unknown
/// indexes that leaves dimensions, to one `NonQuadratic` cell. Stored into a variable at known indexes, that
/// cell lands first (a weak store) and the rest keep their values; stored into a signal, every addressed
/// cell counts as assigned (`perform_signal_assignment`). The witness stores the whole selected array. An
/// inline array with such an element stores through `storeRows`. Null when `value_node` is none of these
/// forms; its value when its condition and indexes are known.
fn storeFolded(ex: *Executor, frame: *Frame, target: Target, at: []const usize, value_node: api.NodeId, span: api.Span) api.Failure!?Value {
    const item = try ex.get(value_node);
    var copies: std.ArrayList(Copy) = .empty;
    switch (item.data) {
        .conditional => |choice| {
            // An array slot takes an array whatever the arms' forms (a call arm's shape shows only once it runs).
            const slot = execute.locate(target.dims(), at);
            const row = if (slot) |found| found[1].len > 0 else false;
            if (!row and !try arrayValued(ex, frame, choice.yes) and !try arrayValued(ex, frame, choice.no)) return null;
            const condition = try ex.single(try ex.eval(frame, choice.condition), item.span);
            // A known condition selects its arm, where an inline switch still moves into a variable of its own, as
            // in an arm of one with an unknown condition.
            const chosen: ?api.NodeId = if (condition.value == .number) if (field.language.truth(condition.value.number)) choice.yes else choice.no else null;
            if (chosen) |arm| if (!row or (try ex.get(arm)).data != .conditional) return try ex.eval(frame, arm);
            const unknown = chosen == null;
            const parent = frame.emitter.current;
            if (unknown) frame.speculative += 1;
            defer if (unknown) {
                frame.speculative -= 1;
            };
            if (unknown) frame.arms += 1;
            defer if (unknown) {
                frame.arms -= 1;
            };
            const shape = frame.shape;
            defer frame.shape = shape;
            frame.shape = if (slot) |found| found[1] else null;
            const fit = frame.fit;
            defer frame.fit = fit;
            frame.fit = true;
            var arms: [2]ir.BlockId = undefined;
            const both = [_]api.NodeId{ choice.yes, choice.no };
            for (if (chosen) |*arm| arm[0..1] else &both, arms[0..if (unknown) 2 else 1]) |arm, *block| {
                if (unknown) {
                    block.* = try frame.emitter.block(ex.scratch);
                    frame.emitter.current = block.index();
                }
                const mixed = try mixedAccess(ex, frame, arm);
                const groups = frame.groups.items.len;
                const selected: Element = if (mixed) |found| .{ .value = try storeMixed(ex, frame, target, at, found, span) orelse continue } else try armElement(ex, frame, arm, row);
                const value = selected.witness orelse if (unknown) selected.value else return selected.value;
                if (row) Executor.storedGroup(frame, value, groups, try count(ex, slot.?[1], span));
                if (!unknown and selected.whole) return try wholeValue(ex, frame, target, at, selected.value, value, span);
                copies.clearRetainingCapacity();
                _ = insertPlan(ex.scratch, target.dims(), at, value.dims, 0, &copies) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.OutOfBounds => return ex.fail(.out_of_bounds, span),
                };
                for (copies.items) |copy| try target.store(ex, frame, copy.target, value.cells[copy.source].register, span);
            }
            frame.emitter.current = parent;
            if (unknown) try frame.emitter.emit(ex.scratch, .{ .branch = .{ .condition = condition.register, .then = arms[0], .otherwise = arms[1] } });
        },
        .name, .index, .member => {
            const access = try accessOf(ex, value_node) orelse return null;
            const symbol = frame.find(access.name) orelse return null;
            if (try mixedAccess(ex, frame, value_node)) |mixed| {
                if (try storeMixed(ex, frame, target, at, mixed, item.span)) |value| return value;
            } else {
                const read_value = try partial(ex, frame, value_node, symbol, access, item.span) orelse return null;
                const witness = read_value.witness orelse return read_value.value;
                _ = insertPlan(ex.scratch, target.dims(), at, witness.dims, 0, &copies) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.OutOfBounds => return ex.fail(.out_of_bounds, span),
                };
                for (copies.items) |copy| try target.store(ex, frame, copy.target, witness.cells[copy.source].register, span);
            }
        },
        .array_literal => |elements| {
            const literal = try arrayLiteral(ex, frame, elements, item.span);
            if (!literal.folded) return literal.value;
            try storeRows(ex, frame, target, at, literal, span);
            return .{ .dims = &.{}, .cells = &.{} };
        },
        else => return null,
    }
    const offset, const rest = execute.locate(target.dims(), at) orelse return ex.fail(.out_of_bounds, span);
    switch (target) {
        .variable => |variable| {
            variable.cells[offset] = .non_quadratic;
            const fold = try foldFor(ex, frame);
            for (offset + 1..offset + try count(ex, rest, span)) |cell| {
                if (variable.cells[cell] != .number) continue;
                if (frame.runtime) variable.cells[cell] = .non_quadratic else try fold.locals.put(ex.scratch, variable.first_local + @as(u32, @intCast(cell)), {});
            }
        },
        .signal => |store| {
            try ex.markAssigned(store.signal.states[offset .. offset + try count(ex, rest, span)], try ex.currentState(frame, span), span);
            if (store.origin == .constrained) return ex.fail(if (frame.unknown) .constraint_in_unknown else .non_quadratic, span);
        },
        // Every addressed cell counts as assigned, but the input's count of cells left drops by the value's
        // one cell (`update_unassigned_inputs`), so a longer input stays missing.
        .input => |store| {
            const first = store.first + offset;
            const cells = try count(ex, rest, span);
            try ex.markAssigned(store.cell.inputs[first .. first + cells], try ex.currentState(frame, span), span);
            store.cell.remaining -|= 1;
            if (cells > 1 and store.cell.short == null) store.cell.short = store.name;
            if (store.origin == .constrained) return ex.fail(if (frame.unknown) .constraint_in_unknown else .non_quadratic, span);
        },
    }
    return .{ .dims = &.{}, .cells = &.{} };
}

/// A store of an inline array with a folded element at known indexes `at`. Constraint generation stores its
/// value as any other (`insert_values`, strict for a signal). The reference's sugar removal turns the witness
/// into one store per element, `target[at][k] = element`, of as many cells as both the element and the row
/// have; one past the target's last cell writes past the array in the reference, and is left out.
fn storeRows(ex: *Executor, frame: *Frame, target: Target, at: []const usize, literal: Literal, span: api.Span) api.Failure!void {
    const value = literal.value;
    const dims = target.dims();
    switch (target) {
        .variable => |variable| {
            var copies: std.ArrayList(Copy) = .empty;
            const fit = insertPlan(ex.scratch, dims, at, value.dims, 0, &copies) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.OutOfBounds => return ex.fail(.out_of_bounds, span),
            };
            if (fit == .weak) try weakWarning(ex, frame, dims, at, value.dims, span);
            for (copies.items) |copy| variable.cells[copy.target] = if (frame.unknown) .non_quadratic else value.cells[copy.source].value;
        },
        .signal => |store| {
            _ = try ex.checkDims(dims, at, value.dims, span);
            const offset, _ = execute.locate(dims, at).?;
            try ex.markAssigned(store.signal.states[offset .. offset + value.cells.len], try ex.currentState(frame, span), span);
        },
        .input => |store| {
            _ = try ex.checkDims(dims, at, value.dims, span);
            const offset, _ = execute.locate(dims, at).?;
            try ex.markAssigned(store.cell.inputs[store.first + offset ..][0..value.cells.len], try ex.currentState(frame, span), span);
            store.cell.remaining -|= value.cells.len;
        },
    }
    if (at.len >= dims.len) return ex.fail(.out_of_bounds, span);
    const start, _ = execute.locate(dims, at) orelse return ex.fail(.out_of_bounds, span);
    const width = try count(ex, dims[at.len + 1 ..], span);
    const total = try count(ex, dims, span);
    const fold = try foldFor(ex, frame);
    for (literal.rows, 0..) |row, index| {
        const source = row.witness orelse row.value;
        for (source.cells[0..@min(width, source.cells.len)], 0..) |cell, position| {
            const target_cell = start + index * width + position;
            if (target_cell >= total) break;
            try target.store(ex, frame, target_cell, cell.register, span);
            if (target == .variable) {
                const variable = target.variable;
                const local = variable.first_local + @as(u32, @intCast(target_cell));
                if (variable.cells[target_cell] == .number and frame.runtime) variable.cells[target_cell] = .non_quadratic;
                if (variable.cells[target_cell] == .number) try fold.locals.put(ex.scratch, local, {}) else _ = fold.locals.remove(local);
            }
        }
    }
    if (target.constrained()) return ex.fail(if (frame.unknown) .constraint_in_unknown else .non_quadratic, span);
}

/// A variable store of `value_node` at known indexes `at`, through `storeFolded` when it applies.
fn storeNode(ex: *Executor, frame: *Frame, variable: *Variable, at: []const usize, value_node: api.NodeId, span: api.Span) api.Failure!void {
    const value = try storeFolded(ex, frame, .{ .variable = variable }, at, value_node, span) orelse try ex.eval(frame, value_node);
    // A folded store has already happened and returns no cells.
    if (value.cells.len == 0) return;
    return storeVariable(ex, frame, variable, at, value, span);
}

/// An inline switch stored through unknown indexes `items` into a row of `target`'s: the reference's code is
/// `if (c) target[i] = yes; else target[i] = no;` as at known indexes, so it runs as `storeFolded` on a
/// variable holding the row `items` select at run time (zero for a signal, whose cells left are unset), whose
/// cells are then stored to that row. Constraint generation stores its one `NonQuadratic` cell through the
/// unknown indexes. The value constraint generation checks, when the switch is not folded.
fn storeSwitchUnknown(ex: *Executor, frame: *Frame, target: Target, items: []const Index, value_node: api.NodeId, span: api.Span) api.Failure!?Value {
    const dims = target.dims();
    if (items.len > dims.len) return ex.malformed(span);
    const rest = dims[items.len..];
    const stride = try count(ex, rest, span);
    const flat = try flatIndex(ex, frame, dims, items, span);
    const first = try zeroLocals(ex, frame, stride);
    if (target == .variable) {
        var row: usize = 0;
        while (stride > 0 and row < target.variable.cells.len) : (row += stride) {
            const parent = try open(ex, frame, try selects(ex, frame, flat, 0, row, span));
            for (0..stride) |cell| {
                const out = try loadLocal(ex, frame, target.variable.first_local + @as(u32, @intCast(row + cell)));
                try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(cell))), .value = out } });
            }
            close(frame, parent);
        }
    }
    const cells = try ex.scratch.alloc(Expression, stride);
    @memset(cells, .non_quadratic);
    var row_variable: Variable = .{ .dims = rest, .cells = cells, .first_local = first };
    const stored = try storeFolded(ex, frame, .{ .variable = &row_variable }, &.{}, value_node, span) orelse try ex.eval(frame, value_node);
    // A folded store has already happened and returns no cells.
    var copies: std.ArrayList(Copy) = .empty;
    if (stored.cells.len > 0) _ = insertPlan(ex.scratch, rest, &.{}, stored.dims, 0, &copies) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Type checking rejects a value with more dimensions than the row (T2061).
        error.OutOfBounds => return ex.malformed(span),
    };
    for (copies.items) |copy| try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(copy.target))), .value = stored.cells[copy.source].register } });
    const row_value = try loadLocals(ex, frame, first, rest, stride);
    var at: usize = 0;
    const total = try count(ex, dims, span);
    while (stride > 0 and at < total) : (at += stride) {
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, at, span));
        for (row_value.cells, 0..) |cell, position| try target.store(ex, frame, at + position, cell.register, span);
        close(frame, parent);
    }
    if (target == .variable) @memset(target.variable.cells, .non_quadratic);
    return if (stored.cells.len > 0) stored else null;
}

fn assignVariable(ex: *Executor, frame: *Frame, variable: *Variable, access: Access, value_node: api.NodeId, span: api.Span) api.Failure!void {
    const items = try indexes(ex, frame, access.before, span);
    if (try numbers(ex, items)) |at| return storeNode(ex, frame, variable, at, value_node, span);
    if (items.len <= variable.dims.len and try rowSwitch(ex, variable.dims[items.len..], value_node)) {
        _ = try storeSwitchUnknown(ex, frame, .{ .variable = variable }, items, value_node, span);
        return;
    }
    const value = try element(ex, frame, value_node);
    return storeUnknown(ex, frame, variable, items, value.witness orelse value.value, span);
}

// ------------------------------------------------------------------ declarations

/// Array lengths: every one known (`valid_array_declaration`), then each a host integer (`ArraySizeTooBig`).
fn dimensions(ex: *Executor, frame: *Frame, nodes: []const api.NodeId, span: api.Span) api.Failure![]const usize {
    const values = try ex.scratch.alloc(Expression, nodes.len);
    for (nodes, values) |id, *slot| slot.* = (try ex.single(try ex.eval(frame, id), span)).value;
    for (values) |value| if (value != .number) return ex.fail(.unknown_dimension, span);
    const dims = try ex.scratch.alloc(usize, nodes.len);
    for (values, dims) |value, *slot| {
        slot.* = std.math.cast(usize, value.number) orelse return ex.fail(.array_size_too_big, span);
    }
    _ = try count(ex, dims, span);
    return dims;
}

/// `execute_declaration`: array variables start as zeros (`split_declaration_into_single_nodes`) before
/// their initializer, unless `--no_init`; signals and components as in the core.
fn declare(ex: *Executor, frame: *Frame, declaration: Declaration, span: api.Span) api.Failure!void {
    const name = try ex.canon(declaration.name, span);
    const dims = try dimensions(ex, frame, declaration.dimensions, span);
    try ex.recordLengths(frame, declaration, dims, span);
    const cells = try count(ex, dims, span);
    switch (declaration.kind) {
        .variable => {
            const variable = try ex.scratch.create(Variable);
            const values = try ex.scratch.alloc(Expression, cells);
            @memset(values, .non_quadratic);
            variable.* = .{ .dims = dims, .cells = values, .first_local = try frame.emitter.local(cells) };
            try frame.declare(ex.scratch, .{ .name = name, .data = .{ .variable = variable } });
            const zeros = try ex.scratch.alloc(Cell, cells);
            // Under `--no_init` the cells stay `NonQuadratic`; the witness reads zero.
            const zero: Expression = if (declaration.zeroed) .{ .number = 0 } else .non_quadratic;
            if (cells > 0) @memset(zeros, .{ .value = zero, .register = try ex.constant(frame, 0) });
            try storeVariable(ex, frame, variable, &.{}, .{ .dims = dims, .cells = zeros }, span);
            if (declaration.initializer) |initializer| try storeNode(ex, frame, variable, &.{}, initializer, span);
        },
        .signal_input, .signal_output, .signal_internal => {
            if (frame.unknown) return ex.fail(.declaration_in_unknown, span);
            const kind: ir.SignalKind = switch (declaration.kind) {
                .signal_input => .input,
                .signal_output => .output,
                else => .intermediate,
            };
            const states = try ex.scratch.alloc(Assignment, cells);
            @memset(states, if (kind == .input) Assignment{ .assigned = null } else .none);
            const index: u32 = @intCast(frame.signals.items.len);
            try frame.signals.append(ex.scratch, .{ .name = name, .kind = kind, .dims = dims, .first_key = try frame.key(cells), .states = states });
            try frame.declare(ex.scratch, .{ .name = name, .data = .{ .signal = index } });
        },
        .component => {
            if (frame.unknown) return ex.fail(.declaration_in_unknown, span);
            const component = try ex.scratch.create(Component);
            const values = try ex.scratch.alloc(execute.ComponentCell, cells);
            @memset(values, .{});
            component.* = .{ .name = name, .dims = dims, .cells = values };
            try frame.components.append(ex.scratch, component);
            try frame.declare(ex.scratch, .{ .name = name, .data = .{ .component = component } });
            if (declaration.initializer) |initializer| {
                if (try arrayCall(ex, frame, initializer))
                    try createComponent(ex, frame, component, &.{}, initializer, span)
                else
                    try ex.createComponent(frame, component, &.{}, initializer, span);
            }
        },
    }
}

// ------------------------------------------------------------------ signal stores

/// `perform_assign` on an own signal with indexes. Known indexes behave as the core; an unknown one makes the
/// whole signal the target (`perform_signal_assignment` with no access), checked strictly against the
/// value's dimensions, and the witness stores each value cell where the run-time index selects.
fn assignSignal(ex: *Executor, frame: *Frame, signal_index: u32, access: Access, value_node: api.NodeId, origin: ir.Origin, span: api.Span) api.Failure!void {
    const items = try indexes(ex, frame, access.before, span);
    const known_at = try numbers(ex, items);
    const signal = &frame.signals.items[signal_index];
    const folded = if (known_at) |at| blk: {
        if (signal.kind == .input) return ex.fail(.assignment_input, span);
        break :blk try storeFolded(ex, frame, .{ .signal = .{ .signal = signal, .origin = origin } }, at, value_node, span);
    } else null;
    if (known_at == null and signal.kind != .input and items.len <= signal.dims.len and try rowSwitch(ex, signal.dims[items.len..], value_node)) {
        const switched = try storeSwitchUnknown(ex, frame, .{ .signal = .{ .signal = signal, .origin = origin } }, items, value_node, span);
        const state = try ex.currentState(frame, span);
        if (switched) |value| {
            if (value.dims.len > signal.dims.len) return ex.fail(.out_of_bounds, span);
            for (value.dims, signal.dims[0..value.dims.len]) |given, length| if (given != length) return ex.failDetail(.mismatched_dimensions, span, .{ .lengths = .{ length, given } });
        }
        try ex.markAssigned(signal.states, state, span);
        if (origin == .constrained) return ex.unsupported(span, "constraints through unknown indexes are not supported");
        return;
    }
    // Through unknown indexes a folded value is checked as its one cell and stored whole.
    const unknown_value: ?Element = if (known_at == null) try element(ex, frame, value_node) else null;
    const value = folded orelse if (unknown_value) |result| result.value else try ex.eval(frame, value_node);
    // A folded store has already happened and returns no cells.
    if (folded != null and value.cells.len == 0) return;
    const state = try ex.currentState(frame, span);
    if (signal.kind == .input) return ex.fail(.assignment_input, span);
    if (known_at) |before| {
        _ = try ex.checkDims(signal.dims, before, value.dims, span);
        const offset, _ = execute.locate(signal.dims, before).?;
        try ex.markAssigned(signal.states[offset .. offset + value.cells.len], state, span);
        const keys = try ex.scratch.alloc(u32, value.cells.len);
        for (keys, value.cells, 0..) |*slot, cell, position| {
            slot.* = signal.first_key + @as(u32, @intCast(offset + position));
            try frame.emitter.emit(ex.scratch, .{ .store_signal = .{ .signal = .{ .offset = slot.* }, .value = cell.register, .origin = origin, .span = span } });
        }
        if (origin != .constrained) return;
        if (frame.unknown) return ex.fail(.constraint_in_unknown, span);
        for (value.cells, keys) |cell, key| {
            if (cell.value == .non_quadratic) return ex.fail(.non_quadratic, span);
            const difference = algebra.expression.sub(ex.scratch, .{ .signal = @fromBackingInt(key) }, cell.value) catch |err| return ex.arithmetic(err, span);
            try ex.addRow(frame, difference, span);
        }
        return;
    }
    if (items.len > signal.dims.len) return ex.malformed(span);
    if (value.dims.len > signal.dims.len) return ex.fail(.out_of_bounds, span);
    for (value.dims, signal.dims[0..value.dims.len]) |given, length| if (given != length) return ex.failDetail(.mismatched_dimensions, span, .{ .lengths = .{ length, given } });
    try ex.markAssigned(signal.states, state, span);
    // Type checking rejects constraints through unknown indexes (T20462).
    if (origin == .constrained) return ex.unsupported(span, "constraints through unknown indexes are not supported");
    const rest = signal.dims[items.len..];
    // A shorter row keeps the cells it has (`perform_signal_assignment` checks the whole signal).
    const stored = unknown_value.?.witness orelse value;
    var copies: std.ArrayList(Copy) = .empty;
    _ = insertPlan(ex.scratch, rest, &.{}, stored.dims, 0, &copies) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutOfBounds => return ex.malformed(span),
    };
    const flat = try flatIndex(ex, frame, signal.dims, items, span);
    const stride = try count(ex, rest, span);
    var row: usize = 0;
    while (stride > 0 and row < signal.states.len) : (row += stride) {
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, row, span));
        for (copies.items) |copy| try frame.emitter.emit(ex.scratch, .{ .store_signal = .{ .signal = .{ .offset = signal.first_key + @as(u32, @intCast(row + copy.target)) }, .value = stored.cells[copy.source].register, .origin = origin, .span = span } });
        close(frame, parent);
    }
}

/// Whether every created cell of `component` declares `member` as a plain input signal.
fn plainInput(ex: *Executor, component: *Component, member: api.NameId) error{OutOfMemory}!bool {
    const facts = try ex.memberFacts(component, member);
    return facts.declared and !facts.missing and facts.inputs;
}

/// `perform_assign` on a component's input at known indexes of a value `storeFolded` may fold, which the
/// reference counts as one cell assigned (`d.in <-- c[k].q`). Any other store is the core's.
fn assignInput(ex: *Executor, frame: *Frame, target: api.NodeId, value_node: api.NodeId, origin: ir.Origin, span: api.Span) api.Failure!void {
    const access = try ex.path(target);
    const symbol = frame.find(access.name) orelse return ex.malformed(span);
    const before = try ex.requireKnown(try ex.indexes(frame, access.before, span), span);
    const after = try ex.requireKnown(try ex.indexes(frame, access.after, span), span);
    const cell = try ex.componentCell(symbol.data.component, before, span);
    const declared = if (cell.node) |child| ex.nodes.items[child].find(access.member.?) else null;
    const value = if (declared) |input| try storeFolded(ex, frame, .{ .input = .{ .cell = cell, .name = input.name, .first = input.first, .dims = input.dims, .origin = origin } }, after, value_node, span) orelse
        try ex.eval(frame, value_node) else try ex.eval(frame, value_node);
    // A folded store has already happened and returns no cells.
    if (declared != null and value.cells.len == 0) return;
    return ex.assignValue(frame, access, symbol, before, after, value, origin, span);
}

// ------------------------------------------------------------------ reads

/// `execute_variable`, `execute_signal` and `execute_component` for an indexed access. Known indexes read as
/// the core does; an unknown index reads a single `NonQuadratic` without any check, its witness value
/// selected at run time.
fn read(ex: *Executor, frame: *Frame, id: api.NodeId, access: Access, span: api.Span) api.Failure!?Value {
    const symbol = frame.find(access.name) orelse return ex.malformed(span);
    if (symbol.data != .component and access.member != null) return null;
    if (symbol.data == .signal and frame.signals.items[symbol.data.signal].layout != null) return null;
    const items = if (symbol.data == .component) &.{} else try indexes(ex, frame, access.before, span);
    return readWith(ex, frame, id, symbol, access, items, span);
}

/// `read` of expression `id` with the indexes before any member already evaluated (none for a component).
/// A stale cell (`Fold`) is read from its local, and a scalar read records what it computed.
fn readWith(ex: *Executor, frame: *Frame, id: api.NodeId, symbol: *execute.Symbol, access: Access, items: []const Index, span: api.Span) api.Failure!?Value {
    switch (symbol.data) {
        .variable => |variable| {
            if (access.member != null) return null;
            const fold = foldOf(frame);
            const at = (try numbers(ex, items)) orelse {
                if (items.len < variable.dims.len) {
                    const rows = try oneCell(ex, frame, try selectRows(ex, frame, .{ .local = variable.first_local }, variable.dims, items, span));
                    if (fold) |state| try state.recordOne(ex, frame, id, .non_quadratic, null);
                    return if (frame.whole == id) rows.witness.? else rows.value;
                }
                const flat = try flatIndex(ex, frame, variable.dims, items, span);
                const out = try selectLocal(ex, frame, flat, variable.first_local, variable.cells.len, span);
                if (fold) |state| try state.recordOne(ex, frame, id, .non_quadratic, null);
                return try ex.scalar(.non_quadratic, out);
            };
            const offset, const rest = execute.locate(variable.dims, at) orelse return ex.fail(.out_of_bounds, span);
            const cells = try ex.transient().alloc(Cell, try count(ex, rest, span));
            for (cells, 0..) |*cell, index| {
                const value = variable.cells[offset + index];
                const local = variable.first_local + @as(u32, @intCast(offset + index));
                const stale = value == .number and fold != null and fold.?.locals.contains(local);
                cell.* = .{ .value = value, .register = if (value == .number and !stale) try ex.constant(frame, value.number) else blk: {
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(ex.scratch, .{ .load_local = .{ .result = out, .local = @fromBackingInt(local) } });
                    break :blk out;
                } };
                // Only a scalar read may be replaced by its value.
                if (fold) |state| {
                    if (rest.len == 0) {
                        try state.recordOne(ex, frame, id, value, if (stale) cell.register else null);
                    } else if (stale) try state.registers.put(ex.scratch, cell.register, {});
                }
            }
            return .{ .dims = rest, .cells = cells };
        },
        .signal => |index| {
            const signal = frame.signals.items[index];
            if (access.member != null or signal.layout != null) return null;
            const at = (try numbers(ex, items)) orelse {
                if (items.len < signal.dims.len) {
                    const rows = try oneCell(ex, frame, try selectRows(ex, frame, .{ .signal = signal.first_key }, signal.dims, items, span));
                    return if (frame.whole == id) rows.witness.? else rows.value;
                }
                const flat = try flatIndex(ex, frame, signal.dims, items, span);
                const local = try zeroLocal(ex, frame);
                for (0..signal.states.len) |cell| {
                    const parent = try open(ex, frame, try selects(ex, frame, flat, 0, cell, span));
                    const out = try frame.emitter.register();
                    try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .offset = signal.first_key + @as(u32, @intCast(cell)) }, .span = span } });
                    try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = out } });
                    close(frame, parent);
                }
                return try ex.scalar(.non_quadratic, try loadLocal(ex, frame, local));
            };
            const offset, const rest = execute.locate(signal.dims, at) orelse return ex.fail(.out_of_bounds, span);
            const cells = try ex.transient().alloc(Cell, try count(ex, rest, span));
            for (cells, 0..) |*cell, position| {
                if (signal.states[offset + position] == .none and frame.speculative == 0) return ex.fail(.uninitialized_signal, span);
                const key = signal.first_key + @as(u32, @intCast(offset + position));
                const out = try frame.emitter.register();
                try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .offset = key }, .span = span } });
                cell.* = .{ .value = .{ .signal = @fromBackingInt(key) }, .register = out };
            }
            return .{ .dims = rest, .cells = cells };
        },
        .component => |component| {
            const member = access.member orelse return null;
            const before = try indexes(ex, frame, access.before, span);
            const after = try indexes(ex, frame, access.after, span);
            if (frame.whole == id and (try numbers(ex, before) == null or try numbers(ex, after) == null)) return try readUnknownComponent(ex, frame, component, member, before, after, true, span);
            return try readComponent(ex, frame, component, member, before, after, span);
        },
    }
}

/// A component signal read with its indexes evaluated.
fn readComponent(ex: *Executor, frame: *Frame, component: *Component, member: api.NameId, before: []const Index, after: []const Index, span: api.Span) api.Failure!Value {
    const at = try numbers(ex, before);
    const tail = try numbers(ex, after);
    if (at == null or tail == null) return try readUnknownComponent(ex, frame, component, member, before, after, false, span);
    const cell = try ex.componentCell(component, at.?, span);
    const child_index = cell.node orelse {
        if (frame.speculative == 0) return ex.fail(.uninitialized_component, span);
        return ex.laterRead(frame, component, cell, member, tail.?, span);
    };
    const child = ex.nodes.items[child_index];
    const declared = child.find(member) orelse return ex.malformed(span);
    if (declared.kind == .intermediate) return ex.malformed(span);
    if (declared.kind == .output and cell.remaining != 0 and frame.speculative == 0) return ex.failDetail(.missing_inputs, span, .{ .name = ex.missingInput(child, cell.*) });
    const offset, const rest = execute.locate(declared.dims, tail.?) orelse return ex.fail(.out_of_bounds, span);
    const cells = try ex.transient().alloc(Cell, try count(ex, rest, span));
    for (cells, 0..) |*item, position| {
        const local = declared.first + @as(u32, @intCast(offset + position));
        if (cell.inputs[local] == .none and frame.speculative == 0) return ex.fail(.uninitialized_signal, span);
        const key = try Executor.componentKey(frame, cell, local);
        const out = try frame.emitter.register();
        try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = local }, .span = span } });
        item.* = .{ .value = .{ .signal = @fromBackingInt(key) }, .register = out };
    }
    return .{ .dims = rest, .cells = cells };
}

/// A body local set to zero, so that a value selected under unknown branches is always defined.
fn zeroLocal(ex: *Executor, frame: *Frame) api.Failure!u32 {
    const local = try frame.emitter.local(1);
    try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = try ex.constant(frame, 0) } });
    return local;
}

fn loadLocal(ex: *Executor, frame: *Frame, local: u32) api.Failure!ir.Register {
    const out = try frame.emitter.register();
    try frame.emitter.emit(ex.scratch, .{ .load_local = .{ .result = out, .local = @fromBackingInt(local) } });
    return out;
}

/// The variable cell `flat` selects, through a zeroed local.
fn selectLocal(ex: *Executor, frame: *Frame, flat: ir.Register, first: u32, cells: usize, span: api.Span) api.Failure!ir.Register {
    const local = try zeroLocal(ex, frame);
    for (0..cells) |cell| {
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, cell, span));
        const value = try loadLocal(ex, frame, first + @as(u32, @intCast(cell)));
        try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = value } });
        close(frame, parent);
    }
    return loadLocal(ex, frame, local);
}

/// A component signal read through an unknown index: `NonQuadratic` with no check. The witness reads the
/// selected signal of each created component cell the run-time indexes may select; with `whole`, a read
/// leaving dimensions gives the array it selects (`Frame.whole`).
fn readUnknownComponent(ex: *Executor, frame: *Frame, component: *Component, member: api.NameId, before: []const Index, after: []const Index, whole: bool, span: api.Span) api.Failure!Value {
    if (before.len != component.dims.len) return ex.malformed(span);
    const flat = try flatIndex(ex, frame, component.dims, before, span);
    const local = try zeroLocal(ex, frame);
    for (component.cells, 0..) |*cell, position| {
        const child_index = cell.node orelse continue;
        const declared = ex.nodes.items[child_index].find(member) orelse return ex.malformed(span);
        if (declared.kind == .intermediate) return ex.malformed(span);
        if (after.len != declared.dims.len) {
            const rows = try oneCell(ex, frame, try componentRows(ex, frame, component, member, before, after, whole, span));
            return if (whole) rows.witness.? else rows.value;
        }
        const parent = try open(ex, frame, try selects(ex, frame, flat, 0, position, span));
        const inner = try flatIndex(ex, frame, declared.dims, after, span);
        var cells: usize = 1;
        for (declared.dims) |length| cells *= length;
        for (0..cells) |offset| {
            const branch = try open(ex, frame, try selects(ex, frame, inner, 0, offset, span));
            const out = try frame.emitter.register();
            try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = declared.first + @as(u32, @intCast(offset)) }, .span = span } });
            try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(local), .value = out } });
            close(frame, branch);
        }
        close(frame, parent);
    }
    return ex.scalar(.non_quadratic, try loadLocal(ex, frame, local));
}

// ------------------------------------------------------------------ array template arguments

/// Whether a call argument is an array by its form: an inline array, a variable access with dimensions left,
/// or an inline switch with a branch that is. Other arguments go through the core.
fn arrayValued(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    return switch (item.data) {
        .array_literal => true,
        .conditional => |choice| try arrayValued(ex, frame, choice.yes) or try arrayValued(ex, frame, choice.no),
        .name, .index => {
            const access = try accessOf(ex, id) orelse return false;
            const symbol = frame.find(access.name) orelse return false;
            return symbol.data == .variable and access.member == null and access.before.len < symbol.data.variable.dims.len;
        },
        else => false,
    };
}

/// Whether `id` is a template call with an argument that is or may be an array: an array by its form, or a
/// function call, whose result shape is only known once it runs.
fn arrayCall(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    if (item.data != .call) return false;
    const target = try ex.get(item.data.call.callee);
    if (target.data != .name or ex.templateNamed(try ex.canon(target.data.name, target.span)) == null) return false;
    for (item.data.call.arguments) |argument| {
        if (try arrayValued(ex, frame, argument)) return true;
        const call = try ex.get(argument);
        if (call.data != .call) continue;
        const callee = try ex.get(call.data.call.callee);
        if (callee.data == .name and ex.templateNamed(try ex.canon(callee.data.name, callee.span)) == null) return true;
    }
    return false;
}

/// Parameter values with their shapes, encoded as the instance key in `Node.params`: per parameter its
/// dimension count, lengths and cells. Every parameter takes at least two entries, so no key collides with
/// the core's one entry per scalar parameter.
fn instanceKey(ex: *Executor, values: []const Value) api.Failure![]const u256 {
    var key: std.ArrayList(u256) = .empty;
    for (values) |value| {
        try key.append(ex.scratch, value.dims.len);
        for (value.dims) |length| try key.append(ex.scratch, length);
        for (value.cells) |cell| try key.append(ex.scratch, cell.value.number);
    }
    return key.items;
}

/// `c = T(args)` with array arguments: `createComponent` of the core, executing the instance itself.
fn createComponent(ex: *Executor, frame: *Frame, component: *Component, at: []const usize, value_node: api.NodeId, span: api.Span) api.Failure!void {
    const call_node = try ex.get(value_node);
    const call = call_node.data.call;
    const target = try ex.get(call.callee);
    const template = ex.templateNamed(try ex.canon(target.data.name, target.span)).?;
    if (call.arguments.len != ex.templates.items[template].parameters.len) return ex.malformed(call_node.span);
    const values = try ex.scratch.alloc(Value, call.arguments.len);
    for (call.arguments, values) |argument, *value| {
        value.* = try ex.eval(frame, argument);
        for (value.cells) |cell| if (cell.value != .number) return ex.fail(.unknown_template, call_node.span);
    }
    if (frame.unknown) return ex.unsupported(span, "components created under unknown conditions are not supported");
    if (at.len != component.dims.len) return ex.unsupported(span, "partial component array assignments are not supported");
    try ex.reserveAnonymous(component, at);
    const offset, _ = execute.locate(component.dims, at) orelse return ex.fail(.out_of_bounds, span);
    const cell = &component.cells[offset];
    if (cell.node != null) return ex.fail(.component_assigned_twice, span);
    ex.lend(frame);
    const executed = executeInstance(ex, template, values, span);
    ex.reclaim(frame);
    const child_index = try executed;
    const child = ex.nodes.items[child_index];
    const inputs = try ex.scratch.alloc(Assignment, child.locals.len);
    for (inputs, child.locals) |*state, local| state.* = if (local.kind == .input) .none else .{ .assigned = null };
    const keys = try ex.scratch.alloc(u32, child.locals.len);
    @memset(keys, 0);
    const slot = frame.emitter.slots;
    frame.emitter.slots += 1;
    cell.* = .{ .node = child_index, .slot = slot, .span = span, .inputs = inputs, .keys = keys, .remaining = child.inputs };
    ex.created(component, child);
    try frame.slots.append(ex.scratch, @intCast(frame.links.items.len));
    try frame.links.append(ex.scratch, .{ .component = component, .name = ex.nameText(component.name), .indexes = try ex.scratch.dupe(usize, at), .cell = @intCast(offset) });
    try frame.emitter.emit(ex.scratch, .{ .create_component = .{ .slot = @fromBackingInt(slot), .span = span } });
}

/// `execute_template_call` with array parameters: an instance is reused when template and parameter slices
/// (shapes included) are equal.
fn executeInstance(ex: *Executor, template: u32, values: []const Value, span: api.Span) api.Failure!u32 {
    // Scalar arguments only (a function returned one): the core's instance, keyed as the core keys it.
    for (values) |value| {
        if (value.dims.len != 0) break;
    } else {
        const params = try ex.scratch.alloc(u256, values.len);
        for (values, params) |value, *param| param.* = value.cells[0].value.number;
        return ex.execute(template, params, &.{}, false, span);
    }
    const key = try instanceKey(ex, values);
    if (ex.instance(template, key)) |index| return index;
    try ex.enter(span);
    defer ex.leave();
    const definition = ex.templates.items[template];
    ex.pushTrace(definition.name);
    defer ex.trace_len -= 1;
    var frame: Frame = .{ .template = template, .params = key, .public = &.{}, .is_main = false };
    frame.emitter.deferring = ex.deferring;
    ex.adopt(&frame);
    defer ex.release(&frame);
    if (ex.observer()) |o| try o.begin(o.context, ex, &frame);
    _ = try frame.emitter.block(ex.scratch);
    try frame.marks.append(ex.scratch, 0);
    for (definition.parameters, values) |name, value| {
        const variable = try ex.scratch.create(Variable);
        const cells = try ex.scratch.alloc(Expression, value.cells.len);
        variable.* = .{ .dims = try ex.scratch.dupe(usize, value.dims), .cells = cells, .first_local = try frame.emitter.local(cells.len) };
        for (cells, value.cells, 0..) |*slot, cell, position| {
            slot.* = .{ .number = cell.value.number };
            const constant = try ex.constant(&frame, cell.value.number);
            try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(variable.first_local + @as(u32, @intCast(position))), .value = constant } });
        }
        try frame.declare(ex.scratch, .{ .name = try ex.canon(name, span), .data = .{ .variable = variable } });
    }
    const body = try ex.get(definition.body);
    if (body.data != .block) return ex.malformed(body.span);
    try ex.statements(&frame, body.data.block);
    try finish(null, ex, &frame);
    for (frame.components.items) |component| {
        for (component.cells) |cell| {
            if (cell.node != null and cell.remaining != 0) return ex.failDetail(.unassigned_component_inputs, cell.span, .{ .name = ex.nameText(component.name) });
        }
    }
    const index = try ex.finish(&frame);
    if (ex.observer()) |o| try o.finish(o.context, ex, &frame, index);
    return index;
}

fn expectPlan(dims: []const usize, access: []const usize, given: []const usize, fit: Fit, expected: []const [2]usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var copies: std.ArrayList(Copy) = .empty;
    try std.testing.expectEqual(fit, try insertPlan(arena.allocator(), dims, access, given, 0, &copies));
    try std.testing.expectEqual(expected.len, copies.items.len);
    for (expected, copies.items) |pair, copy| try std.testing.expectEqual(Copy{ .target = pair[0], .source = pair[1] }, copy);
}

test "insert plans follow MemorySlice::insert_values" {
    // Exact shapes copy in row-major order from the addressed cell.
    try expectPlan(&.{ 2, 3 }, &.{1}, &.{3}, .exact, &.{ .{ 3, 0 }, .{ 4, 1 }, .{ 5, 2 } });
    try expectPlan(&.{ 2, 3 }, &.{ 1, 2 }, &.{}, .exact, &.{.{ 5, 0 }});
    // Shorter and longer rows keep what fits.
    try expectPlan(&.{4}, &.{}, &.{2}, .weak, &.{ .{ 0, 0 }, .{ 1, 1 } });
    try expectPlan(&.{2}, &.{}, &.{3}, .weak, &.{ .{ 0, 0 }, .{ 1, 1 } });
    // Rows of a larger value whose inner length differs are inserted one by one.
    try expectPlan(&.{ 2, 3 }, &.{}, &.{ 2, 4 }, .weak, &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 }, .{ 3, 4 }, .{ 4, 5 }, .{ 5, 6 } });
    // Too many dimensions or an index past the end is out of bounds.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var copies: std.ArrayList(Copy) = .empty;
    try std.testing.expectError(error.OutOfBounds, insertPlan(arena.allocator(), &.{2}, &.{}, &.{ 2, 1 }, 0, &copies));
    try std.testing.expectError(error.OutOfBounds, insertPlan(arena.allocator(), &.{2}, &.{2}, &.{}, 0, &copies));
}
