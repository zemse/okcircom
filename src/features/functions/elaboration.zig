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
//! The reference stops a function at its first `return`, even one under an unknown condition. Witness
//! code still needs the rest of the body, so execution continues past such a return without changing
//! the result; a rejection raised only by that continuation reports `UnsupportedFeature` instead.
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
    /// The reference's result, once a `return` under an unknown condition ended the function there.
    settled: ?Value = null,
    /// Set while a statement after `settled` runs, so its rejections can be converted.
    guarding: bool = false,
    /// A statement handed back to the core once.
    bypass: ?api.NodeId = null,
    /// Values every `return` of the witness function yields, and their dimensions.
    results: ?usize = null,
    dims: []const usize = &.{},
    /// The reference ran a `log`, or an `assert` over an unknown value, in this body: it then keeps the call
    /// whatever it computed (`can_be_simplified`).
    direct: bool = false,
    /// The witness code logs or asserts, here or in a function it calls.
    effects: bool = false,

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
const State = struct { expansions: constants.Expansions = .empty, plans: hoist.Plans = .empty };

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
    if (call == null or call.?.bypass != id) {
        const moved = hoisted(executor, frame, id) catch |err| {
            if (call) |current| if (current.settled != null) return continued(executor, err, item.span);
            return err;
        };
        if (moved) return true;
    }
    if (call) |current| {
        if (current.bypass == id) {
            current.bypass = null;
            return false;
        }
        if (current.settled != null and !current.guarding) {
            current.guarding = true;
            defer current.guarding = false;
            _ = dispatch(executor, frame, call, id, item, true) catch |err| return continued(executor, err, item.span);
            return true;
        }
    }
    return dispatch(executor, frame, call, id, item, false);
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
    const Entry = struct { call: api.NodeId, value: Value, hits: u32 = 0, looped: bool = false };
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
            try moved.entries.append(executor.scratch, .{ .call = item.call, .value = try dropped(executor, frame, moved, item), .hits = 1, .looped = looped });
            continue;
        }
        if (run == .speculative) frame.speculative += 1;
        defer if (run == .speculative) {
            frame.speculative -= 1;
        };
        const previous = moved.running;
        moved.running = item.call;
        defer moved.running = previous;
        const value = try executor.eval(frame, item.call);
        try moved.entries.append(executor.scratch, .{ .call = item.call, .value = value, .looped = looped });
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

fn decide(executor: *Executor, frame: *Frame, guards: []const hoist.Guard, in_function: bool) api.Failure!Run {
    var run: Run = .normal;
    for (guards) |guard| {
        // A condition calling a function is left unevaluated here.
        if (try callsIn(executor, guard.condition)) {
            if (!in_function) return .skip;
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
fn dropped(executor: *Executor, frame: *Frame, moved: *Moved, item: hoist.Item) api.Failure!Value {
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
    const arguments = try scratch.alloc(Value, node.data.call.arguments.len);
    const value = for (node.data.call.arguments, arguments) |argument, *slot| {
        slot.* = executor.eval(frame, argument) catch |err| break err;
    } else callOver(executor, frame, item.call, function, arguments, node.span);
    moved.running = previous;
    frame.speculative -= 1;
    emitter.current = parent;
    const result = try value;
    const first = try emitter.local(result.cells.len);
    const zero = try executor.constant(frame, 0);
    for (0..result.cells.len) |index| try emitter.emit(scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(index))), .value = zero } });
    emitter.current = block.index();
    for (result.cells, 0..) |cell, index| try emitter.emit(scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(index))), .value = cell.register } });
    emitter.current = parent;
    try emitter.emit(scratch, .{ .branch = .{ .condition = try executor.constant(frame, 1), .then = block } });
    const cells = try scratch.alloc(execute.Cell, result.cells.len);
    for (cells, result.cells, 0..) |*cell, source, index| {
        const out = try emitter.register();
        try emitter.emit(scratch, .{ .load_local = .{ .result = out, .local = @fromBackingInt(first + @as(u32, @intCast(index))) } });
        cell.* = .{ .value = source.value, .register = out };
    }
    const known = try scratch.alloc(?u256, arguments.len);
    for (known, arguments) |*slot, argument| slot.* = if (argument.dims.len == 0 and argument.cells[0].value == .number) argument.cells[0].value.number else null;
    try moved.drops.append(scratch, .{ .block = block.index(), .item = item, .function = function, .arguments = known, .first = first, .results = result.cells.len });
    return .{ .dims = result.dims, .cells = cells };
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
    const stores = try emitter.stores.clone(executor.scratch);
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
    emitter.discard(blocks);
    moved.drops.shrinkRetainingCapacity(drops);
    emitter.current = block;
    emitter.blocks.items[block].shrinkRetainingCapacity(emitted);
    emitter.forget(virtuals);
    emitter.stores = stores;
    emitter.last = last;
    restore(before);
    {
        frame.speculative += 1;
        defer frame.speculative -= 1;
        moved.witness = true;
        defer moved.witness = false;
        try unknownLoop(executor, frame, null, .{ .condition = loop.condition, .body = loop.body, .step = null }, item.span);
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
    return field.language.truth(cell.value.number);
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
    const called = try invoke(executor, frame, function, arguments, span, .values, false);
    if (emitter.blocks.items.len == blocks and emitter.current == block and emitter.stores.count() == stores)
        emitter.blocks.items[block].shrinkRetainingCapacity(emitted);
    return called;
}

