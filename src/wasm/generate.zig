//! The elaboration observer and the circuit model `Circuit::build` (circuit_design/build.rs) starts from: one
//! instance per new node in completion order (circom's `vcp.templates`), its wires, used components, uniform
//! clusters and translated code, then the producer's totals (`produce_dags_stats`, the witness list).
const std = @import("std");
const api = @import("api");
const elaborate = @import("elaborate");
const ir = @import("ir.zig");
const translate = @import("translate.zig");
const emit = @import("emit.zig");
const functions = @import("functions.zig");
const bus_lane = @import("buses").elaboration_handler;

const Executor = elaborate.execute.Executor;
const Frame = elaborate.execute.Frame;
const Value = elaborate.execute.Value;

pub const Instance = struct {
    header: []const u8,
    wires: []const translate.Wire,
    inputs: usize,
    outputs: usize,
    number_of_components: usize,
    /// `produce_dags_stats` over this subtree.
    created: usize,
    needed_indexes: usize,
    /// Signals of the subtree, constant one excluded.
    total: usize,
    code: []*ir.Inst = &.{},
    var_stack_depth: usize = 0,
    expression_depth: usize = 0,
    template: []const u8 = "",
    /// Created in a mixed component array somewhere (`templates_in_mixed`): it gets an io table.
    in_mixed: bool = false,
    /// The parameter values, in name order (`TemplateInstance::header`).
    parameters: []const translate.Parameter = &.{},
    /// An `extern_c` custom template: the C producer calls a user-written function for its body.
    extern_c: bool = false,
};

