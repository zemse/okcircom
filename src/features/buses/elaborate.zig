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
//!
//! Tags of buses and bus fields (`BusTagInfo`) live in the tags lane's frame state and follow its API: this
//! lane declares them, propagates them through bus assignments, reads and writes them, and defers stores
//! into a component's bus inputs until the tags lane creates the component.
const std = @import("std");
const api = @import("api");
const algebra = @import("algebra");
const elaborate = @import("elaborate");
const language = @import("field").language;
const tags_lane = @import("tags");

const execute = elaborate.execute;
const Executor = execute.Executor;
const Frame = execute.Frame;
const Value = execute.Value;
const Cell = execute.Cell;
const Variable = execute.Variable;
const Component = execute.Component;
const ComponentCell = execute.ComponentCell;
const Assignment = execute.Assignment;
const TagWire = tags_lane.TagWire;
const BusTags = tags_lane.BusTags;
const FieldTags = tags_lane.FieldTags;
const Expression = algebra.Expression;
const ir = api.witness;
const Data = @FieldType(api.Node, "data");
const Declaration = @FieldType(Data, "declaration");

const Definition = struct { name: api.NameId, parameters: []const api.NameId, body: []const api.NodeId, span: api.Span };

/// A field of a bus instance; `element` cells per array element, from cell `offset` of the instance.
pub const Field = struct { name: api.NameId, text: []const u8, dims: []const usize, bus: ?u32, offset: usize, element: usize, tags: []const api.NameId };

/// An `ExecutedBus`: one bus definition under one parameter vector.
pub const Instance = struct {
    definition: u32,
    key: []const u256,
    fields: []const Field,
    size: usize,
    /// Name suffix of each cell, such as `.x`, `.a[1]` or `.c.d`.
    suffixes: []const []const u8,
    /// Cells in `get_accesses_bus` order.
    sorted: []const u32,
    /// A field declares tags, at any depth.
    tagged: bool,

    fn field(self: Instance, name: api.NameId) ?Field {
        for (self.fields) |item| if (item.name == name) return item;
        return null;
    }
};

/// The bus of a bus signal: its instance and bus array lengths.
pub const Wire = struct { instance: u32, dims: []const usize };

/// Per-elaboration state in the `Executor.lanes` slot.
pub const State = struct {
    definitions: std.ArrayList(Definition) = .empty,
    instances: std.ArrayList(Instance) = .empty,
    /// `instances` by definition and key, the first of equal ones.
    lookup: std.HashMapUnmanaged(execute.Instance, u32, execute.Instance.Context, std.hash_map.default_max_load_percentage) = .empty,
    /// Bus signals by the address of their `dims`.
    wires: std.AutoHashMapUnmanaged(usize, Wire) = .empty,

    pub fn wire(self: *State, dims: []const usize) ?Wire {
        if (dims.len == 0) return null;
        return self.wires.get(@intFromPtr(dims.ptr));
    }
};

/// The lane's state once a bus was declared, for the wasm and C producers (B39): `instances` in creation
/// order are circom's `vcp.buses`.
pub fn peek(ex: *Executor) ?*State {
    const slot = ex.lanes.get(.buses) orelse return null;
    return @ptrCast(@alignCast(slot));
}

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
    if (state.lookup.get(.{ .template = index, .params = key.items })) |position| return position;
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
        try inner.declare(ex.scratch, .{ .name = try ex.canon(parameter, bus.span), .data = .{ .variable = variable } });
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
        const tags = try canonTags(ex, declaration.tags, declaration_node.span);
        try fields.append(ex.scratch, .{ .name = field_name, .text = ex.nameText(field_name), .dims = dims, .bus = nested, .offset = size, .element = element, .tags = tags });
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
    var tagged = false;
    for (fields.items) |field| {
        if (field.tags.len > 0) tagged = true;
        if (field.bus) |nested| if (state.instances.items[nested].tagged) {
            tagged = true;
        };
    }
    const result: u32 = @intCast(state.instances.items.len);
    try state.instances.append(ex.scratch, .{
        .definition = index,
        .key = key.items,
        .fields = fields.items,
        .size = size,
        .suffixes = suffixes.items,
        .sorted = sorted.items,
        .tagged = tagged,
    });
    const entry = try state.lookup.getOrPut(ex.scratch, .{ .template = index, .params = key.items });
    if (!entry.found_existing) entry.value_ptr.* = result;
    return result;
}

fn canonTags(ex: *Executor, tags: []const api.NameId, span: api.Span) api.Failure![]const api.NameId {
    const names = try ex.scratch.alloc(api.NameId, tags.len);
    for (tags, names) |tag, *slot| slot.* = try ex.canon(tag, span);
    return names;
}

// ------------------------------------------------------------------ declarations

/// `execute_bus_declaration` then the bus call of the split substitution: one flattened `OwnSignal`.
fn declare(ex: *Executor, frame: *Frame, state: *State, declaration: Declaration, span: api.Span) api.Failure!void {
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
    try frame.declare(ex.scratch, .{ .name = name, .data = .{ .signal = signal } });
    try state.wires.put(ex.scratch, @intFromPtr(own.ptr), .{ .instance = index, .dims = dims });
    try declareTags(ex, frame, state, signal, declaration, index, elements, span);
}

/// The bus's `BusTagInfo` in the tags lane: an input of a component from the wire its instance received
/// (`generate_tags_data`), any other bus from its declared tags with every field's (`collect_info_tags`).
fn declareTags(ex: *Executor, frame: *Frame, state: *State, signal: u32, declaration: Declaration, instance: u32, elements: usize, span: api.Span) api.Failure!void {
    if (!try tags_lane.tracked(ex, frame)) {
        if (declaration.tags.len > 0 or state.instances.items[instance].tagged)
            return ex.unsupported(span, "tagged buses in a template the tags lane does not run are not supported");
        return;
    }
    const input = declaration.kind == .signal_input;
    const tags = if (input and !frame.is_main) try tags_lane.busFromWire(ex, try tags_lane.inputWire(ex, frame, try ex.canon(declaration.name, span)) orelse return ex.malformed(span)) else try tags_lane.declareBus(ex, try canonTags(ex, declaration.tags, span), elements, elements, input, try fieldTags(ex, state, instance, elements, span));
    try tags_lane.putBusTags(ex, frame, signal, tags);
}

