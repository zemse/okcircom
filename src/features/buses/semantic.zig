//! B21 semantic handler: bus definitions, bus declarations and the access chains through buses, following
//! type_analysis at the pinned revision (buses_free_of_invalid_statements.rs, the `Bus` and `BusCall` cases
//! of symbol_analysis.rs, type_check.rs and unknown_known_analysis.rs), tags of buses and bus fields included.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");
const tags_lane = @import("tags");

const Analyzer = semantic.Analyzer;
const Visit = semantic.Visit;
const Outcome = semantic.Outcome;
const Folded = @FieldType(Outcome, "folded");
const Exit = @FieldType(Outcome, "exit");
const Data = @FieldType(api.Node, "data");
const Declaration = @FieldType(Data, "declaration");
const Assignment = @FieldType(Data, "assignment");

fn Pointee(comptime field: []const u8) type {
    return @typeInfo(@FieldType(Visit, field)).pointer.child;
}

fn Entry(comptime Scope: type) type {
    return @typeInfo(@FieldType(@FieldType(Scope, "entries"), "items")).pointer.child;
}

const Named = Pointee("symbols");
const TypedScope = Pointee("types");
const Typed = Entry(TypedScope);
const Tagged = Pointee("tag");
const Kind = @FieldType(Typed, "kind");

/// A field of a bus definition, or a template wire: a signal or a bus (by ordinal) with its dimension count
/// and declared tags.
pub const Field = struct { name: api.NameId, bus: ?u32, dimensions: u32, tags: []const api.NameId = &.{}, input: bool = false };

pub const Bus = struct {
    node: api.NodeId,
    span: api.Span,
    name: api.NameId,
    parameters: []const api.NameId,
    /// The body block's statements.
    statements: []const api.NodeId,
    /// Field declarations in source order.
    body: []const api.NodeId,
    fields: []const Field = &.{},

    pub fn field(self: Bus, name: api.NameId) ?Field {
        for (self.fields) |item| if (item.name == name) return item;
        return null;
    }
};

/// A typed bus instance (`registered_calls` of type_check.rs): the bus and the dimension count of each argument.
const Instance = struct { bus: u32, dimensions: []const u32 };

/// Per-analysis state in the `Analyzer.lanes` slot.
const State = struct {
    buses: std.ArrayList(Bus) = .empty,
    prepared: bool = false,
    typed: std.ArrayList(Instance) = .empty,
    /// `busWire` results by template and wire name.
    wires: std.AutoHashMapUnmanaged(struct { u32, api.NameId }, ?Field) = .empty,
};

fn stateOf(analyzer: *Analyzer) api.Failure!*State {
    if (analyzer.lanes.get(.buses)) |slot| return @ptrCast(@alignCast(slot));
    const state = try analyzer.scratch.create(State);
    state.* = .{};
    analyzer.lanes.set(.buses, state);
    return state;
}

fn definitions(analyzer: *Analyzer) api.Failure!usize {
    var total: usize = 0;
    for (analyzer.program.roots) |root| total += @intFromBool((try analyzer.get(root)).data == .bus_definition);
    return total;
}

fn busNamed(state: *State, name: api.NameId) ?u32 {
    for (state.buses.items, 0..) |bus, index| if (bus.name == name) return @intCast(index);
    return null;
}

/// One step of an access chain: the root name or a member, then its indexes.
const Segment = struct { name: api.NameId, indexes: []const api.NodeId };

/// `name ([index])* (.member ([index])*)*`; `segments[0]` is the root.
const Chain = struct {
    root: api.NodeId,
    segments: []const Segment,

    fn members(self: Chain) usize {
        return self.segments.len - 1;
    }
};

fn chainOf(analyzer: *Analyzer, id: api.NodeId) api.Failure!?Chain {
    const Step = union(enum) { index: api.NodeId, member: api.NameId };
    var steps: std.ArrayList(Step) = .empty;
    var current = id;
    while (true) {
        if (steps.items.len >= semantic.max_depth) return analyzer.reject(.capacity, null, "access chain exceeds the semantic depth limit");
        const item = try analyzer.get(current);
        switch (item.data) {
            .name => |name| {
                std.mem.reverse(Step, steps.items);
                var segments: std.ArrayList(Segment) = .empty;
                var indexes: std.ArrayList(api.NodeId) = .empty;
                var segment_name = try analyzer.canon(name, item.span);
                for (steps.items) |step| switch (step) {
                    .index => |index| try indexes.append(analyzer.scratch, index),
                    .member => |member| {
                        try segments.append(analyzer.scratch, .{ .name = segment_name, .indexes = indexes.items });
                        indexes = .empty;
                        segment_name = member;
                    },
                };
                try segments.append(analyzer.scratch, .{ .name = segment_name, .indexes = indexes.items });
                return .{ .root = current, .segments = segments.items };
            },
            .index => |index| {
                try steps.append(analyzer.scratch, .{ .index = index.index });
                current = index.base;
            },
            .member => |member| {
                try steps.append(analyzer.scratch, .{ .member = try analyzer.canon(member.name, item.span) });
                current = member.base;
            },
            else => return null,
        }
    }
}

/// The root name, first member and member count of an access chain, read without allocating.
const Peek = struct { name: api.NameId, member: ?api.NameId, members: usize };

fn peek(analyzer: *Analyzer, id: api.NodeId) api.Failure!?Peek {
    var member: ?api.NameId = null;
    var members: usize = 0;
    var current = id;
    var steps: usize = 0;
    while (steps < semantic.max_depth) : (steps += 1) {
        const item = try analyzer.get(current);
        switch (item.data) {
            .name => |name| return .{ .name = try analyzer.canon(name, item.span), .member = member, .members = members },
            .index => |index| current = index.base,
            .member => |access| {
                member = try analyzer.canon(access.name, item.span);
                members += 1;
                current = access.base;
            },
            else => return null,
        }
    }
    return analyzer.reject(.capacity, null, "access chain exceeds the semantic depth limit");
}

/// The bus a declaration's bus type node names, with its call arguments.
fn busType(analyzer: *Analyzer, state: *State, id: api.NodeId) api.Failure!struct { ?u32, []const api.NodeId, api.Span } {
    const item = try analyzer.get(id);
    const callee, const arguments = switch (item.data) {
        .name => .{ id, &[_]api.NodeId{} },
        .call => |call| .{ call.callee, call.arguments },
        else => return analyzer.malformed(item.span, "a bus type is a name or a call"),
    };
    const target = try analyzer.get(callee);
    if (target.data != .name) return analyzer.malformed(target.span, "a bus type is a name or a call");
    return .{ busNamed(state, try analyzer.canon(target.data.name, target.span)), arguments, item.span };
}

