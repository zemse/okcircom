//! B20 elaboration after constraint_generation at the pinned revision (execute.rs `perform_assign`,
//! `execute_signal`, `execute_component`, `execute_template_call`; assignment_utils.rs tag propagation;
//! component_representation.rs deferred creation): tag values and their propagation through signal,
//! variable and component input assignments, tag reads and writes, and components with tagged inputs, which
//! run once every tagged input is assigned and are specialized by the input tag values.
//!
//! The lane runs the body of every template that declares a tagged signal or creates such a template, so
//! it sees each statement before the arrays lane, and takes over main's body at its first statement offered
//! here. Writes it does not see (a loop body without braces) are found in the witness code: a `<--` one
//! updates the tag state exactly, a `<==` one fails closed once tags exist in the template.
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
const ComponentCell = execute.ComponentCell;
const Assignment = execute.Assignment;
const Expression = algebra.Expression;
const ir = api.witness;
const Data = @FieldType(api.Node, "data");
const Declaration = @FieldType(Data, "declaration");

/// A tag and its value, null when it has none (`TagInfo`). Sets are sorted by tag spelling, as the
/// reference's `BTreeMap`.
pub const TagValue = struct { name: api.NameId, value: ?u256 };

// ------------------------------------------------------------------ lane state

/// A tag of a signal or bus field: its value and `TagState` (declared by the user, valued by the user).
pub const Tag = struct { name: api.NameId, value: ?u256, defined: bool, value_defined: bool };

/// `TagInfo`: the tags of one signal or bus field, sorted by spelling, its cells not assigned yet and
/// whether any assignment happened.
pub const TagState = struct {
    tags: std.ArrayList(Tag) = .empty,
    remaining: usize,
    init: bool,
};

/// An input or output declaration of a template, with its tags sorted.
const Wire = struct { name: api.NameId, tags: []const api.NameId, bus: bool };

const TemplateInfo = struct {
    inputs: []const Wire,
    outputs: []const Wire,
    /// Declares a tagged signal or creates a template that is relevant: its body runs in this lane.
    relevant: bool,
    tagged_inputs: bool,

    fn wire(self: TemplateInfo, name: api.NameId) ?struct { Wire, bool } {
        var index = self.inputs.len;
        while (index > 0) {
            index -= 1;
            if (self.inputs[index].name == name) return .{ self.inputs[index], true };
        }
        index = self.outputs.len;
        while (index > 0) {
            index -= 1;
            if (self.outputs[index].name == name) return .{ self.outputs[index], false };
        }
        return null;
    }
};

/// Tag values one input carries into an instance (`TagWire` of `inputs_tags`).
pub const InputTags = struct { name: api.NameId, tags: []TagValue, assigned: bool = false };

/// An input assignment to a component not created yet (`to_assign_inputs`).
const Queued = struct {
    member: api.NameId,
    after: []const usize,
    dims: []const usize,
    cells: []const Cell,
    keys: []const u32,
    state: Assignment,
    origin: ir.Origin,
    unknown: bool,
    block: usize,
    span: api.Span,
};

/// `ComponentRepresentation` of a cell whose template has tagged inputs.
const CellTags = struct {
    template: u32,
    params: []const Value,
    span: api.Span,
    component: *Component,
    at: []const usize,
    offset: usize,
    /// Every input of the template in declaration order, tagged or not.
    inputs: []InputTags,
    /// Tagged inputs not assigned yet (`unassigned_tags`).
    unassigned: usize,
    queue: std.ArrayList(Queued) = .empty,
    initialized: bool = false,
};

const CellKey = struct { component: *Component, offset: usize };

/// A template body this lane runs.
const FrameTags = struct {
    frame: *Frame,
    /// Tag values of the instance's inputs, empty for main.
    inputs: []const InputTags,
    signals: std.AutoHashMapUnmanaged(u32, *TagState) = .empty,
    variables: std.AutoHashMapUnmanaged(*Variable, []const TagValue) = .empty,
    /// Variables a read was stored into where this lane could not follow it, their tags unknown.
    unknown: std.AutoHashMapUnmanaged(*Variable, void) = .empty,
    cells: std.AutoHashMapUnmanaged(CellKey, *CellTags) = .empty,
    /// Witness instructions already inspected, per block.
    marks: std.ArrayList(usize) = .empty,
    /// Main's body, until this lane runs the rest of it.
    main: bool = false,
    taken: bool = false,
    /// Set once a value can carry tags in this body.
    active: bool = false,
    /// The statement or tag read being handled, where a write found in the witness code is reported.
    at: ?api.Span = null,
};

/// Output tag values of an executed instance (`signal_to_tags`).
const OutputTag = struct { signal: api.NameId, tag: api.NameId, value: u256 };

const Lane = struct {
    tagged: bool,
    templates: []TemplateInfo,
    frames: std.ArrayList(*FrameTags) = .empty,
    outputs: std.AutoHashMapUnmanaged(u32, []const OutputTag) = .empty,
    bypass: ?api.NodeId = null,
};

fn laneOf(ex: *Executor) api.Failure!*Lane {
    if (ex.lanes.get(.tags)) |slot| return @ptrCast(@alignCast(slot));
    const lane = try ex.scratch.create(Lane);
    lane.* = .{ .tagged = false, .templates = &.{} };
    ex.lanes.set(.tags, lane);
    for (ex.program.nodes) |item| switch (item.data) {
        .declaration => |declaration| if (declaration.tags.len > 0 and declaration.bus == null) {
            lane.tagged = true;
        },
        else => {},
    };
    if (!lane.tagged) return lane;
    const count = ex.templates.items.len;
    lane.templates = try ex.scratch.alloc(TemplateInfo, count);
    const calls = try ex.scratch.alloc(std.ArrayList(u32), count);
    for (ex.templates.items, lane.templates, calls) |template, *info, *called| {
        var scan: Scan = .{};
        called.* = .empty;
        try scanTemplate(ex, template.body, &scan, called);
        info.* = .{ .inputs = scan.inputs.items, .outputs = scan.outputs.items, .relevant = scan.declares, .tagged_inputs = false };
        for (scan.inputs.items) |input| if (input.tags.len > 0 and !input.bus) {
            info.tagged_inputs = true;
        };
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (lane.templates, calls) |*info, called| {
            if (info.relevant) continue;
            for (called.items) |callee| if (lane.templates[callee].relevant) {
                info.relevant = true;
                changed = true;
                break;
            };
        }
    }
    return lane;
}

const Scan = struct {
    inputs: std.ArrayList(Wire) = .empty,
    outputs: std.ArrayList(Wire) = .empty,
    declares: bool = false,
};

/// Wires (`fill_inputs_and_outputs`: blocks and branches), tagged declarations and template calls anywhere.
fn scanTemplate(ex: *Executor, id: api.NodeId, scan: *Scan, calls: *std.ArrayList(u32)) api.Failure!void {
    const item = try ex.get(id);
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| try scanTemplate(ex, inner, scan, calls),
        .if_statement => |branch| {
            try scanCalls(ex, branch.condition, calls);
            try scanTemplate(ex, branch.yes, scan, calls);
            if (branch.no) |no| try scanTemplate(ex, no, scan, calls);
        },
        .declaration => |declaration| {
            if (declaration.tags.len > 0 and declaration.bus == null) scan.declares = true;
            if (declaration.kind == .signal_input or declaration.kind == .signal_output) {
                const tags = try ex.scratch.alloc(api.NameId, declaration.tags.len);
                for (declaration.tags, tags) |tag, *slot| slot.* = try ex.canon(tag, item.span);
                sortNames(ex, tags);
                const wire: Wire = .{ .name = try ex.canon(declaration.name, item.span), .tags = tags, .bus = declaration.bus != null };
                try (if (declaration.kind == .signal_input) &scan.inputs else &scan.outputs).append(ex.scratch, wire);
            }
            for (declaration.dimensions) |dimension| try scanCalls(ex, dimension, calls);
            if (declaration.initializer) |value| try scanCalls(ex, value, calls);
        },
        else => try scanCalls(ex, id, calls),
    }
}