/// `collect_info_tags`: each field's declared tags without values, over `inserts` elements of its bus.
fn fieldTags(ex: *Executor, state: *State, instance: u32, inserts: usize, span: api.Span) api.Failure![]FieldTags {
    const fields = state.instances.items[instance].fields;
    const out = try ex.scratch.alloc(FieldTags, fields.len);
    for (fields, out) |field, *slot| {
        const size = try count(ex, field.dims, span);
        const cells = std.math.mul(usize, size, inserts) catch return error.CapacityExceeded;
        const inner: []FieldTags = if (field.bus) |nested| try fieldTags(ex, state, nested, cells, span) else &.{};
        slot.* = .{ .name = field.name, .tags = try tags_lane.declareBus(ex, field.tags, cells, size, false, inner) };
    }
    return out;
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
    owner: union(enum) { own: u32, component: Owner },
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

/// A component cell and where it sits in its component.
const Owner = struct { cell: *ComponentCell, component: *Component, offset: usize };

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

/// The known indexes of segment `position`: evaluated now, or taken from `items` when the chain's indexes
/// were evaluated before (all known).
fn segmentAt(ex: *Executor, frame: *Frame, segments: []const Segment, items: ?[]const []const Index, position: usize, span: api.Span) api.Failure![]const usize {
    const all = items orelse return known(ex, frame, segments[position].indexes, span);
    const result = try ex.scratch.alloc(usize, all[position].len);
    for (all[position], result) |item, *slot| slot.* = item.value orelse return ex.malformed(span);
    return result;
}

/// The component cell a chain's root indexes designate.
fn ownerOf(ex: *Executor, frame: *Frame, component: *Component, segment: Segment, span: api.Span) api.Failure!Owner {
    return ownerAt(ex, component, try known(ex, frame, segment.indexes, span), span);
}

/// The component cell at known indexes `at`.
fn ownerAt(ex: *Executor, component: *Component, at: []const usize, span: api.Span) api.Failure!Owner {
    const cell = try ex.componentCell(component, at, span);
    const offset, _ = execute.locate(component.dims, at).?;
    return .{ .cell = cell, .component = component, .offset = offset };
}

/// An evaluated index: its number when known, and its witness register.
const Index = struct { value: ?usize, register: ir.Register };

/// The indexes of every segment of a chain, evaluated in order, when one of them is not a literal number;
/// null otherwise, leaving `resolve` to evaluate them. `treat_accessing_bus` calls a chain with an index
/// unknown at constraint generation `undefined`.
fn evaluated(ex: *Executor, frame: *Frame, segments: []const Segment, span: api.Span) api.Failure!?[]const []const Index {
    const literal = blk: {
        for (segments) |segment| for (segment.indexes) |node| if ((try ex.get(node)).data != .number) break :blk false;
        break :blk true;
    };
    if (literal) return null;
    const result = try ex.scratch.alloc([]const Index, segments.len);
    for (segments, result) |segment, *slot| {
        const items = try ex.scratch.alloc(Index, segment.indexes.len);
        for (segment.indexes, items) |node, *item| {
            const cell = try ex.single(try ex.eval(frame, node), span);
            item.* = .{ .value = null, .register = cell.register };
            if (cell.value == .number) item.value = std.math.cast(usize, cell.value.number) orelse return ex.fail(.out_of_bounds, span);
        }
        slot.* = items;
    }
    return result;
}

fn moves(items: ?[]const []const Index) bool {
    for (items orelse return false) |segment| for (segment) |item| if (item.value == null) return true;
    return false;
}

/// A chain through a bus with an unknown index: `place` from its static part, the run-time cell offset
/// past `place.first`, and the end `limit` of the owner's cells the offset may select among.
const Moving = struct { place: Place, offset: ir.Register, limit: usize };

fn binary(ex: *Executor, frame: *Frame, opcode: ir.Opcode, left: ir.Register, right: ir.Register, span: api.Span) api.Failure!ir.Register {
    const out = try frame.emitter.register();
    try frame.emitter.emit(ex.scratch, .{ .binary = .{ .result = out, .opcode = opcode, .left = left, .right = right, .span = span } });
    return out;
}

/// Adds to `offset` the run-time cell number `items` select in an array of `dims` elements of `size` cells,
/// asserting that each unknown index is in range.
fn moveBy(ex: *Executor, frame: *Frame, offset: ir.Register, dims: []const usize, items: []const Index, size: usize, span: api.Span) api.Failure!ir.Register {
    if (items.len > dims.len) return ex.malformed(span);
    var total = offset;
    for (items, 0..) |item, position| {
        if (item.value == null or item.value.? >= dims[position]) {
            // A residue above p/2 compares as negative, so `p - 1 < length` holds without the `>= 0` check.
            const above = try binary(ex, frame, .ge, item.register, try ex.constant(frame, 0), span);
            try frame.emitter.emit(ex.scratch, .{ .assert = .{ .condition = above, .span = span } });
            const below = try binary(ex, frame, .lt, item.register, try ex.constant(frame, dims[position]), span);
            try frame.emitter.emit(ex.scratch, .{ .assert = .{ .condition = below, .span = span } });
        }
        var stride: usize = size;
        for (dims[position + 1 ..]) |rest| stride = std.math.mul(usize, stride, rest) catch return ex.fail(.capacity, span);
        const term = if (stride == 1) item.register else try binary(ex, frame, .mul, item.register, try ex.constant(frame, stride), span);
        total = try binary(ex, frame, .add, total, term, span);
    }
    return total;
}

/// The walk of `resolve` from the bus at `place` (array lengths `place.dims` left, unindexed) down
/// `segments`, whose evaluated indexes are `items`: known indexes move `place.first`, unknown ones the
/// run-time `offset`.
fn walk(ex: *Executor, frame: *Frame, state: *State, start: Place, segments: []const Segment, items: []const []const Index, offset: ir.Register, span: api.Span) api.Failure!struct { Place, ir.Register } {
    var place = start;
    var moved = offset;
    for (segments, items, 0..) |segment, at, position| {
        if (position > 0) {
            if (place.dims.len != 0) return ex.malformed(span);
            const instance = state.instances.items[place.instance orelse return ex.malformed(span)];
            const field = instance.field(segment.name) orelse return ex.malformed(span);
            place.first += field.offset;
            place.dims = field.dims;
            place.instance = field.bus;
        }
        if (at.len > place.dims.len) return ex.fail(.out_of_bounds, span);
        const size = if (place.instance) |index| state.instances.items[index].size else 1;
        moved = try moveBy(ex, frame, moved, place.dims, at, size, span);
        place.dims = place.dims[at.len..];
    }
    return .{ place, moved };
}

/// Opens a block run when `condition` holds; returns the block to restore.
fn open(ex: *Executor, frame: *Frame, condition: ir.Register) api.Failure!usize {
    const parent = frame.emitter.current;
    const block = try frame.emitter.block(ex.scratch);
    try frame.emitter.emit(ex.scratch, .{ .branch = .{ .condition = condition, .then = block } });
    frame.emitter.current = block.index();
    return parent;
}

/// Runs `body` for each cell offset `moving` may select, under a branch taken when it does.
fn eachOffset(ex: *Executor, frame: *Frame, moving: Moving, cells: usize, span: api.Span, context: anytype, comptime body: fn (@TypeOf(context), usize) api.Failure!void) api.Failure!void {
    var shift: usize = 0;
    while (moving.place.first + shift + cells <= moving.limit) : (shift += 1) {
        const parent = try open(ex, frame, try binary(ex, frame, .eq, moving.offset, try ex.constant(frame, shift), span));
        try body(context, moving.place.first + shift);
        frame.emitter.current = parent;
    }
}

/// A read through a bus with an unknown index: one `NonQuadratic` cell without any check
/// (`execute_bus` and `execute_component` with an `undefined` access). The witness reads the cells the
/// run-time indexes select: the first, or with `whole` every cell of the addressed bus elements of an own
/// bus, as the value of a store the reference leaves to the witness.
fn readMoving(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, items: []const []const Index, whole: bool, span: api.Span) api.Failure!Value {
    const Load = struct {
        ex: *Executor,
        frame: *Frame,
        owner: ir.SignalRef,
        local: u32,
        cells: usize,
        span: api.Span,
        fn run(self: @This(), first: usize) api.Failure!void {
            for (0..self.cells) |position| {
                var signal = self.owner;
                signal.offset += @intCast(first + position);
                const out = try self.frame.emitter.register();
                try self.frame.emitter.emit(self.ex.scratch, .{ .load_signal = .{ .result = out, .signal = signal, .span = self.span } });
                try self.frame.emitter.emit(self.ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(self.local + @as(u32, @intCast(position))), .value = out } });
            }
        }
    };
    var cells: usize = 1;
    var dims: []const usize = &.{};
    var local: u32 = 0;
    const symbol = frame.find(segments[0].name) orelse return ex.malformed(span);
    switch (symbol.data) {
        .signal => |index| {
            const signal = frame.signals.items[index];
            const wire = state.wire(signal.dims) orelse return ex.malformed(span);
            const root: Place = .{ .owner = .{ .own = index }, .kind = signal.kind, .first = 0, .dims = wire.dims, .instance = wire.instance };
            const place, const offset = try walk(ex, frame, state, root, segments, items, try ex.constant(frame, 0), span);
            if (whole) {
                cells = try place.cells(ex, state, span);
                dims = try place.valueDims(ex, state);
            }
            local = try zeroLocals(ex, frame, cells);
            const moving: Moving = .{ .place = place, .offset = offset, .limit = signal.states.len };
            try eachOffset(ex, frame, moving, cells, span, Load{ .ex = ex, .frame = frame, .owner = .{ .offset = signal.first_key }, .local = local, .cells = cells, .span = span }, Load.run);
        },
        .component => |component| {
            if (segments.len < 2 or whole) return ex.unsupported(span, "whole component buses read through unknown indexes are not supported");
            local = try zeroLocals(ex, frame, 1);
            const outer = try moveBy(ex, frame, try ex.constant(frame, 0), component.dims, items[0], 1, span);
            if (items[0].len != component.dims.len) return ex.malformed(span);
            for (component.cells, 0..) |*cell, position| {
                const child = ex.nodes.items[cell.node orelse continue];
                const declared = child.find(segments[1].name) orelse return ex.malformed(span);
                if (declared.kind == .intermediate) return ex.malformed(span);
                const wire = state.wire(declared.dims) orelse return ex.malformed(span);
                const parent = try open(ex, frame, try binary(ex, frame, .eq, outer, try ex.constant(frame, position), span));
                const root: Place = .{ .owner = .{ .component = .{ .cell = cell, .component = component, .offset = position } }, .kind = declared.kind, .first = declared.first, .dims = wire.dims, .instance = wire.instance };
                const place, const offset = try walk(ex, frame, state, root, segments[1..], items[1..], try ex.constant(frame, 0), span);
                const limit = declared.first + try count(ex, wire.dims, span) * state.instances.items[wire.instance].size;
                const moving: Moving = .{ .place = place, .offset = offset, .limit = limit };
                try eachOffset(ex, frame, moving, 1, span, Load{ .ex = ex, .frame = frame, .owner = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = 0 }, .local = local, .cells = 1, .span = span }, Load.run);
                frame.emitter.current = parent;
            }
        },
        .variable => return ex.malformed(span),
    }
    const out = try ex.scratch.alloc(Cell, cells);
    for (out, 0..) |*cell, position| {
        const register = try frame.emitter.register();
        try frame.emitter.emit(ex.scratch, .{ .load_local = .{ .result = register, .local = @fromBackingInt(local + @as(u32, @intCast(position))) } });
        cell.* = .{ .value = .non_quadratic, .register = register };
    }
    if (!whole) return ex.scalar(.non_quadratic, out[0].register);
    return .{ .dims = dims, .cells = out };
}