fn tagNames(analyzer: *Analyzer, tags: []const api.NameId, span: api.Span) api.Failure![]const api.NameId {
    const names = try analyzer.scratch.alloc(api.NameId, tags.len);
    for (tags, names) |tag, *slot| slot.* = try analyzer.canon(tag, span);
    return names;
}

fn kindOf(kind: api.DeclarationKind) Kind {
    return switch (kind) {
        .variable => .variable,
        .signal_input => .signal_input,
        .signal_output => .signal_output,
        .signal_internal => .signal_intermediate,
        .component => .component,
    };
}

// ------------------------------------------------------------------ definitions

/// Accepts a bus root: records it and checks for a duplicated callable name.
pub fn definition(_: ?*anyopaque, analyzer: *Analyzer, id: api.NodeId) api.Failure!bool {
    const root = try analyzer.get(id);
    if (root.data != .bus_definition) return false;
    const state = try stateOf(analyzer);
    const bus = root.data.bus_definition;
    const name = try analyzer.canon(bus.name, root.span);
    for (bus.parameters) |parameter| _ = try analyzer.canon(parameter, root.span);
    // `program_merger`: one namespace for templates, functions and buses.
    for (analyzer.program.roots) |other| {
        if (other == id) continue;
        const prior = try analyzer.get(other);
        const prior_name = switch (prior.data) {
            .template => |template| template.name,
            .function => |callable| callable.name,
            .bus_definition => |definition_node| definition_node.name,
            else => continue,
        };
        if (try analyzer.canon(prior_name, prior.span) == name and (other.index() < id.index() or prior.data == .template))
            return analyzer.reject(.same_symbol_declared_twice, if (other.index() < id.index()) root.span else prior.span, "T2008: duplicated callable symbol");
    }
    const body = try analyzer.get(bus.body);
    if (body.data != .block) return analyzer.malformed(body.span, "bus body is not a block");
    var items: std.ArrayList(api.NodeId) = .empty;
    try flatten(analyzer, body.data.block, &items);
    for (items.items) |item| try shape(analyzer, item);
    try state.buses.append(analyzer.scratch, .{ .node = id, .span = root.span, .name = name, .parameters = bus.parameters, .statements = body.data.block, .body = items.items });
    return true;
}

fn flatten(analyzer: *Analyzer, items: []const api.NodeId, out: *std.ArrayList(api.NodeId)) api.Failure!void {
    for (items) |id| switch ((try analyzer.get(id)).data) {
        .block, .initialization => |inner| try flatten(analyzer, inner, out),
        else => try out.append(analyzer.scratch, id),
    };
}

/// Shape checks of a bus body statement, leaving the reference's statement checks to `phase`.
fn shape(analyzer: *Analyzer, id: api.NodeId) api.Failure!void {
    const item = try analyzer.get(id);
    switch (item.data) {
        .declaration => |declaration| if (declaration.kind == .signal_internal) try declarationShape(analyzer, item, declaration) else try analyzer.statementShape(id),
        else => try analyzer.statementShape(id),
    }
}

fn declarationShape(analyzer: *Analyzer, item: api.Node, declaration: Declaration) api.Failure!void {
    _ = try analyzer.canon(declaration.name, item.span);
    for (declaration.tags) |tag| _ = try analyzer.canon(tag, item.span);
    for (declaration.dimensions) |dimension| try analyzer.expressionShape(dimension);
    if (declaration.initializer != null) return analyzer.malformed(item.span, "signal declarations carry no initializer");
    if (declaration.bus) |bus| {
        const bus_node = try analyzer.get(bus);
        switch (bus_node.data) {
            .name => |name| _ = try analyzer.canon(name, bus_node.span),
            .call => |call| {
                const callee = try analyzer.get(call.callee);
                if (callee.data != .name) return analyzer.malformed(callee.span, "a bus type is a name or a call");
                _ = try analyzer.canon(callee.data.name, callee.span);
                for (call.arguments) |argument| try analyzer.expressionShape(argument);
            },
            else => return analyzer.malformed(bus_node.span, "a bus type is a name or a call"),
        }
    }
}

/// The fields of each bus once every definition is known. Other statements fail `bus_level` first.
fn prepare(analyzer: *Analyzer, state: *State) api.Failure!void {
    state.prepared = true;
    for (state.buses.items) |*bus| {
        var fields: std.ArrayList(Field) = .empty;
        for (bus.body) |id| {
            const item = try analyzer.get(id);
            if (item.data != .declaration or item.data.declaration.kind != .signal_internal) continue;
            const declaration = item.data.declaration;
            const field_bus = if (declaration.bus) |bus_node| (try busType(analyzer, state, bus_node))[0] else null;
            try fields.append(analyzer.scratch, .{ .name = try analyzer.canon(declaration.name, item.span), .bus = field_bus, .dimensions = @intCast(declaration.dimensions.len), .tags = try tagNames(analyzer, declaration.tags, item.span) });
        }
        bus.fields = fields.items;
    }
}

/// The check_types.rs passes over buses, in root order; the reference walks a hash map, so its order among
/// buses is random.
pub fn phase(_: ?*anyopaque, analyzer: *Analyzer, which: semantic.Phase, _: ?api.NodeId) api.Failure!void {
    const state = try stateOf(analyzer);
    for (state.buses.items, 0..) |bus, index| switch (which) {
        // `check_naming_correctness`: buses after templates and functions.
        .symbols => {
            var scope: Named = .{};
            try scope.push(analyzer.scratch);
            try analyzer.symbolParameters(&scope, bus.parameters, bus.span);
            for (bus.statements) |item| try analyzer.symbolStatement(&scope, item);
        },
        .bus_level => for (bus.statements) |item| try freeStatement(analyzer, state, item),
        .bus_decorators => {
            var constants: Constants = .{ .analyzer = analyzer };
            try constants.bus(bus);
        },
        // Only buses type checking reached; the reference removes the others first.
        .bus_knownness => for (state.typed.items) |instance| {
            if (instance.bus != index) continue;
            var scope: Tagged = .{};
            try scope.push(analyzer.scratch);
            for (bus.parameters) |name|
                try scope.entries.append(analyzer.scratch, .{ .name = try analyzer.canon(name, bus.span), .kind = .parameter, .tag = .known, .array = true, .declaration = bus.node });
            var modified: std.ArrayList(api.NameId) = .empty;
            for (bus.statements) |item| _ = try analyzer.tagStatement(&scope, &modified, item);
            break;
        },
        .template_level, .function_level, .function_decorators, .types => return,
    };
}