/// Template calls anywhere under `id`, loops included.
fn scanCalls(ex: *Executor, id: api.NodeId, calls: *std.ArrayList(u32)) api.Failure!void {
    const item = try ex.get(id);
    switch (item.data) {
        .call => |call| {
            const callee = try ex.get(call.callee);
            if (callee.data == .name) if (ex.templateNamed(try ex.canon(callee.data.name, callee.span))) |template| try calls.append(ex.scratch, template);
            for (call.arguments) |argument| try scanCalls(ex, argument, calls);
        },
        .block, .initialization, .array_literal, .tuple, .log_statement => |items| for (items) |inner| try scanCalls(ex, inner, calls),
        .declaration => |declaration| {
            for (declaration.dimensions) |dimension| try scanCalls(ex, dimension, calls);
            if (declaration.initializer) |value| try scanCalls(ex, value, calls);
        },
        .assignment => |assignment| {
            try scanCalls(ex, assignment.target, calls);
            try scanCalls(ex, assignment.value, calls);
        },
        .constraint => |constraint| {
            try scanCalls(ex, constraint.left, calls);
            try scanCalls(ex, constraint.right, calls);
        },
        .if_statement => |branch| {
            try scanCalls(ex, branch.condition, calls);
            try scanCalls(ex, branch.yes, calls);
            if (branch.no) |no| try scanCalls(ex, no, calls);
        },
        .while_statement => |loop| {
            try scanCalls(ex, loop.condition, calls);
            try scanCalls(ex, loop.body, calls);
        },
        .for_statement => |loop| for ([_]api.NodeId{ loop.initializer, loop.condition, loop.step, loop.body }) |inner| try scanCalls(ex, inner, calls),
        .return_statement => |value| if (value) |inner| try scanCalls(ex, inner, calls),
        .assert_statement, .parallel => |inner| try scanCalls(ex, inner, calls),
        .unary => |unary| try scanCalls(ex, unary.operand, calls),
        .binary => |binary| {
            try scanCalls(ex, binary.left, calls);
            try scanCalls(ex, binary.right, calls);
        },
        .conditional => |choice| for ([_]api.NodeId{ choice.condition, choice.yes, choice.no }) |inner| try scanCalls(ex, inner, calls),
        .index => |access| {
            try scanCalls(ex, access.base, calls);
            try scanCalls(ex, access.index, calls);
        },
        .member => |access| try scanCalls(ex, access.base, calls),
        else => {},
    }
}

fn sortNames(ex: *Executor, names: []api.NameId) void {
    std.mem.sort(api.NameId, names, ex, struct {
        fn less(context: *Executor, a: api.NameId, b: api.NameId) bool {
            return std.mem.order(u8, context.nameText(a), context.nameText(b)) == .lt;
        }
    }.less);
}

fn nameLess(ex: *Executor, a: api.NameId, b: api.NameId) bool {
    return std.mem.order(u8, ex.nameText(a), ex.nameText(b)) == .lt;
}

/// The lane's view of `frame`: one it runs, main (from its first statement offered here), or null.
fn frameOf(lane: *Lane, ex: *Executor, frame: *Frame) api.Failure!?*FrameTags {
    var index = lane.frames.items.len;
    while (index > 0) {
        index -= 1;
        if (lane.frames.items[index].frame == frame) return lane.frames.items[index];
    }
    if (!frame.is_main or !lane.templates[frame.template].relevant) return null;
    const tags = try ex.scratch.create(FrameTags);
    tags.* = .{ .frame = frame, .inputs = &.{}, .main = true };
    try lane.frames.insert(ex.scratch, 0, tags);
    return tags;
}

// ------------------------------------------------------------------ hooks

pub fn statement(_: ?*anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const lane = try laneOf(ex);
    if (!lane.tagged) return false;
    if (lane.bypass == id) {
        lane.bypass = null;
        return false;
    }
    const tags = try frameOf(lane, ex, frame) orelse return foreign(ex, frame, id);
    if (tags.main and !tags.taken) {
        const body = (try ex.get(ex.templates.items[frame.template].body)).data.block;
        if (std.mem.indexOfScalar(api.NodeId, body, id)) |start| {
            // Main's remaining statements, then its end-of-body check, run here; `returned` stops the core's
            // loop over the same body.
            tags.taken = true;
            for (body[start..]) |item| {
                if (frame.returned != null) break;
                try run(lane, ex, tags, item);
            }
            try reconcile(lane, ex, tags);
            try checkComponents(lane, ex, tags);
            frame.returned = .{ .dims = &.{}, .cells = &.{} };
            return true;
        }
    }
    return handle(lane, ex, tags, id);
}

