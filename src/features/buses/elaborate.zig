//! B21 elaboration after constraint_generation at the pinned revision: bus instances (`execute_bus_call`,
//! executed_bus.rs), bus declarations, field reads and the bus cases of `perform_assign` and
//! `ConstraintEquality` in execute.rs, bus_representation.rs and assignment_utils.rs.
//!
//! A bus signal is one `OwnSignal` whose cells are its flattened signals (generate_bus_symbols of
//! executed_template.rs): bus array elements row-major, each element its fields in declaration order, a
//! field array row-major and a bus field recursively. Its `dims` are the bus array lengths followed by the
//! element size, so an indexed read through the core or the arrays lane addresses whole elements. The
//! address of `dims`, shared with the `Declared` entry of a finished node, identifies the signal's bus.
//! Whole-bus assignments and equalities pair signals in `get_accesses_bus` order: fields by name.
const std = @import("std");
const api = @import("api");
const algebra = @import("algebra");
const elaborate = @import("elaborate");

const execute = elaborate.execute;
const Executor = execute.Executor;
const Frame = execute.Frame;
const Value = execute.Value;
const Cell = execute.Cell;
const Variable = execute.Variable;
const ComponentCell = execute.ComponentCell;
const Assignment = execute.Assignment;
const Expression = algebra.Expression;
const ir = api.witness;
const Data = @FieldType(api.Node, "data");
const Declaration = @FieldType(Data, "declaration");

const Definition = struct { name: api.NameId, parameters: []const api.NameId, body: []const api.NodeId, span: api.Span };

/// A field of a bus instance; `element` cells per array element, from cell `offset` of the instance.
const Field = struct { name: api.NameId, text: []const u8, dims: []const usize, bus: ?u32, offset: usize, element: usize };

/// An `ExecutedBus`: one bus definition under one parameter vector.
const Instance = struct {
    definition: u32,
    key: []const u256,
    fields: []const Field,
    size: usize,
    /// Name suffix of each cell, such as `.x`, `.a[1]` or `.c.d`.
    suffixes: []const []const u8,
    /// Cells in `get_accesses_bus` order.
    sorted: []const u32,

    fn field(self: Instance, name: api.NameId) ?Field {
        for (self.fields) |item| if (item.name == name) return item;
        return null;
    }
};

/// The bus of a bus signal: its instance and bus array lengths.
const Wire = struct { instance: u32, dims: []const usize };

/// Per-elaboration state in the `Executor.lanes` slot.
const State = struct {
    definitions: std.ArrayList(Definition) = .empty,
    instances: std.ArrayList(Instance) = .empty,
    /// Bus signals by the address of their `dims`.
    wires: std.AutoHashMapUnmanaged(usize, Wire) = .empty,

    fn wire(self: *State, dims: []const usize) ?Wire {
        if (dims.len == 0) return null;
        return self.wires.get(@intFromPtr(dims.ptr));
    }
};

fn stateOf(ex: *Executor) api.Failure!*State {
    if (ex.lanes.get(.buses)) |slot| return @ptrCast(@alignCast(slot));
    const state = try ex.scratch.create(State);
    state.* = .{};
    ex.lanes.set(.buses, state);
    return state;
}

fn count(ex: *Executor, dims: []const usize, span: api.Span) api.Failure!usize {
    return execute.cellCount(dims) catch return ex.fail(.capacity, span);
}

// ------------------------------------------------------------------ definitions and instances

pub fn definition(_: ?*anyopaque, ex: *Executor, id: api.NodeId) api.Failure!bool {
    const root = try ex.get(id);
    if (root.data != .bus_definition) return false;
    const state = try stateOf(ex);
    const bus = root.data.bus_definition;
    const body = try ex.get(bus.body);
    if (body.data != .block) return ex.malformed(body.span);
    var items: std.ArrayList(api.NodeId) = .empty;
    try flatten(ex, body.data.block, &items);
    try state.definitions.append(ex.scratch, .{ .name = try ex.canon(bus.name, root.span), .parameters = bus.parameters, .body = items.items, .span = root.span });
    return true;
}

fn flatten(ex: *Executor, items: []const api.NodeId, out: *std.ArrayList(api.NodeId)) api.Failure!void {
    for (items) |id| switch ((try ex.get(id)).data) {
        .block, .initialization => |inner| try flatten(ex, inner, out),
        else => try out.append(ex.scratch, id),
    };
}