/// buses_free_of_invalid_statements.rs `analyse_statement`: T2052 for every statement but an intermediate
/// signal or bus declaration.
fn freeStatement(analyzer: *Analyzer, state: *State, id: api.NodeId) api.Failure!void {
    const item = try analyzer.get(id);
    switch (item.data) {
        .if_statement => try invalidStatement(analyzer, item.span, "Conditional statement used inside the bus"),
        .while_statement => try invalidStatement(analyzer, item.span, "Loop statement used inside the bus"),
        // `Block[init, While(cond, Block[body, step])]`.
        .for_statement => |loop| {
            try freeStatement(analyzer, state, loop.initializer);
            try invalidStatement(analyzer, item.span, "Loop statement used inside the bus");
        },
        .block, .initialization => |items| for (items) |inner| try freeStatement(analyzer, state, inner),
        .declaration => |declaration| {
            if (declaration.kind == .signal_internal) {
                for (declaration.dimensions) |dimension| try freeExpression(analyzer, state, dimension);
            } else try invalidStatement(analyzer, item.span, "Template elements declared inside the bus");
            // The parser's substitution of a `var` (zero when uninitialized) or an initialized component.
            if (declaration.kind == .variable or declaration.initializer != null)
                try invalidStatement(analyzer, item.span, "Substitution statement used inside the bus");
        },
        .assignment => |assignment| {
            try invalidStatement(analyzer, item.span, "Substitution statement used inside the bus");
            const chain = try chainOf(analyzer, assignment.target) orelse return;
            try freeChain(analyzer, state, chain, item.span);
        },
        .constraint => try invalidStatement(analyzer, item.span, "Constraint statement used inside the bus"),
        .log_statement => try invalidStatement(analyzer, item.span, "I/O statement used inside the bus"),
        .assert_statement => try invalidStatement(analyzer, item.span, "Assert statement used inside the bus"),
        .return_statement => try invalidStatement(analyzer, item.span, "Return statement used inside the bus"),
        else => {},
    }
}

fn invalidStatement(analyzer: *Analyzer, span: api.Span, title: []const u8) api.Failure!void {
    return analyzer.note(.undefined_bus, span, "T2052: invalid statement inside a bus", .{ .title = title, .label = "Using invalid statement" });
}

/// `analyse_access`: each index in order, and T2052 at the whole access for each member.
fn freeChain(analyzer: *Analyzer, state: *State, chain: Chain, span: api.Span) api.Failure!void {
    for (chain.segments, 0..) |segment, index| {
        if (index > 0) try analyzer.note(.undefined_bus, span, "T2052: buses cannot use name-access operators", .{ .title = "Bus uses name-access operators", .label = "Template operator found" });
        for (segment.indexes) |inner| try freeExpression(analyzer, state, inner);
    }
}

/// `analyse_expression` of buses_free_of_invalid_statements.rs: no member access and no template or bus call.
fn freeExpression(analyzer: *Analyzer, state: *State, id: api.NodeId) api.Failure!void {
    const item = try analyzer.get(id);
    switch (item.data) {
        .index, .member => if (try chainOf(analyzer, id)) |chain| try freeChain(analyzer, state, chain, item.span) else switch (item.data) {
            .index => |index| {
                try freeExpression(analyzer, state, index.base);
                try freeExpression(analyzer, state, index.index);
            },
            .member => |member| try freeExpression(analyzer, state, member.base),
            else => unreachable,
        },
        .unary => |unary| try freeExpression(analyzer, state, unary.operand),
        .parallel => |value| try freeExpression(analyzer, state, value),
        .binary => |binary| {
            try freeExpression(analyzer, state, binary.left);
            try freeExpression(analyzer, state, binary.right);
        },
        .conditional => |conditional| {
            try freeExpression(analyzer, state, conditional.condition);
            try freeExpression(analyzer, state, conditional.yes);
            try freeExpression(analyzer, state, conditional.no);
        },
        .call => |call| {
            const callee = try analyzer.get(call.callee);
            if (callee.data == .name) {
                const name = try analyzer.canon(callee.data.name, callee.span);
                if (analyzer.template(name) != null or busNamed(state, name) != null)
                    try analyzer.note(.undefined_bus, item.span, "T2052: only function calls are allowed inside a bus", .{ .title = "Unknown call in bus", .label = "Is not a function call" });
            }
            for (call.arguments) |argument| try freeExpression(analyzer, state, argument);
        },
        .array_literal => |values| for (values) |value| try freeExpression(analyzer, state, value),
        .anonymous_component => try analyzer.note(.undefined_bus, item.span, "T2052: template elements declared inside the bus", .{ .title = "Template elements declared inside the bus", .label = "Declaring template element" }),
        else => {},
    }
}

/// `handle_bus_constants`: parameters are constant and fields are not, so `statement_invariant_check`
/// reports T20463 for every field length that reads a field.
const Constants = struct {
    analyzer: *Analyzer,
    scope: semantic.Scope(Flag) = .{},

    const Flag = struct { name: api.NameId, constant: bool };

    fn bus(self: *Constants, definition_bus: Bus) api.Failure!void {
        try self.scope.push(self.analyzer.scratch);
        for (definition_bus.parameters) |parameter| try self.scope.entries.append(self.analyzer.scratch, .{ .name = try self.analyzer.canon(parameter, definition_bus.span), .constant = true });
        for (definition_bus.statements) |item| try self.statement(item);
    }

    fn statement(self: *Constants, id: api.NodeId) api.Failure!void {
        const item = try self.analyzer.get(id);
        switch (item.data) {
            .block => |items| {
                try self.scope.push(self.analyzer.scratch);
                for (items) |inner| try self.statement(inner);
                self.scope.pop();
            },
            .initialization => |items| for (items) |inner| try self.statement(inner),
            .declaration => |declaration| {
                for (declaration.dimensions) |dimension| if (!try self.constantValue(dimension))
                    try self.analyzer.note(.non_constant_array_length, (try self.analyzer.get(dimension)).span, "T20463: array lengths in buses must be constant expressions", .{});
                try self.scope.entries.append(self.analyzer.scratch, .{ .name = try self.analyzer.canon(declaration.name, item.span), .constant = false });
            },
            else => {},
        }
    }

    /// `has_constant_value`.
    fn constantValue(self: *Constants, id: api.NodeId) api.Failure!bool {
        const item = try self.analyzer.get(id);
        return switch (item.data) {
            .number, .literal => true,
            .call => |call| for (call.arguments) |argument| {
                if (!try self.constantValue(argument)) break false;
            } else true,
            .binary => |binary| try self.constantValue(binary.left) and try self.constantValue(binary.right),
            .unary => |unary| try self.constantValue(unary.operand),
            .parallel => |value| try self.constantValue(value),
            .conditional => |conditional| try self.constantValue(conditional.condition) and try self.constantValue(conditional.yes) and try self.constantValue(conditional.no),
            .name, .index, .member => if (self.scope.find((try self.analyzer.path(id)).name)) |entry| entry.constant else false,
            else => false,
        };
    }
};