pub fn expression(_: ?*anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?Value {
    const item = try ex.get(id);
    if (item.data != .member) return null;
    const lane = try laneOf(ex);
    if (!lane.tagged) return null;
    const chain = try chainOf(ex, id) orelse return null;
    const symbol = frame.find(chain.name) orelse return null;
    switch (symbol.data) {
        .signal => |index| if (frame.signals.items[index].layout != null) return null,
        .component => |component| {
            if (chain.members.len == 1 and chain.before.len == 0 and component.dims.len == 0) {
                // A signal of a component still waiting for tagged inputs (`check_initialized_inputs`).
                const tags = try frameOf(lane, ex, frame) orelse return null;
                if (tags.cells.get(.{ .component = component, .offset = 0 })) |pending| if (!pending.initialized) return missingTags(ex, item.span);
            }
            if (chain.members.len < 2 or try busWire(lane, ex, frame, component, chain.members[0].name)) return null;
        },
        .variable => return null,
    }
    const tags = try frameOf(lane, ex, frame) orelse return ex.unsupported(item.span, "tags in a template the tags lane does not run are not supported");
    tags.at = item.span;
    try reconcile(lane, ex, tags);
    const value = switch (symbol.data) {
        .signal => |index| try readTag(ex, tags, index, chain.members[0].name, item.span),
        .component => |component| try readComponentTag(lane, ex, tags, component, chain, item.span),
        .variable => unreachable,
    };
    return try ex.scalar(.{ .number = value }, try ex.constant(frame, value));
}

/// Tag constructs in a body this lane does not run fail closed; anything else is declined.
fn foreign(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    switch (item.data) {
        .declaration => |declaration| if (declaration.tags.len > 0 and declaration.bus == null)
            return ex.unsupported(item.span, "tagged signals in a template the tags lane does not run (one with array arguments) are not supported"),
        .assignment => |assignment| if ((try ex.get(assignment.target)).data == .member) {
            const chain = try chainOf(ex, assignment.target) orelse return false;
            const symbol = frame.find(chain.name) orelse return false;
            if (symbol.data == .signal and frame.signals.items[symbol.data.signal].layout == null)
                return ex.unsupported(item.span, "tags in a template the tags lane does not run are not supported");
        },
        else => {},
    }
    return false;
}

/// Runs one statement of a body this lane runs: here when it involves tags, otherwise through the other
/// handlers and the core.
fn run(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId) api.Failure!void {
    if (try handle(lane, ex, tags, id)) return;
    try dispatch(lane, ex, tags, id);
}

/// Hands `id` to the other handlers and the core, past this lane.
fn dispatch(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId) api.Failure!void {
    const saved = lane.bypass;
    lane.bypass = id;
    defer lane.bypass = saved;
    try ex.statement(tags.frame, id);
}

fn handle(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId) api.Failure!bool {
    const frame = tags.frame;
    const item = try ex.get(id);
    tags.at = item.span;
    try reconcile(lane, ex, tags);
    try ex.enter(item.span);
    defer ex.leave();
    switch (item.data) {
        .block => |items| {
            try frame.marks.append(ex.scratch, frame.symbols.items.len);
            for (items) |inner| {
                if (frame.returned != null) break;
                try run(lane, ex, tags, inner);
            }
            frame.symbols.shrinkRetainingCapacity(frame.marks.pop().?);
            return true;
        },
        .initialization => |items| {
            for (items) |inner| {
                if (frame.returned != null) break;
                try run(lane, ex, tags, inner);
            }
            return true;
        },
        .if_statement => |branch| {
            try conditional(lane, ex, tags, branch);
            return true;
        },
        .declaration => |declaration| return declare(lane, ex, tags, id, item, declaration),
        .assignment => |assignment| return assign(lane, ex, tags, id, item, assignment),
        else => return false,
    }
}

/// `execute_conditional_statement` with its branches run here.
fn conditional(lane: *Lane, ex: *Executor, tags: *FrameTags, branch: @FieldType(Data, "if_statement")) api.Failure!void {
    const frame = tags.frame;
    const span = (try ex.get(branch.condition)).span;
    const condition = try ex.single(try ex.eval(frame, branch.condition), span);
    if (condition.value == .number) {
        if (field.language.truth(condition.value.number)) return run(lane, ex, tags, branch.yes);
        if (branch.no) |other| return run(lane, ex, tags, other);
        return;
    }
    const previous_unknown = frame.unknown;
    frame.unknown = true;
    defer frame.unknown = previous_unknown;
    try frame.conditions.append(ex.scratch, .{ .counter = ex.unknown_counter, .branch = true });
    ex.unknown_counter += 1;
    defer _ = frame.conditions.pop();
    const parent = frame.emitter.current;
    const then_block = try frame.emitter.block(ex.scratch);
    frame.emitter.current = then_block.index();
    try run(lane, ex, tags, branch.yes);
    var else_block: ?ir.BlockId = null;
    if (branch.no) |other| {
        frame.conditions.items[frame.conditions.items.len - 1].branch = false;
        else_block = try frame.emitter.block(ex.scratch);
        frame.emitter.current = else_block.?.index();
        try run(lane, ex, tags, other);
    }
    frame.emitter.current = parent;
    try frame.emitter.emit(ex.scratch, .{ .branch = .{ .condition = condition.register, .then = then_block, .otherwise = else_block } });
}

// ------------------------------------------------------------------ access chains

const Member = struct { name: api.NameId, indexes: []const api.NodeId };
const Chain = struct { name: api.NameId, before: []const api.NodeId, members: []const Member };

/// `name ([index])* (.member ([index])*)*`, or null for any other expression.
fn chainOf(ex: *Executor, id: api.NodeId) api.Failure!?Chain {
    var steps: std.ArrayList(api.NodeId) = .empty;
    var current = id;
    while (true) {
        const item = try ex.get(current);
        if (steps.items.len >= execute.max_depth) return ex.fail(.capacity, item.span);
        switch (item.data) {
            .name => |name| {
                var before: std.ArrayList(api.NodeId) = .empty;
                var members: std.ArrayList(Member) = .empty;
                var indexes: std.ArrayList(api.NodeId) = .empty;
                var index = steps.items.len;
                while (index > 0) {
                    index -= 1;
                    const step = try ex.get(steps.items[index]);
                    switch (step.data) {
                        .index => |access| if (members.items.len == 0) try before.append(ex.scratch, access.index) else try indexes.append(ex.scratch, access.index),
                        .member => |access| {
                            if (members.items.len > 0) members.items[members.items.len - 1].indexes = try indexes.toOwnedSlice(ex.scratch);
                            try members.append(ex.scratch, .{ .name = try ex.canon(access.name, step.span), .indexes = &.{} });
                        },
                        else => unreachable,
                    }
                }
                if (members.items.len > 0) members.items[members.items.len - 1].indexes = try indexes.toOwnedSlice(ex.scratch);
                return .{ .name = try ex.canon(name, item.span), .before = before.items, .members = members.items };
            },
            .index => |access| {
                try steps.append(ex.scratch, current);
                current = access.base;
            },
            .member => |access| {
                try steps.append(ex.scratch, current);
                current = access.base;
            },
            else => return null,
        }
    }
}

/// The template of a component: its first created cell's, or a pending cell's.
fn templateOf(ex: *Executor, tags: ?*FrameTags, component: *Component) ?u32 {
    for (component.cells, 0..) |cell, offset| {
        if (cell.node) |node| return ex.nodes.items[node].template;
        if (tags) |frame_tags| if (frame_tags.cells.get(.{ .component = component, .offset = offset })) |pending| return pending.template;
    }
    return null;
}

fn busWire(lane: *Lane, ex: *Executor, frame: *Frame, component: *Component, member: api.NameId) api.Failure!bool {
    const tags = try frameOf(lane, ex, frame);
    const template = templateOf(ex, tags, component) orelse return false;
    const wire, _ = lane.templates[template].wire(member) orelse return false;
    return wire.bus;
}

// ------------------------------------------------------------------ witness inspection

/// Applies the signal and variable writes in witness code emitted since the last inspection, which this
/// lane did not see as statements.
fn reconcile(lane: *Lane, ex: *Executor, tags: *FrameTags) api.Failure!void {
    _ = try inspect(lane, ex, tags, .none);
}

const Target = union(enum) { none, signal: u32, variable: *Variable };

/// Walks the witness code emitted since the last inspection: writes to `target` are counted, any other
/// write to an own signal or a variable is one this lane did not see. Such a write stored an arithmetic
/// result or constant, which carries no tags, or a read, whose tags are unknown here.
fn inspect(lane: *Lane, ex: *Executor, tags: *FrameTags, target: Target) api.Failure!usize {
    _ = lane;
    const frame = tags.frame;
    const blocks = frame.emitter.blocks.items;
    if (tags.marks.items.len > blocks.len) tags.marks.shrinkRetainingCapacity(blocks.len);
    while (tags.marks.items.len < blocks.len) try tags.marks.append(ex.scratch, 0);
    var count: usize = 0;
    for (blocks, tags.marks.items) |list, *mark| {
        if (mark.* > list.items.len) mark.* = list.items.len;
        const start = mark.*;
        mark.* = list.items.len;
        for (list.items[start..], start..) |instruction, position| switch (instruction) {
            .store_signal => |op| if (op.signal.owner == .self) {
                const index = signalAt(frame, op.signal.offset) orelse continue;
                if (frame.signals.items[index].layout != null) continue;
                if (target == .signal and target.signal == index) {
                    count += 1;
                } else {
                    try missedSignal(ex, tags, index, op.origin == .witness or untagged(list.items[0..position], op.value), op.span);
                }
            },
            .store_local => |op| {
                const local: u32 = @intCast(op.local.index());
                if (target == .variable and within(target.variable, local)) {
                    count += 1;
                    continue;
                }
                try missedVariable(ex, tags, local, untagged(list.items[0..position], op.value));
            },
            else => {},
        };
    }
    return count;
}

/// Whether `register`, as last written before a store, holds an arithmetic result, a constant or a call's
/// result rather than a read.
fn untagged(before: []const ir.Instruction, register: ir.Register) bool {
    var index = before.len;
    while (index > 0) {
        index -= 1;
        switch (before[index]) {
            .constant => |op| if (op.result == register) return true,
            .unary => |op| if (op.result == register) return true,
            .binary => |op| if (op.result == register) return true,
            .call => |op| for (op.results) |result| if (result == register) return true,
            .load_local => |op| if (op.result == register) return false,
            .load_signal => |op| if (op.result == register) return false,
            else => {},
        }
    }
    return false;
}

fn missedVariable(ex: *Executor, tags: *FrameTags, local: u32, plain: bool) api.Failure!void {
    var variables = tags.variables.keyIterator();
    while (variables.next()) |variable| if (within(variable.*, local)) {
        if (!plain) return ex.unsupported(tags.at, "a tagged variable written where the tags lane cannot follow it (a loop body or step without braces) is not supported");
        // A store of an untagged value leaves the variable without tags.
        _ = tags.variables.remove(variable.*);
        return;
    };
    if (plain or !tags.active) return;
    for (tags.frame.symbols.items) |symbol| switch (symbol.data) {
        .variable => |variable| if (within(variable, local)) try tags.unknown.put(ex.scratch, variable, {}),
        else => {},
    };
}

fn within(variable: *Variable, local: u32) bool {
    return local >= variable.first_local and local - variable.first_local < variable.cells.len;
}

fn cellsOf(signal: execute.OwnSignal) usize {
    if (signal.layout) |layout| return layout.len;
    return execute.cellCount(signal.dims) catch unreachable;
}

/// The own signal whose cells use temporary key `key`.
fn signalAt(frame: *Frame, key: u32) ?u32 {
    const signals = frame.signals.items;
    var low: usize = 0;
    var high: usize = signals.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (signals[middle].first_key <= key) low = middle + 1 else high = middle;
    }
    if (low == 0) return null;
    const signal = signals[low - 1];
    if (key - signal.first_key >= cellsOf(signal)) return null;
    return @intCast(low - 1);
}