/// `execute_bus_call`: the bus type node's arguments evaluated in `frame`, then the instance with equal
/// definition and parameters, executing the body the first time.
fn instantiate(ex: *Executor, frame: *Frame, state: *State, type_node: api.NodeId) api.Failure!u32 {
    const item = try ex.get(type_node);
    const callee, const arguments = switch (item.data) {
        .name => .{ type_node, &[_]api.NodeId{} },
        .call => |call| .{ call.callee, call.arguments },
        else => return ex.malformed(item.span),
    };
    const target = try ex.get(callee);
    if (target.data != .name) return ex.malformed(target.span);
    const name = try ex.canon(target.data.name, target.span);
    const index: u32 = for (state.definitions.items, 0..) |candidate, position| {
        if (candidate.name == name) break @intCast(position);
    } else return ex.malformed(item.span);
    const bus = state.definitions.items[index];
    if (arguments.len != bus.parameters.len) return ex.malformed(item.span);
    const values = try ex.scratch.alloc(Value, arguments.len);
    var key: std.ArrayList(u256) = .empty;
    for (arguments, values) |argument, *value| {
        value.* = try ex.eval(frame, argument);
        try key.append(ex.scratch, value.dims.len);
        for (value.dims) |length| try key.append(ex.scratch, length);
        for (value.cells) |cell| {
            if (cell.value != .number) return ex.fail(.unknown_template, item.span);
            try key.append(ex.scratch, cell.value.number);
        }
    }
    for (state.instances.items, 0..) |instance, position| {
        if (instance.definition == index and std.mem.eql(u256, instance.key, key.items)) return @intCast(position);
    }
    try ex.enter(item.span);
    defer ex.leave();
    var inner: Frame = .{ .template = 0, .params = &.{}, .public = &.{}, .is_main = false };
    _ = try inner.emitter.block(ex.scratch);
    try inner.marks.append(ex.scratch, 0);
    for (bus.parameters, values) |parameter, value| {
        const variable = try ex.scratch.create(Variable);
        const cells = try ex.scratch.alloc(Expression, value.cells.len);
        for (cells, value.cells) |*slot, cell| slot.* = cell.value;
        variable.* = .{ .dims = try ex.scratch.dupe(usize, value.dims), .cells = cells, .first_local = try inner.emitter.local(cells.len) };
        try inner.symbols.append(ex.scratch, .{ .name = try ex.canon(parameter, bus.span), .data = .{ .variable = variable } });
    }
    var fields: std.ArrayList(Field) = .empty;
    var size: usize = 0;
    for (bus.body) |id| {
        const declaration_node = try ex.get(id);
        if (declaration_node.data != .declaration) return ex.malformed(declaration_node.span);
        const declaration = declaration_node.data.declaration;
        const dims = try ex.dimensions(&inner, declaration.dimensions, declaration_node.span);
        const nested = if (declaration.bus) |bus_node| try instantiate(ex, &inner, state, bus_node) else null;
        const element = if (nested) |position| state.instances.items[position].size else 1;
        const field_name = try ex.canon(declaration.name, declaration_node.span);
        try fields.append(ex.scratch, .{ .name = field_name, .text = ex.nameText(field_name), .dims = dims, .bus = nested, .offset = size, .element = element });
        size = std.math.add(usize, size, std.math.mul(usize, try count(ex, dims, declaration_node.span), element) catch return error.CapacityExceeded) catch return error.CapacityExceeded;
        _ = try count(ex, &.{size}, declaration_node.span);
    }
    var suffixes: std.ArrayList([]const u8) = .empty;
    for (fields.items) |field| {
        const elements = try count(ex, field.dims, bus.span);
        for (0..elements) |position| {
            const base = try ex.cellName(try std.mem.concat(ex.scratch, u8, &.{ ".", field.text }), field.dims, position);
            if (field.bus) |nested| {
                for (state.instances.items[nested].suffixes) |suffix| try suffixes.append(ex.scratch, try std.mem.concat(ex.scratch, u8, &.{ base, suffix }));
            } else try suffixes.append(ex.scratch, base);
        }
    }
    // `get_accesses_bus` walks the `BTreeMap` of fields: by name, each field row-major.
    const by_name = try ex.scratch.dupe(Field, fields.items);
    std.mem.sort(Field, by_name, {}, struct {
        fn less(_: void, left: Field, right: Field) bool {
            return std.mem.order(u8, left.text, right.text) == .lt;
        }
    }.less);
    var sorted: std.ArrayList(u32) = .empty;
    for (by_name) |field| {
        const elements = try count(ex, field.dims, bus.span);
        for (0..elements) |position| {
            const first = field.offset + position * field.element;
            if (field.bus) |nested| {
                for (state.instances.items[nested].sorted) |cell| try sorted.append(ex.scratch, @intCast(first + cell));
            } else try sorted.append(ex.scratch, @intCast(first));
        }
    }
    const result: u32 = @intCast(state.instances.items.len);
    try state.instances.append(ex.scratch, .{
        .definition = index,
        .key = key.items,
        .fields = fields.items,
        .size = size,
        .suffixes = suffixes.items,
        .sorted = sorted.items,
    });
    return result;
}