// ------------------------------------------------------------------ hook

pub fn node(_: ?*anyopaque, analyzer: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!?Outcome {
    const item = try analyzer.get(id);
    switch (item.data) {
        .declaration => |declaration| if (declaration.bus == null) return null,
        .assignment, .constraint, .name, .index, .member => {},
        else => return null,
    }
    const state = try stateOf(analyzer);
    // Function definitions run walks during `structure`, before later roots are offered; templates are
    // registered after every definition.
    if (!state.prepared and analyzer.templates.items.len > 0 and state.buses.items.len == try definitions(analyzer)) try prepare(analyzer, state);
    return switch (item.data) {
        .declaration => |declaration| try busDeclaration(analyzer, state, visit, id, item, declaration),
        .assignment => |assignment| try busAssignment(analyzer, state, visit, item, assignment),
        .constraint => |constraint| try busConstraint(analyzer, state, visit, constraint.left, constraint.right),
        else => try busAccess(analyzer, state, visit, id),
    };
}

// ------------------------------------------------------------------ declarations

fn busDeclaration(analyzer: *Analyzer, state: *State, visit: Visit, id: api.NodeId, item: api.Node, declaration: Declaration) api.Failure!?Outcome {
    switch (visit) {
        .shape => try declarationShape(analyzer, item, declaration),
        // Core input and output wires: the name and dimension count of the bus signal.
        .wires, .infer, .apply_inference, .execution => return null,
        .returns => {},
        .symbols => |scope| try symbolDeclaration(analyzer, state, scope, item, declaration),
        .types => |scope| try typeDeclaration(analyzer, state, scope, id, item, declaration),
        .knownness => |walk| return .{ .exit = try knownDeclaration(analyzer, walk.scope, id, item, declaration) },
        .inference, .tag, .unknown_index, .uses, .constant => return analyzer.malformed(item.span, "an expression walk visited a statement"),
    }
    return .none;
}

/// symbol_analysis.rs: the dimensions, the declared name and its tags, then the split substitution's value,
/// the `BusCall` inside one `UniformArray` per dimension, innermost first.
fn symbolDeclaration(analyzer: *Analyzer, state: *State, scope: *Named, item: api.Node, declaration: Declaration) api.Failure!void {
    for (declaration.dimensions) |dimension| try analyzer.symbolExpression(scope, dimension);
    try analyzer.declareSymbol(scope, try analyzer.canon(declaration.name, item.span), item.span);
    const bus, const arguments, const span = try busType(analyzer, state, declaration.bus orelse return);
    if (bus) |index| for (declaration.tags) |tag| {
        const name = try analyzer.canon(tag, item.span);
        for (state.buses.items[index].body) |id| {
            const field = try analyzer.get(id);
            if (field.data != .declaration or try analyzer.canon(field.data.declaration.name, field.span) != name) continue;
            try analyzer.note(.same_symbol_declared_twice, item.span, "T2008: a tag name is also a field name of the bus", .{ .title = "Declaring same symbol twice", .label = "This tag name is also a field name in the bus." });
            break;
        }
    };
    if (bus) |index| {
        if (arguments.len != state.buses.items[index].parameters.len) {
            try analyzer.note(.bus_wrong_number_of_arguments, span, "BU01: instantiating bus with wrong number of arguments", .{ .values = .{ state.buses.items[index].parameters.len, arguments.len } });
        } else for (arguments) |argument| try analyzer.symbolExpression(scope, argument);
    } else try analyzer.note(.non_existent_symbol, span, "T2021: calling unknown symbol", .{ .title = "Calling symbol", .label = "Calling unknown symbol" });
    var index = declaration.dimensions.len;
    while (index > 0) {
        index -= 1;
        try analyzer.symbolExpression(scope, declaration.dimensions[index]);
    }
}

/// type_check.rs `Declaration` then the `BusCall` of the split substitution.
fn typeDeclaration(analyzer: *Analyzer, state: *State, scope: *TypedScope, id: api.NodeId, item: api.Node, declaration: Declaration) api.Failure!void {
    for (declaration.dimensions) |dimension| try singleIndex(analyzer, scope, dimension);
    const name = try analyzer.canon(declaration.name, item.span);
    const bus, const arguments, _ = try busType(analyzer, state, declaration.bus.?);
    const index = bus orelse return analyzer.malformed(item.span, "unresolved bus type");
    try scope.entries.append(analyzer.scratch, .{
        .name = name,
        .kind = kindOf(declaration.kind),
        .dimensions = @intCast(declaration.dimensions.len),
        .template = null,
        .declaration = id,
        .bus = index,
    });
    try analyzer.declared.put(analyzer.scratch, id, try declarationType(analyzer, index, declaration));
    // The split substitution's `BusCall`: after an argument error it types as the bus with as many
    // dimensions as the bus has fields, which the substitution then compares with the declaration's.
    const fields = state.buses.items[index].body.len;
    const folded = try analyzer.typeArguments(scope, arguments) orelse return busFallback(analyzer, item, declaration, fields);
    const dimensions = try analyzer.scratch.alloc(u32, arguments.len);
    var passed = true;
    for (arguments, folded, dimensions) |argument, kind, *slot| switch (kind) {
        .template => {
            try analyzer.note(.invalid_argument_in_bus_instantiation_t, (try analyzer.get(argument)).span, "BU02: components can not be passed as bus arguments", .{});
            passed = false;
        },
        .bus => {
            try analyzer.note(.invalid_argument_in_bus_instantiation_b, (try analyzer.get(argument)).span, "BU03: buses can not be passed as bus arguments", .{});
            passed = false;
        },
        .arithmetic => |count| slot.* = count,
    };
    if (!passed) return busFallback(analyzer, item, declaration, fields);
    try typeBus(analyzer, state, index, dimensions);
}

fn busFallback(analyzer: *Analyzer, item: api.Node, declaration: Declaration, fields: usize) api.Failure!void {
    if (declaration.dimensions.len != fields)
        try analyzer.note(.assign_different_dimensions, item.span, "T2061: assignee and assigned dimensions do not match", .{ .values = .{ declaration.dimensions.len, fields } });
}

fn declarationType(analyzer: *Analyzer, bus: u32, declaration: Declaration) api.Failure!api.TypeId {
    const element = try analyzer.typeId(.{ .bus = bus });
    if (declaration.dimensions.len == 0) return element;
    const lengths = try analyzer.retained.alloc(?u32, declaration.dimensions.len);
    for (declaration.dimensions, lengths) |dimension, *length| {
        length.* = null;
        if (try analyzer.constant(dimension)) |known| length.* = std.math.cast(u32, std.mem.readInt(u256, &known.little_endian, .little));
    }
    return analyzer.typeId(.{ .array = .{ .element = element, .dimensions = lengths } });
}

/// `type_bus`: the body typed once per argument-dimension vector, parameters as variables.
fn typeBus(analyzer: *Analyzer, state: *State, index: u32, dimensions: []const u32) api.Failure!void {
    for (state.typed.items) |instance| {
        if (instance.bus == index and std.mem.eql(u32, instance.dimensions, dimensions)) return;
    }
    try state.typed.append(analyzer.scratch, .{ .bus = index, .dimensions = dimensions });
    const bus = state.buses.items[index];
    var scope: TypedScope = .{};
    try scope.push(analyzer.scratch);
    for (bus.parameters, dimensions) |parameter, count| {
        try scope.entries.append(analyzer.scratch, .{ .name = try analyzer.canon(parameter, bus.span), .kind = .parameter, .dimensions = count, .template = null, .declaration = bus.node });
    }
    for (bus.body) |id| typeField(analyzer, state, &scope, id) catch |err| try analyzer.absorb(err);
}

/// A statement of `type_bus`, ending at its first error as `typeStatement` does.
fn typeField(analyzer: *Analyzer, state: *State, scope: *TypedScope, id: api.NodeId) api.Failure!void {
    const item = try analyzer.get(id);
    const declaration = item.data.declaration;
    if (declaration.bus == null) {
        for (declaration.dimensions) |dimension| try singleIndex(analyzer, scope, dimension);
        try scope.entries.append(analyzer.scratch, .{ .name = try analyzer.canon(declaration.name, item.span), .kind = .signal_intermediate, .dimensions = @intCast(declaration.dimensions.len), .template = null, .declaration = id });
    } else try typeDeclaration(analyzer, state, scope, id, item, declaration);
}

/// An array length or index: a single arithmetic expression (T2033, T2053 for a bus).
fn singleIndex(analyzer: *Analyzer, scope: *TypedScope, id: api.NodeId) api.Failure!void {
    const folded = try analyzer.typeExpression(scope, id);
    switch (folded) {
        .arithmetic => |dimensions| if (dimensions == 0) return,
        .bus => return analyzer.rejectDetail(.invalid_array_size_bus, (try analyzer.get(id)).span, "T2053: a bus can not be used as an array length or index", semantic.arraySize(folded)),
        .template => {},
    }
    return analyzer.rejectDetail(.invalid_array_size, (try analyzer.get(id)).span, "T2033: array lengths and indexes must be single arithmetic expressions", semantic.arraySize(folded));
}

/// unknown_known_analysis.rs: an unknown signal; known dimensions (T20460) and bus arguments (T20467).
fn knownDeclaration(analyzer: *Analyzer, scope: *Tagged, id: api.NodeId, item: api.Node, declaration: Declaration) api.Failure!Exit {
    try scope.entries.append(analyzer.scratch, .{
        .name = try analyzer.canon(declaration.name, item.span),
        .kind = kindOf(declaration.kind),
        .tag = .unknown,
        .array = declaration.dimensions.len > 0,
        .declaration = id,
    });
    // The split substitution's value, the `BusCall` inside a `UniformArray` per dimension, is unknown
    // when an argument or a length is.
    var value: api.Knownness = .known;
    for (declaration.dimensions) |dimension| {
        try analyzer.recordUses(scope, dimension);
        if (try analyzer.tag(scope, dimension) == .unknown) {
            value = .unknown;
            try analyzer.note(.unknown_dimension, (try analyzer.get(dimension)).span, "T20460: the length of every array must be known during the constraint generation phase", .{});
        }
    }
    const bus = try analyzer.get(declaration.bus.?);
    if (bus.data == .call) for (bus.data.call.arguments) |argument| {
        try analyzer.recordUses(scope, argument);
        if (try analyzer.tag(scope, argument) == .unknown) value = .unknown;
    };
    if (value == .unknown) try analyzer.note(.unknown_bus, item.span, "T20467: parameters of a bus must be known during the constraint generation phase", .{});
    return .{ .signals = true };
}

// ------------------------------------------------------------------ accesses

/// What an access designates (`SymbolInformation` of type_check.rs).
const Designated = union(enum) {
    variable: u32,
    signal: u32,
    component: ?u32,
    bus: struct { bus: u32, dimensions: u32 },
    tag,
};

/// A bus input or output of a template: its bus and dimension count, from the last declaration of `name`.
fn busWire(analyzer: *Analyzer, state: *State, template: u32, name: api.NameId) api.Failure!?Field {
    if (state.wires.get(.{ template, name })) |known| return known;
    var found: ?Field = null;
    for (analyzer.templates.items[template].body) |id| try findWire(analyzer, state, id, name, &found);
    try state.wires.put(analyzer.scratch, .{ template, name }, found);
    return found;
}

fn findWire(analyzer: *Analyzer, state: *State, id: api.NodeId, name: api.NameId, found: *?Field) api.Failure!void {
    const item = try analyzer.get(id);
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| try findWire(analyzer, state, inner, name, found),
        .if_statement => |statement| {
            try findWire(analyzer, state, statement.yes, name, found);
            if (statement.no) |no| try findWire(analyzer, state, no, name, found);
        },
        .declaration => |declaration| switch (declaration.kind) {
            .signal_input, .signal_output => if (try analyzer.canon(declaration.name, item.span) == name) {
                const bus = if (declaration.bus) |bus_node| (try busType(analyzer, state, bus_node))[0] else null;
                found.* = .{ .name = name, .bus = bus, .dimensions = @intCast(declaration.dimensions.len), .tags = try tagNames(analyzer, declaration.tags, item.span), .input = declaration.kind == .signal_input };
            },
            else => {},
        },
        else => {},
    }
}