fn missedSignal(ex: *Executor, tags: *FrameTags, index: u32, plain: bool, span: ?api.Span) api.Failure!void {
    if (!plain and tags.active)
        return ex.unsupported(span, "a <== signal assignment the tags lane cannot follow (a loop body without braces) in a template with tags is not supported");
    const state = try observe(ex, tags, index);
    state.remaining -|= 1;
    propagate(state, &.{});
}

// ------------------------------------------------------------------ signal tags

/// The tag state of own signal `index`, created on first use.
fn observe(ex: *Executor, tags: *FrameTags, index: u32) api.Failure!*TagState {
    if (tags.signals.get(index)) |state| return state;
    const signal = tags.frame.signals.items[index];
    const instance: []const TagValue = if (signal.kind == .input) for (tags.inputs) |input| {
        if (input.name == signal.name) break input.tags;
    } else &.{} else &.{};
    var declared: std.ArrayList(api.NameId) = .empty;
    for (instance) |tag| try declared.append(ex.scratch, tag.name);
    const state = try declareTags(ex, declared.items, cellsOf(signal), signal.kind == .input, instance);
    try tags.signals.put(ex.scratch, index, state);
    return state;
}

/// A new tag state (`environment_shortcut_add_*`): the `declared` tags without values, an input's with the
/// values its instance received in `instance`. An input starts initialized and complete; anything else has
/// `cells` cells to assign.
pub fn declareTags(ex: *Executor, declared: []const api.NameId, cells: usize, input: bool, instance: []const TagValue) api.Failure!*TagState {
    const state = try ex.scratch.create(TagState);
    state.* = if (input) .{ .remaining = 0, .init = true } else .{ .remaining = cells, .init = false };
    const names = try ex.scratch.dupe(api.NameId, declared);
    sortNames(ex, names);
    for (names) |name| {
        const value = if (input) (if (lookup(instance, name)) |found| found.value else null) else null;
        try state.tags.append(ex.scratch, .{ .name = name, .value = value, .defined = true, .value_defined = value != null });
    }
    return state;
}

/// An assignment of `cells` cells whose value carries `assigned` (`perform_tag_propagation`; `<--` carries
/// none).
pub fn assignTags(ex: *Executor, state: *TagState, assigned: []const TagValue, cells: usize) api.Failure!void {
    state.remaining -|= cells;
    try propagateNew(ex, state, assigned);
}

/// The value a read of tag `name` gives (`execute_signal`): set by the user, or the state complete.
pub fn tagValue(ex: *Executor, state: *TagState, name: api.NameId, span: api.Span) api.Failure!u256 {
    const tag = findTag(state, name) orelse return ex.malformed(span);
    if (tag.value) |value| if (tag.value_defined or state.remaining == 0) return value;
    return ex.fail(.tag_not_initialized, span);
}

/// `x.tag = value` (`perform_assign` on a tag), after the value is evaluated: an input's tag, an unknown
/// condition, an assigned signal, an unknown value and a second value fail in that order.
pub fn writeTagValue(ex: *Executor, state: *TagState, name: api.NameId, value: Expression, input: bool, unknown: bool, span: api.Span) api.Failure!void {
    if (input) return ex.fail(.tag_input, span);
    if (unknown) return ex.fail(.tag_assignment_in_unknown, span);
    if (state.init) return ex.fail(.tag_after_init, span);
    if (value != .number) return ex.fail(.non_valid_tag_assignment, span);
    const tag = findTag(state, name) orelse return ex.malformed(span);
    if (tag.value != null) return ex.fail(.tag_twice, span);
    tag.value = value.number;
    tag.value_defined = true;
}

fn findTag(state: *TagState, name: api.NameId) ?*Tag {
    for (state.tags.items) |*tag| if (tag.name == name) return tag;
    return null;
}

fn lookup(set: []const TagValue, name: api.NameId) ?TagValue {
    for (set) |tag| if (tag.name == name) return tag;
    return null;
}

fn sameValue(a: ?u256, b: ?u256) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.? == b.?;
}

/// `perform_tag_propagation` of an assignment carrying `assigned`, then the signal is initialized.
fn propagate(state: *TagState, assigned: []const TagValue) void {
    var kept: usize = 0;
    for (state.tags.items) |tag| {
        var next = tag;
        const new = lookup(assigned, tag.name);
        if (tag.defined) {
            if (!tag.value_defined) {
                next.value = if (state.init)
                    (if (new != null and sameValue(new.?.value, tag.value)) tag.value else null)
                else if (new) |found| found.value else null;
            }
        } else if (new == null or !sameValue(new.?.value, tag.value)) continue;
        state.tags.items[kept] = next;
        kept += 1;
    }
    state.tags.shrinkRetainingCapacity(kept);
    state.init = true;
}

fn propagateNew(ex: *Executor, state: *TagState, assigned: []const TagValue) api.Failure!void {
    const first = !state.init;
    propagate(state, assigned);
    if (!first) return;
    for (assigned) |tag| {
        if (findTag(state, tag.name) != null) continue;
        var position: usize = 0;
        while (position < state.tags.items.len and nameLess(ex, state.tags.items[position].name, tag.name)) position += 1;
        try state.tags.insert(ex.scratch, position, .{ .name = tag.name, .value = tag.value, .defined = false, .value_defined = false });
    }
}

/// `compute_propagated_tags`: the tags a read of the signal or field carries.
pub fn carriedTags(ex: *Executor, state: *TagState) api.Failure![]const TagValue {
    var out: std.ArrayList(TagValue) = .empty;
    for (state.tags.items) |tag| {
        if (tag.value_defined or state.remaining == 0) {
            try out.append(ex.scratch, .{ .name = tag.name, .value = tag.value });
        } else if (tag.defined) {
            try out.append(ex.scratch, .{ .name = tag.name, .value = null });
        }
    }
    return out.items;
}

/// `execute_signal` on a tag of own signal `index`.
fn readTag(ex: *Executor, tags: *FrameTags, index: u32, name: api.NameId, span: api.Span) api.Failure!u256 {
    return tagValue(ex, try observe(ex, tags, index), name, span);
}

// ------------------------------------------------------------------ tags of values