// ------------------------------------------------------------------ declarations

/// `execute_bus_declaration` then the bus call of the split substitution: one flattened `OwnSignal`.
fn declare(ex: *Executor, frame: *Frame, state: *State, declaration: Declaration, span: api.Span) api.Failure!void {
    if (declaration.tags.len > 0) return ex.unsupported(span, "tagged buses are not supported");
    if (frame.unknown) return ex.fail(.declaration_in_unknown, span);
    const name = try ex.canon(declaration.name, span);
    const dims = try ex.dimensions(frame, declaration.dimensions, span);
    const index = try instantiate(ex, frame, state, declaration.bus.?);
    const instance = state.instances.items[index];
    const elements = try count(ex, dims, span);
    const cells = std.math.mul(usize, elements, instance.size) catch return error.CapacityExceeded;
    _ = try count(ex, &.{cells}, span);
    const own = try ex.scratch.alloc(usize, dims.len + 1);
    @memcpy(own[0..dims.len], dims);
    own[dims.len] = instance.size;
    const layout = try ex.scratch.alloc([]const u8, cells);
    for (0..elements) |position| {
        const prefix = try ex.cellName("", dims, position);
        for (instance.suffixes, 0..) |suffix, cell| layout[position * instance.size + cell] = try std.mem.concat(ex.scratch, u8, &.{ prefix, suffix });
    }
    const kind: ir.SignalKind = switch (declaration.kind) {
        .signal_input => .input,
        .signal_output => .output,
        .signal_internal => .intermediate,
        else => return ex.malformed(span),
    };
    const assignments = try ex.scratch.alloc(Assignment, cells);
    @memset(assignments, if (kind == .input) Assignment{ .assigned = null } else .none);
    const signal: u32 = @intCast(frame.signals.items.len);
    try frame.signals.append(ex.scratch, .{ .name = name, .kind = kind, .dims = own, .layout = layout, .first_key = try frame.key(cells), .states = assignments });
    try frame.symbols.append(ex.scratch, .{ .name = name, .data = .{ .signal = signal } });
    try state.wires.put(ex.scratch, @intFromPtr(own.ptr), .{ .instance = index, .dims = dims });
}

// ------------------------------------------------------------------ accesses

const Segment = struct { name: api.NameId, indexes: []const api.NodeId };

fn chainOf(ex: *Executor, id: api.NodeId) api.Failure!?[]const Segment {
    const Step = union(enum) { index: api.NodeId, member: api.NameId };
    var steps: std.ArrayList(Step) = .empty;
    var current = id;
    while (true) {
        const item = try ex.get(current);
        if (steps.items.len >= execute.max_depth) return ex.fail(.capacity, item.span);
        switch (item.data) {
            .name => |name| {
                std.mem.reverse(Step, steps.items);
                var segments: std.ArrayList(Segment) = .empty;
                var indexes: std.ArrayList(api.NodeId) = .empty;
                var segment_name = try ex.canon(name, item.span);
                for (steps.items) |step| switch (step) {
                    .index => |index| try indexes.append(ex.scratch, index),
                    .member => |member| {
                        try segments.append(ex.scratch, .{ .name = segment_name, .indexes = indexes.items });
                        indexes = .empty;
                        segment_name = member;
                    },
                };
                try segments.append(ex.scratch, .{ .name = segment_name, .indexes = indexes.items });
                return segments.items;
            },
            .index => |index| {
                try steps.append(ex.scratch, .{ .index = index.index });
                current = index.base;
            },
            .member => |member| {
                try steps.append(ex.scratch, .{ .member = try ex.canon(member.name, item.span) });
                current = member.base;
            },
            else => return null,
        }
    }
}

