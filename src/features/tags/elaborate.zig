//! B20 elaboration after constraint_generation at the pinned revision (execute.rs `perform_assign`,
//! `execute_signal`, `execute_component`, `execute_template_call`; assignment_utils.rs tag propagation;
//! component_representation.rs deferred creation): tag values and their propagation through signal,
//! variable and component input assignments, tag reads and writes, and components with tagged inputs, which
//! run once every tagged input is assigned and are specialized by the input tag values.
//!
//! The lane runs the body of every template that declares a tagged signal or bus (a bus with tagged fields
//! included) or creates such a template, and follows main's body from its first statement; dispatched before
//! the arrays lane, it is offered every statement of those bodies, loop bodies included. The frame-end hook
//! checks main's components. Bus tag states and bus inputs of waiting components are the buses lane's, through
//! the API below.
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

/// `TagWire`: the tags a value carries and, for a bus value, those of each field by spelling (null for a
/// signal). The input wires of a component mark which tagged nodes were assigned.
pub const TagWire = struct { tags: []TagValue = &.{}, fields: ?[]WireField = null, assigned: bool = false };
pub const WireField = struct { name: api.NameId, wire: TagWire };

/// `BusTagInfo`: the tag state of a bus signal, a bus field or a signal field of a bus, the cells it has
/// per element of its parent and its fields' states by spelling.
pub const BusTags = struct { state: *TagState, size: usize, fields: []FieldTags };
pub const FieldTags = struct { name: api.NameId, tags: *BusTags };

/// A field of a bus definition, with its tags sorted, and the bus of a bus field.
const BusField = struct { name: api.NameId, tags: []const api.NameId, bus: ?u32 };

/// A bus definition: its fields by spelling, and whether a field declares tags at any depth.
const BusInfo = struct { name: api.NameId, fields: []BusField, tagged: bool = false };

/// An input or output declaration of a template, with its tags sorted and the bus of a bus wire.
const Wire = struct { name: api.NameId, tags: []const api.NameId, bus: ?u32 };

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
pub const InputTags = struct { name: api.NameId, wire: TagWire };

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
    /// A bus read through unknown indexes the reference stores as a signal into a bus input: `AssignmentOutput`.
    misplaced: bool = false,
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
    /// Tagged inputs and input bus fields not assigned yet (`unassigned_tags`).
    unassigned: usize,
    queue: std.ArrayList(Queued) = .empty,
    /// Whole bus inputs and input bus fields waiting for creation (`to_assign_input_buses` and
    /// `to_assign_input_bus_fields`), stored by the buses lane.
    buses: std.ArrayList(Deferred) = .empty,
    fields: std.ArrayList(Deferred) = .empty,
    initialized: bool = false,
};

/// A component cell waiting for its tagged inputs.
pub const Pending = CellTags;

/// An input store another lane defers until its component exists: `replay` performs it on the created cell
/// bound to child node `child`, reporting failures at `span`, the statement that completed the tagged inputs.
pub const Deferred = struct {
    context: *anyopaque,
    replay: *const fn (context: *anyopaque, ex: *Executor, frame: *Frame, cell: *ComponentCell, child: u32, span: api.Span) api.Failure!void,
};

const CellKey = struct { component: *Component, offset: usize };

/// A template body this lane runs.
const FrameTags = struct {
    frame: *Frame,
    /// Tag values of the instance's inputs, empty for main.
    inputs: []const InputTags,
    signals: std.AutoHashMapUnmanaged(u32, *TagState) = .empty,
    /// Tag states of bus signals, which the buses lane declares and updates.
    buses: std.AutoHashMapUnmanaged(u32, *BusTags) = .empty,
    variables: std.AutoHashMapUnmanaged(*Variable, []const TagValue) = .empty,
    cells: std.AutoHashMapUnmanaged(CellKey, *CellTags) = .empty,
    /// Witness instructions already counted, per block.
    marks: std.ArrayList(usize) = .empty,
    /// Set once a value can carry tags in this body.
    active: bool = false,
    /// Tag reads in arms of inline switches with an unknown condition still without a value (`armRead`).
    arms: std.ArrayList(ArmTag) = .empty,
};

/// A tag an arm of an inline switch with an unknown condition reads: of own signal or bus `index`, or of
/// `member` of the component cell at `offset`, then the fields down to the tagged one and the tag (`path`).
pub const ArmRead = union(enum) {
    own: struct { index: u32, path: []const api.NameId },
    component: struct { component: *Component, offset: usize, member: api.NameId, path: []const api.NameId },
};

/// An `ArmRead` whose tag has no value yet, and the constant at `register` that its value replaces.
const ArmTag = struct { read: ArmRead, register: ir.Register, span: api.Span };

/// Output tag values of an executed instance (`signal_to_tags`): the output, the fields down to the tagged
/// one and the tag.
const OutputTag = struct { signal: api.NameId, fields: []const api.NameId = &.{}, tag: api.NameId, value: u256 };