/// Whether the reference types this chain through a bus: rooted at a bus, a bus input or output of a
/// component, or two or more member accesses deep.
fn busChain(analyzer: *Analyzer, state: *State, chain: Peek, bus: bool, template: ?u32) api.Failure!bool {
    if (bus or chain.members >= 2) return true;
    const member = chain.member orelse return false;
    const wire = try busWire(analyzer, state, template orelse return false, member) orelse return false;
    return wire.bus != null;
}

/// The wire a chain starts from before its members: a signal or bus with its declared tags, or a component's
/// wire with the members it consumed.
const Start = struct { bus: ?u32, tags: []const api.NameId, input: bool = false, position: usize = 1, accessed: usize };

fn contains(names: []const api.NameId, name: api.NameId) bool {
    return std.mem.indexOfScalar(api.NameId, names, name) != null;
}

fn declaredTags(analyzer: *Analyzer, declaration: api.NodeId) api.Failure![]const api.NameId {
    const item = try analyzer.get(declaration);
    if (item.data != .declaration) return &.{};
    return tagNames(analyzer, item.data.declaration.tags, item.span);
}

/// `check_if_it_is_a_tag` after the start: whether the last member is a tag of the bus or signal before it,
/// rejecting a tag reached through array accesses or of a subcomponent's input. With `report` false a
/// rejection is a plain false, for walks after typing.
fn tagAccess(analyzer: *Analyzer, state: *State, chain: Chain, start: Start, report: bool, span: api.Span) api.Failure!bool {
    var bus = start.bus;
    var tags = start.tags;
    var accessed = start.accessed;
    var position = start.position;
    while (position < chain.segments.len) : (position += 1) {
        const segment = chain.segments[position];
        const last = position == chain.segments.len - 1;
        accessed += segment.indexes.len;
        if (bus) |current| if (state.buses.items[current].field(segment.name)) |field| {
            if (last) return false;
            bus = field.bus;
            tags = field.tags;
            continue;
        };
        if (!contains(tags, segment.name)) {
            if (bus != null or !report) return false;
            return invalidTag(analyzer, span);
        }
        if (!report) return last and accessed == 0 and !start.input;
        if (last and accessed == 0) {
            if (start.input) return analyzer.reject(.input_tag_cannot_be_accessed_outside, span, "T2048-C: Input tag from a subcomponent cannot be accessed");
            return true;
        }
        if (accessed > 0) return analyzer.reject(.invalid_tag_access_after_array, span, "T2049: Invalid access to the tag of an array element: tags belong to complete arrays, not to individual positions");
        return invalidTag(analyzer, span);
    }
    return false;
}