/// The tags the value of `id` carries in `frame` (`FoldedValue.tags`), null when it carries none or the
/// frame is not one this lane runs. For the buses lane's assignments into bus fields.
pub fn valueTags(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?[]const TagValue {
    const lane = try laneOf(ex);
    if (!lane.tagged) return null;
    const tags = try frameOf(lane, ex, frame) orelse return null;
    return tagsOf(lane, ex, tags, id);
}

/// The tags an expression's value carries (`FoldedValue.tags`), null when it carries none. Reads the
/// lane's state only; evaluates an index or condition only to tell whether it is known, discarding its
/// witness code.
fn tagsOf(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId) api.Failure!?[]const TagValue {
    const item = try ex.get(id);
    switch (item.data) {
        .name, .index, .member => return chainTags(lane, ex, tags, id),
        .conditional => |choice| {
            const condition = try known(ex, tags.frame, choice.condition) orelse return null;
            return tagsOf(lane, ex, tags, if (field.language.truth(condition)) choice.yes else choice.no);
        },
        .array_literal => |elements| {
            var result: ?[]const TagValue = null;
            for (elements, 0..) |element, position| {
                const next = try tagsOf(lane, ex, tags, element) orelse return null;
                if (position == 0) {
                    result = next;
                    continue;
                }
                var joined: std.ArrayList(TagValue) = .empty;
                for (result.?) |tag| if (lookup(next, tag.name)) |other| if (sameValue(other.value, tag.value)) try joined.append(ex.scratch, tag);
                result = joined.items;
            }
            return result;
        },
        else => return null,
    }
}

fn chainTags(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId) api.Failure!?[]const TagValue {
    const frame = tags.frame;
    const span = (try ex.get(id)).span;
    const chain = try chainOf(ex, id) orelse return null;
    const symbol = frame.find(chain.name) orelse return null;
    switch (symbol.data) {
        .variable => |variable| {
            if (chain.members.len > 0) return null;
            if (tags.unknown.contains(variable))
                return ex.unsupported(span, "a variable a read was stored into where the tags lane cannot follow it (a loop body or step without braces) is not supported as a tag source");
            const set = tags.variables.get(variable) orelse return &.{};
            if (!try allKnown(ex, frame, chain.before)) return null;
            return set;
        },
        .signal => |index| {
            if (frame.signals.items[index].layout != null or chain.members.len > 0) return null;
            const set = try carriedTags(ex, try observe(ex, tags, index));
            if (set.len > 0 and !try allKnown(ex, frame, chain.before)) return null;
            return set;
        },
        .component => |component| {
            if (chain.members.len != 1) return null;
            const template = templateOf(ex, tags, component) orelse return &.{};
            const wire, const input = lane.templates[template].wire(chain.members[0].name) orelse return &.{};
            if (wire.bus or wire.tags.len == 0) return &.{};
            if (!try allKnown(ex, frame, chain.before) or !try allKnown(ex, frame, chain.members[0].indexes)) return null;
            const at = try ex.scratch.alloc(usize, chain.before.len);
            for (chain.before, at) |index, *slot| slot.* = std.math.cast(usize, (try known(ex, frame, index)).?) orelse return null;
            if (at.len != component.dims.len) return null;
            const offset, _ = execute.locate(component.dims, at) orelse return null;
            const cell = component.cells[offset];
            const set = try ex.scratch.alloc(TagValue, wire.tags.len);
            if (input) {
                const pending = tags.cells.get(.{ .component = component, .offset = offset }) orelse return &.{};
                for (pending.inputs) |entry| if (entry.name == wire.name) return entry.tags;
                return &.{};
            }
            const node = cell.node orelse return &.{};
            const recorded = lane.outputs.get(node) orelse
                return ex.unsupported(span, "output tags of a component the tags lane did not run are not supported");
            for (wire.tags, set) |tag, *slot| {
                slot.* = .{ .name = tag, .value = null };
                for (recorded) |output| if (output.signal == wire.name and output.tag == tag) {
                    slot.value = output.value;
                };
            }
            return set;
        },
    }
}

fn allKnown(ex: *Executor, frame: *Frame, indexes: []const api.NodeId) api.Failure!bool {
    for (indexes) |index| if (try known(ex, frame, index) == null) return false;
    return true;
}

/// The value of `id` when known at constraint generation, evaluated with its witness code discarded. A
/// failing evaluation counts as unknown; the statement's own evaluation reports it.
fn known(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?u256 {
    const emitter = &frame.emitter;
    const current = emitter.current;
    const blocks = emitter.blocks.items.len;
    const length = emitter.blocks.items[current].items.len;
    const registers = emitter.registers;
    const locals = emitter.locals;
    const slots = emitter.slots;
    const report = if (ex.report) |out| out.* else null;
    defer {
        emitter.blocks.shrinkRetainingCapacity(blocks);
        emitter.blocks.items[current].shrinkRetainingCapacity(length);
        emitter.current = current;
        emitter.registers = registers;
        emitter.locals = locals;
        emitter.slots = slots;
    }
    const value = ex.eval(frame, id) catch |err| switch (err) {
        error.InvalidSource, error.UnsupportedFeature => {
            if (ex.report) |out| out.* = report.?;
            return null;
        },
        else => return err,
    };
    if (value.dims.len != 0 or value.cells[0].value != .number) return null;
    return value.cells[0].value.number;
}

// ------------------------------------------------------------------ declarations and assignments

fn declare(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId, item: api.Node, declaration: Declaration) api.Failure!bool {
    if (declaration.bus != null) return false;
    if (declaration.tags.len > 0) {
        try declareTagged(ex, tags, item, declaration);
        return true;
    }
    switch (declaration.kind) {
        .component => {
            const initializer = declaration.initializer orelse return false;
            if (declaration.dimensions.len > 0 or declaration.anonymous) return false;
            const template = try relevantCall(lane, ex, initializer) orelse return false;
            var plain = declaration;
            plain.initializer = null;
            try ex.declare(tags.frame, plain, item.span);
            const component = tags.frame.find(try ex.canon(declaration.name, item.span)).?.data.component;
            try create(lane, ex, tags, component, &.{}, template, initializer, item.span);
            return true;
        },
        .variable => {
            if (declaration.initializer == null) return false;
            const assigned = try tagsOf(lane, ex, tags, declaration.initializer.?);
            try dispatch(lane, ex, tags, id);
            const variable = tags.frame.find(try ex.canon(declaration.name, item.span)).?.data.variable;
            // The arrays lane stores an array's zeros before its initializer.
            try storedVariable(lane, ex, tags, variable, .declaration, assigned);
            return true;
        },
        else => return false,
    }
}

/// A tagged signal declaration (`execute_signal_declaration`): an input takes the instance's tag values.
fn declareTagged(ex: *Executor, tags: *FrameTags, item: api.Node, declaration: Declaration) api.Failure!void {
    const frame = tags.frame;
    const span = item.span;
    const values = try ex.scratch.alloc(Expression, declaration.dimensions.len);
    for (declaration.dimensions, values) |dimension, *slot| slot.* = (try ex.single(try ex.eval(frame, dimension), span)).value;
    for (values) |value| if (value != .number) return ex.fail(.unknown_dimension, span);
    const dims = try ex.scratch.alloc(usize, values.len);
    for (values, dims) |value, *slot| slot.* = std.math.cast(usize, value.number) orelse return ex.fail(.array_size_too_big, span);
    const cells = execute.cellCount(dims) catch return ex.fail(.capacity, span);
    if (frame.unknown) return ex.fail(.declaration_in_unknown, span);
    const kind: ir.SignalKind = switch (declaration.kind) {
        .signal_input => .input,
        .signal_output => .output,
        .signal_internal => .intermediate,
        else => return ex.malformed(span),
    };
    const name = try ex.canon(declaration.name, span);
    const states = try ex.scratch.alloc(Assignment, cells);
    @memset(states, if (kind == .input) Assignment{ .assigned = null } else .none);
    const index: u32 = @intCast(frame.signals.items.len);
    try frame.signals.append(ex.scratch, .{ .name = name, .kind = kind, .dims = dims, .first_key = try frame.key(cells), .states = states });
    try frame.symbols.append(ex.scratch, .{ .name = name, .data = .{ .signal = index } });

    const declared = try ex.scratch.alloc(api.NameId, declaration.tags.len);
    for (declaration.tags, declared) |tag, *slot| slot.* = try ex.canon(tag, span);
    const instance: []const TagValue = if (kind == .input) for (tags.inputs) |input| {
        if (input.name == name) break input.tags;
    } else &.{} else &.{};
    const state = try declareTags(ex, declared, cells, kind == .input, instance);
    try tags.signals.put(ex.scratch, index, state);
    tags.active = true;
}

fn assign(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId, item: api.Node, assignment: @FieldType(Data, "assignment")) api.Failure!bool {
    const frame = tags.frame;
    const chain = try chainOf(ex, assignment.target) orelse return false;
    const symbol = frame.find(chain.name) orelse return false;
    switch (symbol.data) {
        .signal => |index| {
            if (frame.signals.items[index].layout != null) return false;
            if (chain.members.len > 0) {
                if (assignment.kind != .variable or chain.members.len != 1) return false;
                try writeTag(ex, tags, index, chain.members[0].name, assignment.value, item.span);
                return true;
            }
            if (assignment.kind == .variable) return false;
            const assigned = if (assignment.kind == .constrain_left or assignment.kind == .constrain_right) try tagsOf(lane, ex, tags, assignment.value) else null;
            const state = try observe(ex, tags, index);
            try dispatch(lane, ex, tags, id);
            const count = try inspect(lane, ex, tags, .{ .signal = index });
            try assignTags(ex, state, assigned orelse &.{}, count);
            if (state.tags.items.len > 0) tags.active = true;
            return true;
        },
        .variable => |variable| {
            if (chain.members.len > 0 or assignment.kind != .variable) return false;
            const assigned = try tagsOf(lane, ex, tags, assignment.value);
            try dispatch(lane, ex, tags, id);
            try storedVariable(lane, ex, tags, variable, if (chain.before.len == 0) .whole else .part, assigned);
            return true;
        },
        .component => |component| {
            if (chain.members.len == 0) {
                if (assignment.kind != .variable) return false;
                const template = try relevantCall(lane, ex, assignment.value) orelse return false;
                const at = try ex.requireKnown(try ex.indexes(frame, chain.before, item.span), item.span);
                try create(lane, ex, tags, component, at, template, assignment.value, item.span);
                return true;
            }
            if (chain.members.len != 1 or assignment.kind == .variable) return false;
            const template = templateOf(ex, tags, component) orelse return false;
            if (!lane.templates[template].tagged_inputs) return false;
            const wire, _ = lane.templates[template].wire(chain.members[0].name) orelse return false;
            if (wire.bus) {
                // Bus inputs are the buses lane's, which cannot wait for this lane's tagged inputs.
                for (0..component.cells.len) |offset| if (tags.cells.get(.{ .component = component, .offset = offset })) |pending| if (!pending.initialized)
                    return ex.unsupported(item.span, "bus inputs of a component waiting for tagged inputs are not supported");
                return false;
            }
            try assignInput(lane, ex, tags, component, template, chain, assignment, item.span);
            return true;
        },
    }
}

/// `perform_assign` to a variable: a complete, known store copies the value's tags, any other clears them.
fn storedVariable(lane: *Lane, ex: *Executor, tags: *FrameTags, variable: *Variable, store: enum { whole, part, declaration }, assigned: ?[]const TagValue) api.Failure!void {
    const count = try inspect(lane, ex, tags, .{ .variable = variable });
    _ = tags.unknown.remove(variable);
    const set = assigned orelse &.{};
    const complete = switch (store) {
        .whole => count == variable.cells.len,
        .part => false,
        .declaration => count == variable.cells.len or count == 2 * variable.cells.len,
    };
    if (!complete or tags.frame.unknown or set.len == 0) {
        _ = tags.variables.remove(variable);
        return;
    }
    try tags.variables.put(ex.scratch, variable, set);
    tags.active = true;
}

/// `x.tag = value` on own signal `index`.
fn writeTag(ex: *Executor, tags: *FrameTags, index: u32, name: api.NameId, value_node: api.NodeId, span: api.Span) api.Failure!void {
    const frame = tags.frame;
    const value = try ex.single(try ex.eval(frame, value_node), span);
    const state = try observe(ex, tags, index);
    try writeTagValue(ex, state, name, value.value, frame.signals.items[index].kind == .input, frame.unknown, span);
}

// ------------------------------------------------------------------ components

/// The template a call to a relevant template names, or null for any other value.
fn relevantCall(lane: *Lane, ex: *Executor, id: api.NodeId) api.Failure!?u32 {
    const item = try ex.get(id);
    if (item.data != .call) return null;
    const callee = try ex.get(item.data.call.callee);
    if (callee.data != .name) return null;
    const template = ex.templateNamed(try ex.canon(callee.data.name, callee.span)) orelse return null;
    return if (lane.templates[template].relevant) template else null;
}

/// `c = T(args)` of a relevant template: created at once (`is_ready_initialize`), or, with tagged inputs,
/// once each of them is assigned.
fn create(lane: *Lane, ex: *Executor, tags: *FrameTags, component: *Component, at: []const usize, template: u32, value_node: api.NodeId, span: api.Span) api.Failure!void {
    const frame = tags.frame;
    const call_node = try ex.get(value_node);
    const params = try arguments(ex, frame, template, call_node);
    if (frame.unknown) return ex.unsupported(span, "components created under unknown conditions are not supported");
    if (at.len != component.dims.len) return ex.unsupported(span, "partial component array assignments are not supported");
    try ex.reserveAnonymous(component, at);
    const offset, _ = execute.locate(component.dims, at) orelse return ex.fail(.out_of_bounds, span);
    const key: CellKey = .{ .component = component, .offset = offset };
    if (component.cells[offset].node != null or tags.cells.contains(key)) return ex.fail(.component_assigned_twice, span);
    tags.active = true;
    const info = lane.templates[template];
    if (!info.tagged_inputs) {
        ex.lend(frame);
        const executed = instantiate(lane, ex, template, params, &.{}, span);
        ex.reclaim(frame);
        const child_index = try executed;
        try reserve(ex, frame, component, at, offset, span);
        try bind(ex, &component.cells[offset], child_index);
        return;
    }
    if (tags.main and !tags.taken and !try laterTakeover(ex, tags, span))
        return ex.unsupported(span, "a component with tagged inputs created where the tags lane cannot check its inputs at the end of main is not supported");
    const inputs = try ex.scratch.alloc(InputTags, info.inputs.len);
    var unassigned: usize = 0;
    for (info.inputs, inputs) |wire, *input| {
        const values = try ex.scratch.alloc(TagValue, wire.tags.len);
        for (wire.tags, values) |tag, *slot| slot.* = .{ .name = tag, .value = null };
        input.* = .{ .name = wire.name, .tags = values };
        if (wire.tags.len > 0) unassigned += 1;
    }
    const pending = try ex.scratch.create(CellTags);
    pending.* = .{ .template = template, .params = params, .span = span, .component = component, .at = at, .offset = offset, .inputs = inputs, .unassigned = unassigned };
    try tags.cells.put(ex.scratch, key, pending);
    // The witness creates the slot here, so input stores waiting in any block follow it.
    try reserve(ex, frame, component, at, offset, span);
}

/// The arguments of a template call (`execute_call`), each cell known.
fn arguments(ex: *Executor, frame: *Frame, template: u32, call_node: api.Node) api.Failure![]const Value {
    const call = call_node.data.call;
    if (call.arguments.len != ex.templates.items[template].parameters.len) return ex.malformed(call_node.span);
    const values = try ex.scratch.alloc(Value, call.arguments.len);
    for (call.arguments, values) |argument, *value| {
        value.* = try ex.eval(frame, argument);
        for (value.cells) |cell| if (cell.value != .number) return ex.fail(.unknown_template, call_node.span);
    }
    return values;
}

/// Whether main's body has a statement surely offered to this lane after the one containing `span`, where
/// the lane takes over the rest of the body and checks its components at its end.
fn laterTakeover(ex: *Executor, tags: *FrameTags, span: api.Span) api.Failure!bool {
    const body = (try ex.get(ex.templates.items[tags.frame.template].body)).data.block;
    var after = false;
    for (body) |id| {
        const item = try ex.get(id);
        if (after and try offered(ex, body, item)) return true;
        if (item.span.source == span.source and item.span.start <= span.start and span.end <= item.span.end) after = true;
    }
    return false;
}

/// Whether a statement of main's body reaches this lane: no earlier lane takes it.
fn offered(ex: *Executor, body: []const api.NodeId, item: api.Node) api.Failure!bool {
    return switch (item.data) {
        .constraint, .assert_statement, .log_statement, .if_statement, .block, .initialization => true,
        .declaration => |declaration| declaration.tags.len > 0 or declaration.bus != null or
            (declaration.dimensions.len == 0 and !declaration.anonymous and (declaration.kind != .component or declaration.initializer == null)),
        .assignment => |assignment| blk: {
            const target = try ex.get(assignment.target);
            const value = try ex.get(assignment.value);
            const name = switch (target.data) {
                .name => |name| name,
                .member => |access| inner: {
                    const base = try ex.get(access.base);
                    if (base.data != .name) break :blk false;
                    // A component's input: no earlier lane takes it.
                    break :inner base.data.name;
                },
                else => break :blk false,
            };
            const kind = try declaredKind(ex, body, try ex.canon(name, target.span)) orelse break :blk false;
            if (target.data == .member) break :blk kind == .component;
            break :blk kind != .variable and kind != .component and assignment.kind != .variable and value.data != .index and value.data != .conditional;
        },
        else => false,
    };
}

fn declaredKind(ex: *Executor, body: []const api.NodeId, name: api.NameId) api.Failure!?api.DeclarationKind {
    for (body) |id| {
        const item = try ex.get(id);
        if (item.data == .declaration and item.data.declaration.bus == null and try ex.canon(item.data.declaration.name, item.span) == name)
            return item.data.declaration.kind;
    }
    return null;
}

/// The core's `createComponent` up to the child: the slot, the connexion and the witness creation.
fn reserve(ex: *Executor, frame: *Frame, component: *Component, at: []const usize, offset: usize, span: api.Span) api.Failure!void {
    const slot = frame.emitter.slots;
    frame.emitter.slots += 1;
    component.cells[offset] = .{ .slot = slot, .span = span };
    try frame.slots.append(ex.scratch, @intCast(frame.links.items.len));
    try frame.links.append(ex.scratch, .{ .component = component, .name = ex.nameText(component.name), .indexes = at, .cell = @intCast(offset) });
    try frame.emitter.emit(ex.scratch, .{ .create_component = .{ .slot = @fromBackingInt(slot), .span = span } });
}

/// Binds a reserved cell to its executed child: input states, keys and the inputs left.
fn bind(ex: *Executor, cell: *ComponentCell, child_index: u32) api.Failure!void {
    const child = ex.nodes.items[child_index];
    const inputs = try ex.scratch.alloc(Assignment, child.locals.len);
    for (inputs, child.locals) |*state, local| state.* = if (local.kind == .input) .none else .{ .assigned = null };
    const keys = try ex.scratch.alloc(u32, child.locals.len);
    @memset(keys, 0);
    cell.node = child_index;
    cell.inputs = inputs;
    cell.keys = keys;
    cell.remaining = child.inputs;
}

/// `execute_template_call`: an instance is reused when template, parameters and input tag values are equal
/// (`identify_node`). The key is the core's (one entry per scalar parameter) or, with an array argument, the
/// arrays lane's (per parameter its dimension count, lengths and cells). Input tag values extend it after
/// the lane marker, per tagged input in declaration order and per tag by spelling: zero for no value, else
/// one and the value.
fn instantiate(lane: *Lane, ex: *Executor, template: u32, params: []const Value, inputs: []const InputTags, span: api.Span) api.Failure!u32 {
    var key: std.ArrayList(u256) = .empty;
    const arrays = for (params) |value| {
        if (value.dims.len != 0) break true;
    } else false;
    for (params) |value| {
        if (arrays) {
            try key.append(ex.scratch, value.dims.len);
            for (value.dims) |length| try key.append(ex.scratch, length);
        }
        for (value.cells) |cell| try key.append(ex.scratch, cell.value.number);
    }
    if (lane.templates[template].tagged_inputs) {
        try key.appendSlice(ex.scratch, &.{ std.math.maxInt(u256), @backingInt(api.features.Lane.tags) });
        for (inputs) |input| for (input.tags) |tag| {
            if (tag.value) |value| try key.appendSlice(ex.scratch, &.{ 1, value }) else try key.append(ex.scratch, 0);
        };
    }
    for (ex.nodes.items, 0..) |existing, index| {
        if (existing.template == template and std.mem.eql(u256, existing.params, key.items)) return @intCast(index);
    }
    try ex.enter(span);
    defer ex.leave();
    const definition = ex.templates.items[template];
    var frame: Frame = .{ .template = template, .params = key.items, .public = &.{}, .is_main = false };
    ex.adopt(&frame);
    defer ex.release(&frame);
    _ = try frame.emitter.block(ex.scratch);
    try frame.marks.append(ex.scratch, 0);
    for (definition.parameters, params) |name, value| {
        const variable = try ex.scratch.create(Variable);
        const cells = try ex.scratch.alloc(Expression, value.cells.len);
        variable.* = .{ .dims = try ex.scratch.dupe(usize, value.dims), .cells = cells, .first_local = try frame.emitter.local(cells.len) };
        for (cells, value.cells, 0..) |*slot, cell, position| {
            slot.* = .{ .number = cell.value.number };
            const register = try ex.constant(&frame, cell.value.number);
            try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(variable.first_local + @as(u32, @intCast(position))), .value = register } });
        }
        try frame.symbols.append(ex.scratch, .{ .name = try ex.canon(name, span), .data = .{ .variable = variable } });
    }
    const tags = try ex.scratch.create(FrameTags);
    tags.* = .{ .frame = &frame, .inputs = inputs };
    try lane.frames.append(ex.scratch, tags);
    defer _ = lane.frames.pop();
    const body = try ex.get(definition.body);
    if (body.data != .block) return ex.malformed(body.span);
    for (body.data.block) |item| {
        if (frame.returned != null) break;
        try run(lane, ex, tags, item);
    }
    try reconcile(lane, ex, tags);
    try checkComponents(lane, ex, tags);
    // `environment_get_value_tags_signal` over the outputs: valued tags the user defined.
    var outputs: std.ArrayList(OutputTag) = .empty;
    for (frame.signals.items, 0..) |signal, index| {
        if (signal.kind != .output or signal.layout != null) continue;
        const state = try observe(ex, tags, @intCast(index));
        for (state.tags.items) |tag| if (tag.value) |value| if (tag.defined and (tag.value_defined or state.remaining == 0)) {
            try outputs.append(ex.scratch, .{ .signal = signal.name, .tag = tag.name, .value = value });
        };
    }
    const index = try ex.finish(&frame);
    try lane.outputs.put(ex.scratch, index, outputs.items);
    return index;
}

