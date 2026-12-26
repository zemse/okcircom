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
const irlog = @import("irlog.zig");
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
    /// B40b: a `template parallel`; created by a `parallel` call somewhere, and by a plain one (main counts);
    /// one of its subcomponents runs in parallel.
    is_parallel: bool = false,
    is_parallel_component: bool = false,
    is_not_parallel_component: bool = false,
    has_parallel_sub_cmp: bool = false,
};

/// What `parallel` marks in the program as parsed, which the sugar lane's lowering erases (B40b).
pub const Parallel = struct {
    /// The templates declared `parallel`.
    templates: []const []const u8 = &.{},
    /// The `parallel` nodes over a template call: the lowering puts the call in their place.
    calls: []const api.NodeId = &.{},
    /// The anonymous components under `parallel`: the lowering's call takes their span.
    anonymous: []const api.Span = &.{},

    pub fn of(arena: std.mem.Allocator, program: api.Program) error{OutOfMemory}!Parallel {
        var templates: std.ArrayList([]const u8) = .empty;
        var calls: std.ArrayList(api.NodeId) = .empty;
        var anonymous: std.ArrayList(api.Span) = .empty;
        for (program.nodes, 0..) |node, index| switch (node.data) {
            .template => |t| if (t.parallel) try templates.append(arena, try arena.dupe(u8, program.names[t.name.index()])),
            .parallel => |operand| {
                const inner = program.nodes[operand.index()];
                switch (inner.data) {
                    .call => try calls.append(arena, api.NodeId.fromIndex(index) catch continue),
                    .anonymous_component => try anonymous.append(arena, inner.span),
                    else => {},
                }
            },
            else => {},
        };
        return .{ .templates = templates.items, .calls = calls.items, .anonymous = anonymous.items };
    }

    pub fn any(self: Parallel) bool {
        return self.templates.len + self.calls.len + self.anonymous.len > 0;
    }

    fn template(self: Parallel, name: []const u8) bool {
        for (self.templates) |declared| if (std.mem.eql(u8, declared, name)) return true;
        return false;
    }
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
    /// Set by the C producer's caller before elaboration; the wasm producer ignores `parallel`.
    parallel: Parallel = .{},

    /// Program the observed frames run, set by `begin`.
    program: ?api.Program = null,
    /// `assert` arguments, to tell an `assert` over an unknown value.
    asserted: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    /// Per observed template frame: its own body's first statement and the parameter values read there.
    states: std.AutoHashMapUnmanaged(*Frame, State) = .empty,
    /// Template-frame calls under evaluation, innermost last.
    calls: std.ArrayList(Call) = .empty,
    /// The last frame looked up in `frames` and `states`, cleared whenever either map changes.
    last: ?Lookup = null,
    /// Per template body, the first of its top-level component declarations of each name (`hoisted`).
    declared: std.AutoHashMapUnmanaged(api.NodeId, std.StringHashMapUnmanaged(api.NodeId)) = .empty,
    /// Whether some function's lengths vary between runs, so the analyses keep the numbers each node took
    /// (`Analysis.seen`); set by the first `begin`.
    varying: ?bool = null,

    const Lookup = struct { frame: *Frame, analysis: ?*translate.Analysis, state: ?*State };

    /// `frames` and `states` of `frame`; the executor runs one frame's statements and expressions in a row.
    fn lookup(self: *Generator, frame: *Frame) Lookup {
        if (self.last) |last| if (last.frame == frame) return last;
        const found: Lookup = .{ .frame = frame, .analysis = self.frames.get(frame), .state = self.states.getPtr(frame) };
        self.last = found;
        return found;
    }

    /// `can_be_simplified` of a call (execute.rs `execute_function_call`): false once its body itself, not
    /// a function it calls, runs a `log` or an `assert` over an unknown value. `body` is the frame of the
    /// first statement run while the call is innermost: arguments' calls are closed by then.
    const Call = struct { body: ?*Frame = null, dirty: bool = false };

    /// `statement` is the last one the frame began and `links` whether each component cell it created so
    /// far came from a `parallel` call.
    const State = struct { first: ?api.NodeId = null, source: ?elaborate.execute.Template = null, parameters: ?[]const translate.Parameter = null, statement: ?api.NodeId = null, links: std.ArrayList(bool) = .empty };

    /// The component cells created since the last statement began are that statement's.
    fn attribute(self: *Generator, frame: *Frame, state: *State) error{OutOfMemory}!void {
        while (state.links.items.len < frame.links.items.len) try state.links.append(self.arena, self.parallelStatement(state.statement));
    }

    /// Whether a statement creates its component from a `parallel` call.
    fn parallelStatement(self: *Generator, statement_id: ?api.NodeId) bool {
        const program = self.program orelse return false;
        const id = statement_id orelse return false;
        const value = switch (program.nodes[id.index()].data) {
            .assignment => |a| a.value,
            .declaration => |d| d.initializer orelse return false,
            else => return false,
        };
        for (self.parallel.calls) |call| if (call == value) return true;
        const node = program.nodes[value.index()];
        if (node.data != .call) return false;
        for (self.parallel.anonymous) |span| if (std.meta.eql(span, node.span)) return true;
        return false;
    }

    pub fn observer(self: *Generator) elaborate.execute.Observer {
        return .{ .context = self, .begin = begin, .finish = finish, .statement = statement, .enter = enter, .expression = expression };
    }

    fn isCall(self: *Generator, id: api.NodeId) bool {
        const program = self.program orelse return false;
        return program.nodes[id.index()].data == .call;
    }

    fn enter(raw: *anyopaque, frame: *Frame, id: api.NodeId) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        if (!self.isCall(id) or self.lookup(frame).analysis == null) return;
        try self.calls.append(self.arena, .{});
    }

    /// The innermost template-frame call whose body `frame` runs, if any.
    fn ownCall(self: *Generator, frame: *Frame) ?*Call {
        if (self.calls.items.len == 0 or self.lookup(frame).analysis != null) return null;
        const call = &self.calls.items[self.calls.items.len - 1];
        if (call.body == null) call.body = frame;
        return if (call.body == frame) call else null;
    }

    fn begin(raw: *anyopaque, executor: *Executor, frame: *Frame) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        self.program = executor.program;
        self.last = null;
        if (self.varying == null) self.varying = try self.functions.anyVarying(self.arena, executor.program, self.no_init);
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
        const found = self.lookup(frame);
        const analysis = found.analysis orelse return;
        try analysis.reached.put(self.arena, id, {});
        if (found.state) |state| {
            try self.attribute(frame, state);
            state.statement = id;
        }
        if (found.state) |state| if (state.parameters == null and state.first != null and state.first.? == id) {
            state.parameters = self.parameterValues(frame, state.source.?) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => null,
            };
        };
    }

    /// `Analysis::computed`: a single known number joins the values seen, anything else is top.
    fn expression(raw: *anyopaque, frame: *Frame, id: api.NodeId, value: Value) error{OutOfMemory}!void {
        const self: *Generator = @ptrCast(@alignCast(raw));
        if ((value.cells.len != 1 or value.cells[0].value != .number) and self.asserted.contains(id)) if (self.ownCall(frame)) |call| {
            call.dirty = true;
        };
        // Only a call or a single cell changes anything, so most values skip the frame lookup.
        const call_value = self.isCall(id);
        if (!call_value and (value.dims.len != 0 or value.cells.len != 1)) return;
        const analysis = self.lookup(frame).analysis orelse return;
        var simplifiable = true;
        if (call_value) {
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
            return;
        }
        const old = entry.value_ptr.*;
        if (old == .value and !(new == .value and new.value == old.value)) entry.value_ptr.* = .top;
        if (self.varying == true and (old == .top or entry.value_ptr.* == .top)) try analysis.see(self.arena, id, old, new);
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
        self.last = null;
        if (index != self.instances.items.len) return self.fail("instances finished out of order");
        if (self.states.getPtr(frame)) |state| try self.attribute(frame, state);
        self.add(executor, frame, index, analysis) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => {},
        };
        // `temp_instances[dag.main_id()].is_not_parallel_component = true`.
        if (frame.is_main and index < self.instances.items.len) self.instances.items[index].is_not_parallel_component = true;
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
        var placeholder: Instance = .{ .template = try a.dupe(u8, name), .header = header, .wires = &.{}, .inputs = node.inputs, .outputs = node.outputs, .number_of_components = 0, .created = 1, .needed_indexes = 0, .total = node.total, .is_parallel = self.parallel.template(name) };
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

        // `build_triggers`, `add_edge`: a cell created by a `parallel` call marks its instance and this one.
        const link_flags = frame_state.links.items;
        const edge_links = try linkIndexesOfEdges(a, frame, node.edges);
        // Per declared component its edges in edge order; per edge prefix the DAG component offset, every
        // subtree's component count (`add_edge`).
        var component_edges: std.AutoHashMapUnmanaged(*elaborate.execute.Component, std.ArrayList(u32)) = .empty;
        const offsets = try a.alloc(usize, node.edges.len + 1);
        offsets[0] = 0;
        for (node.edges, edge_links, 0..) |edge, edge_link, edge_index| {
            offsets[edge_index + 1] = offsets[edge_index] + self.instances.items[edge.child].created;
            const at = edge_link orelse continue;
            const entry = try component_edges.getOrPut(a, frame.links.items[at].component);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(a, @intCast(edge_index));
        }
        for (node.edges, edge_links) |edge, edge_link| {
            const at = edge_link orelse continue;
            const flag = at < link_flags.len and link_flags[at];
            const sub = &self.instances.items[edge.child];
            sub.is_parallel_component = sub.is_parallel_component or flag;
            sub.is_not_parallel_component = sub.is_not_parallel_component or !flag;
            placeholder.has_parallel_sub_cmp = placeholder.has_parallel_sub_cmp or flag or sub.is_parallel;
        }
        // Triggers in `build_connexions` order, which `finish` gave the edges.
        var components: std.ArrayList(translate.Component) = .empty;
        var created: usize = 1;
        var needed: usize = 0;
        // `execute_delayed_declarations`: the anonymous component arrays follow the declared components, in
        // name order (a `BTreeMap`), each as long as its loop's counter ended.
        var ordered: std.ArrayList(*elaborate.execute.Component) = .empty;
        for (frame.components.items) |component| if (!component.anonymous) try ordered.append(a, component);
        const declared_count = ordered.items.len;
        for (frame.components.items) |component| if (component.anonymous) try ordered.append(a, component);
        const ByName = struct {
            executor: *Executor,
            fn less(context: @This(), l: *elaborate.execute.Component, r: *elaborate.execute.Component) bool {
                return std.mem.lessThan(u8, context.executor.nameText(l.name), context.executor.nameText(r.name));
            }
        };
        std.mem.sort(*elaborate.execute.Component, ordered.items[declared_count..], ByName{ .executor = executor }, ByName.less);
        for (ordered.items) |declared_component| {
            var resized = declared_component.*;
            if (resized.anonymous) resized.dims = try a.dupe(usize, &.{anonymousLength(executor, frame, source.body, declared_component) orelse {
                self.fail("an anonymous component array of unknown length");
                return error.Unsupported;
            }});
            const component = &resized;
            const is_anonymous = resized.anonymous or try self.hoisted(executor, source.body, declared_component);
            var child: ?usize = null;
            var mixed = false;
            var first_edge: ?usize = null;
            const Position = struct { at: usize, parallel: bool };
            var positions: std.ArrayList(Position) = .empty;
            // `ParallelClusters`: `uniform_parallel_value` while every trigger of the component agrees.
            var uniform: ?bool = null;
            var differs = false;
            const own_edges: []const u32 = if (component_edges.get(declared_component)) |list| list.items else &.{};
            for (own_edges) |edge_index| {
                const edge = node.edges[edge_index];
                const at = edge_links[edge_index].?;
                const link = frame.links.items[at];
                if (first_edge == null) first_edge = edge_index;
                if (child) |c| {
                    if (c != edge.child) mixed = true;
                } else child = edge.child;
                const flag = (at < link_flags.len and link_flags[at]) or self.instances.items[edge.child].is_parallel;
                if (uniform) |value| {
                    if (value != flag) differs = true;
                } else uniform = flag;
                try positions.append(a, .{ .at = flatten(component.dims, link.indexes), .parallel = flag });
            }
            const uniform_parallel: ?bool = if (differs) null else uniform;
            const instance = child orelse continue;
            if (mixed) {
                var cells: std.ArrayList(ir.Inst.Create) = .empty;
                var kinds: std.ArrayList(usize) = .empty;
                var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
                for (own_edges) |edge_index| {
                    const edge = node.edges[edge_index];
                    const at = edge_links[edge_index].?;
                    const link = frame.links.items[at];
                    const sub = &self.instances.items[edge.child];
                    const cell_parallel = uniform_parallel orelse ((at < link_flags.len and link_flags[at]) or sub.is_parallel);
                    var cell_name: std.ArrayList(u8) = .empty;
                    try cell_name.appendSlice(a, executor.nameText(component.name));
                    for (link.indexes) |i| try elaborate.execute.appendIndex(&cell_name, a, i);
                    sub.in_mixed = true;
                    if (!(try seen.getOrPut(a, edge.child)).found_existing) try kinds.append(a, edge.child);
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
                        .component_offset = offsets[edge_index],
                        .parallel_positions = try a.dupe(bool, &.{cell_parallel}),
                        .uniform_parallel = cell_parallel,
                        .mixed_not_uniform_parallel = uniform_parallel == null,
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
                    .anonymous = is_anonymous,
                    .parallel = uniform_parallel,
                });
                placeholder.number_of_components += translate.product(component.dims);
                continue;
            }
            const sub = self.instances.items[instance];
            std.mem.sort(Position, positions.items, {}, struct {
                fn less(_: void, l: Position, r: Position) bool {
                    return l.at < r.at;
                }
            }.less);
            const defined = try a.alloc(usize, positions.items.len);
            const defined_parallel = try a.alloc(bool, positions.items.len);
            for (positions.items, defined, defined_parallel) |position, *at, *flag| {
                at.* = position.at;
                flag.* = position.parallel;
            }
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
                    .defined_positions = defined,
                    .signal_offset_jump = sub.total,
                    .has_inputs = sub.inputs > 0,
                    .name = try a.dupe(u8, executor.nameText(component.name)),
                    .dims = try a.dupe(usize, component.dims),
                    .component_offset = offsets[first_edge.?],
                    .component_offset_jump = sub.created,
                    .parallel_positions = defined_parallel,
                    .uniform_parallel = uniform_parallel,
                },
                .anonymous = is_anonymous,
                .parallel = uniform_parallel,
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
                slot.* = .{ .name = try a.dupe(u8, field.text), .dims = try a.dupe(usize, field.dims), .size = count * field.element, .element = field.element, .offset = field.offset, .bus = if (field.bus) |inner| @as(usize, inner) else null };
            }
            try self.buses.append(a, .{ .fields = fields, .size = instance.size });
        }
    }

    /// `main_input_list`: main's inputs by name, a bus input as every signal it holds under its qualified
    /// name, then the bus itself.
    pub fn mainInputs(self: *const Generator, a: std.mem.Allocator) error{ OutOfMemory, Unsupported }![]const emit.InputInfo {
        const instances = self.instances.items;
        const main = instances[instances.len - 1];
        var list: std.ArrayList(emit.InputInfo) = .empty;
        for (main.wires) |wire| {
            if (wire.kind != .input) continue;
            const bus = wire.bus orelse {
                try list.append(a, .{ .name = wire.name, .start = wire.local_id + 1, .size = wire.size });
                continue;
            };
            // An array of no elements names no bus (the reference divides by its element count and panics).
            var names: std.ArrayList(Element) = .empty;
            try elements(a, &names, wire.dims, "", 0);
            for (names.items) |element| try self.qualified(a, &list, bus, wire.local_id + 1 + element.position * self.buses.items[bus].size, try std.mem.concat(a, u8, &.{ wire.name, element.text }));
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
    fn qualified(self: *const Generator, a: std.mem.Allocator, list: *std.ArrayList(emit.InputInfo), bus: usize, start: usize, prefix: []const u8) error{OutOfMemory}!void {
        for (self.buses.items[bus].fields) |field| {
            const name = try std.mem.concat(a, u8, &.{ prefix, ".", field.name });
            const inner = field.bus orelse {
                try list.append(a, .{ .name = name, .start = start + field.offset, .size = field.size });
                continue;
            };
            var names: std.ArrayList(Element) = .empty;
            try elements(a, &names, field.dims, "", 0);
            for (names.items) |item| try self.qualified(a, list, inner, start + field.offset + item.position * field.element, try std.mem.concat(a, u8, &.{ name, item.text }));
        }
    }

    /// One element's cells of a wire: its bus's, or one, for an array of no elements too.
    pub fn elementSize(self: *const Generator, wire: translate.Wire) usize {
        const count = translate.product(wire.dims);
        if (count != 0) return wire.size / count;
        return if (wire.bus) |bus| self.buses.items[bus].size else 1;
    }

    /// `get_info_buses`: per bus instance, its fields in declaration order.
    pub fn busFields(self: *const Generator, a: std.mem.Allocator) error{OutOfMemory}![]const []const emit.FieldDef {
        const out = try a.alloc([]const emit.FieldDef, self.buses.items.len);
        for (out, self.buses.items) |*slot, bus| {
            const fields = try a.alloc(emit.FieldDef, bus.fields.len);
            for (fields, bus.fields) |*def, field| def.* = .{ .offset = field.offset, .dims = field.dims, .size = field.element, .bus = field.bus };
            slot.* = fields;
        }
        return out;
    }

    /// `--irout`: `ir_log/template_<id>.txt` for every template instance, then `ir_log/function_<id>.txt`.
    pub fn irLog(self: *const Generator, a: std.mem.Allocator) error{ OutOfMemory, Unsupported }![]const LogFile {
        if (self.reason != null) return error.Unsupported;
        var files: std.ArrayList(LogFile) = .empty;
        for (self.instances.items, 0..) |instance, id| {
            try files.append(a, .{ .name = try std.fmt.allocPrint(a, "template_{d}.txt", .{id}), .bytes = try irlog.body(a, "TEMPLATE", instance.header, instance.code) });
        }
        for (self.functions.list.items, 0..) |f, id| {
            try files.append(a, .{ .name = try std.fmt.allocPrint(a, "function_{d}.txt", .{id}), .bytes = try irlog.body(a, "FUNCTION", f.header, f.code) });
        }
        return files.items;
    }

    pub const LogFile = struct { name: []const u8, bytes: []const u8 };

    /// `--inputs`: `log_input_signals.txt` (`write_main_inputs_log_old`) and `log_input_signals_new.txt`
    /// (`write_main_inputs_log_new`, a bus's fields in name order as its `BTreeMap` keeps them).
    pub fn inputsLog(self: *const Generator, a: std.mem.Allocator) error{OutOfMemory}![2][]const u8 {
        const instances = self.instances.items;
        const main = instances[instances.len - 1];
        var old: std.Io.Writer.Allocating = .init(a);
        var new: std.Io.Writer.Allocating = .init(a);
        for (main.wires) |wire| {
            if (wire.kind != .input) continue;
            old.writer.print("main.{s} {d}\n", .{ wire.name, wire.size }) catch return error.OutOfMemory;
            try self.inputLine(a, &new.writer, wire.name, wire.dims, wire.bus);
        }
        return .{ old.written(), new.written() };
    }

    fn inputLine(self: *const Generator, a: std.mem.Allocator, out: *std.Io.Writer, name: []const u8, dims: []const usize, bus: ?usize) error{OutOfMemory}!void {
        const length = translate.product(dims);
        const id = bus orelse {
            out.print("{s} {d} 0\n", .{ name, length }) catch return error.OutOfMemory;
            return;
        };
        const fields = try a.dupe(translate.Field, self.buses.items[id].fields);
        out.print("{s} {d} {d}\n", .{ name, length, fields.len }) catch return error.OutOfMemory;
        std.mem.sort(translate.Field, fields, {}, struct {
            fn less(_: void, x: translate.Field, y: translate.Field) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);
        for (fields) |field| try self.inputLine(a, out, field.name, field.dims, field.bus);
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

    /// The `.wat` text in `a`; null with `reason` set when the circuit is outside the subset. It only reads the
    /// generator, so the C producer may read it at the same time.
    pub fn wat(self: *const Generator, a: std.mem.Allocator, witness: []const api.SignalId, support: Support, comments: bool) error{ OutOfMemory, Unsupported }![]const u8 {
        if (self.reason != null) return error.Unsupported;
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
                try list.append(a, .{ .code = code, .offset = wire.local_id, .lengths = wire.dims, .size = self.elementSize(wire), .bus = wire.bus });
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
            .constants = self.tracker.values.items,
            .strings = self.strings.list.items,
            .templates = templates.items,
            .functions = function_list.items,
            .io_map = io_map,
            .buses = try self.busFields(a),
            .comments = comments,
            .support = support,
        };
        return emit.wat(a, &circuit, api.laneCount(8));
    }

    /// Whether a component is the one the sugar lane declared for an anonymous call outside a loop: a
    /// declaration of the template body named `{template}_{line}_{offset}` after its own span.
    fn hoisted(self: *Generator, executor: *Executor, body: api.NodeId, component: *const elaborate.execute.Component) error{OutOfMemory}!bool {
        const program = executor.program;
        const name = executor.nameText(component.name);
        const block = program.nodes[body.index()].data;
        if (block != .block) return false;
        const declared = try self.declared.getOrPut(self.arena, body);
        if (!declared.found_existing) {
            declared.value_ptr.* = .empty;
            for (block.block) |item| {
                const node = program.nodes[item.index()];
                if (node.data != .declaration or node.data.declaration.kind != .component) continue;
                const first = try declared.value_ptr.getOrPut(self.arena, program.names[node.data.declaration.name.index()]);
                if (!first.found_existing) first.value_ptr.* = item;
            }
        }
        const node = program.nodes[(declared.value_ptr.get(name) orelse return false).index()];
        const source = for (program.sources) |s| {
            if (s.id == node.span.source) break s;
        } else return false;
        if (node.span.start > source.bytes.len) return false;
        var buffer: [64]u8 = undefined;
        // The offset first: counting lines up to it is linear in the source.
        const offset = std.fmt.bufPrint(&buffer, "_{d}", .{node.span.start}) catch return false;
        if (!std.mem.endsWith(u8, name, offset)) return false;
        const suffix = std.fmt.bufPrint(&buffer, "_{d}_{d}", .{ std.mem.count(u8, source.bytes[0..node.span.start], "\n") + 1, node.span.start }) catch return false;
        return std.mem.endsWith(u8, name, suffix);
    }
};

/// The length of an anonymous component array: the value its loop's counter ended with, the counter being
/// the dimension of the array's hoisted declaration.
fn anonymousLength(executor: *Executor, frame: *Frame, body: api.NodeId, component: *const elaborate.execute.Component) ?usize {
    const program = executor.program;
    const name = executor.nameText(component.name);
    const block = program.nodes[body.index()].data;
    if (block != .block) return null;
    const counter = for (block.block) |item| {
        const declaration = switch (program.nodes[item.index()].data) {
            .declaration => |d| d,
            else => continue,
        };
        if (!declaration.anonymous or declaration.dimensions.len != 1) continue;
        if (!std.mem.eql(u8, program.names[declaration.name.index()], name)) continue;
        const dimension = program.nodes[declaration.dimensions[0].index()].data;
        if (dimension != .name) return null;
        break program.names[dimension.name.index()];
    } else return null;
    var i = frame.symbols.items.len;
    while (i > 0) {
        i -= 1;
        const symbol = frame.symbols.items[i];
        if (!std.mem.eql(u8, executor.nameText(symbol.name), counter)) continue;
        if (symbol.data != .variable or symbol.data.variable.cells.len != 1 or symbol.data.variable.cells[0] != .number) return null;
        return std.math.cast(usize, symbol.data.variable.cells[0].number);
    }
    return null;
}

/// The template a frame's definition was copied from (`T` for the arrays lane's copy `T$main`), else itself.
fn originalOf(executor: *Executor, definition: elaborate.execute.Template) elaborate.execute.Template {
    const original = definition.original orelse return definition;
    for (executor.templates.items) |other| {
        if (other.name == original) return other;
    }
    return definition;
}

/// Per edge, the position in `frame.links` of the first component cell it was added for: same child, and
/// the link's name and indexes spell the edge's label.
fn linkIndexesOfEdges(a: std.mem.Allocator, frame: *Frame, edges: []const elaborate.execute.Edge) error{OutOfMemory}![]?usize {
    const Key = struct { child: u32, label: []const u8 };
    const Context = struct {
        pub fn hash(_: @This(), key: Key) u64 {
            return std.hash.Wyhash.hash(key.child, key.label);
        }
        pub fn eql(_: @This(), l: Key, r: Key) bool {
            return l.child == r.child and std.mem.eql(u8, l.label, r.label);
        }
    };
    var first: std.HashMapUnmanaged(Key, ?usize, Context, std.hash_map.default_max_load_percentage) = .empty;
    try first.ensureTotalCapacity(a, std.math.cast(u32, edges.len) orelse return error.OutOfMemory);
    for (edges) |edge| first.putAssumeCapacity(.{ .child = edge.child, .label = edge.label }, null);
    var label: std.ArrayList(u8) = .empty;
    for (frame.links.items, 0..) |link, at| {
        const child = link.component.cells[link.cell].node orelse continue;
        label.clearRetainingCapacity();
        try label.appendSlice(a, link.name);
        for (link.indexes) |index| try elaborate.execute.appendIndex(&label, a, index);
        const slot = first.getPtr(.{ .child = child, .label = label.items }) orelse continue;
        if (slot.* == null) slot.* = at;
    }
    const out = try a.alloc(?usize, edges.len);
    for (edges, out) |edge, *at| at.* = first.get(.{ .child = edge.child, .label = edge.label }).?;
    return out;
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