fn invalidTag(analyzer: *Analyzer, span: api.Span) api.Failure {
    return analyzer.reject(.invalid_tag_access, span, "T2048: Tag not found in signal: only accesses to tags that appear in the definition of the signal are allowed");
}

/// Whether a chain designates a tag, in a walk after typing: the tagged scope gives declarations, from which
/// the bus and tags of the root or of a component's wire follow.
fn knownTagChain(analyzer: *Analyzer, state: *State, scope: *Tagged, chain: Chain) api.Failure!bool {
    if (chain.members() == 0) return false;
    const symbol = scope.find(chain.segments[0].name) orelse return false;
    const span = (try analyzer.get(chain.root)).span;
    const start: Start = switch (symbol.kind) {
        .parameter, .variable => return false,
        .signal_input, .signal_output, .signal_intermediate => start: {
            const item = try analyzer.get(symbol.declaration);
            if (item.data != .declaration) return false;
            const bus = if (item.data.declaration.bus) |bus_node| (try busType(analyzer, state, bus_node))[0] else null;
            break :start .{ .bus = bus, .tags = try declaredTags(analyzer, symbol.declaration), .accessed = chain.segments[0].indexes.len };
        },
        .component => start: {
            if (chain.members() < 2) return false;
            const template = analyzer.inferred.get(symbol.declaration) orelse return false;
            const wire = try busWire(analyzer, state, template, chain.segments[1].name) orelse return false;
            break :start .{ .bus = wire.bus, .tags = wire.tags, .input = wire.input, .position = 2, .accessed = chain.segments[1].indexes.len };
        },
    };
    return tagAccess(analyzer, state, chain, start, false, span);
}

/// `apply_access_to_symbol` over a chain through buses and components, tags first (`check_if_it_is_a_tag`).
fn designate(analyzer: *Analyzer, state: *State, scope: *TypedScope, chain: Chain, span: api.Span) api.Failure!Designated {
    const symbol = (scope.find(chain.segments[0].name) orelse return analyzer.reject(.non_existent_symbol, span, "T2021: undeclared symbol")).*;
    if (symbol.declaration != chain.root) try analyzer.uses.put(analyzer.scratch, chain.root, symbol.declaration);
    const before: u32 = @intCast(chain.segments[0].indexes.len);
    const own_tags: []const api.NameId = switch (symbol.kind) {
        .signal_input, .signal_output, .signal_intermediate => try declaredTags(analyzer, symbol.declaration),
        else => &.{},
    };
    if (chain.members() > 0) {
        const start: ?Start = switch (symbol.kind) {
            .parameter, .variable => null,
            .signal_input, .signal_output, .signal_intermediate => .{ .bus = symbol.bus, .tags = own_tags, .accessed = before },
            .component => start: {
                if (before != symbol.dimensions) return analyzer.reject(.invalid_partial_array, span, "T2043: only variable arrays can be accessed partially");
                if (chain.members() < 2) break :start null;
                const template = symbol.template orelse return analyzer.unsupported(span, "tags of a component no template is assigned to are not supported (the reference crashes)");
                const segment = chain.segments[1];
                const wire = try busWire(analyzer, state, template, segment.name) orelse
                    return analyzer.reject(.invalid_signal_access, span, "T2046: only accesses to input/output signals of a component are allowed");
                break :start .{ .bus = wire.bus, .tags = wire.tags, .input = wire.input, .position = 2, .accessed = segment.indexes.len };
            },
        };
        if (start) |from| if (try tagAccess(analyzer, state, chain, from, true, span)) return .tag;
    }
    if (before > symbol.dimensions) return analyzer.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
    var dimensions = symbol.dimensions - before;
    if (chain.members() == 0) return switch (symbol.kind) {
        .parameter, .variable => .{ .variable = dimensions },
        .signal_input, .signal_output, .signal_intermediate => if (symbol.bus) |bus| .{ .bus = .{ .bus = bus, .dimensions = dimensions } } else .{ .signal = dimensions },
        .component => if (dimensions == 0) .{ .component = symbol.template } else analyzer.reject(.invalid_partial_array, span, "T2043: only variable arrays can be accessed partially"),
    };
    if (dimensions > 0 and (chain.members() > 1 or !contains(own_tags, chain.segments[1].name)))
        return analyzer.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
    var bus: ?u32 = null;
    var tags = own_tags;
    var position: usize = 1;
    switch (symbol.kind) {
        .component => {
            const template = symbol.template orelse return analyzer.reject(.uninitialized_component, span, "T20466: accessing a signal of a component that has not been initialized");
            const segment = chain.segments[1];
            const wire = analyzer.templates.items[template].wire(segment.name) orelse
                return analyzer.reject(.invalid_signal_access, span, "T2046: only accesses to input/output signals of a component are allowed");
            if (segment.indexes.len > wire.dimensions) return analyzer.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
            dimensions = wire.dimensions - @as(u32, @intCast(segment.indexes.len));
            const found = try busWire(analyzer, state, template, segment.name) orelse return analyzer.malformed(span, "unresolved component wire");
            bus = found.bus;
            tags = found.tags;
            position = 2;
        },
        .signal_input, .signal_output, .signal_intermediate => bus = symbol.bus,
        .parameter, .variable => return analyzer.reject(.invalid_tag_access, span, "T2048: variables have no tags or fields"),
    }
    while (position < chain.segments.len) : (position += 1) {
        const segment = chain.segments[position];
        const last = position == chain.segments.len - 1;
        if (dimensions > 0 and (!last or !contains(tags, segment.name)))
            return analyzer.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
        // A member that is no field is a tag reached wrongly (valid tags returned above) or nothing.
        const field = (if (bus) |current| state.buses.items[current].field(segment.name) else null) orelse {
            if (!contains(tags, segment.name)) return invalidTag(analyzer, span);
            const previous = if (chain.members() > 1) chain.segments[chain.segments.len - 2].indexes.len else before;
            if (previous > 0) return analyzer.reject(.invalid_tag_access_after_array, span, "T2049: Invalid access to the tag of an array element: tags belong to complete arrays, not to individual positions");
            return invalidTag(analyzer, span);
        };
        if (segment.indexes.len > field.dimensions) return analyzer.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
        dimensions = field.dimensions - @as(u32, @intCast(segment.indexes.len));
        bus = field.bus;
        tags = field.tags;
    }
    return if (bus) |found| .{ .bus = .{ .bus = found, .dimensions = dimensions } } else .{ .signal = dimensions };
}