/// `environment_check_all_components_assigned`, in declaration order: a created component, or one waiting
/// for tagged inputs, with an input left unassigned.
fn checkComponents(lane: *Lane, ex: *Executor, tags: *FrameTags) api.Failure!void {
    _ = lane;
    for (tags.frame.components.items) |component| {
        for (component.cells, 0..) |cell, offset| {
            if (tags.cells.get(.{ .component = component, .offset = offset })) |pending| {
                if (!pending.initialized) return ex.fail(.unassigned_component_inputs, pending.span);
            }
            if (cell.node != null and cell.remaining != 0) return ex.fail(.unassigned_component_inputs, cell.span);
        }
    }
}

/// `c.in <== value` on a component whose template has tagged inputs: the tags are checked
/// (`handle_tag_assignment_no_init` or `_init`); before creation the assignment waits in the cell's queue.
fn assignInput(lane: *Lane, ex: *Executor, tags: *FrameTags, component: *Component, template: u32, chain: Chain, assignment: @FieldType(Data, "assignment"), span: api.Span) api.Failure!void {
    const frame = tags.frame;
    const origin: ir.Origin = if (assignment.kind == .witness_left or assignment.kind == .witness_right) .witness else .constrained;
    const member = chain.members[0];
    const before = try ex.requireKnown(try ex.indexes(frame, chain.before, span), span);
    const after = try ex.requireKnown(try ex.indexes(frame, member.indexes, span), span);
    const assigned: []const TagValue = if (origin == .constrained) (try tagsOf(lane, ex, tags, assignment.value)) orelse &.{} else &.{};
    const value = try ex.eval(frame, assignment.value);
    const state = try ex.currentState(frame, span);
    _ = try ex.componentCell(component, before, span);
    const offset, _ = execute.locate(component.dims, before).?;
    const cell = &component.cells[offset];
    const pending = tags.cells.get(.{ .component = component, .offset = offset });
    const wire, const input = lane.templates[template].wire(member.name) orelse return ex.malformed(span);
    var keys: []const u32 = undefined;
    if (pending != null and !pending.?.initialized) {
        const waiting = pending.?;
        if (!input) return ex.fail(.assignment_output, span);
        if (wire.tags.len > 0) try checkInputTags(ex, waiting, wire.name, assigned, span);
        // Keys now only for the constraint's cells; a `<--` store takes the cell's key when it lands.
        const fresh = try ex.scratch.alloc(u32, if (origin == .constrained) value.cells.len else 0);
        for (fresh) |*slot| slot.* = try frame.key(1);
        keys = fresh;
        try waiting.queue.append(ex.scratch, .{
            .member = member.name,
            .after = after,
            .dims = value.dims,
            .cells = value.cells,
            .keys = fresh,
            .state = state,
            .origin = origin,
            .unknown = frame.unknown,
            .block = frame.emitter.current,
            .span = span,
        });
        if (waiting.unassigned == 0) try initialize(lane, ex, tags, waiting);
    } else {
        const child_index = cell.node orelse return ex.unsupported(span, "assignments to components before their creation are not supported");
        if (!input) return ex.fail(.assignment_output, span);
        if (wire.tags.len > 0) {
            const created = pending orelse return ex.unsupported(span, "tagged inputs of a component the tags lane did not create are not supported");
            for (created.inputs) |entry| if (entry.name == wire.name) for (entry.tags) |tag| {
                const new = lookup(assigned, tag.name) orelse return ex.fail(.missing_tags, span);
                if (!sameValue(new.value, tag.value)) return ex.fail(.tag_input_twice, span);
            };
        }
        keys = try storeInput(ex, frame, cell, child_index, .{
            .member = member.name,
            .after = after,
            .dims = value.dims,
            .cells = value.cells,
            .keys = &.{},
            .state = state,
            .origin = origin,
            .unknown = frame.unknown,
            .block = frame.emitter.current,
            .span = span,
        });
    }
    if (origin != .constrained) return;
    if (frame.unknown) return ex.fail(.constraint_in_unknown, span);
    for (value.cells, keys) |item, key| {
        if (item.value == .non_quadratic) return ex.fail(.non_quadratic, span);
        const difference = algebra.expression.sub(ex.scratch, .{ .signal = @fromBackingInt(key) }, item.value) catch |err| return ex.arithmetic(err, span);
        try ex.addRow(frame, difference, span);
    }
}