pub const Generator = struct {
    arena: std.mem.Allocator,
    no_init: bool = false,
    /// The field the circuit was compiled in (`--prime`).
    prime: api.Prime = .bn128,
    frames: std.AutoHashMapUnmanaged(*Frame, *translate.Analysis) = .empty,
    instances: std.ArrayList(Instance) = .empty,
    tracker: translate.Tracker = .{},
    strings: translate.Strings = .{},
    functions: functions.Functions = .{},
    /// The bus instances created so far, by bus ID (`vcp.buses`).
    buses: std.ArrayList(translate.Bus) = .empty,
    /// The first construct outside the v1 subset, if any.
    reason: ?[]const u8 = null,

    /// Program the observed frames run, set by `begin`.
    program: ?api.Program = null,
    /// `assert` arguments, to tell an `assert` over an unknown value.
    asserted: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    /// Per observed template frame: its own body's first statement and the parameter values read there.
    states: std.AutoHashMapUnmanaged(*Frame, State) = .empty,
    /// Template-frame calls under evaluation, innermost last.
    calls: std.ArrayList(Call) = .empty,

    /// `can_be_simplified` of a call (execute.rs `execute_function_call`): false once its body itself, not
    /// a function it calls, runs a `log` or an `assert` over an unknown value. `body` is the frame of the
    /// first statement run while the call is innermost: arguments' calls are closed by then.
    const Call = struct { body: ?*Frame = null, dirty: bool = false };

    const State = struct { first: ?api.NodeId = null, source: ?elaborate.execute.Template = null, parameters: ?[]const translate.Parameter = null };

    pub fn observer(self: *Generator) elaborate.execute.Observer {
        return .{ .context = self, .begin = begin, .finish = finish, .statement = statement, .enter = enter, .expression = expression };
    }

    fn isCall(self: *Generator, id: api.NodeId) bool {
        const program = self.program orelse return false;
        return program.nodes[id.index()].data == .call;
    }

    fn enter(raw: *anyopaque, frame: *Frame, id: api.NodeId) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        if (!self.frames.contains(frame) or !self.isCall(id)) return;
        try self.calls.append(self.arena, .{});
    }

    /// The innermost template-frame call whose body `frame` runs, if any.
    fn ownCall(self: *Generator, frame: *Frame) ?*Call {
        if (self.frames.contains(frame) or self.calls.items.len == 0) return null;
        const call = &self.calls.items[self.calls.items.len - 1];
        if (call.body == null) call.body = frame;
        return if (call.body == frame) call else null;
    }

    fn begin(raw: *anyopaque, executor: *Executor, frame: *Frame) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        self.program = executor.program;
        const analysis = try self.arena.create(translate.Analysis);
        analysis.* = .{};
        try self.frames.put(self.arena, frame, analysis);
        // The first statement of the template's own body (a `T$main` copy declares its array parameters first).
        const source = originalOf(executor, executor.templates.items[frame.template]);
        const body = executor.program.nodes[source.body.index()];
        const first: ?api.NodeId = if (body.data == .block and body.data.block.len > 0) body.data.block[0] else null;
        try self.states.put(self.arena, frame, .{ .first = first, .source = source });
    }

    fn statement(raw: *anyopaque, frame: *Frame, id: api.NodeId) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        const own = self.ownCall(frame);
        if (self.program) |program| switch (program.nodes[id.index()].data) {
            .log_statement => if (own) |call| {
                call.dirty = true;
            },
            .assert_statement => |argument| try self.asserted.put(self.arena, argument, {}),
            else => {},
        };
        const analysis = self.frames.get(frame) orelse return;
        try analysis.reached.put(self.arena, id, {});
        if (self.states.getPtr(frame)) |state| if (state.parameters == null and state.first != null and state.first.? == id) {
            state.parameters = self.parameterValues(frame, state.source.?) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => null,
            };
        };
    }

    /// `Analysis::computed`: a single known number joins the values seen, anything else is top.
    fn expression(raw: *anyopaque, frame: *Frame, id: api.NodeId, value: Value) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        if (self.asserted.contains(id) and (value.cells.len != 1 or value.cells[0].value != .number)) if (self.ownCall(frame)) |call| {
            call.dirty = true;
        };
        const analysis = self.frames.get(frame) orelse return;
        var simplifiable = true;
        if (self.isCall(id)) {
            const call = self.calls.pop() orelse return;
            simplifiable = !call.dirty;
        }
        if (value.dims.len != 0 or value.cells.len != 1) return;
        const new: translate.Computed = if (!simplifiable) .top else switch (value.cells[0].value) {
            .number => |n| .{ .value = n },
            else => .top,
        };
        const entry = try analysis.computed.getOrPut(self.arena, id);
        if (!entry.found_existing) {
            entry.value_ptr.* = new;
        } else if (entry.value_ptr.* == .value and !(new == .value and new.value == entry.value_ptr.value)) {
            entry.value_ptr.* = .top;
        }
    }

    fn fail(self: *Generator, why: []const u8) void {
        if (self.reason == null) self.reason = why;
    }

    fn finish(raw: *anyopaque, executor: *Executor, frame: *Frame, index: u32) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        const analysis = self.frames.get(frame) orelse {
            // A body a lane runs without the core's statement walk (tags): its analysis is incomplete.
            try self.instances.append(self.arena, .{ .header = "", .wires = &.{}, .inputs = 0, .outputs = 0, .number_of_components = 0, .created = 1, .needed_indexes = 0, .total = 0 });
            return self.fail("templates with tagged inputs");
        };
        _ = self.frames.remove(frame);
        if (index != self.instances.items.len) return self.fail("instances finished out of order");
        self.add(executor, frame, index, analysis) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => {},
        };
        // Main finishes last: every function instance a template calls exists, and the program is alive.
        if (frame.is_main and self.reason == null) self.addFunctions(executor) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => {},
        };
    }

    /// The instance's parameter values (`header`): the frame's variables named as the parameters, shapes
    /// included (array arguments). A body may assign a parameter, so they are read before its first statement.
    fn parameterValues(self: *Generator, frame: *Frame, source: elaborate.execute.Template) translate.Error![]const translate.Parameter {
        const a = self.arena;
        const program = self.program orelse return error.Unsupported;
        var parameters: std.ArrayList(translate.Parameter) = .empty;
        for (source.parameters) |parameter| {
            const name = program.names[parameter.index()];
            const symbol = for (frame.symbols.items) |symbol| {
                if (std.mem.eql(u8, program.names[symbol.name.index()], name)) break symbol;
            } else {
                self.fail("malformed template frame");
                return error.Unsupported;
            };
            if (symbol.data != .variable) {
                self.fail("malformed template frame");
                return error.Unsupported;
            }
            const variable = symbol.data.variable;
            const values = try a.alloc(u256, variable.cells.len);
            for (values, variable.cells) |*v, cell| {
                if (cell != .number) {
                    self.fail("an unknown template argument");
                    return error.Unsupported;
                }
                v.* = cell.number;
            }
            try parameters.append(a, .{ .name = try a.dupe(u8, name), .dims = try a.dupe(usize, variable.dims), .values = values });
        }
        return parameters.items;
    }

    fn add(self: *Generator, executor: *Executor, frame: *Frame, index: u32, analysis: *translate.Analysis) translate.Error!void {
        const frame_state = self.states.get(frame) orelse State{};
        const a = self.arena;
        const node = executor.nodes.items[index];
        const definition = executor.templates.items[frame.template];
        // The arrays lane runs a main with inline-array arguments as a copy `T$main` whose array parameters
        // are variables declared first in its body; circom's instance is `T`, those arrays its parameters.
        const source = originalOf(executor, definition);
        const name = executor.nameText(source.name);
        const header = try std.fmt.allocPrint(a, "{s}_{d}", .{ name, index });
        var placeholder: Instance = .{ .template = try a.dupe(u8, name), .header = header, .wires = &.{}, .inputs = node.inputs, .outputs = node.outputs, .number_of_components = 0, .created = 1, .needed_indexes = 0, .total = node.total };
        // Keep the instance list aligned with the nodes even when this one is outside the subset.
        try self.instances.append(a, placeholder);
        const slot = &self.instances.items[index];

        try self.addBuses(executor);
        if (frame.symbols.items.len < source.parameters.len) {
            self.fail("malformed template frame");
            return error.Unsupported;
        }
        var wires: std.ArrayList(translate.Wire) = .empty;
        for (node.declared) |declared| {
            // A bus signal's lengths end with its element size.
            const bus = if (bus_lane.peek(executor)) |state| state.wire(declared.dims) else null;
            try wires.append(a, .{
                .name = try a.dupe(u8, executor.nameText(declared.name)),
                .kind = switch (declared.kind) {
                    .input => .input,
                    .output => .output,
                    .intermediate => .intermediate,
                },
                .dims = try a.dupe(usize, if (bus) |b| b.dims else declared.dims),
                .local_id = declared.first,
                .size = translate.product(declared.dims),
                .bus = if (bus) |b| @as(usize, b.instance) else null,
            });
        }
        slot.wires = wires.items;
        placeholder = slot.*;

        // Triggers in `build_connexions` order, which `finish` gave the edges.
        var components: std.ArrayList(translate.Component) = .empty;
        var created: usize = 1;
        var needed: usize = 0;
        for (frame.components.items) |component| {
            if (component.anonymous) {
                self.fail("anonymous components");
                return error.Unsupported;
            }
            var child: ?usize = null;
            var mixed = false;
            var first_edge: ?usize = null;
            var positions: std.ArrayList(usize) = .empty;
            for (node.edges, 0..) |edge, edge_index| {
                const link = linkOfEdge(executor, frame, edge) orelse continue;
                if (link.component != component) continue;
                if (first_edge == null) first_edge = edge_index;
                if (child) |c| {
                    if (c != edge.child) mixed = true;
                } else child = edge.child;
                try positions.append(a, flatten(component.dims, link.indexes));
            }
            const instance = child orelse continue;
            if (mixed) {
                var cells: std.ArrayList(ir.Inst.Create) = .empty;
                var kinds: std.ArrayList(usize) = .empty;
                for (node.edges, 0..) |edge, edge_index| {
                    const link = linkOfEdge(executor, frame, edge) orelse continue;
                    if (link.component != component) continue;
                    const sub = &self.instances.items[edge.child];
                    var cell_name: std.ArrayList(u8) = .empty;
                    try cell_name.appendSlice(a, executor.nameText(component.name));
                    for (link.indexes) |i| try cell_name.print(a, "[{d}]", .{i});
                    sub.in_mixed = true;
                    if (std.mem.indexOfScalar(usize, kinds.items, edge.child) == null) try kinds.append(a, edge.child);
                    try cells.append(a, .{
                        .message_id = index,
                        .symbol = sub.header,
                        .cmp = undefined,
                        .signal_offset = edge.in_number,
                        .number_of_cmp = 1,
                        .defined_positions = &.{0},
                        // The cell's offset in the array, until translation builds its slot.
                        .signal_offset_jump = flatten(component.dims, link.indexes),
                        .has_inputs = sub.inputs > 0,
                        .name = cell_name.items,
                        .dims = try a.dupe(usize, component.dims),
                        .component_offset = self.componentOffset(node.edges[0..edge_index]),
                    });
                }
                try components.append(a, .{
                    .name = try a.dupe(u8, executor.nameText(component.name)),
                    .dims = try a.dupe(usize, component.dims),
                    .instance = null,
                    .create = null,
                    .instances = kinds.items,
                    .template = self.instances.items[instance].template,
                    .mixed = cells.items,
                });
                placeholder.number_of_components += translate.product(component.dims);
                continue;
            }
            const sub = self.instances.items[instance];
            std.mem.sort(usize, positions.items, {}, std.sort.asc(usize));
            const count = translate.product(component.dims);
            try components.append(a, .{
                .name = try a.dupe(u8, executor.nameText(component.name)),
                .dims = try a.dupe(usize, component.dims),
                .instance = instance,
                .create = .{
                    .message_id = index,
                    .symbol = sub.header,
                    .cmp = undefined,
                    .signal_offset = node.edges[first_edge.?].in_number,
                    .number_of_cmp = count,
                    .defined_positions = positions.items,
                    .signal_offset_jump = sub.total,
                    .has_inputs = sub.inputs > 0,
                    .name = try a.dupe(u8, executor.nameText(component.name)),
                    .dims = try a.dupe(usize, component.dims),
                    .component_offset = self.componentOffset(node.edges[0..first_edge.?]),
                    .component_offset_jump = sub.created,
                },
            });
            placeholder.number_of_components += count;
        }
        for (node.edges) |edge| {
            const sub = self.instances.items[edge.child];
            created += sub.created;
            needed += sub.needed_indexes;
        }
        placeholder.created = created;
        placeholder.needed_indexes = needed + placeholder.number_of_components;
        slot.* = placeholder;

        var parameters: std.ArrayList(translate.Parameter) = .empty;
        try parameters.appendSlice(a, frame_state.parameters orelse try self.parameterValues(frame, source));
        std.mem.sort(translate.Parameter, parameters.items, {}, struct {
            fn less(_: void, l: translate.Parameter, r: translate.Parameter) bool {
                return std.mem.lessThan(u8, l.name, r.name);
            }
        }.less);
        slot.parameters = parameters.items;
        const declaration = executor.program.nodes[source.node.index()].data;
        slot.extern_c = declaration == .template and declaration.template.extern_c;
        var children: std.ArrayList(translate.Child) = .empty;
        for (self.instances.items[0..index]) |instance| {
            try children.append(a, .{ .header = instance.header, .template = instance.template, .wires = instance.wires, .inputs = instance.inputs });
        }
        var reason: []const u8 = "";
        var translator: translate.Translator = .{
            .arena = a,
            .tracker = &self.tracker,
            .strings = &self.strings,
            .functions = &self.functions,
            .reason = &reason,
            .input = .{
                .program = executor.program,
                .body = source.body,
                .parameters = parameters.items,
                .wires = wires.items,
                .components = components.items,
                .children = children.items,
                .buses = self.buses.items,
                .analysis = analysis,
                .message_id = index,
                .no_init = self.no_init,
            },
        };
        const out = translator.run() catch |err| {
            if (err == error.Unsupported) self.fail(reason);
            return err;
        };
        slot.code = out.code;
        slot.var_stack_depth = out.var_stack_depth;
        slot.expression_depth = out.expression_depth;
    }

    /// The bus instances the lane created since the last template, as `build_bus_info` describes them.
    fn addBuses(self: *Generator, executor: *Executor) translate.Error!void {
        const state = bus_lane.peek(executor) orelse return;
        const a = self.arena;
        for (state.instances.items[self.buses.items.len..]) |instance| {
            const fields = try a.alloc(translate.Field, instance.fields.len);
            for (fields, instance.fields) |*slot, field| {
                const count = translate.product(field.dims);
                // The reference divides a field's size by its element count (`get_info_buses`) and panics.
                if (count == 0) {
                    self.fail("a bus field of no elements");
                    return error.Unsupported;
                }
                slot.* = .{ .name = try a.dupe(u8, field.text), .dims = try a.dupe(usize, field.dims), .size = count * field.element, .offset = field.offset, .bus = if (field.bus) |inner| @as(usize, inner) else null };
            }
            try self.buses.append(a, .{ .fields = fields, .size = instance.size });
        }
    }

    /// `main_input_list`: main's inputs by name, a bus input as every signal it holds under its qualified
    /// name, then the bus itself.
    pub fn mainInputs(self: *Generator, a: std.mem.Allocator) error{ OutOfMemory, Unsupported }![]const emit.InputInfo {
        const instances = self.instances.items;
        const main = instances[instances.len - 1];
        var list: std.ArrayList(emit.InputInfo) = .empty;
        for (main.wires) |wire| {
            if (wire.kind != .input) continue;
            const bus = wire.bus orelse {
                try list.append(a, .{ .name = wire.name, .start = wire.local_id + 1, .size = wire.size });
                continue;
            };
            const count = translate.product(wire.dims);
            // The reference divides the bus array's size by its element count and panics.
            if (count == 0) {
                self.fail("a bus array of no elements");
                return error.Unsupported;
            }
            var names: std.ArrayList(Element) = .empty;
            try elements(a, &names, wire.dims, "", 0);
            for (names.items) |element| try self.qualified(a, &list, bus, wire.local_id + 1 + element.position * (wire.size / count), try std.mem.concat(a, u8, &.{ wire.name, element.text }));
        }
        for (main.wires) |wire| if (wire.kind == .input and wire.bus != null) try list.append(a, .{ .name = wire.name, .start = wire.local_id + 1, .size = wire.size });
        return list.items;
    }

    const Element = struct { text: []const u8, position: usize };

    /// `get_accesses`: every element of an array as its index text and row-major position.
    fn elements(a: std.mem.Allocator, out: *std.ArrayList(Element), dims: []const usize, prefix: []const u8, base: usize) error{OutOfMemory}!void {
        if (dims.len == 0) return out.append(a, .{ .text = prefix, .position = base });
        const jump = translate.product(dims[1..]);
        for (0..dims[0]) |i| try elements(a, out, dims[1..], try std.fmt.allocPrint(a, "{s}[{d}]", .{ prefix, i }), base + i * jump);
    }

    /// `get_qualified_names`.
    fn qualified(self: *Generator, a: std.mem.Allocator, list: *std.ArrayList(emit.InputInfo), bus: usize, start: usize, prefix: []const u8) error{OutOfMemory}!void {
        for (self.buses.items[bus].fields) |field| {
            const name = try std.mem.concat(a, u8, &.{ prefix, ".", field.name });
            const inner = field.bus orelse {
                try list.append(a, .{ .name = name, .start = start + field.offset, .size = field.size });
                continue;
            };
            var names: std.ArrayList(Element) = .empty;
            try elements(a, &names, field.dims, "", 0);
            const element = field.size / translate.product(field.dims);
            for (names.items) |item| try self.qualified(a, list, inner, start + field.offset + item.position * element, try std.mem.concat(a, u8, &.{ name, item.text }));
        }
    }

    /// `get_info_buses`: per bus instance, its fields in declaration order.
    pub fn busFields(self: *Generator, a: std.mem.Allocator) error{OutOfMemory}![]const []const emit.FieldDef {
        const out = try a.alloc([]const emit.FieldDef, self.buses.items.len);
        for (out, self.buses.items) |*slot, bus| {
            const fields = try a.alloc(emit.FieldDef, bus.fields.len);
            for (fields, bus.fields) |*def, field| def.* = .{ .offset = field.offset, .dims = field.dims, .size = field.size / translate.product(field.dims), .bus = field.bus };
            slot.* = fields;
        }
        return out;
    }

    /// The DAG component offset after `edges`: every subtree's component count (`add_edge`).
    fn componentOffset(self: *Generator, edges: []const elaborate.execute.Edge) usize {
        var offset: usize = 0;
        for (edges) |edge| offset += self.instances.items[edge.child].created;
        return offset;
    }

    /// `build_function_instances`: each instance's body, in creation order; bodies may add instances.
    fn addFunctions(self: *Generator, executor: *Executor) translate.Error!void {
        var index: usize = 0;
        while (index < self.functions.list.items.len) : (index += 1) {
            const instance = self.functions.list.items[index];
            var reason: []const u8 = "";
            const empty_analysis: translate.Analysis = .{};
            var translator: translate.Translator = .{
                .arena = self.arena,
                .tracker = &self.tracker,
                .strings = &self.strings,
                .functions = &self.functions,
                .reason = &reason,
                .input = .{
                    .program = executor.program,
                    .body = executor.program.nodes[instance.node.index()].data.function.body,
                    .parameters = &.{},
                    .wires = &.{},
                    .components = &.{},
                    .children = &.{},
                    .analysis = &empty_analysis,
                    .message_id = self.instances.items.len + index,
                    .no_init = self.no_init,
                },
            };
            const out = translator.runFunction(instance) catch |err| {
                if (err == error.Unsupported) self.fail(reason);
                return err;
            };
            const slot = &self.functions.list.items[index];
            slot.code = out.code;
            slot.var_stack_depth = out.var_stack_depth;
            slot.expression_depth = out.expression_depth;
        }
    }

    pub const Files = struct { wat: []const u8 };

    pub const Support = emit.Support;

    /// The `.wat` text; null with `reason` set when the circuit is outside the subset.
    pub fn wat(self: *Generator, witness: []const api.SignalId, support: Support, comments: bool) error{ OutOfMemory, Unsupported }![]const u8 {
        if (self.reason != null) return error.Unsupported;
        const a = self.arena;
        const instances = self.instances.items;
        if (instances.len == 0) return error.Unsupported;
        const main = instances[instances.len - 1];
        const inputs = try self.mainInputs(a);
        const witness_list = try a.alloc(usize, witness.len);
        for (witness_list, witness) |*slot, signal| slot.* = signal.index();
        var messages: std.ArrayList([]const u8) = .empty;
        var templates: std.ArrayList(emit.Template) = .empty;
        var function_list: std.ArrayList(emit.Function) = .empty;
        for (instances) |instance| try messages.append(a, try std.fmt.allocPrint(a, "Error in template {s}", .{instance.header}));
        for (self.functions.list.items) |f| {
            try messages.append(a, try std.fmt.allocPrint(a, "Error in function {s}", .{f.header}));
            try function_list.append(a, .{ .header = f.header, .var_stack_depth = f.var_stack_depth, .expression_depth = f.expression_depth, .code = f.code });
        }
        // `build_io_map`: the io signals of every instance created in a mixed array, coded by their
        // position in the first instance of the same template.
        const io_map = try a.alloc(?[]const emit.IoDef, instances.len);
        for (instances, io_map) |instance, *entry| {
            entry.* = null;
            if (!instance.in_mixed) continue;
            const first = for (instances) |other| {
                if (std.mem.eql(u8, other.template, instance.template)) break other;
            } else unreachable;
            var list: std.ArrayList(emit.IoDef) = .empty;
            for (instance.wires) |wire| {
                if (wire.kind == .intermediate) continue;
                const code = for (first.wires, 0..) |w, k| {
                    if (std.mem.eql(u8, w.name, wire.name)) break k;
                } else return error.Unsupported;
                try list.append(a, .{ .code = code, .offset = wire.local_id, .lengths = wire.dims, .size = wire.size / translate.product(wire.dims), .bus = wire.bus });
            }
            entry.* = list.items;
        }
        for (instances, 0..) |instance, id| {
            try templates.append(a, .{
                .header = instance.header,
                .id = id,
                .number_of_inputs = instance.inputs,
                .number_of_components = instance.number_of_components,
                .var_stack_depth = instance.var_stack_depth,
                .expression_depth = instance.expression_depth,
                .code = instance.code,
            });
        }
        const circuit: emit.Circuit = .{
            .prime = self.prime.modulus(),
            .limbs = (@as(usize, self.prime.bits()) + 31) / 32,
            .fr_memory_size = if (self.prime == .goldilocks) 412 else 1948,
            .main_header = main.header,
            .main_inputs = main.inputs,
            .main_outputs = main.outputs,
            .input_list = inputs,
            .witness = witness_list,
            .total_signals = main.total + 1,
            .component_tree_size = main.created * 3 + main.needed_indexes,
            .template_count = instances.len,
            .messages = messages.items,
            .constants = self.tracker.list.items,
            .strings = self.strings.list.items,
            .templates = templates.items,
            .functions = function_list.items,
            .io_map = io_map,
            .buses = try self.busFields(a),
            .comments = comments,
            .support = support,
        };
        return emit.wat(a, &circuit);
    }
};