/// Body locals set to zero, so that values selected under unknown branches are always defined.
fn zeroLocals(ex: *Executor, frame: *Frame, cells: usize) api.Failure!u32 {
    const first = try frame.emitter.local(cells);
    const zero = try ex.constant(frame, 0);
    for (0..cells) |cell| try frame.emitter.emit(ex.scratch, .{ .store_local = .{ .local = @fromBackingInt(first + @as(u32, @intCast(cell))), .value = zero } });
    return first;
}

/// `perform_assign` into an own bus through an unknown index: constraint generation changes nothing
/// (`undefined` access), and the witness stores the value where the run-time indexes select.
fn assignMoving(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, items: []const []const Index, value: Value, origin: ir.Origin, span: api.Span) api.Failure!void {
    const symbol = frame.find(segments[0].name) orelse return ex.malformed(span);
    if (symbol.data != .signal) return ex.malformed(span);
    // Type checking rejects constraints through unknown indexes (T20462).
    if (origin == .constrained) return ex.fail(.non_quadratic, span);
    const index = symbol.data.signal;
    const signal = frame.signals.items[index];
    const wire = state.wire(signal.dims) orelse return ex.malformed(span);
    const root: Place = .{ .owner = .{ .own = index }, .kind = signal.kind, .first = 0, .dims = wire.dims, .instance = wire.instance };
    const place, const offset = try walk(ex, frame, state, root, segments, items, try ex.constant(frame, 0), span);
    const cells = @min(try place.cells(ex, state, span), value.cells.len);
    const moving: Moving = .{ .place = place, .offset = offset, .limit = signal.states.len };
    const Store = struct {
        ex: *Executor,
        frame: *Frame,
        key: u32,
        value: Value,
        cells: usize,
        origin: ir.Origin,
        span: api.Span,
        fn run(self: @This(), first: usize) api.Failure!void {
            for (self.value.cells[0..self.cells], 0..) |cell, position| {
                try self.frame.emitter.emit(self.ex.scratch, .{ .store_signal = .{ .signal = .{ .offset = self.key + @as(u32, @intCast(first + position)) }, .value = cell.register, .origin = self.origin, .span = self.span } });
            }
        }
    };
    try eachOffset(ex, frame, moving, cells, span, Store{ .ex = ex, .frame = frame, .key = signal.first_key, .value = value, .cells = cells, .origin = origin, .span = span }, Store.run);
}