/// `handle_tag_assignment_no_init`: the first assignment to a tagged input sets its tag values, later ones
/// must repeat them.
fn checkInputTags(ex: *Executor, pending: *CellTags, name: api.NameId, assigned: []const TagValue, span: api.Span) api.Failure!void {
    for (pending.inputs) |*input| {
        if (input.name != name) continue;
        const first = !input.assigned;
        if (first) {
            input.assigned = true;
            pending.unassigned -= 1;
        }
        for (input.tags) |*tag| {
            const new = lookup(assigned, tag.name) orelse return ex.fail(.missing_tags, span);
            if (first) {
                tag.value = new.value;
            } else if (!sameValue(new.value, tag.value)) return ex.fail(.tag_input_twice, span);
        }
        return;
    }
}

/// Runs a component whose tagged inputs are all assigned (`execute_template_call_complete` with the
/// collected tag values), links it and replays the queued input assignments.
fn initialize(lane: *Lane, ex: *Executor, tags: *FrameTags, pending: *CellTags) api.Failure!void {
    const frame = tags.frame;
    ex.lend(frame);
    const executed = instantiate(lane, ex, pending.template, pending.params, pending.inputs, pending.span);
    ex.reclaim(frame);
    const child_index = try executed;
    const cell = &pending.component.cells[pending.offset];
    try bind(ex, cell, child_index);
    pending.initialized = true;
    for (pending.queue.items) |entry| _ = try storeInput(ex, frame, cell, child_index, entry);
}