fn continued(executor: *Executor, err: api.Failure, span: api.Span) api.Failure {
    if (err != error.InvalidSource) return err;
    return executor.unsupported(span, "a function fails after returning under a condition unknown at compile time, where the reference stops");
}

/// Runs `item` if this lane owns it; with `force`, hands any other statement to the core.
fn dispatch(executor: *Executor, frame: *Frame, call: ?*Call, id: api.NodeId, item: api.Node, force: bool) api.Failure!bool {
    switch (item.data) {
        .while_statement => |loop| try whileLoop(executor, frame, call, .{ .condition = loop.condition, .body = loop.body, .step = null }, item.span),
        .for_statement => |loop| {
            // `for_into_while`: Block[init, While(cond, Block[body, step])].
            try frame.marks.append(executor.scratch, frame.symbols.items.len);
            try executor.statement(frame, loop.initializer);
            try whileLoop(executor, frame, call, .{ .condition = loop.condition, .body = loop.body, .step = loop.step }, item.span);
            frame.symbols.shrinkRetainingCapacity(frame.marks.pop().?);
        },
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
    if (cell.value == .number and !field.language.truth(cell.value.number)) return executor.fail(.false_assert, span);
    try frame.emitter.emit(executor.scratch, .{ .assert = .{ .condition = cell.register, .span = span } });
    if (cell.value != .number) call.effect(frame);
}

fn settle(executor: *Executor, call: ?*Call, value: Value, span: api.Span) api.Failure!void {
    const current = call orelse return executor.malformed(span);
    if (current.settled == null) current.settled = value;
}

/// `Return`: under an unknown condition every returned cell is non-quadratic.
fn returnStatement(executor: *Executor, frame: *Frame, call: *Call, value_node: ?api.NodeId, span: api.Span) api.Failure!void {
    const value = try executor.eval(frame, value_node orelse return executor.malformed(span));
    const cells = try executor.scratch.alloc(execute.Cell, value.cells.len);
    const registers = try executor.scratch.alloc(ir.Register, value.cells.len);
    for (cells, registers, value.cells) |*cell, *register, source| {
        cell.* = .{ .value = if (frame.unknown) .non_quadratic else source.value, .register = source.register };
        register.* = source.register;
    }
    if (call.results) |count| {
        if (count != cells.len) return executor.unsupported(span, "returns of different sizes in one function are not supported");
    } else {
        call.results = cells.len;
        call.dims = value.dims;
    }
    try frame.emitter.emit(executor.scratch, .{ .@"return" = registers });
    frame.returned = .{ .dims = value.dims, .cells = cells };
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
    var returned = frame.returned;
    frame.returned = null;
    var else_block: ?ir.BlockId = null;
    if (branch.no) |no| {
        // A loop in the first branch can pop this condition and more; the reference then indexes an
        // empty list and panics.
        if (frame.conditions.items.len == 0) return executor.unsupported(span, "the reference panics on this loop inside a branch with an unknown condition");
        frame.conditions.items[frame.conditions.items.len - 1].branch = false;
        else_block = try emitter.block(scratch);
        emitter.current = else_block.?.index();
        try executor.statement(frame, no);
        if (frame.returned) |other| {
            if (returned == null or other.cells.len > returned.?.cells.len) returned = other;
        }
        frame.returned = null;
    }
    emitter.current = parent;
    _ = frame.conditions.pop();
    try emitter.emit(scratch, .{ .branch = .{ .condition = condition.register, .then = then_block, .otherwise = else_block } });
    if (returned) |value| try settle(executor, call, value, span);
}

// ------------------------------------------------------------------ loops

const Loop = struct { condition: api.NodeId, body: api.NodeId, step: ?api.NodeId };

/// The `While` case: the loop pushes one condition state on entry and pops one after every completed
/// known iteration, its own first and then its enclosing ones, as the reference does. Assignment states
/// of signals in later iterations and after the loop depend on it.
fn whileLoop(executor: *Executor, frame: *Frame, call: ?*Call, loop: Loop, span: api.Span) api.Failure!void {
    try frame.conditions.append(executor.scratch, .{ .counter = executor.unknown_counter, .branch = true });
    executor.unknown_counter += 1;
    const condition_span = (try executor.get(loop.condition)).span;
    var iterations: usize = 0;
    while (true) : (iterations += 1) {
        if (iterations >= iteration_limit) return executor.fail(.capacity, span);
        const emitter = &frame.emitter;
        const blocks = emitter.blocks.items.len;
        const block = emitter.current;
        const emitted = emitter.blocks.items[block].items.len;
        const virtuals = emitter.virtuals;
        const stores = emitter.stores.count();
        const mark = executor.transientMark();
        const condition = try executor.single(try executor.eval(frame, loop.condition), condition_span);
        if (condition.value != .number) return unknownLoop(executor, frame, call, loop, span);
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
    frame.symbols.shrinkRetainingCapacity(frame.marks.pop().?);
}

/// An unknown condition: the reference runs the body in unknown mode, then evaluates the condition and
/// runs it once more, unless the first pass returned. The first pass's witness code reads values from
/// before the loop, so it is discarded; the second becomes the `loop` body, with the condition in its
/// header.
fn unknownLoop(executor: *Executor, frame: *Frame, call: ?*Call, loop: Loop, span: api.Span) api.Failure!void {
    const scratch = executor.scratch;
    const emitter = &frame.emitter;
    const parent = emitter.current;
    const mark = emitter.blocks.items.len;
    emitter.current = (try emitter.block(scratch)).index();
    const first = try unknownPass(executor, frame, loop);
    emitter.blocks.shrinkRetainingCapacity(mark);
    emitter.current = parent;
    emitter.discard(mark);
    if (first) |value| try settle(executor, call, value, span);

    const header = try emitter.block(scratch);
    emitter.current = header.index();
    const condition_span = (try executor.get(loop.condition)).span;
    const evaluated = executor.eval(frame, loop.condition) catch |err| {
        if (first != null) return continued(executor, err, condition_span);
        return err;
    };
    const condition = try executor.single(evaluated, condition_span);
    // Every variable the condition reads that the body writes is unknown after the first pass.
    if (condition.value == .number) return executor.malformed(condition_span);
    const body_block = try emitter.block(scratch);
    emitter.current = body_block.index();
    const second = try unknownPass(executor, frame, loop);
    emitter.current = parent;
    try emitter.emit(scratch, .{ .loop = .{ .header = header, .condition = condition.register, .body = body_block } });
    if (first == null) if (second) |value| try settle(executor, call, value, span);
}

/// `execute_conditional_statement` with an unknown condition and no else branch.
fn unknownPass(executor: *Executor, frame: *Frame, loop: Loop) api.Failure!?Value {
    const previous_unknown = frame.unknown;
    frame.unknown = true;
    defer frame.unknown = previous_unknown;
    try frame.conditions.append(executor.scratch, .{ .counter = executor.unknown_counter, .branch = true });
    executor.unknown_counter += 1;
    defer _ = frame.conditions.pop();
    try body(executor, frame, loop);
    const returned = frame.returned;
    frame.returned = null;
    return returned;
}

// ------------------------------------------------------------------ calls

fn expression(_: ?*anyopaque, executor: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?Value {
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
    for (call.arguments, arguments) |argument, *slot| slot.* = try executor.eval(frame, argument);
    if (moved) |entry| {
        entry.hits += 1;
        return try reread(executor, frame, id, entry, function, arguments, item.span);
    }
    return try callOver(executor, frame, id, function, arguments, item.span);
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
            if (!other.generalized) return (try invoke(executor, frame, function, arguments, span, .generalized, true)).value;
            return try recursive(executor, frame, other, arguments, span);
        }
    }
    var reads = false;
    if (frame.stale) |stale| for (arguments) |argument| for (argument.cells) |cell| {
        reads = reads or (cell.value == .number and stale.holds(stale.context, cell.register));
    };
    if (!reads) {
        const result = try invoke(executor, frame, function, arguments, span, .values, true);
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
    return try witnessed(executor, frame, id, function, arguments, span, try invoke(executor, frame, function, arguments, span, .values, false));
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
    const runtime = try invoke(executor, frame, function, arguments, span, .runtime, true);
    if (runtime.value.cells.len != known.value.cells.len) return executor.unsupported(span, "returns of different sizes in one function are not supported");
    const cells = try executor.scratch.alloc(execute.Cell, known.value.cells.len);
    for (cells, known.value.cells, runtime.value.cells) |*cell, value, witness| cell.* = .{ .value = value.value, .register = witness.register };
    const result: Value = .{ .dims = known.value.dims, .cells = cells };
    if (frame.stale) |stale| {
        if (known.direct and !runtimeSite(frame)) {
            try stale.keep(stale.context, executor, frame, id, try computed(executor, result), runtime.writes);
        } else try stale.record(stale.context, executor, frame, id, try observed(executor, result), runtime.writes);
    }
    return result;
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

fn argumentRegisters(executor: *Executor, arguments: []const Value, count: usize) api.Failure![]const ir.Register {
    const registers = try executor.scratch.alloc(ir.Register, count);
    var position: usize = 0;
    for (arguments) |argument| for (argument.cells) |cell| {
        registers[position] = cell.register;
        position += 1;
    };
    return registers;
}

/// A `call` of a generalized specialization still being emitted; its value is unknown.
fn recursive(executor: *Executor, caller: *Frame, target: *Call, arguments: []const Value, span: api.Span) api.Failure!Value {
    var parameters: usize = 0;
    for (arguments) |argument| parameters += argument.cells.len;
    // Before the function's first return its result is taken to be one value; a later return of
    // another size then fails as unsupported.
    const count = target.results orelse 1;
    target.results = count;
    if (parameters != target.parameters) return executor.unsupported(span, "recursive calls with arguments of another size are not supported");
    const index = target.reserved orelse blk: {
        const reserved = try ir.FunctionId.fromIndex(executor.functions.items.len);
        try executor.functions.append(executor.scratch, undefined);
        target.reserved = reserved;
        break :blk reserved;
    };
    const cells = try executor.scratch.alloc(execute.Cell, count);
    const results = try executor.scratch.alloc(ir.Register, count);
    for (cells, results) |*cell, *register| {
        register.* = try caller.emitter.register();
        cell.* = .{ .value = .non_quadratic, .register = register.* };
    }
    try caller.emitter.emit(executor.scratch, .{ .call = .{ .function = index, .arguments = try argumentRegisters(executor, arguments, parameters), .results = results, .span = span } });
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
};

/// `execute_function_call`: a fresh known frame without condition states over the argument values in
/// `mode`. Without `emit` only the result's values are wanted, and no `call` is emitted.
fn invoke(executor: *Executor, caller: *Frame, function_id: api.NodeId, arguments: []const Value, span: api.Span, mode: Mode, emit: bool) api.Failure!Called {
    const scratch = executor.scratch;
    const root = try executor.get(function_id);
    const function = root.data.function;
    if (function.parameters.len != arguments.len) return executor.malformed(span);
    try executor.enter(span);
    defer executor.leave();
    executor.pushTrace(function.name);
    defer executor.trace_len -= 1;
    // The body allocates from `frames`, freed below when the call leaves only known values behind: no
    // witness function and no lane state a handler created on first use.
    const frames = if (executor.deferring) executor.frames else null;
    const mark = if (frames) |stack| stack.mark() else undefined;
    const functions = executor.functions.items.len;
    const lanes = executor.lanes;
    if (frames) |stack| executor.scratch = stack.allocator();
    defer executor.scratch = scratch;
    const local = executor.scratch;
    var frame: Frame = .{ .template = caller.template, .params = &.{}, .public = &.{}, .is_main = false, .speculative = caller.speculative, .runtime = mode == .runtime or caller.runtime };
    frame.emitter.deferring = executor.deferring;
    _ = try frame.emitter.block(local);
    var parameters: usize = 0;
    for (function.parameters, arguments) |parameter, argument| {
        const variable = try local.create(execute.Variable);
        const cells = try local.alloc(algebra.Expression, argument.cells.len);
        for (cells, argument.cells) |*cell, source| cell.* = switch (mode) {
            .values => source.value,
            .generalized => .non_quadratic,
            .runtime => if (source.value == .number and if (caller.stale) |stale| stale.holds(stale.context, source.register) else false) .non_quadratic else source.value,
        };
        variable.* = .{ .dims = argument.dims, .cells = cells, .first_local = try frame.emitter.local(cells.len) };
        try frame.symbols.append(local, .{ .name = try executor.canon(parameter, root.span), .data = .{ .variable = variable } });
        parameters += cells.len;
    }
    var call: Call = .{ .frame = &frame, .previous = active, .function = function_id, .parameters = parameters, .generalized = mode == .generalized };
    active = &call;
    defer active = call.previous;
    const body_node = try executor.get(function.body);
    if (body_node.data != .block) return executor.malformed(body_node.span);
    // Lane state never grows inside a call (features-v1): `frames` may free what the body allocated.
    const expansions = if (stateOf(executor)) |state| state.expansions.capacity() else 0;
    executor.statements(&frame, body_node.data.block) catch |err| {
        // A call in a ternary arm with an unknown condition, which the reference never evaluates.
        if (caller.speculative != 0 and err == error.InvalidSource) return executor.unsupported(span, "a function call the reference never evaluates fails");
        return err;
    };
    if (stateOf(executor)) |state| std.debug.assert(state.expansions.capacity() == expansions);
    executor.scratch = scratch;
    const result = call.settled orelse frame.returned orelse return executor.malformed(span);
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
        if (frames) |stack| if (executor.functions.items.len == functions and std.meta.eql(executor.lanes.values, lanes.values)) stack.restore(mark);
        if (rerun) return .{ .value = .{ .dims = dims, .cells = cells }, .rerun = true, .direct = call.direct };
        for (cells) |*cell| cell.register = try executor.constant(caller, cell.value.number);
        return .{ .value = .{ .dims = dims, .cells = cells }, .direct = call.direct };
    }
    const cells = try scratch.alloc(execute.Cell, result.cells.len);
    if (call.results != result.cells.len) return executor.unsupported(span, "returns of different sizes in one function are not supported");
    const blocks = try scratch.alloc([]const ir.Instruction, frame.emitter.blocks.items.len);
    for (frame.emitter.blocks.items, blocks) |list, *out| out.* = list.items;
    const code: ir.Function = .{
        .name = executor.nameText(function.name),
        .parameters = std.math.cast(u32, parameters) orelse return error.CapacityExceeded,
        .results = std.math.cast(u32, cells.len) orelse return error.CapacityExceeded,
        .registers = frame.emitter.registers,
        .locals = frame.emitter.locals,
        .blocks = blocks,
    };
    if (!emit) {
        // A recursive call may refer to the reserved function already.
        if (call.reserved) |index| executor.functions.items[index.index()] = code;
        for (cells, result.cells) |*cell, source| cell.* = .{ .value = source.value, .register = source.register };
        return .{ .value = .{ .dims = result.dims, .cells = cells }, .direct = call.direct };
    }
    const index = call.reserved orelse try ir.FunctionId.fromIndex(executor.functions.items.len);
    if (call.reserved == null) try executor.functions.append(scratch, code) else executor.functions.items[index.index()] = code;
    const results = try scratch.alloc(ir.Register, cells.len);
    for (results, cells, result.cells) |*register, *cell, source| {
        register.* = try caller.emitter.register();
        cell.* = .{ .value = source.value, .register = register.* };
    }
    try caller.emitter.emit(scratch, .{ .call = .{ .function = index, .arguments = try argumentRegisters(executor, arguments, parameters), .results = results, .span = span } });
    if (call.effects) if (callOf(caller)) |outer| {
        outer.effects = true;
    };
    const kept = known and keep and !runtimeSite(caller);
    const writes = try scratch.alloc(execute.Stale.Write, if (stale or kept) results.len else 0);
    const position = caller.emitter.blocks.items[caller.emitter.current].items.len - 1;
    for (writes, results[0..writes.len]) |*write, register| write.* = .{ .index = position, .register = register };
    return .{ .value = .{ .dims = result.dims, .cells = cells }, .writes = writes, .direct = call.direct, .kept = kept };
}