/// Whether `id` is a chain the bus lane types, and the chain.
fn claimedChain(analyzer: *Analyzer, state: *State, scope: *TypedScope, id: api.NodeId) api.Failure!?Chain {
    const chain = try peek(analyzer, id) orelse return null;
    const symbol = scope.find(chain.name) orelse return null;
    const template = if (symbol.kind == .component) symbol.template else null;
    if (!try busChain(analyzer, state, chain, symbol.bus != null, template)) return null;
    return try chainOf(analyzer, id);
}

fn typeIndexes(analyzer: *Analyzer, scope: *TypedScope, chain: Chain) api.Failure!void {
    for (chain.segments) |segment| for (segment.indexes) |index| try singleIndex(analyzer, scope, index);
}

fn foldDesignated(analyzer: *Analyzer, designated: Designated, span: api.Span) api.Failure!Folded {
    return switch (designated) {
        .component => |known| .{ .template = known orelse return analyzer.reject(.uninitialized_symbol_in_expression, span, "T2003: the type of this symbol is not known") },
        .variable, .signal => |dimensions| .{ .arithmetic = dimensions },
        .bus => |bus| .{ .bus = .{ .bus = bus.bus, .dimensions = bus.dimensions } },
        .tag => .{ .arithmetic = 0 },
    };
}

fn busAccess(analyzer: *Analyzer, state: *State, visit: Visit, id: api.NodeId) api.Failure!?Outcome {
    const item = try analyzer.get(id);
    switch (visit) {
        .types => |scope| {
            const chain = try claimedChain(analyzer, state, scope, id) orelse return null;
            try typeIndexes(analyzer, scope, chain);
            return .{ .folded = try foldDesignated(analyzer, try designate(analyzer, state, scope, chain, item.span), item.span) };
        },
        // The core walks a chain of at most one member; signals and buses are unknown.
        .shape => {
            if ((try peek(analyzer, id) orelse return null).members < 2) return null;
            const chain = (try chainOf(analyzer, id)).?;
            for (chain.segments) |segment| for (segment.indexes) |index| try analyzer.expressionShape(index);
            return .none;
        },
        // `TypeReduction::Tag` is known.
        .tag => |scope| {
            const members = (try peek(analyzer, id) orelse return null).members;
            if (members == 0) return null;
            if (try knownTagChain(analyzer, state, scope, (try chainOf(analyzer, id)).?)) return .{ .knownness = .known };
            if (members < 2) return null;
            return .{ .knownness = .unknown };
        },
        .unknown_index => |scope| {
            const members = (try peek(analyzer, id) orelse return null).members;
            if (members == 0) return null;
            const chain = (try chainOf(analyzer, id)).?;
            if (members < 2 and !try knownTagChain(analyzer, state, scope, chain)) return null;
            return .{ .flag = try unknownIndex(analyzer, scope, chain) };
        },
        else => return null,
    }
}

fn unknownIndex(analyzer: *Analyzer, scope: *Tagged, chain: Chain) api.Failure!bool {
    for (chain.segments) |segment| for (segment.indexes) |index| {
        if (try analyzer.tag(scope, index) == .unknown) return true;
    };
    return false;
}

// ------------------------------------------------------------------ statements

fn busAssignment(analyzer: *Analyzer, state: *State, visit: Visit, item: api.Node, assignment: Assignment) api.Failure!?Outcome {
    const chain = try chainOf(analyzer, assignment.target) orelse return null;
    const deep = chain.members() >= 2;
    switch (visit) {
        .shape => {
            if (!deep) return null;
            for (chain.segments) |segment| for (segment.indexes) |index| try analyzer.expressionShape(index);
            try analyzer.expressionShape(assignment.value);
        },
        .symbols => |scope| {
            if (!deep) return null;
            try analyzer.symbolExpression(scope, assignment.value);
            if (scope.find(chain.segments[0].name) == null) try analyzer.note(.non_existent_symbol, item.span, "T2021: undeclared symbol", .{});
            for (chain.segments) |segment| for (segment.indexes) |index| try analyzer.symbolExpression(scope, index);
        },
        .infer, .execution => if (!deep) return null,
        .knownness => |walk| {
            if (try knownTagChain(analyzer, state, walk.scope, chain)) return .{ .exit = try tags_lane.analysis_handler.knownTagAssignment(analyzer, walk.scope, item, assignment) };
            if (!deep) return null;
            try analyzer.recordUses(walk.scope, assignment.target);
            try analyzer.recordUses(walk.scope, assignment.value);
            return .{ .exit = try knownAssignment(analyzer, walk.scope, item, assignment, chain) };
        },
        .types => |scope| return typeAssignment(analyzer, state, scope, item, assignment, chain),
        .wires, .returns, .apply_inference => return null,
        .inference, .tag, .unknown_index, .uses, .constant => return analyzer.malformed(item.span, "an expression walk visited a statement"),
    }
    return .none;
}