/// The template a frame's definition was copied from (`T` for the arrays lane's copy `T$main`), else itself.
fn originalOf(executor: *Executor, definition: elaborate.execute.Template) elaborate.execute.Template {
    const original = definition.original orelse return definition;
    for (executor.templates.items) |other| {
        if (other.name == original) return other;
    }
    return definition;
}

fn linkOfEdge(executor: *Executor, frame: *Frame, edge: elaborate.execute.Edge) ?elaborate.execute.Link {
    _ = executor;
    for (frame.links.items) |link| {
        const cell = link.component.cells[link.cell];
        if (cell.node == null or cell.node.? != edge.child) continue;
        if (!sameLabel(link, edge.label)) continue;
        return link;
    }
    return null;
}

fn sameLabel(link: elaborate.execute.Link, label: []const u8) bool {
    if (!std.mem.startsWith(u8, label, link.name)) return false;
    var rest = label[link.name.len..];
    for (link.indexes) |index| {
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "[{d}]", .{index}) catch return false;
        if (!std.mem.startsWith(u8, rest, text)) return false;
        rest = rest[text.len..];
    }
    return rest.len == 0;
}

fn flatten(dims: []const usize, indexes: []const usize) usize {
    var jump: usize = 0;
    var full = translate.product(dims);
    for (indexes, 0..) |index, k| {
        full /= dims[k];
        jump += index * full;
    }
    return jump;
}