const Lane = struct {
    tagged: bool,
    templates: []TemplateInfo,
    buses: []BusInfo = &.{},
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
        .declaration => |declaration| if (declaration.tags.len > 0) {
            lane.tagged = true;
        },
        else => {},
    };
    if (!lane.tagged) return lane;
    lane.buses = try scanBuses(ex);
    const count = ex.templates.items.len;
    lane.templates = try ex.scratch.alloc(TemplateInfo, count);
    const calls = try ex.scratch.alloc(std.ArrayList(u32), count);
    for (ex.templates.items, lane.templates, calls) |template, *info, *called| {
        var scan: Scan = .{};
        called.* = .empty;
        try scanTemplate(lane, ex, template.body, &scan, called);
        info.* = .{ .inputs = scan.inputs.items, .outputs = scan.outputs.items, .relevant = scan.declares, .tagged_inputs = false };
        for (scan.inputs.items) |input| if (wireTagged(lane, input)) {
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

/// Bus definitions in root order, their fields by spelling, and which declare tags at any depth.
fn scanBuses(ex: *Executor) api.Failure![]BusInfo {
    var buses: std.ArrayList(BusInfo) = .empty;
    var bodies: std.ArrayList(api.NodeId) = .empty;
    for (ex.program.roots) |root| {
        const item = try ex.get(root);
        if (item.data != .bus_definition) continue;
        try buses.append(ex.scratch, .{ .name = try ex.canon(item.data.bus_definition.name, item.span), .fields = &.{} });
        try bodies.append(ex.scratch, item.data.bus_definition.body);
    }
    for (buses.items, bodies.items) |*bus, body| {
        var fields: std.ArrayList(BusField) = .empty;
        try scanFields(ex, buses.items, body, &fields);
        std.mem.sort(BusField, fields.items, ex, struct {
            fn less(context: *Executor, a: BusField, b: BusField) bool {
                return nameLess(context, a.name, b.name);
            }
        }.less);
        bus.fields = fields.items;
        for (fields.items) |item| if (item.tags.len > 0) {
            bus.tagged = true;
        };
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (buses.items) |*bus| {
            if (bus.tagged) continue;
            for (bus.fields) |item| if (item.bus) |inner| if (buses.items[inner].tagged) {
                bus.tagged = true;
                changed = true;
            };
        }
    }
    return buses.items;
}

fn scanFields(ex: *Executor, buses: []const BusInfo, id: api.NodeId, fields: *std.ArrayList(BusField)) api.Failure!void {
    const item = try ex.get(id);
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| try scanFields(ex, buses, inner, fields),
        .declaration => |declaration| try fields.append(ex.scratch, .{
            .name = try ex.canon(declaration.name, item.span),
            .tags = try sortedTags(ex, declaration.tags, item.span),
            .bus = if (declaration.bus) |bus| try busNamed(ex, buses, bus) else null,
        }),
        else => {},
    }
}

/// The bus a bus type node (a name or a call) names.
fn busNamed(ex: *Executor, buses: []const BusInfo, type_node: api.NodeId) api.Failure!?u32 {
    const item = try ex.get(type_node);
    const callee = try ex.get(switch (item.data) {
        .name => type_node,
        .call => |call| call.callee,
        else => return null,
    });
    if (callee.data != .name) return null;
    const name = try ex.canon(callee.data.name, callee.span);
    for (buses, 0..) |bus, index| if (bus.name == name) return @intCast(index);
    return null;
}

fn sortedTags(ex: *Executor, tags: []const api.NameId, span: api.Span) api.Failure![]const api.NameId {
    const names = try ex.scratch.alloc(api.NameId, tags.len);
    for (tags, names) |tag, *slot| slot.* = try ex.canon(tag, span);
    sortNames(ex, names);
    return names;
}

/// Whether a wire declares tags or its bus has tagged fields.
fn wireTagged(lane: *Lane, wire: Wire) bool {
    return wire.tags.len > 0 or (wire.bus != null and lane.buses[wire.bus.?].tagged);
}

/// Wires (`fill_inputs_and_outputs`: blocks and branches), tagged declarations and template calls anywhere.
fn scanTemplate(lane: *Lane, ex: *Executor, id: api.NodeId, scan: *Scan, calls: *std.ArrayList(u32)) api.Failure!void {
    const item = try ex.get(id);
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| try scanTemplate(lane, ex, inner, scan, calls),
        .if_statement => |branch| {
            try scanCalls(ex, branch.condition, calls);
            try scanTemplate(lane, ex, branch.yes, scan, calls);
            if (branch.no) |no| try scanTemplate(lane, ex, no, scan, calls);
        },
        .declaration => |declaration| {
            const wire: Wire = .{
                .name = try ex.canon(declaration.name, item.span),
                .tags = try sortedTags(ex, declaration.tags, item.span),
                .bus = if (declaration.bus) |bus| try busNamed(ex, lane.buses, bus) else null,
            };
            if (wireTagged(lane, wire)) scan.declares = true;
            if (declaration.kind == .signal_input or declaration.kind == .signal_output)
                try (if (declaration.kind == .signal_input) &scan.inputs else &scan.outputs).append(ex.scratch, wire);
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
    tags.* = .{ .frame = frame, .inputs = &.{} };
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
    return handle(lane, ex, tags, id);
}

/// The end of main's body (`environment_check_all_components_assigned`), components waiting for tagged
/// inputs included. Other bodies this lane runs are checked where it runs them.
pub fn finish(_: ?*anyopaque, ex: *Executor, frame: *Frame) api.Failure!void {
    const lane = try laneOf(ex);
    if (!lane.tagged or !frame.is_main) return;
    const tags = try frameOf(lane, ex, frame) orelse return;
    try checkComponents(lane, ex, tags);
    try resolveArms(lane, ex, tags);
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
            if (chain.members.len == 1 and chain.before.len == component.dims.len) {
                // A signal of a component still waiting for tagged inputs (`check_initialized_inputs`).
                const tags = try frameOf(lane, ex, frame) orelse return null;
                if (try pendingCell(ex, tags, component, chain.before)) |pending| if (!pending.initialized and frame.speculative == 0) return missingTags(ex, pending, item.span);
            }
            if (chain.members.len < 2 or try busWire(lane, ex, frame, chain.name, component, chain.members[0].name)) return null;
        },
        .variable => return null,
    }
    if (frame.arms != 0) {
        const path = try ex.scratch.alloc(api.NameId, chain.members.len);
        for (chain.members, path) |member, *name| name.* = member.name;
        return try armRead(ex, frame, switch (symbol.data) {
            .signal => |index| .{ .own = .{ .index = index, .path = path } },
            .component => |component| .{ .component = .{ .component = component, .offset = try armOffset(ex, frame, component, chain.before, item.span), .member = path[0], .path = path[1..] } },
            .variable => unreachable,
        }, item.span);
    }
    const tags = try frameOf(lane, ex, frame) orelse return ex.unsupported(item.span, "tags in a template the tags lane does not run are not supported");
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
    // `Analysis::reached` for a statement the core's walk may never see (B39).
    if (ex.observer()) |o| try o.statement(o.context, tags.frame, id);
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
    try sync(ex, tags);
    try ex.enter(item.span);
    defer ex.leave();
    switch (item.data) {
        .block => |items| {
            try frame.marks.append(ex.scratch, frame.symbols.items.len);
            for (items) |inner| {
                if (frame.returned != null) break;
                try run(lane, ex, tags, inner);
            }
            frame.truncate(frame.marks.pop().?);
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

/// Whether `member` of `component` is a bus. With its `name`, a component no cell of which is created or
/// waiting yet asks the template the body creates it with later (`Executor.laterWire`).
fn busWire(lane: *Lane, ex: *Executor, frame: *Frame, name: ?api.NameId, component: *Component, member: api.NameId) api.Failure!bool {
    const tags = try frameOf(lane, ex, frame);
    const template = templateOf(ex, tags, component) orelse {
        const later = try ex.laterWire(frame, name orelse return false, &.{member}) orelse return false;
        return later.bus;
    };
    const wire, _ = lane.templates[template].wire(member) orelse return false;
    return wire.bus != null;
}

// ------------------------------------------------------------------ stored cells

/// Skips the witness code emitted before the statement being handled.
fn sync(ex: *Executor, tags: *FrameTags) api.Failure!void {
    _ = try inspect(ex, tags, .none);
}

const Target = union(enum) { none, signal: u32, variable: *Variable };

/// The cells of `target` the witness code emitted since the last call stores.
fn inspect(ex: *Executor, tags: *FrameTags, target: Target) api.Failure!usize {
    const frame = tags.frame;
    const blocks = frame.emitter.blocks.items;
    if (tags.marks.items.len > blocks.len) tags.marks.shrinkRetainingCapacity(blocks.len);
    while (tags.marks.items.len < blocks.len) try tags.marks.append(ex.scratch, 0);
    var count: usize = 0;
    for (blocks, tags.marks.items) |list, *mark| {
        if (mark.* > list.items.len) mark.* = list.items.len;
        const start = mark.*;
        mark.* = list.items.len;
        for (list.items[start..]) |instruction| switch (instruction) {
            .store_signal => |op| if (target == .signal and op.signal.owner == .self and signalAt(frame, op.signal.offset) == target.signal) {
                count += 1;
            },
            .store_local => |op| if (target == .variable and within(target.variable, @intCast(op.local.index()))) {
                count += 1;
            },
            else => {},
        };
    }
    return count;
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

// ------------------------------------------------------------------ signal tags

/// The tag state of own signal `index`, created on first use.
fn observe(ex: *Executor, tags: *FrameTags, index: u32) api.Failure!*TagState {
    if (tags.signals.get(index)) |state| return state;
    const signal = tags.frame.signals.items[index];
    const instance: []const TagValue = if (signal.kind == .input) for (tags.inputs) |input| {
        if (input.name == signal.name) break input.wire.tags;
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

// ------------------------------------------------------------------ bus tags

/// The state of field `name` of a bus state.
pub fn fieldTags(state: *BusTags, name: api.NameId) ?*BusTags {
    for (state.fields) |item| if (item.name == name) return item.tags;
    return null;
}

/// A bus state (`environment_shortcut_add_bus_*`, `collect_info_tags`): the `declared` tags without values,
/// `cells` cells to assign (none and initialized for an input), `size` cells per element of its parent and
/// the fields' states, sorted here.
pub fn declareBus(ex: *Executor, declared: []const api.NameId, cells: usize, size: usize, input: bool, fields: []FieldTags) api.Failure!*BusTags {
    const state = try ex.scratch.create(BusTags);
    std.mem.sort(FieldTags, fields, ex, struct {
        fn less(context: *Executor, a: FieldTags, b: FieldTags) bool {
            return nameLess(context, a.name, b.name);
        }
    }.less);
    state.* = .{ .state = try declareTags(ex, declared, cells, input, &.{}), .size = size, .fields = fields };
    return state;
}

/// `generate_tags_data`: the state of an input bus from the wire its instance received, complete.
pub fn busFromWire(ex: *Executor, wire: TagWire) api.Failure!*BusTags {
    const names = try ex.scratch.alloc(api.NameId, wire.tags.len);
    for (wire.tags, names) |tag, *slot| slot.* = tag.name;
    const fields = try ex.scratch.alloc(FieldTags, if (wire.fields) |items| items.len else 0);
    for (wire.fields orelse &.{}, fields) |item, *slot| slot.* = .{ .name = item.name, .tags = try busFromWire(ex, item.wire) };
    const state = try ex.scratch.create(BusTags);
    state.* = .{ .state = try declareTags(ex, names, 0, true, wire.tags), .size = 0, .fields = fields };
    return state;
}

/// `compute_propagated_tags_bus`: the tags a read of the bus or field carries, fields included.
pub fn carriedWire(ex: *Executor, state: *BusTags) api.Failure!TagWire {
    const fields = try ex.scratch.alloc(WireField, state.fields.len);
    for (state.fields, fields) |item, *slot| slot.* = .{ .name = item.name, .wire = try carriedWire(ex, item.tags) };
    return .{ .tags = @constCast(try carriedTags(ex, state.state)), .fields = fields };
}

/// `perform_tag_propagation_bus`: an assignment of `inserts` elements carrying `assigned`, each field
/// receiving its own tags, if any, over its cells.
pub fn propagateBus(ex: *Executor, state: *BusTags, assigned: TagWire, inserts: usize) api.Failure!void {
    try assignTags(ex, state.state, assigned.tags, inserts);
    for (state.fields) |item| {
        const inner: TagWire = if (wireField(assigned, item.name)) |found| found.* else .{};
        try propagateBus(ex, item.tags, inner, std.math.mul(usize, item.tags.size, inserts) catch return error.CapacityExceeded);
    }
}

/// Whether this lane runs `frame` and keeps the tag states of its buses.
pub fn tracked(ex: *Executor, frame: *Frame) api.Failure!bool {
    const lane = try laneOf(ex);
    return lane.tagged and try frameOf(lane, ex, frame) != null;
}

/// The tag state of own bus signal `signal` in a frame this lane runs.
pub fn busTags(ex: *Executor, frame: *Frame, signal: u32) api.Failure!?*BusTags {
    const lane = try laneOf(ex);
    if (!lane.tagged) return null;
    const tags = try frameOf(lane, ex, frame) orelse return null;
    return tags.buses.get(signal);
}

pub fn putBusTags(ex: *Executor, frame: *Frame, signal: u32, state: *BusTags) api.Failure!void {
    const lane = try laneOf(ex);
    const tags = try frameOf(lane, ex, frame) orelse return;
    try tags.buses.put(ex.scratch, signal, state);
    tags.active = true;
}

/// The wire input `name` of the instance `frame` runs received (`tag_instances`), null for main.
pub fn inputWire(ex: *Executor, frame: *Frame, name: api.NameId) api.Failure!?TagWire {
    const lane = try laneOf(ex);
    if (!lane.tagged or frame.is_main) return null;
    const tags = try frameOf(lane, ex, frame) orelse return null;
    for (tags.inputs) |input| if (input.name == name) return input.wire;
    const wire, _ = lane.templates[frame.template].wire(name) orelse return null;
    return try skeleton(lane, ex, wire.tags, wire.bus);
}

/// The `TagWire` the value of `id` carries in a frame this lane runs, null when it carries none.
pub fn valueWire(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?TagWire {
    const lane = try laneOf(ex);
    if (!lane.tagged) return null;
    const tags = try frameOf(lane, ex, frame) orelse return null;
    const item = try ex.get(id);
    switch (item.data) {
        .name, .index, .member => return chainWire(lane, ex, tags, id),
        // `ArrayInLine`: the elements' wires joined, none when an element carries none.
        .array_literal => |elements| {
            var result: ?TagWire = null;
            for (elements) |element| {
                const next = try valueWire(ex, frame, element) orelse return null;
                result = if (result) |joined| try joinWire(ex, joined, next, item.span) else next;
            }
            return result;
        },
        else => return if (try tagsOf(lane, ex, tags, id)) |set| .{ .tags = @constCast(set) } else null,
    }
}

/// `join_tags_propagation`: the tags both wires carry with the same value, field by field.
fn joinWire(ex: *Executor, first: TagWire, next: TagWire, span: api.Span) api.Failure!TagWire {
    var joined: std.ArrayList(TagValue) = .empty;
    for (first.tags) |tag| if (lookup(next.tags, tag.name)) |other| if (sameValue(other.value, tag.value)) try joined.append(ex.scratch, tag);
    const fields = first.fields orelse return .{ .tags = joined.items };
    if (fields.len == 0) return .{ .tags = joined.items };
    const result = try ex.scratch.alloc(WireField, fields.len);
    for (fields, result) |item, *slot| {
        // A wire without fields (an untagged component wire) carries no tags in any field.
        const other: TagWire = if (wireField(next, item.name)) |found| found.* else .{};
        slot.* = .{ .name = item.name, .wire = try joinWire(ex, item.wire, other, span) };
    }
    return .{ .tags = joined.items, .fields = result };
}

/// Whether `member` is a bus wire of the template of `component`, whose cells may wait for tagged inputs.
pub fn busMember(ex: *Executor, frame: *Frame, component: *Component, member: api.NameId) api.Failure!bool {
    const lane = try laneOf(ex);
    if (!lane.tagged) return false;
    return busWire(lane, ex, frame, null, component, member);
}

/// The cell of `component` at `offset` while it waits for its tagged inputs, else null.
pub fn waitingCell(ex: *Executor, frame: *Frame, component: *Component, offset: usize) api.Failure!?*Pending {
    const lane = try laneOf(ex);
    if (!lane.tagged) return null;
    const tags = try frameOf(lane, ex, frame) orelse return null;
    const pending = tags.cells.get(.{ .component = component, .offset = offset }) orelse return null;
    return if (pending.initialized) null else pending;
}

/// `assign_value_to_bus_no_init` (`whole`) or `assign_value_to_bus_field_no_init`: the tags at `path` (the
/// input, then fields) checked, the store deferred, and the component run once every tagged input is
/// assigned.
pub fn deferBusInput(ex: *Executor, frame: *Frame, pending: *Pending, path: []const api.NameId, assigned: TagWire, deferred: Deferred, whole: bool, span: api.Span) api.Failure!void {
    const lane = try laneOf(ex);
    const tags = try frameOf(lane, ex, frame) orelse return ex.malformed(span);
    try checkInputTags(ex, pending, path, assigned, span);
    try (if (whole) &pending.buses else &pending.fields).append(ex.scratch, deferred);
    if (pending.unassigned == 0) try initialize(lane, ex, tags, pending, span);
}

/// `assign_value_to_signal_no_init` of a `<--` store of a bus read through unknown indexes, which the
/// reference reads as one signal value, into bus input `name`: the tags checked now, and `AssignmentOutput`
/// once the component exists, `name` being no input signal.
pub fn deferMisplaced(ex: *Executor, frame: *Frame, pending: *Pending, name: api.NameId, span: api.Span) api.Failure!void {
    const lane = try laneOf(ex);
    const tags = try frameOf(lane, ex, frame) orelse return ex.malformed(span);
    try checkInputTags(ex, pending, &.{name}, .{}, span);
    try pending.queue.append(ex.scratch, .{ .member = name, .after = &.{}, .dims = &.{}, .cells = &.{}, .keys = &.{}, .state = .none, .origin = .witness, .unknown = frame.unknown, .block = frame.emitter.current, .span = span, .misplaced = true });
    if (pending.unassigned == 0) try initialize(lane, ex, tags, pending, span);
}

/// `handle_tag_assignment_init`: an assignment to the input at `path` of a created component repeats the
/// tag values its instance received.
pub fn checkBusInput(ex: *Executor, frame: *Frame, component: *Component, offset: usize, path: []const api.NameId, assigned: TagWire, span: api.Span) api.Failure!void {
    const lane = try laneOf(ex);
    if (!lane.tagged) return;
    const tags = try frameOf(lane, ex, frame) orelse return;
    const created = tags.cells.get(.{ .component = component, .offset = offset }) orelse return;
    try checkCreated(ex, (try inputAt(ex, created, path, span)).*, assigned, span);
}

/// The `TagWire` of `component`'s wire `member` at `offset`: an input's as assigned, an output's as its
/// instance valued it; null before the cell holds an instance.
pub fn componentWire(ex: *Executor, frame: *Frame, component: *Component, offset: usize, member: api.NameId, span: api.Span) api.Failure!?TagWire {
    const lane = try laneOf(ex);
    if (!lane.tagged) return null;
    return componentWireAt(lane, ex, try frameOf(lane, ex, frame), component, offset, member, span);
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
        .name, .index, .member => return if (try chainWire(lane, ex, tags, id)) |wire| wire.tags else null,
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

/// The `TagWire` an access chain's value carries, null when it carries none (an unknown index).
fn chainWire(lane: *Lane, ex: *Executor, tags: *FrameTags, id: api.NodeId) api.Failure!?TagWire {
    const frame = tags.frame;
    const span = (try ex.get(id)).span;
    const chain = try chainOf(ex, id) orelse return null;
    const symbol = frame.find(chain.name) orelse return null;
    switch (symbol.data) {
        .variable => |variable| {
            if (chain.members.len > 0) return null;
            const set = tags.variables.get(variable) orelse return .{};
            if (!try allKnown(ex, frame, chain.before)) return null;
            return .{ .tags = @constCast(set) };
        },
        .signal => |index| {
            if (frame.signals.items[index].layout != null) {
                // `execute_bus`: the propagated tags of the bus or field read; a tag read carries none.
                var state = tags.buses.get(index) orelse return .{};
                if (!try allKnown(ex, frame, chain.before)) return null;
                for (chain.members) |member| {
                    state = fieldTags(state, member.name) orelse return null;
                    if (!try allKnown(ex, frame, member.indexes)) return null;
                }
                return try carriedWire(ex, state);
            }
            if (chain.members.len > 0) return null;
            const set = try carriedTags(ex, try observe(ex, tags, index));
            if (set.len > 0 and !try allKnown(ex, frame, chain.before)) return null;
            return .{ .tags = @constCast(set) };
        },
        .component => |component| {
            if (chain.members.len == 0) return null;
            const template = templateOf(ex, tags, component) orelse return .{};
            const wire, _ = lane.templates[template].wire(chain.members[0].name) orelse return .{};
            if (chain.members.len > 1 and wire.bus == null) return null;
            if (!wireTagged(lane, wire)) return .{};
            if (!try allKnown(ex, frame, chain.before)) return null;
            for (chain.members) |member| if (!try allKnown(ex, frame, member.indexes)) return null;
            const at = try ex.scratch.alloc(usize, chain.before.len);
            for (chain.before, at) |index, *slot| slot.* = std.math.cast(usize, (try known(ex, frame, index)).?) orelse return null;
            if (at.len != component.dims.len) return null;
            const offset, _ = execute.locate(component.dims, at) orelse return null;
            var found = try componentWireAt(lane, ex, tags, component, offset, chain.members[0].name, span) orelse return .{};
            for (chain.members[1..]) |member| found = (wireField(found, member.name) orelse return null).*;
            return found;
        },
    }
}

/// The `TagWire` of a component's input (`inputs_tags`, valued as assigned) or output (`outputs_tags`,
/// valued by the executed instance); null when the cell holds no instance yet.
fn componentWireAt(lane: *Lane, ex: *Executor, tags: ?*FrameTags, component: *Component, offset: usize, member: api.NameId, span: api.Span) api.Failure!?TagWire {
    const template = templateOf(ex, tags, component) orelse return null;
    const wire, const input = lane.templates[template].wire(member) orelse return null;
    if (input) {
        if (tags) |frame_tags| if (frame_tags.cells.get(.{ .component = component, .offset = offset })) |pending| {
            for (pending.inputs) |entry| if (entry.name == wire.name) return entry.wire;
        };
        return try skeleton(lane, ex, wire.tags, wire.bus);
    }
    const node = component.cells[offset].node orelse return null;
    var result = try skeleton(lane, ex, wire.tags, wire.bus);
    if (!wireTagged(lane, wire)) return result;
    const recorded = lane.outputs.get(node) orelse
        return ex.unsupported(span, "output tags of a component the tags lane did not run are not supported");
    // `insert_tags_output`.
    for (recorded) |output| if (output.signal == wire.name) {
        var at = &result;
        for (output.fields) |name| at = wireField(at.*, name) orelse return ex.malformed(span);
        for (at.tags) |*tag| if (tag.name == output.tag) {
            tag.value = output.value;
        };
    };
    return result;
}

/// A wire with the declared tags of a signal or bus without values, and its fields' for a bus.
fn skeleton(lane: *Lane, ex: *Executor, names: []const api.NameId, bus: ?u32) api.Failure!TagWire {
    const values = try ex.scratch.alloc(TagValue, names.len);
    for (names, values) |name, *slot| slot.* = .{ .name = name, .value = null };
    const index = bus orelse return .{ .tags = values };
    const fields = try ex.scratch.alloc(WireField, lane.buses[index].fields.len);
    for (lane.buses[index].fields, fields) |item, *slot| slot.* = .{ .name = item.name, .wire = try skeleton(lane, ex, item.tags, item.bus) };
    return .{ .tags = values, .fields = fields };
}

/// The field `name` of a bus wire.
pub fn wireField(wire: TagWire, name: api.NameId) ?*TagWire {
    for (wire.fields orelse return null) |*item| if (item.name == name) return &item.wire;
    return null;
}

/// Tagged nodes of a wire, each assigned once before its component runs.
fn taggedNodes(wire: TagWire) usize {
    var total: usize = @intFromBool(wire.tags.len > 0);
    for (wire.fields orelse &.{}) |item| total += taggedNodes(item.wire);
    return total;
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
            try storedVariable(ex, tags, variable, .declaration, assigned);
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
    try frame.declare(ex.scratch, .{ .name = name, .data = .{ .signal = index } });

    const declared = try ex.scratch.alloc(api.NameId, declaration.tags.len);
    for (declaration.tags, declared) |tag, *slot| slot.* = try ex.canon(tag, span);
    const instance: []const TagValue = if (kind == .input) for (tags.inputs) |input| {
        if (input.name == name) break input.wire.tags;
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
            const count = try inspect(ex, tags, .{ .signal = index });
            try assignTags(ex, state, assigned orelse &.{}, count);
            if (state.tags.items.len > 0) tags.active = true;
            return true;
        },
        .variable => |variable| {
            if (chain.members.len > 0 or assignment.kind != .variable) return false;
            const assigned = try tagsOf(lane, ex, tags, assignment.value);
            try dispatch(lane, ex, tags, id);
            try storedVariable(ex, tags, variable, if (chain.before.len == 0) .whole else .part, assigned);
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
            // Bus inputs are the buses lane's, which defers them through `deferBusInput`.
            if (wire.bus != null) return false;
            try assignInput(lane, ex, tags, component, template, chain, assignment, item.span);
            return true;
        },
    }
}

/// `perform_assign` to a variable: a complete, known store copies the value's tags, any other clears them.
fn storedVariable(ex: *Executor, tags: *FrameTags, variable: *Variable, store: enum { whole, part, declaration }, assigned: ?[]const TagValue) api.Failure!void {
    const count = try inspect(ex, tags, .{ .variable = variable });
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
        try ex.resolveReads(frame, &component.cells[offset]);
        return;
    }
    const inputs = try ex.scratch.alloc(InputTags, info.inputs.len);
    var unassigned: usize = 0;
    for (info.inputs, inputs) |wire, *input| {
        input.* = .{ .name = wire.name, .wire = try skeleton(lane, ex, wire.tags, wire.bus) };
        unassigned += taggedNodes(input.wire);
    }
    // The cell waits past its statement, whose cells are freed when it ends.
    const kept = try ex.scratch.alloc(Value, params.len);
    for (kept, params) |*copy, value| copy.* = .{ .dims = try ex.scratch.dupe(usize, value.dims), .cells = try ex.scratch.dupe(Cell, value.cells) };
    const pending = try ex.scratch.create(CellTags);
    pending.* = .{ .template = template, .params = kept, .span = span, .component = component, .at = try ex.scratch.dupe(usize, at), .offset = offset, .inputs = inputs, .unassigned = unassigned };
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

/// The core's `createComponent` up to the child: the slot, the connexion and the witness creation.
fn reserve(ex: *Executor, frame: *Frame, component: *Component, at: []const usize, offset: usize, span: api.Span) api.Failure!void {
    const slot = frame.emitter.slots;
    frame.emitter.slots += 1;
    component.cells[offset] = .{ .slot = slot, .span = span };
    try frame.slots.append(ex.scratch, @intCast(frame.links.items.len));
    try frame.links.append(ex.scratch, .{ .component = component, .name = ex.nameText(component.name), .indexes = try ex.scratch.dupe(usize, at), .cell = @intCast(offset) });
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
/// the lane marker, per input in declaration order its wire: per tag by spelling zero for no value, else one
/// and the value, then its fields' by spelling.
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
        for (inputs) |input| try wireKey(ex, &key, input.wire);
    }
    if (ex.instance(template, key.items)) |index| return index;
    try ex.enter(span);
    defer ex.leave();
    const definition = ex.templates.items[template];
    ex.pushTrace(definition.name);
    defer ex.trace_len -= 1;
    var frame: Frame = .{ .template = template, .params = key.items, .public = &.{}, .is_main = false };
    ex.adopt(&frame);
    defer ex.release(&frame);
    if (ex.observer()) |o| try o.begin(o.context, ex, &frame);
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
        try frame.declare(ex.scratch, .{ .name = try ex.canon(name, span), .data = .{ .variable = variable } });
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
    try checkComponents(lane, ex, tags);
    try resolveArms(lane, ex, tags);
    // `environment_get_value_tags_signal` over the outputs: valued tags the user defined.
    var outputs: std.ArrayList(OutputTag) = .empty;
    for (frame.signals.items, 0..) |signal, index| {
        if (signal.kind != .output) continue;
        if (signal.layout != null) {
            // `environment_get_value_tags_bus`.
            var fields: std.ArrayList(api.NameId) = .empty;
            if (tags.buses.get(@intCast(index))) |state| try busOutputs(ex, &outputs, signal.name, &fields, state);
            continue;
        }
        const state = try observe(ex, tags, @intCast(index));
        for (state.tags.items) |tag| if (tag.value) |value| if (tag.defined and (tag.value_defined or state.remaining == 0)) {
            try outputs.append(ex.scratch, .{ .signal = signal.name, .tag = tag.name, .value = value });
        };
    }
    const index = try ex.finish(&frame);
    if (ex.observer()) |o| try o.finish(o.context, ex, &frame, index);
    try lane.outputs.put(ex.scratch, index, outputs.items);
    return index;
}

fn wireKey(ex: *Executor, key: *std.ArrayList(u256), wire: TagWire) api.Failure!void {
    for (wire.tags) |tag| {
        if (tag.value) |value| try key.appendSlice(ex.scratch, &.{ 1, value }) else try key.append(ex.scratch, 0);
    }
    for (wire.fields orelse &.{}) |item| try wireKey(ex, key, item.wire);
}

/// The valued tags of a bus output the user defined, the bus's then each field's by spelling.
fn busOutputs(ex: *Executor, outputs: *std.ArrayList(OutputTag), signal: api.NameId, fields: *std.ArrayList(api.NameId), state: *BusTags) api.Failure!void {
    for (state.state.tags.items) |tag| if (tag.value) |value| if (tag.defined and (tag.value_defined or state.state.remaining == 0)) {
        try outputs.append(ex.scratch, .{ .signal = signal, .fields = try ex.scratch.dupe(api.NameId, fields.items), .tag = tag.name, .value = value });
    };
    for (state.fields) |item| {
        try fields.append(ex.scratch, item.name);
        try busOutputs(ex, outputs, signal, fields, item.tags);
        _ = fields.pop();
    }
}

/// `environment_check_all_components_assigned`, in declaration order: a created component, or one waiting
/// for tagged inputs, with an input left unassigned.
fn checkComponents(lane: *Lane, ex: *Executor, tags: *FrameTags) api.Failure!void {
    _ = lane;
    for (tags.frame.components.items) |component| {
        for (component.cells, 0..) |cell, offset| {
            if (tags.cells.get(.{ .component = component, .offset = offset })) |pending| {
                if (!pending.initialized) return ex.failDetail(.unassigned_component_inputs, pending.span, .{ .name = ex.nameText(component.name) });
            }
            if (cell.node != null and cell.remaining != 0) return ex.failDetail(.unassigned_component_inputs, cell.span, .{ .name = ex.nameText(component.name) });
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
        try checkInputTags(ex, waiting, &.{wire.name}, .{ .tags = @constCast(assigned) }, span);
        // Keys now only for the constraint's cells; a `<--` store takes the cell's key when it lands.
        const fresh = try ex.scratch.alloc(u32, if (origin == .constrained) value.cells.len else 0);
        for (fresh) |*slot| slot.* = try frame.key(1);
        keys = fresh;
        // The store waits past its statement, whose cells are freed when it ends.
        try waiting.queue.append(ex.scratch, .{
            .member = member.name,
            .after = try ex.scratch.dupe(usize, after),
            .dims = try ex.scratch.dupe(usize, value.dims),
            .cells = try ex.scratch.dupe(Cell, value.cells),
            .keys = fresh,
            .state = state,
            .origin = origin,
            .unknown = frame.unknown,
            .block = frame.emitter.current,
            .span = span,
        });
        if (waiting.unassigned == 0) try initialize(lane, ex, tags, waiting, span);
    } else {
        const child_index = cell.node orelse return ex.unsupported(span, "assignments to components before their creation are not supported");
        if (!input) return ex.fail(.assignment_output, span);
        if (wire.tags.len > 0) {
            const created = pending orelse return ex.unsupported(span, "tagged inputs of a component the tags lane did not create are not supported");
            try checkCreated(ex, (try inputAt(ex, created, &.{wire.name}, span)).*, .{ .tags = @constCast(assigned) }, span);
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
        }, span);
    }
    if (origin != .constrained) return;
    if (frame.unknown) return ex.fail(.constraint_in_unknown, span);
    for (value.cells, keys) |item, key| {
        if (item.value == .non_quadratic) return ex.fail(.non_quadratic, span);
        const difference = algebra.expression.sub(ex.scratch, .{ .signal = @fromBackingInt(key) }, item.value) catch |err| return ex.arithmetic(err, span);
        try ex.addRow(frame, difference, span);
    }
}
/// The wire of an input at `path`: the input, then fields; an output cannot be assigned (`AssignmentOutput`).
/// The wire of an input at `path`: the input, then fields.
fn inputAt(ex: *Executor, pending: *CellTags, path: []const api.NameId, span: api.Span) api.Failure!*TagWire {
    for (pending.inputs) |*input| {
        if (input.name != path[0]) continue;
        var at = &input.wire;
        for (path[1..]) |name| at = wireField(at.*, name) orelse return ex.malformed(span);
        return at;
    }
    return ex.fail(.assignment_output, span);
}

/// `handle_tag_assignment_no_init`: the first assignment to a tagged input or input bus field sets its tag
/// values, later ones must repeat them; a bus's fields take the assigned value's fields' tags.
fn checkInputTags(ex: *Executor, pending: *CellTags, path: []const api.NameId, assigned: TagWire, span: api.Span) api.Failure!void {
    checkWaiting(ex, pending, try inputAt(ex, pending, path, span), assigned, span) catch |err| {
        // `AssignmentMissingTags(signal, tag)` names the input and the first tag it lacks.
        const out = ex.report orelse return err;
        if (out.code != .missing_tags or path.len == 0) return err;
        const arena = out.arena orelse return err;
        const wire = try inputAt(ex, pending, path, span);
        const missing = for (wire.tags) |tag| {
            if (lookup(assigned.tags, tag.name) == null) break tag.name;
        } else return err;
        return ex.failDetail(.missing_tags, span, .{ .message = try std.fmt.allocPrint(arena, "Invalid assignment: missing tags required by input signal. \n Missing tag: input signal {s} requires tag {s}", .{ ex.nameText(path[path.len - 1]), ex.nameText(missing) }) });
    };
}

fn checkWaiting(ex: *Executor, pending: *CellTags, wire: *TagWire, assigned: TagWire, span: api.Span) api.Failure!void {
    const first = !wire.assigned;
    if (first and wire.tags.len > 0) {
        wire.assigned = true;
        pending.unassigned -= 1;
    }
    for (wire.tags) |*tag| {
        const new = lookup(assigned.tags, tag.name) orelse return ex.fail(.missing_tags, span);
        if (first) {
            tag.value = new.value;
        } else if (!sameValue(new.value, tag.value)) return ex.fail(.tag_input_twice, span);
    }
    if (wire.fields) |fields| for (fields) |*item| {
        const inner: TagWire = if (wireField(assigned, item.name)) |found| found.* else .{};
        try checkWaiting(ex, pending, &item.wire, inner, span);
    };
}

/// `handle_tag_assignment_init`: the assigned value repeats the tag values the instance received.
fn checkCreated(ex: *Executor, wire: TagWire, assigned: TagWire, span: api.Span) api.Failure!void {
    for (wire.tags) |tag| {
        const new = lookup(assigned.tags, tag.name) orelse return ex.fail(.missing_tags, span);
        if (!sameValue(new.value, tag.value)) return ex.fail(.tag_input_twice, span);
    }
    for (wire.fields orelse &.{}) |item| {
        const inner: TagWire = if (wireField(assigned, item.name)) |found| found.* else .{};
        try checkCreated(ex, item.wire, inner, span);
    }
}

/// Runs a component whose tagged inputs are all assigned (`execute_template_call_complete` with the
/// collected tag values), links it and replays the queued input assignments; a replay fails at `span`, the
/// statement that assigned the last tagged input.
fn initialize(lane: *Lane, ex: *Executor, tags: *FrameTags, pending: *CellTags, span: api.Span) api.Failure!void {
    const frame = tags.frame;
    ex.lend(frame);
    const executed = instantiate(lane, ex, pending.template, pending.params, pending.inputs, pending.span);
    ex.reclaim(frame);
    const child_index = try executed;
    const cell = &pending.component.cells[pending.offset];
    try bind(ex, cell, child_index);
    pending.initialized = true;
    try ex.resolveReads(frame, cell);
    // `initialize_component`: signals, then whole buses, then bus fields.
    for (pending.queue.items) |entry| _ = try storeInput(ex, frame, cell, child_index, entry, span);
    for (pending.buses.items) |entry| try entry.replay(entry.context, ex, frame, cell, child_index, span);
    for (pending.fields.items) |entry| try entry.replay(entry.context, ex, frame, cell, child_index, span);
}

/// The core's assignment to a created component's input: checks, assignment states, keys and witness
/// stores, failing at `span`. Queued assignments keep the keys their constraints already use.
fn storeInput(ex: *Executor, frame: *Frame, cell: *ComponentCell, child_index: u32, entry: Queued, span: api.Span) api.Failure![]const u32 {
    const child = ex.nodes.items[child_index];
    const declared = child.find(entry.member) orelse return ex.malformed(span);
    if (declared.kind != .input or entry.misplaced) return ex.fail(.assignment_output, span);
    _ = try ex.checkDims(declared.dims, entry.after, entry.dims, span);
    const offset, _ = execute.locate(declared.dims, entry.after).?;
    const first = declared.first + @as(u32, @intCast(offset));
    try ex.markAssigned(cell.inputs[first .. first + entry.cells.len], entry.state, span);
    const keys = try ex.scratch.alloc(u32, entry.cells.len);
    for (keys, entry.cells, 0..) |*slot, item, position| {
        const local = first + @as(u32, @intCast(position));
        if (entry.keys.len > 0) {
            if (cell.keys[local] != 0 and cell.keys[local] != entry.keys[position])
                return ex.unsupported(span, "an input assigned twice before its component with tagged inputs is created is not supported");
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

/// The pending cell `before` designates, null when it is not one or an index is not known.
fn pendingCell(ex: *Executor, tags: *FrameTags, component: *Component, before: []const api.NodeId) api.Failure!?*CellTags {
    const at = try ex.scratch.alloc(usize, before.len);
    for (before, at) |index, *slot| slot.* = std.math.cast(usize, try known(ex, tags.frame, index) orelse return null) orelse return null;
    const offset, _ = execute.locate(component.dims, at) orelse return null;
    return tags.cells.get(.{ .component = component, .offset = offset });
}

/// What `resolveArms` refuses.
pub const unvalued = "a tag without a value read in an arm of an inline switch with an unknown condition";

/// A tag read the lane cannot follow in an arm of an inline switch with an unknown condition.
pub fn armTag(ex: *Executor, span: api.Span) api.Failure {
    return ex.unsupported(span, "a tag read in an arm of an inline switch with an unknown condition, in a template the tags lane does not run, is not supported");
}

/// The cell of `component` at the indexes `before` of a tag read in such an arm, which must be known.
pub fn armOffset(ex: *Executor, frame: *Frame, component: *Component, before: []const api.NodeId, span: api.Span) api.Failure!usize {
    const at = try ex.indexes(frame, before, span) orelse return ex.unsupported(span, "a tag read of a component at an unknown index in an arm of an inline switch with an unknown condition is not supported");
    const offset, _ = execute.locate(component.dims, at) orelse return ex.fail(.out_of_bounds, span);
    return offset;
}

/// A tag read in an arm of an inline switch with an unknown condition. Constraint generation does not
/// evaluate the arm, so the read stays in the reference's code, where `run_preprocessing` finds no type for
/// it and panics (`merger.rs:661`, `668`, `676`) after `template instances`. A tag holds one value per
/// instance, so okcircom reads that value: the one the tag has now, or else, as the arm's witness code runs
/// only after the body, the one it has once the body ran (a component created later, or one waiting for
/// its tagged inputs), a constant `resolveArms` sets.
pub fn armRead(ex: *Executor, frame: *Frame, read: ArmRead, span: api.Span) api.Failure!Value {
    const lane = try laneOf(ex);
    const tags = try frameOf(lane, ex, frame) orelse return armTag(ex, span);
    if (try armValue(lane, ex, tags, read, span)) |value| return try ex.scalar(.{ .number = value }, try ex.constant(frame, value));
    const register = try frame.emitter.register();
    try frame.emitter.emit(ex.scratch, .{ .constant = .{ .result = register, .value = algebra.expression.element(0) } });
    try tags.arms.append(ex.scratch, .{ .read = read, .register = register, .span = span });
    return try ex.scalar(.non_quadratic, register);
}

/// The value of the tag `read` names as the lane's state holds it, null while it has none.
fn armValue(lane: *Lane, ex: *Executor, tags: *FrameTags, read: ArmRead, span: api.Span) api.Failure!?u256 {
    switch (read) {
        .own => |own| {
            const last = own.path.len - 1;
            const state = if (tags.buses.get(own.index)) |bus| state: {
                var at = bus;
                for (own.path[0..last]) |name| at = fieldTags(at, name) orelse return ex.malformed(span);
                break :state at.state;
            } else try observe(ex, tags, own.index);
            const tag = findTag(state, own.path[last]) orelse return ex.malformed(span);
            const value = tag.value orelse return null;
            return if (tag.value_defined or state.remaining == 0) value else null;
        },
        .component => |wire| {
            const last = wire.path.len - 1;
            var at = try componentWireAt(lane, ex, tags, wire.component, wire.offset, wire.member, span) orelse return null;
            for (wire.path[0..last]) |name| at = (wireField(at, name) orelse return ex.malformed(span)).*;
            return (lookup(at.tags, wire.path[last]) orelse return ex.malformed(span)).value;
        },
    }
}

/// Once the body ran, the value of each tag `armRead` left without one, in the constant it emitted. A tag
/// still without a value then has none to read, where an evaluated read fails (`tag_not_initialized`): it is
/// refused, as the reference panics, once constraint generation succeeded (`Report.refused`).
fn resolveArms(lane: *Lane, ex: *Executor, tags: *FrameTags) api.Failure!void {
    for (tags.arms.items) |pending| {
        const value = try armValue(lane, ex, tags, pending.read, pending.span) orelse {
            const out = ex.report orelse return ex.unsupported(pending.span, unvalued);
            if (out.refused == null) out.refused = .{ .construct = unvalued, .span = pending.span };
            continue;
        };
        for (tags.frame.emitter.blocks.items) |list| for (list.items) |*instruction| switch (instruction.*) {
            .constant => |*op| if (op.result == pending.register) {
                op.value = algebra.expression.element(value);
            },
            else => {},
        };
    }
}

/// `MissingInputTags`: a signal of a component read before each of its tagged inputs is assigned, naming
/// the first such input in declaration order where the reference names the first of a HashSet.
pub fn missingTags(ex: *Executor, pending: *const Pending, span: api.Span) api.Failure {
    const text = "Exception caused by invalid access: trying to access to a signal of a component with not all its inputs with tags initialized.";
    const out = ex.report orelse return ex.failDetail(.missing_inputs, span, .{ .message = text });
    const arena = out.arena orelse return ex.failDetail(.missing_inputs, span, .{ .message = text });
    const input = for (pending.inputs) |input| {
        if (unassignedNode(input.wire)) break input;
    } else return ex.failDetail(.missing_inputs, span, .{ .message = text });
    return ex.failDetail(.missing_inputs, span, .{ .message = try std.fmt.allocPrint(arena, "{s}\n Missing input (with tags): {s}", .{ text, ex.nameText(input.name) }) });
}

fn unassignedNode(wire: TagWire) bool {
    if (wire.tags.len > 0 and !wire.assigned) return true;
    for (wire.fields orelse &.{}) |item| if (unassignedNode(item.wire)) return true;
    return false;
}

/// `c.out.tag` (`get_tag_value`): the component must be complete, and the tag valued by its instance.
fn readComponentTag(lane: *Lane, ex: *Executor, tags: *FrameTags, component: *Component, chain: Chain, span: api.Span) api.Failure!u256 {
    const frame = tags.frame;
    const at = try ex.requireKnown(try ex.indexes(frame, chain.before, span), span);
    const cell = try ex.componentCell(component, at, span);
    const offset, _ = execute.locate(component.dims, at).?;
    if (tags.cells.get(.{ .component = component, .offset = offset })) |pending| if (!pending.initialized) return missingTags(ex, pending, span);
    const child_index = cell.node orelse return ex.fail(.uninitialized_component, span);
    const child = ex.nodes.items[child_index];
    const declared = child.find(chain.members[0].name) orelse return ex.malformed(span);
    if (declared.kind == .output and cell.remaining != 0) return ex.failDetail(.missing_inputs, span, .{ .name = ex.missingInput(child, cell.*) });
    const recorded = lane.outputs.get(child_index) orelse return ex.unsupported(span, "output tags of a component the tags lane did not run are not supported");
    for (recorded) |output| if (output.signal == chain.members[0].name and output.tag == chain.members[1].name) return output.value;
    return ex.fail(.tag_not_initialized, span);
}