/// `Substitution` of unknown_known_analysis.rs for a signal or bus reached through members.
fn knownAssignment(analyzer: *Analyzer, scope: *Tagged, item: api.Node, assignment: Assignment, chain: Chain) api.Failure!Exit {
    var exit: Exit = .{};
    _ = try analyzer.tag(scope, assignment.value);
    var access: api.Knownness = .known;
    for (chain.segments) |segment| for (segment.indexes) |index| {
        if (try analyzer.tag(scope, index) == .unknown) access = .unknown;
    };
    const entry = scope.find(chain.segments[0].name) orelse return analyzer.malformed(item.span, "assignment to an unresolved symbol");
    if (assignment.kind == .constrain_left or assignment.kind == .constrain_right) {
        exit.constraints = true;
        if (try analyzer.unknownIndex(scope, assignment.value))
            try analyzer.note(.non_quadratic, (try analyzer.get(assignment.value)).span, "T20462: using an unknown index makes the constraint non-quadratic", .{});
        if (access == .unknown) try analyzer.note(.non_quadratic, item.span, "T20462: using an unknown index makes the constraint non-quadratic", .{});
    } else if (entry.kind == .component and access == .unknown) {
        try analyzer.note(.unknown_template_assignment, item.span, "T2O461-A: assignments to signals within an unknown access to an array of components are not allowed", .{});
    }
    return exit;
}

/// `Substitution` of type_check.rs when the target or the value is typed through a bus.
fn typeAssignment(analyzer: *Analyzer, state: *State, scope: *TypedScope, item: api.Node, assignment: Assignment, chain: Chain) api.Failure!?Outcome {
    const target_claimed = (try claimedChain(analyzer, state, scope, assignment.target)) != null;
    const value_claimed = (try claimedChain(analyzer, state, scope, assignment.value)) != null;
    if (!target_claimed and !value_claimed) return null;
    const span = item.span;
    const folded = try analyzer.typeExpression(scope, assignment.value);
    try typeIndexes(analyzer, scope, chain);
    const designated = try designate(analyzer, state, scope, chain, span);
    const signal_operator = assignment.kind != .variable;
    switch (designated) {
        .signal => if (!signal_operator)
            return analyzer.reject(.assign_signal_with_variable_operator, span, "T2054: assignments to signals do not allow the operator =, try using <== or <-- instead"),
        .bus => if (!signal_operator)
            return analyzer.reject(.wrong_types_in_assign_operation_bus, span, "T2059: a bus is assigned with the operator ="),
        .variable, .component, .tag => if (signal_operator)
            return analyzer.reject(.assign_non_signal_with_signal_operator, span, "T2055: only assignments to signals allow the operators <== and <--, try using = instead"),
    }
    if (designated == .tag) {
        const symbol = scope.find(chain.segments[0].name).?;
        if (symbol.kind == .component) {
            // Only an output's tag reaches here: an input's tag already failed as T2048-C.
            const wire = (try busWire(analyzer, state, symbol.template.?, chain.segments[1].name)).?;
            if (!wire.input) return analyzer.reject(.output_tag_cannot_be_modified_outside, span, "T2048-A: Output tag from a subcomponent cannot be modified");
            return analyzer.reject(.input_tag_cannot_be_modified_outside, span, "T2048-B: Input tag from a subcomponent cannot be modified");
        }
    }
    switch (designated) {
        .tag => switch (folded) {
            .template => return analyzer.reject(.assign_component_to_expression, span, "T2060: expected expression but found template"),
            .bus => return analyzer.reject(.wrong_types_in_assign_operation_bus, span, "T2059: a bus is assigned to a tag"),
            .arithmetic => |found| if (found != 0) return analyzer.rejectDetail(.assign_different_dimensions, span, "T2061: assignee and assigned dimensions do not match", .{ .values = .{ 0, found } }),
        },
        .component => return analyzer.reject(.assign_expression_to_component, span, "T2057: expected template but found expression"),
        .bus => |bus| switch (folded) {
            .bus => |value| {
                if (bus.dimensions != value.dimensions) return analyzer.rejectDetail(.assign_different_dimensions, span, "T2061: assignee and assigned dimensions do not match", .{ .values = .{ bus.dimensions, value.dimensions } });
                if (bus.bus != value.bus) return analyzer.reject(.wrong_types_in_assign_operation_different_bus, span, "T2059: assignee and assigned are buses of different types");
            },
            else => return analyzer.reject(.wrong_types_in_assign_operation_bus, span, "T2059: a bus is assigned a value that is not a bus"),
        },
        .variable, .signal => |dimensions| switch (folded) {
            .template => return analyzer.reject(.assign_component_to_expression, span, "T2060: expected expression but found template"),
            .bus => return analyzer.reject(.wrong_types_in_assign_operation_bus, span, "T2059: a bus is assigned to a signal or variable"),
            .arithmetic => |found| if (found != dimensions) return analyzer.rejectDetail(.assign_different_dimensions, span, "T2061: assignee and assigned dimensions do not match", .{ .values = .{ dimensions, found } }),
        },
    }
    return .none;
}

/// `ConstraintEquality` through buses.
fn busConstraint(analyzer: *Analyzer, state: *State, visit: Visit, left: api.NodeId, right: api.NodeId) api.Failure!?Outcome {
    if (visit != .types) return null;
    const scope = visit.types;
    if ((try claimedChain(analyzer, state, scope, left)) == null and (try claimedChain(analyzer, state, scope, right)) == null) return null;
    const left_type = try analyzer.typeExpression(scope, left);
    const right_type = try analyzer.typeExpression(scope, right);
    if (left_type == .template) return analyzer.reject(.must_be_arithmetic, (try analyzer.get(left)).span, "T2047: constraints relate arithmetic expressions, not components");
    if (right_type == .template) return analyzer.reject(.must_be_arithmetic, (try analyzer.get(right)).span, "T2047: constraints relate arithmetic expressions, not components");
    if (left_type == .bus and right_type == .bus) {
        if (left_type.bus.bus != right_type.bus.bus) return analyzer.reject(.must_be_same_bus, (try analyzer.get(left)).span, "BU05: both sides of the constraint must be the same bus");
    } else if (left_type == .bus) {
        return analyzer.reject(.must_be_bus, (try analyzer.get(right)).span, "BU06: a bus is constrained to a value that is not a bus");
    } else if (right_type == .bus) {
        return analyzer.reject(.must_be_bus, (try analyzer.get(left)).span, "BU06: a bus is constrained to a value that is not a bus");
    } else if (left_type.arithmetic != right_type.arithmetic) {
        return analyzer.reject(.must_be_same_dimension, (try analyzer.get(right)).span, "T2046: constrained arrays must have the same dimensions");
    }
    return .none;
}