/// `treat_accessing_bus` and the walk of `get_field`/`assign_value_to_field` down a chain rooted at a bus.
/// A component still waiting for tagged inputs cannot be read (`check_initialized_inputs`).
fn resolve(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, items: ?[]const []const Index, span: api.Span) api.Failure!Place {
    const symbol = frame.find(segments[0].name) orelse return ex.malformed(span);
    var place: Place = undefined;
    var position: usize = 1;
    switch (symbol.data) {
        .signal => |index| {
            const signal = frame.signals.items[index];
            const wire = state.wire(signal.dims) orelse return ex.malformed(span);
            const at = try segmentAt(ex, frame, segments, items, 0, span);
            const offset, const rest = execute.locate(wire.dims, at) orelse return ex.fail(.out_of_bounds, span);
            place = .{ .owner = .{ .own = index }, .kind = signal.kind, .first = offset * state.instances.items[wire.instance].size, .dims = rest, .instance = wire.instance };
        },
        .component => |component| {
            if (segments.len < 2) return ex.malformed(span);
            const owner = try ownerAt(ex, component, try segmentAt(ex, frame, segments, items, 0, span), span);
            if (try tags_lane.waitingCell(ex, frame, component, owner.offset)) |waiting| return tags_lane.missingTags(ex, waiting, span);
            const child = ex.nodes.items[owner.cell.node orelse return ex.fail(.uninitialized_component, span)];
            const declared = child.find(segments[1].name) orelse return ex.malformed(span);
            if (declared.kind == .intermediate) return ex.malformed(span);
            const wire = state.wire(declared.dims) orelse return ex.malformed(span);
            const after = try segmentAt(ex, frame, segments, items, 1, span);
            const offset, const rest = execute.locate(wire.dims, after) orelse return ex.fail(.out_of_bounds, span);
            place = .{ .owner = .{ .component = owner }, .kind = declared.kind, .first = declared.first + offset * state.instances.items[wire.instance].size, .dims = rest, .instance = wire.instance };
            position = 2;
        },
        .variable => return ex.malformed(span),
    }
    while (position < segments.len) : (position += 1) {
        const segment = segments[position];
        const at = try segmentAt(ex, frame, segments, items, position, span);
        if (place.dims.len != 0) return ex.malformed(span);
        const instance = state.instances.items[place.instance orelse return ex.malformed(span)];
        const field = instance.field(segment.name) orelse return ex.malformed(span);
        const offset, const rest = execute.locate(field.dims, at) orelse return ex.fail(.out_of_bounds, span);
        place.first += field.offset + offset * field.element;
        place.dims = rest;
        place.instance = field.bus;
    }
    return place;
}