/// Where an access chain through a bus lands: contiguous cells of an own signal or of a component's child
/// node, with the remaining array lengths and the bus when the cells are whole bus elements.
const Place = struct {
    owner: union(enum) { own: u32, component: *ComponentCell },
    /// Child signal kind for a component, own signal kind otherwise.
    kind: ir.SignalKind,
    first: usize,
    dims: []const usize,
    instance: ?u32,

    fn cells(self: Place, ex: *Executor, state: *State, span: api.Span) api.Failure!usize {
        const element = if (self.instance) |index| state.instances.items[index].size else 1;
        return std.math.mul(usize, try count(ex, self.dims, span), element) catch error.CapacityExceeded;
    }

    /// Value dimensions: the remaining lengths, then the element size for buses.
    fn valueDims(self: Place, ex: *Executor, state: *State) api.Failure![]const usize {
        const index = self.instance orelse return self.dims;
        const dims = try ex.scratch.alloc(usize, self.dims.len + 1);
        @memcpy(dims[0..self.dims.len], self.dims);
        dims[self.dims.len] = state.instances.items[index].size;
        return dims;
    }
};

/// The root name of an access chain and its first member, read without allocating; null for any other node.
const Root = struct { name: api.NameId, member: ?api.NameId };

fn rootOf(ex: *Executor, id: api.NodeId) api.Failure!?Root {
    var member: ?api.NameId = null;
    var current = id;
    var steps: usize = 0;
    while (steps < execute.max_depth) : (steps += 1) {
        const item = try ex.get(current);
        switch (item.data) {
            .name => |name| return .{ .name = try ex.canon(name, item.span), .member = member },
            .index => |index| current = index.base,
            .member => |access| {
                member = try ex.canon(access.name, item.span);
                current = access.base;
            },
            else => return null,
        }
    }
    return null;
}

/// The bus a chain starts through, without evaluating anything: an own bus signal, or a component whose
/// first member is a bus input or output of a created cell. Null for any other chain.
fn rootWire(ex: *Executor, frame: *Frame, state: *State, root: Root) ?Wire {
    const symbol = frame.find(root.name) orelse return null;
    switch (symbol.data) {
        .signal => |index| return state.wire(frame.signals.items[index].dims),
        .component => |component| {
            const member = root.member orelse return null;
            for (component.cells) |cell| {
                const child = ex.nodes.items[cell.node orelse continue];
                const declared = child.find(member) orelse return null;
                return state.wire(declared.dims);
            }
            return null;
        },
        .variable => return null,
    }
}

/// Indexes of one segment, which must be known numbers.
fn known(ex: *Executor, frame: *Frame, nodes: []const api.NodeId, span: api.Span) api.Failure![]const usize {
    return ex.requireKnown(try ex.indexes(frame, nodes, span), span);
}