/// The core's assignment to a created component's input: checks, assignment states, keys and witness
/// stores. Queued assignments keep the keys their constraints already use.
fn storeInput(ex: *Executor, frame: *Frame, cell: *ComponentCell, child_index: u32, entry: Queued) api.Failure![]const u32 {
    const child = ex.nodes.items[child_index];
    const declared = child.find(entry.member) orelse return ex.malformed(entry.span);
    if (declared.kind != .input) return ex.fail(.assignment_output, entry.span);
    _ = try ex.checkDims(declared.dims, entry.after, entry.dims, entry.span);
    const offset, _ = execute.locate(declared.dims, entry.after).?;
    const first = declared.first + @as(u32, @intCast(offset));
    try ex.markAssigned(cell.inputs[first .. first + entry.cells.len], entry.state, entry.span);
    const keys = try ex.scratch.alloc(u32, entry.cells.len);
    for (keys, entry.cells, 0..) |*slot, item, position| {
        const local = first + @as(u32, @intCast(position));
        if (entry.keys.len > 0) {
            if (cell.keys[local] != 0 and cell.keys[local] != entry.keys[position])
                return ex.unsupported(entry.span, "an input assigned twice before its component with tagged inputs is created is not supported");
            cell.keys[local] = entry.keys[position];
            slot.* = entry.keys[position];
        } else {
            slot.* = try Executor.componentKey(frame, cell, local);
        }
        cell.remaining -|= 1;
        const trigger: ir.Trigger = if (entry.unknown) .unknown else if (cell.remaining == 0) .last else .not_last;
        // A waiting store goes to the end of the block it was made in, after the slot's creation.
        try frame.emitter.blocks.items[entry.block].append(ex.scratch, .{ .store_signal = .{
            .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = local },
            .value = item.register,
            .origin = entry.origin,
            .trigger = trigger,
            .span = entry.span,
        } });
    }
    return keys;
}

/// `MissingInputTags`: a signal of a component read before each of its tagged inputs is assigned.
fn missingTags(ex: *Executor, span: api.Span) api.Failure {
    const err = ex.fail(.missing_inputs, span);
    if (ex.report) |out| out.diagnostic.message = "Exception caused by invalid access: trying to access to a signal of a component with not all its inputs with tags initialized.";
    return err;
}

/// `c.out.tag` (`get_tag_value`): the component must be complete, and the tag valued by its instance.
fn readComponentTag(lane: *Lane, ex: *Executor, tags: *FrameTags, component: *Component, chain: Chain, span: api.Span) api.Failure!u256 {
    const frame = tags.frame;
    const at = try ex.requireKnown(try ex.indexes(frame, chain.before, span), span);
    const cell = try ex.componentCell(component, at, span);
    const offset, _ = execute.locate(component.dims, at).?;
    if (tags.cells.get(.{ .component = component, .offset = offset })) |pending| if (!pending.initialized) return missingTags(ex, span);
    const child_index = cell.node orelse return ex.fail(.uninitialized_component, span);
    const child = ex.nodes.items[child_index];
    const declared = child.find(chain.members[0].name) orelse return ex.malformed(span);
    if (declared.kind == .output and cell.remaining != 0) return ex.fail(.missing_inputs, span);
    const recorded = lane.outputs.get(child_index) orelse return ex.unsupported(span, "output tags of a component the tags lane did not run are not supported");
    for (recorded) |output| if (output.signal == chain.members[0].name and output.tag == chain.members[1].name) return output.value;
    return ex.fail(.tag_not_initialized, span);
}