/// The chain of `id` when it starts through a bus, a bus wire of a component waiting for tagged inputs
/// included.
fn claimed(ex: *Executor, frame: *Frame, state: *State, id: api.NodeId) api.Failure!?[]const Segment {
    const root = try rootOf(ex, id) orelse return null;
    if (rootWire(ex, frame, state, root) == null) {
        const symbol = frame.find(root.name) orelse return null;
        if (symbol.data != .component) return null;
        const member = root.member orelse return null;
        // A bus of a component created later: read in an arm of an inline switch with an unknown condition,
        // or before it is created (`resolve` fails).
        const later_bus = if (try ex.laterWire(frame, symbol.data.component.name, &.{member})) |wire| wire.bus else false;
        if (!later_bus and !try tags_lane.busMember(ex, frame, symbol.data.component, member)) return null;
    }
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
        .component => |owner| {
            const component = owner.cell;
            if (place.kind == .output and component.remaining != 0 and frame.speculative == 0) return ex.failDetail(.missing_inputs, span, .{ .name = ex.missingInput(ex.nodes.items[component.node orelse return ex.malformed(span)], component.*) });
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

// ------------------------------------------------------------------ tags

/// A chain ending at a tag: the fields after the root (and a component's wire) down to the tagged one, and
/// the tag.
const TagAccess = struct { fields: []const api.NameId, tag: api.NameId };

/// Whether the members after `first` reach a tag rather than a field, from bus instance `start`.
fn tagAccess(ex: *Executor, state: *State, segments: []const Segment, first: usize, start: u32) api.Failure!?TagAccess {
    var fields: std.ArrayList(api.NameId) = .empty;
    var bus: ?u32 = start;
    for (segments[first..], first..) |segment, position| {
        if (bus) |current| if (state.instances.items[current].field(segment.name)) |field| {
            try fields.append(ex.scratch, field.name);
            bus = field.bus;
            continue;
        };
        if (position != segments.len - 1) return null;
        return .{ .fields = fields.items, .tag = segment.name };
    }
    return null;
}

/// `execute_bus` on a tag of a bus or bus field, and `get_tag_value` on one of a component's bus output.
fn readTag(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, span: api.Span) api.Failure!?Value {
    const symbol = frame.find(segments[0].name) orelse return null;
    switch (symbol.data) {
        .signal => |index| {
            const wire = state.wire(frame.signals.items[index].dims) orelse return null;
            const access = try tagAccess(ex, state, segments, 1, wire.instance) orelse return null;
            if (frame.arms != 0) return try tags_lane.armRead(ex, frame, .{ .own = .{ .index = index, .path = try segmentNames(ex, segments[1..]) } }, span);
            var tags = try tags_lane.busTags(ex, frame, index) orelse return ex.unsupported(span, "tags of buses in a template the tags lane does not run are not supported");
            for (access.fields) |name| tags = tags_lane.fieldTags(tags, name) orelse return ex.malformed(span);
            return try number(ex, frame, try tags_lane.tagValue(ex, tags.state, access.tag, span));
        },
        .component => |component| {
            if (segments.len < 3) return null;
            // Only a tag evaluates the component's indexes here, which must then be known.
            const probe = rootWire(ex, frame, state, .{ .name = segments[0].name, .member = segments[1].name }) orelse {
                if (frame.arms == 0 or !try laterTag(ex, frame, component, segments)) return null;
                return try armComponentTag(ex, frame, component, segments, span);
            };
            if (try tagAccess(ex, state, segments, 2, probe.instance) == null) return null;
            if (frame.arms != 0) return try armComponentTag(ex, frame, component, segments, span);
            const owner = try ownerOf(ex, frame, component, segments[0], span);
            if (try tags_lane.waitingCell(ex, frame, component, owner.offset)) |waiting| return tags_lane.missingTags(ex, waiting, span);
            const child = ex.nodes.items[owner.cell.node orelse return ex.fail(.uninitialized_component, span)];
            const declared = child.find(segments[1].name) orelse return ex.malformed(span);
            const wire = state.wire(declared.dims) orelse return null;
            const access = try tagAccess(ex, state, segments, 2, wire.instance) orelse return null;
            if (declared.kind == .output and owner.cell.remaining != 0) return ex.failDetail(.missing_inputs, span, .{ .name = ex.missingInput(child, owner.cell.*) });
            var tags = try tags_lane.componentWire(ex, frame, component, owner.offset, segments[1].name, span) orelse return ex.malformed(span);
            for (access.fields) |name| tags = (tags_lane.wireField(tags, name) orelse return ex.malformed(span)).*;
            for (tags.tags) |tag| if (tag.name == access.tag) if (tag.value) |value| return try number(ex, frame, value);
            return ex.fail(.tag_not_initialized, span);
        },
        .variable => return null,
    }
}

/// A tag of a wire of `component` read in an arm of an inline switch with an unknown condition.
fn armComponentTag(ex: *Executor, frame: *Frame, component: *Component, segments: []const Segment, span: api.Span) api.Failure!Value {
    const offset = try tags_lane.armOffset(ex, frame, component, segments[0].indexes, span);
    return try tags_lane.armRead(ex, frame, .{ .component = .{ .component = component, .offset = offset, .member = segments[1].name, .path = try segmentNames(ex, segments[2..]) } }, span);
}

/// The names of `segments`.
fn segmentNames(ex: *Executor, segments: []const Segment) api.Failure![]const api.NameId {
    const result = try ex.scratch.alloc(api.NameId, segments.len);
    for (segments, result) |segment, *name| name.* = segment.name;
    return result;
}

/// Whether the last member of `segments` is a tag of a wire of `component`, which no cell created yet gives:
/// the members before it name a wire of the template the body creates the component with later, all of them
/// none (`Executor.laterWire`).
fn laterTag(ex: *Executor, frame: *Frame, component: *Component, segments: []const Segment) api.Failure!bool {
    const members = try ex.scratch.alloc(api.NameId, segments.len - 1);
    for (members, segments[1..]) |*name, segment| name.* = segment.name;
    if (try ex.laterWire(frame, component.name, members[0 .. members.len - 1]) == null) return false;
    return try ex.laterWire(frame, component.name, members) == null;
}

/// A tag's value, known.
fn number(ex: *Executor, frame: *Frame, value: u256) api.Failure!Value {
    return try ex.scalar(.{ .number = value }, try ex.constant(frame, value));
}

/// `perform_assign` on a tag of an own bus or bus field, after the value is evaluated: an input bus, an
/// unknown condition, an unknown value, an assigned bus or field and a second value fail in that order.
fn writeTag(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, value_node: api.NodeId, span: api.Span) api.Failure!bool {
    const symbol = frame.find(segments[0].name) orelse return false;
    if (symbol.data != .signal) return false;
    const index = symbol.data.signal;
    const signal = frame.signals.items[index];
    const wire = state.wire(signal.dims) orelse return false;
    const access = try tagAccess(ex, state, segments, 1, wire.instance) orelse return false;
    const value = (try ex.single(try ex.eval(frame, value_node), span)).value;
    if (signal.kind == .input) return ex.fail(.tag_input, span);
    if (frame.unknown) return ex.fail(.tag_assignment_in_unknown, span);
    if (value != .number) return ex.fail(.non_valid_tag_assignment, span);
    var tags = try tags_lane.busTags(ex, frame, index) orelse return ex.unsupported(span, "tags of buses in a template the tags lane does not run are not supported");
    for (access.fields) |name| tags = tags_lane.fieldTags(tags, name) orelse return ex.malformed(span);
    if (tags.state.init) return ex.fail(.tag_after_init, span);
    for (tags.state.tags.items) |*tag| if (tag.name == access.tag) {
        if (tag.value != null) return ex.fail(.tag_twice, span);
        tag.value = value.number;
        tag.value_defined = true;
    };
    return true;
}

/// The tags an assignment's value carries into a bus or field: a bus value's always, a signal value's only
/// through `<==`.
fn assignedTags(ex: *Executor, frame: *Frame, value_node: api.NodeId, bus: bool, origin: ir.Origin) api.Failure!TagWire {
    if (!bus and origin != .constrained) return .{};
    return try tags_lane.valueWire(ex, frame, value_node) orelse .{};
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
            const state = try stateOf(ex);
            const segments = try claimed(ex, frame, state, assignment.target) orelse return false;
            if (assignment.kind == .variable) return writeTag(ex, frame, state, segments, assignment.value, item.span);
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
    if (item.data == .member) if (try readTag(ex, frame, state, segments, item.span)) |value| return value;
    const items = try evaluated(ex, frame, segments, item.span);
    if (moves(items)) {
        // A call argument's witness (`Frame.whole`) takes every cell an own signal's read selects.
        const own = if (frame.find(segments[0].name)) |symbol| symbol.data == .signal else false;
        return try readMoving(ex, frame, state, segments, items.?, own and frame.whole == id, item.span);
    }
    if (try later(ex, frame, segments, items, item.span)) |value| return value;
    return try read(ex, frame, state, try resolve(ex, frame, state, segments, items, item.span), item.span);
}

/// A bus field of a component not created yet, or waiting for its tagged inputs, read in an arm of an inline
/// switch with an unknown condition, which the reference never evaluates: an `Executor.pendingRead` whose
/// offset `Later.offset` finds once the component is created.
fn later(ex: *Executor, frame: *Frame, segments: []const Segment, items: ?[]const []const Index, span: api.Span) api.Failure!?Value {
    if (frame.speculative == 0) return null;
    const symbol = frame.find(segments[0].name) orelse return null;
    if (symbol.data != .component or segments.len < 2) return null;
    const component = symbol.data.component;
    const owner = try ownerAt(ex, component, try segmentAt(ex, frame, segments, items, 0, span), span);
    if (owner.cell.node != null and try tags_lane.waitingCell(ex, frame, component, owner.offset) == null) return null;
    const known_items = try ex.scratch.alloc([]const Index, segments.len);
    for (known_items, 0..) |*slot, position| {
        const at = try segmentAt(ex, frame, segments, items, position, span);
        const indexes = try ex.scratch.alloc(Index, at.len);
        for (indexes, at) |*index, value| index.* = .{ .value = value, .register = undefined };
        slot.* = indexes;
    }
    const members = try ex.scratch.alloc(api.NameId, segments.len - 1);
    for (members, segments[1..]) |*name, segment| name.* = segment.name;
    const dims: []const usize = dims: {
        const wire = try ex.laterWire(frame, component.name, members) orelse break :dims &.{};
        if (wire.bus) return ex.unsupported(span, Executor.arm_arrays);
        break :dims try ex.laterDims(frame, wire, segments[segments.len - 1].indexes.len) orelse return ex.unsupported(span, Executor.arm_arrays);
    };
    const context = try ex.scratch.create(Later);
    context.* = .{ .segments = try ex.scratch.dupe(Segment, segments), .items = known_items };
    return try ex.pendingRead(frame, owner.cell, .{ .lane = .{ .context = context, .offset = Later.offset } }, dims, span);
}

const Later = struct {
    segments: []const Segment,
    items: []const []const Index,

    fn offset(context: *const anyopaque, ex: *Executor, frame: *Frame, _: *execute.ComponentCell, span: api.Span) api.Failure!struct { u32, usize } {
        const self: *const Later = @ptrCast(@alignCast(context));
        const state = try stateOf(ex);
        const place = try resolve(ex, frame, state, self.segments, self.items, span);
        return .{ std.math.cast(u32, place.first) orelse return error.CapacityExceeded, try place.cells(ex, state, span) };
    }
};

/// Whether `id` is a chain designating whole bus elements, or an inline array whose first element is one,
/// decided without evaluating it.
fn busValued(ex: *Executor, frame: *Frame, state: *State, id: api.NodeId) api.Failure!bool {
    const item = try ex.get(id);
    if (item.data == .array_literal) {
        const elements = item.data.array_literal;
        if (elements.len == 0) return false;
        // An inline switch element is a bus value when its first arm is.
        var first = elements[0];
        while ((try ex.get(first)).data == .conditional) first = (try ex.get(first)).data.conditional.yes;
        return busValued(ex, frame, state, first);
    }
    const segments = try claimed(ex, frame, state, id) orelse return false;
    const wire = rootWire(ex, frame, state, (try rootOf(ex, id)).?) orelse return false;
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

/// `InlineSwitchOp` over buses: a known condition gives the arm it selects; the reference panics on an
/// unknown one, whose value is a single `NonQuadratic`.
fn switched(ex: *Executor, frame: *Frame, id: api.NodeId) api.Failure!api.NodeId {
    var current = id;
    while (true) {
        const item = try ex.get(current);
        if (item.data != .conditional) return current;
        const choice = item.data.conditional;
        const condition = try ex.single(try ex.eval(frame, choice.condition), (try ex.get(choice.condition)).span);
        if (condition.value != .number) return ex.unsupported(item.span, "a bus chosen under a condition unknown at compile time crashes the reference");
        current = if (language.truth(condition.value.number)) choice.yes else choice.no;
    }
}

/// The value of a bus store through an unknown index, which the reference does not check: a bus access,
/// read whole even through unknown indexes.
fn movingBus(ex: *Executor, frame: *Frame, state: *State, value_node: api.NodeId) api.Failure!Value {
    const id = try switched(ex, frame, value_node);
    const item = try ex.get(id);
    if (item.data == .array_literal) return switch (try inlineBuses(ex, frame, state, item)) {
        .value => |value| value.value,
        .moving => |span| ex.unsupported(span, "a whole bus read through an unknown index crashes the reference"),
    };
    const segments = try claimed(ex, frame, state, id) orelse return ex.unsupported(item.span, "bus values other than bus accesses are not supported");
    const items = try evaluated(ex, frame, segments, item.span);
    if (moves(items)) return readMoving(ex, frame, state, segments, items.?, true, item.span);
    return read(ex, frame, state, try resolve(ex, frame, state, segments, items, item.span), item.span);
}

/// `input` is the store's span when the target is a whole input bus of a component: the reference reads a bus
/// through unknown indexes as one signal value and refuses to store it there as into an output.
fn busValue(ex: *Executor, frame: *Frame, state: *State, value_node: api.NodeId, input: ?api.Span) api.Failure!BusValue {
    switch (try busRead(ex, frame, state, value_node)) {
        .value => |value| return value,
        .moving => |span| {
            if (input) |at| return ex.fail(.assignment_output, at);
            return ex.unsupported(span, "a whole bus read through an unknown index crashes the reference");
        },
    }
}

/// A bus value, or the span of a bus access read through unknown indexes, which the reference reads as one
/// signal value.
fn busRead(ex: *Executor, frame: *Frame, state: *State, value_node: api.NodeId) api.Failure!BusRead {
    const id = try switched(ex, frame, value_node);
    const item = try ex.get(id);
    if (item.data == .array_literal) return inlineBuses(ex, frame, state, item);
    const segments = try claimed(ex, frame, state, id) orelse return ex.unsupported(item.span, "bus values other than bus accesses are not supported");
    const items = try evaluated(ex, frame, segments, item.span);
    if (moves(items)) return .{ .moving = item.span };
    const place = try resolve(ex, frame, state, segments, items, item.span);
    if (place.instance == null) return ex.malformed(item.span);
    return .{ .value = .{ .place = place, .value = try read(ex, frame, state, place, item.span) } };
}

const BusRead = union(enum) { value: BusValue, moving: api.Span };

/// `ArrayInLine` of buses: every element read in order, then the elements' lengths (`MultipleSizesInlineBuses`)
/// and buses (`DifferentBusesInline`) checked against the first's. The value's place keeps the first
/// element's owner; only its lengths and bus are read.
fn inlineBuses(ex: *Executor, frame: *Frame, state: *State, item: api.Node) api.Failure!BusRead {
    const elements = item.data.array_literal;
    const values = try ex.scratch.alloc(BusValue, elements.len);
    for (elements, values) |element, *slot| slot.* = switch (try busRead(ex, frame, state, element)) {
        .value => |value| value,
        .moving => |span| return .{ .moving = span },
    };
    const first = values[0].place;
    for (values[1..]) |value| if (!std.mem.eql(usize, value.place.dims, first.dims)) return ex.fail(.multiple_sizes_inline_buses, item.span);
    // The reference reads each element's first bus to compare instances, panicking on none (memory_slice.rs:378).
    if (try count(ex, first.dims, item.span) == 0) return ex.unsupported(item.span, "an inline array of bus arrays of no elements crashes the reference");
    for (values) |value| if (value.place.instance.? != first.instance.?) return ex.fail(.different_buses_inline, item.span);
    const dims = try ex.scratch.alloc(usize, first.dims.len + 1);
    dims[0] = elements.len;
    @memcpy(dims[1..], first.dims);
    var cells: std.ArrayList(Cell) = .empty;
    for (values) |value| try cells.appendSlice(ex.scratch, value.value.cells);
    var place = first;
    place.dims = dims;
    return .{ .value = .{ .place = place, .value = .{ .dims = try place.valueDims(ex, state), .cells = cells.items } } };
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
        .component => |owner| {
            const component = owner.cell;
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
        .component => |owner| owner.cell.inputs,
    };
}

/// The checks and assignment states of a store of `value` into `place`: the target and value cell of each
/// pair, in constraint order. `bus` is the value's bus for a bus value.
fn pair(ex: *Executor, state: *State, frame: *Frame, place: Place, value: Value, value_place: ?Place, condition: Assignment, span: api.Span) api.Failure![]const [2]usize {
    const total = try place.cells(ex, state, span);
    const targets = stateCells(frame, place)[place.first .. place.first + total];
    var pairs: std.ArrayList([2]usize) = .empty;
    if (place.instance) |index| {
        const assigned = value_place orelse return ex.malformed(span);
        if (!std.mem.eql(usize, place.dims, assigned.dims)) return ex.fail(if (place.dims.len != assigned.dims.len) .out_of_bounds else .mismatched_dimensions, span);
        const instance = state.instances.items[index];
        const elements = try count(ex, place.dims, span);
        for (0..elements) |element| {
            const cells = targets[element * instance.size ..][0..instance.size];
            // `completely_assign_bus`: no field assigned for sure, then the same bus instance.
            for (cells) |cell| if (cell == .assigned) return busError(ex, .signal_assigned_twice, span, "Exception caused by invalid assignment\n Bus contains fields that have been previously initialized");
            if (assigned.instance.? != index) return busError(ex, .mismatched_dimensions, span, "Exception caused by invalid assignment: trying to assign a different instance of the bus. The instances of the buses should be equal");
            try ex.markAssigned(cells, condition, span);
            for (instance.sorted) |cell| try pairs.append(ex.scratch, .{ element * instance.size + cell, element * instance.size + cell });
        }
    } else {
        _ = try ex.checkDims(place.dims, &.{}, value.dims, span);
        try ex.markAssigned(targets, condition, span);
        for (0..total) |cell| try pairs.append(ex.scratch, .{ cell, cell });
    }
    return pairs.items;
}

/// `perform_assign` with a bus or a bus field as the target.
fn assign(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, value_id: api.NodeId, origin: ir.Origin, span: api.Span) api.Failure!void {
    var value_node = value_id;
    const symbol = frame.find(segments[0].name) orelse return ex.malformed(span);
    if (symbol.data == .component) {
        const owner = try ownerOf(ex, frame, symbol.data.component, segments[0], span);
        if (try tags_lane.waitingCell(ex, frame, owner.component, owner.offset)) |pending| return deferInput(ex, frame, state, pending, owner, segments, value_node, origin, span);
    }
    // Type checking rejects component signal stores through unknown indexes (T2O461-A).
    const items = if (symbol.data == .signal) try evaluated(ex, frame, segments, span) else null;
    if (moves(items)) {
        var bus: ?u32 = (state.wire(frame.signals.items[symbol.data.signal].dims) orelse return ex.malformed(span)).instance;
        for (segments[1..]) |segment| bus = ((state.instances.items[bus orelse return ex.malformed(span)]).field(segment.name) orelse return ex.malformed(span)).bus;
        const value = if (bus != null) try movingBus(ex, frame, state, value_node) else try ex.eval(frame, value_node);
        return assignMoving(ex, frame, state, segments, items.?, value, origin, span);
    }
    const place = try resolve(ex, frame, state, segments, items, span);
    const condition = try ex.currentState(frame, span);
    var value: Value = undefined;
    var value_place: ?Place = null;
    if (place.instance != null) {
        value_node = try switched(ex, frame, value_node);
        const assigned = try busValue(ex, frame, state, value_node, if (place.owner == .component and segments.len == 2) span else null);
        value = assigned.value;
        value_place = assigned.place;
    } else value = try ex.eval(frame, value_node);
    try checkInput(ex, place, span);
    if (place.owner == .component) {
        const owner = place.owner.component;
        const path = try ex.scratch.alloc(api.NameId, segments.len - 1);
        for (segments[1..], path) |segment, *slot| slot.* = segment.name;
        try tags_lane.checkBusInput(ex, frame, owner.component, owner.offset, path, try assignedTags(ex, frame, value_node, false, origin), span);
    }
    const pairs = try pair(ex, state, frame, place, value, value_place, condition, span);
    if (place.owner == .own) try propagate(ex, frame, state, segments, place, value_node, origin, span);
    const keys = try ex.scratch.alloc(u32, pairs.len);
    for (pairs, keys) |item, *key| key.* = try store(ex, frame, place, place.first + item[0], value.cells[item[1]].register, origin, span);
    try addRows(ex, frame, value, pairs, keys, origin, span);
}

/// `perform_tag_propagation_bus` into the assigned bus or field of an own bus, over the elements or cells
/// assigned.
fn propagate(ex: *Executor, frame: *Frame, state: *State, segments: []const Segment, place: Place, value_node: api.NodeId, origin: ir.Origin, span: api.Span) api.Failure!void {
    var tags = try tags_lane.busTags(ex, frame, place.owner.own) orelse return;
    for (segments[1..]) |segment| tags = tags_lane.fieldTags(tags, segment.name) orelse return ex.malformed(span);
    const inserts = if (place.instance != null) try count(ex, place.dims, span) else try place.cells(ex, state, span);
    try tags_lane.propagateBus(ex, tags, try assignedTags(ex, frame, value_node, place.instance != null, origin), inserts);
}

/// The constraint rows of a `<==` store, each target key minus its value cell.
fn addRows(ex: *Executor, frame: *Frame, value: Value, pairs: []const [2]usize, keys: []const u32, origin: ir.Origin, span: api.Span) api.Failure!void {
    if (origin != .constrained) return;
    if (frame.unknown) return ex.fail(.constraint_in_unknown, span);
    for (pairs, keys) |item, key| {
        const cell = value.cells[item[1]];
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
    return ex.failDetail(code, span, .{ .message = message });
}

// ------------------------------------------------------------------ inputs of components waiting for tags

/// A store into a bus input of a component waiting for its tagged inputs (`to_assign_input_buses` and
/// `to_assign_input_bus_fields`): the access and value evaluated when the statement ran, and the keys its
/// constraint rows already use.
const Waiting = struct {
    state: *State,
    owner: Owner,
    /// The input, then the fields down to the assigned one, with their indexes.
    names: []const api.NameId,
    indexes: []const []const usize,
    value: Value,
    /// The value's bus for a bus value.
    value_place: ?Place,
    keys: []const u32,
    condition: Assignment,
    origin: ir.Origin,
    unknown: bool,
    block: usize,
    span: api.Span,
};

/// `assign_value_to_bus_no_init` and `assign_value_to_bus_field_no_init`: the tags checked now, the store
/// once the component exists; the rows use fresh keys the store binds.
fn deferInput(ex: *Executor, frame: *Frame, state: *State, pending: *tags_lane.Pending, owner: Owner, segments: []const Segment, value_id: api.NodeId, origin: ir.Origin, span: api.Span) api.Failure!void {
    // An inline switch is a bus value when its first arm is; only then is its condition evaluated here.
    var first = value_id;
    while ((try ex.get(first)).data == .conditional) first = (try ex.get(first)).data.conditional.yes;
    const value_node = if (first != value_id and try busValued(ex, frame, state, first)) try switched(ex, frame, value_id) else value_id;
    const bus = try busValued(ex, frame, state, value_node);
    var value: Value = undefined;
    var value_place: ?Place = null;
    if (bus) {
        const assigned = switch (try busRead(ex, frame, state, value_node)) {
            .value => |assigned| assigned,
            // Queued as a signal store, which fails as a store into an output once the component exists.
            .moving => |at| if (segments.len == 2) return tags_lane.deferMisplaced(ex, frame, pending, segments[1].name, span) else return ex.unsupported(at, "a whole bus read through an unknown index crashes the reference"),
        };
        value = assigned.value;
        value_place = assigned.place;
    } else value = try ex.eval(frame, value_node);
    const names = try ex.scratch.alloc(api.NameId, segments.len - 1);
    const indexes = try ex.scratch.alloc([]const usize, segments.len - 1);
    for (segments[1..], names, indexes) |segment, *name, *slot| {
        name.* = segment.name;
        slot.* = try known(ex, frame, segment.indexes, span);
    }
    var pairs: std.ArrayList([2]usize) = .empty;
    if (value_place) |place| {
        const instance = state.instances.items[place.instance.?];
        for (0..try count(ex, place.dims, span)) |element| for (instance.sorted) |cell| try pairs.append(ex.scratch, .{ element * instance.size + cell, element * instance.size + cell });
    } else for (0..value.cells.len) |cell| try pairs.append(ex.scratch, .{ cell, cell });
    const keys = try ex.scratch.alloc(u32, if (origin == .constrained) value.cells.len else 0);
    for (keys) |*key| key.* = try frame.key(1);
    const entry = try ex.scratch.create(Waiting);
    entry.* = .{
        .state = state,
        .owner = owner,
        .names = names,
        .indexes = indexes,
        .value = value,
        .value_place = value_place,
        .keys = keys,
        .condition = try ex.currentState(frame, span),
        .origin = origin,
        .unknown = frame.unknown,
        .block = frame.emitter.current,
        .span = span,
    };
    const tags = try assignedTags(ex, frame, value_node, false, origin);
    try tags_lane.deferBusInput(ex, frame, pending, names, tags, .{ .context = entry, .replay = replay }, names.len == 1, span);
    if (origin != .constrained) return;
    const row_keys = try ex.scratch.alloc(u32, pairs.items.len);
    for (pairs.items, row_keys) |item, *key| key.* = keys[item[0]];
    try addRows(ex, frame, value, pairs.items, row_keys, origin, span);
}

/// Stores a deferred input once its component exists, into the block it was made in; failures are reported
/// at `span`, the statement completing the component's tagged inputs.
fn replay(context: *anyopaque, ex: *Executor, frame: *Frame, cell: *ComponentCell, child_index: u32, span: api.Span) api.Failure!void {
    const entry: *Waiting = @ptrCast(@alignCast(context));
    const state = entry.state;
    const child = ex.nodes.items[child_index];
    const declared = child.find(entry.names[0]) orelse return ex.malformed(span);
    if (declared.kind != .input) return ex.fail(.assignment_output, span);
    const wire = state.wire(declared.dims) orelse return ex.malformed(span);
    const offset, const rest = execute.locate(wire.dims, entry.indexes[0]) orelse return ex.fail(.out_of_bounds, span);
    var place: Place = .{ .owner = .{ .component = .{ .cell = cell, .component = entry.owner.component, .offset = entry.owner.offset } }, .kind = .input, .first = declared.first + offset * state.instances.items[wire.instance].size, .dims = rest, .instance = wire.instance };
    for (entry.names[1..], entry.indexes[1..]) |name, at| {
        if (place.dims.len != 0) return ex.malformed(span);
        const field = state.instances.items[place.instance orelse return ex.malformed(span)].field(name) orelse return ex.malformed(span);
        const field_offset, const field_rest = execute.locate(field.dims, at) orelse return ex.fail(.out_of_bounds, span);
        place.first += field.offset + field_offset * field.element;
        place.dims = field_rest;
        place.instance = field.bus;
    }
    const pairs = try pair(ex, state, frame, place, entry.value, entry.value_place, entry.condition, span);
    for (pairs) |item| {
        const local: u32 = @intCast(place.first + item[0]);
        if (entry.keys.len > 0) {
            if (cell.keys[local] != 0 and cell.keys[local] != entry.keys[item[1]])
                return ex.unsupported(span, "an input assigned twice before its component with tagged inputs is created is not supported");
            cell.keys[local] = entry.keys[item[1]];
        } else _ = try Executor.componentKey(frame, cell, local);
        cell.remaining -|= 1;
        const trigger: ir.Trigger = if (entry.unknown) .unknown else if (cell.remaining == 0) .last else .not_last;
        try frame.emitter.blocks.items[entry.block].append(ex.scratch, .{ .store_signal = .{
            .signal = .{ .owner = .{ .component = @fromBackingInt(cell.slot) }, .offset = local },
            .value = entry.value.cells[item[1]].register,
            .origin = entry.origin,
            .trigger = trigger,
            .span = entry.span,
        } });
    }
}

/// `ConstraintEquality` of two buses: each pair of signals in `get_accesses_bus` order.
fn constrainBuses(ex: *Executor, frame: *Frame, state: *State, left_node: api.NodeId, right_node: api.NodeId, span: api.Span) api.Failure!void {
    if (frame.unknown) return ex.fail(.constraint_in_unknown, span);
    const left = try busValue(ex, frame, state, left_node, null);
    const right = try busValue(ex, frame, state, right_node, null);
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