/// `treat_accessing_bus` and the walk of `get_field`/`assign_value_to_field` down a chain rooted at a bus.
fn resolve(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, span: api.Span) api.Failure!Place {
    const symbol = frame.find(segments[0].name) orelse return ex.malformed(span);
    var place: Place = undefined;
    var position: usize = 1;
    switch (symbol.data) {
        .signal => |index| {
            const signal = frame.signals.items[index];
            const wire = state.wire(signal.dims) orelse return ex.malformed(span);
            const at = try known(ex, frame, segments[0].indexes, span);
            const offset, const rest = execute.locate(wire.dims, at) orelse return ex.fail(.out_of_bounds, span);
            place = .{ .owner = .{ .own = index }, .kind = signal.kind, .first = offset * state.instances.items[wire.instance].size, .dims = rest, .instance = wire.instance };
        },
        .component => |component| {
            if (segments.len < 2) return ex.malformed(span);
            const at = try known(ex, frame, segments[0].indexes, span);
            const cell = try ex.componentCell(component, at, span);
            const child = ex.nodes.items[cell.node orelse return ex.fail(.uninitialized_component, span)];
            const declared = child.find(segments[1].name) orelse return ex.malformed(span);
            if (declared.kind == .intermediate) return ex.malformed(span);
            const wire = state.wire(declared.dims) orelse return ex.malformed(span);
            const after = try known(ex, frame, segments[1].indexes, span);
            const offset, const rest = execute.locate(wire.dims, after) orelse return ex.fail(.out_of_bounds, span);
            place = .{ .owner = .{ .component = cell }, .kind = declared.kind, .first = declared.first + offset * state.instances.items[wire.instance].size, .dims = rest, .instance = wire.instance };
            position = 2;
        },
        .variable => return ex.malformed(span),
    }
    while (position < segments.len) : (position += 1) {
        const segment = segments[position];
        if (place.dims.len != 0) return ex.malformed(span);
        const instance = state.instances.items[place.instance orelse return ex.unsupported(span, api.features.unsupported(.tags))];
        const field = instance.field(segment.name) orelse return ex.unsupported(span, "tagged buses are not supported");
        const at = try known(ex, frame, segment.indexes, span);
        const offset, const rest = execute.locate(field.dims, at) orelse return ex.fail(.out_of_bounds, span);
        place.first += field.offset + offset * field.element;
        place.dims = rest;
        place.instance = field.bus;
    }
    return place;
}

/// The chain of `id` when it starts through a bus.
fn claimed(ex: *Executor, frame: *Frame, state: *State, id: api.NodeId) api.Failure!?[]const Segment {
    if (rootWire(ex, frame, state, try rootOf(ex, id) orelse return null) == null) return null;
    return try chainOf(ex, id);
}

/// `execute_bus` and the bus cases of `execute_component`: the addressed cells, each assigned unless
/// compiling a speculative arm.
fn read(ex: *Executor, frame: *Frame, state: *State, place: Place, span: api.Span) api.Failure!Value {
    const total = try place.cells(ex, state, span);
    const cells = try ex.scratch.alloc(Cell, total);
    switch (place.owner) {
        .own => |index| {
            const signal = frame.signals.items[index];
            for (cells, 0..) |*cell, position| {
                const at = place.first + position;
                if (signal.states[at] == .none and frame.speculative == 0) return uninitialized(ex, place, span);
                const key = signal.first_key + @as(u32, @intCast(at));
                const out = try frame.emitter.register();
                try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .offset = key }, .span = span } });
                cell.* = .{ .value = .{ .signal = @fromBackingInt(key) }, .register = out };
            }
        },
        .component => |component| {
            if (place.kind == .output and component.remaining != 0) return ex.fail(.missing_inputs, span);
            for (cells, 0..) |*cell, position| {
                const local: u32 = @intCast(place.first + position);
                if (component.inputs[local] == .none and frame.speculative == 0) return uninitialized(ex, place, span);
                const key = try Executor.componentKey(frame, component, local);
                const out = try frame.emitter.register();
                try frame.emitter.emit(ex.scratch, .{ .load_signal = .{ .result = out, .signal = .{ .owner = .{ .component = @fromBackingInt(component.slot) }, .offset = local }, .span = span } });
                cell.* = .{ .value = .{ .signal = @fromBackingInt(key) }, .register = out };
            }
        },
    }
    return .{ .dims = try place.valueDims(ex, state), .cells = cells };
}

/// `NoInitializedSignal`, or `NoInitializedBus` for whole bus elements.
fn uninitialized(ex: *Executor, place: Place, span: api.Span) api.Failure {
    if (place.instance == null) return ex.fail(.uninitialized_signal, span);
    return busError(ex, .uninitialized_signal, span, "Exception caused by invalid access: trying to access to a bus whose fields have not been completely initialized");
}

// ------------------------------------------------------------------ hooks

pub fn statement(_: ?*anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    switch (item.data) {
        .declaration => |declaration| {
            if (declaration.bus == null) return false;
            try declare(ex, frame, try stateOf(ex), declaration, item.span);
            return true;
        },
        .assignment => |assignment| {
            if (assignment.kind == .variable) return false;
            const state = try stateOf(ex);
            const segments = try claimed(ex, frame, state, assignment.target) orelse return false;
            const origin: ir.Origin = if (assignment.kind == .witness_left or assignment.kind == .witness_right) .witness else .constrained;
            try assign(ex, frame, state, segments, assignment.value, origin, item.span);
            return true;
        },
        .constraint => |equality| {
            const state = try stateOf(ex);
            if (!try busValued(ex, frame, state, equality.left) and !try busValued(ex, frame, state, equality.right)) return false;
            try constrainBuses(ex, frame, state, equality.left, equality.right, item.span);
            return true;
        },
        else => return false,
    }
}

pub fn expression(_: ?*anyopaque, ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!?Value {
    const item = try ex.get(id);
    switch (item.data) {
        .name, .index, .member => {},
        else => return null,
    }
    const state = try stateOf(ex);
    const segments = try claimed(ex, frame, state, id) orelse return null;
    return try read(ex, frame, state, try resolve(ex, frame, state, segments, item.span), item.span);
}

/// Whether `id` is a chain designating whole bus elements, decided without evaluating it.
fn busValued(ex: *Executor, frame: *Frame, state: *State, id: api.NodeId) api.Failure!bool {
    const segments = try claimed(ex, frame, state, id) orelse return false;
    const wire = rootWire(ex, frame, state, (try rootOf(ex, id)).?).?;
    const symbol = frame.find(segments[0].name).?;
    var bus: ?u32 = wire.instance;
    const first: usize = if (symbol.data == .component) 2 else 1;
    for (segments[first..]) |segment| {
        const instance = state.instances.items[bus orelse return false];
        bus = (instance.field(segment.name) orelse return false).bus;
    }
    return bus != null;
}

// ------------------------------------------------------------------ assignments

/// A bus value: the addressed cells of a chain and their bus.
const BusValue = struct { place: Place, value: Value };

fn busValue(ex: *Executor, frame: *Frame, state: *State, id: api.NodeId) api.Failure!BusValue {
    const item = try ex.get(id);
    const segments = try claimed(ex, frame, state, id) orelse return ex.unsupported(item.span, "bus values other than bus accesses are not supported");
    const place = try resolve(ex, frame, state, segments, item.span);
    if (place.instance == null) return ex.malformed(item.span);
    return .{ .place = place, .value = try read(ex, frame, state, place, item.span) };
}

/// One store into the target cell `cell` (own cell index or child local) of `value`.
fn store(ex: *Executor, frame: *Frame, place: Place, cell: usize, value: ir.Register, origin: ir.Origin, span: api.Span) api.Failure!u32 {
    switch (place.owner) {
        .own => |index| {
            const signal = frame.signals.items[index];
            const key = signal.first_key + @as(u32, @intCast(cell));
            try frame.emitter.emit(ex.scratch, .{ .store_signal = .{ .signal = .{ .offset = key }, .value = value, .origin = origin, .span = span } });
            return key;
        },
        .component => |component| {
            const local: u32 = @intCast(cell);
            const key = try Executor.componentKey(frame, component, local);
            component.remaining -|= 1;
            const trigger: ir.Trigger = if (frame.unknown) .unknown else if (component.remaining == 0) .last else .not_last;
            try frame.emitter.emit(ex.scratch, .{ .store_signal = .{
                .signal = .{ .owner = .{ .component = @fromBackingInt(component.slot) }, .offset = local },
                .value = value,
                .origin = origin,
                .trigger = trigger,
                .span = span,
            } });
            return key;
        },
    }
}

fn stateCells(frame: *Frame, place: Place) []Assignment {
    return switch (place.owner) {
        .own => |index| frame.signals.items[index].states,
        .component => |component| component.inputs,
    };
}

/// `perform_assign` with a bus or a bus field as the target.
fn assign(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, value_node: api.NodeId, origin: ir.Origin, span: api.Span) api.Failure!void {
    const place = try resolve(ex, frame, state, segments, span);
    const total = try place.cells(ex, state, span);
    const targets = stateCells(frame, place)[place.first .. place.first + total];
    const condition = try ex.currentState(frame, span);
    // Target cell and value cell of each pair, in constraint order.
    var pairs: std.ArrayList([2]usize) = .empty;
    var value: Value = undefined;
    if (place.instance) |index| {
        const assigned = try busValue(ex, frame, state, value_node);
        value = assigned.value;
        try checkInput(ex, place, span);
        if (!std.mem.eql(usize, place.dims, assigned.place.dims)) return ex.fail(if (place.dims.len != assigned.place.dims.len) .out_of_bounds else .mismatched_dimensions, span);
        const instance = state.instances.items[index];
        const elements = try count(ex, place.dims, span);
        for (0..elements) |element| {
            const cells = targets[element * instance.size ..][0..instance.size];
            // `completely_assign_bus`: no field assigned for sure, then the same bus instance.
            for (cells) |cell| if (cell == .assigned) return busError(ex, .signal_assigned_twice, span, "Exception caused by invalid assignment\n Bus contains fields that have been previously initialized");
            if (assigned.place.instance.? != index) return busError(ex, .mismatched_dimensions, span, "Exception caused by invalid assignment: trying to assign a different instance of the bus. The instances of the buses should be equal");
            try ex.markAssigned(cells, condition, span);
            for (instance.sorted) |cell| try pairs.append(ex.scratch, .{ element * instance.size + cell, element * instance.size + cell });
        }
    } else {
        value = try ex.eval(frame, value_node);
        try checkInput(ex, place, span);
        _ = try ex.checkDims(place.dims, &.{}, value.dims, span);
        try ex.markAssigned(targets, condition, span);
        for (0..total) |cell| try pairs.append(ex.scratch, .{ cell, cell });
    }
    const keys = try ex.scratch.alloc(u32, pairs.items.len);
    for (pairs.items, keys) |pair, *key| key.* = try store(ex, frame, place, place.first + pair[0], value.cells[pair[1]].register, origin, span);
    if (origin != .constrained) return;
    if (frame.unknown) return ex.fail(.constraint_in_unknown, span);
    for (pairs.items, keys) |pair, key| {
        const cell = value.cells[pair[1]];
        if (cell.value == .non_quadratic) return ex.fail(.non_quadratic, span);
        const difference = algebra.expression.sub(ex.scratch, .{ .signal = @fromBackingInt(key) }, cell.value) catch |err| return ex.arithmetic(err, span);
        try ex.addRow(frame, difference, span);
    }
}

/// Own input buses and component outputs cannot be assigned.
fn checkInput(ex: *Executor, place: Place, span: api.Span) api.Failure!void {
    switch (place.owner) {
        .own => if (place.kind == .input) return ex.fail(.assignment_input, span),
        .component => if (place.kind != .input) return ex.fail(.assignment_output, span),
    }
}

fn busError(ex: *Executor, code: elaborate.Code, span: api.Span, message: []const u8) api.Failure {
    const err = ex.fail(code, span);
    if (ex.report) |out| out.diagnostic.message = message;
    return err;
}

/// `ConstraintEquality` of two buses: each pair of signals in `get_accesses_bus` order.
fn constrainBuses(ex: *Executor, frame: *Frame, state: *State, left_node: api.NodeId, right_node: api.NodeId, span: api.Span) api.Failure!void {
    if (frame.unknown) return ex.fail(.constraint_in_unknown, span);
    const left = try busValue(ex, frame, state, left_node);
    const right = try busValue(ex, frame, state, right_node);
    if (!std.mem.eql(usize, left.place.dims, right.place.dims)) return ex.fail(if (left.place.dims.len != right.place.dims.len) .out_of_bounds else .mismatched_dimensions, span);
    const index = left.place.instance.?;
    const instance = state.instances.items[index];
    const elements = try count(ex, left.place.dims, span);
    if (elements > 0 and right.place.instance.? != index)
        return busError(ex, .mismatched_dimensions, span, "Typing error found: mismatched instances.\n Trying to compare two different instances of a bus, the instances must be equal");
    for (0..elements) |element| for (instance.sorted) |cell| {
        const l = left.value.cells[element * instance.size + cell];
        const r = right.value.cells[element * instance.size + cell];
        const difference = algebra.expression.sub(ex.scratch, l.value, r.value) catch |err| return ex.arithmetic(err, span);
        if (difference == .non_quadratic) return ex.fail(.non_quadratic, span);
        try ex.addRow(frame, difference, span);
        try frame.emitter.emit(ex.scratch, .{ .check_constraint = .{ .left = l.register, .right = r.register, .span = span } });
    };
}
