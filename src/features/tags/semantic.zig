//! B20 semantic walks after type_analysis at the pinned revision: tagged signal declarations, tag reads and
//! tag assignments through `member` chains (type_check.rs `check_if_it_is_a_tag`, `apply_access_to_symbol`
//! and `check_main_has_tags`; unknown_known_analysis.rs `TypeReduction::Tag` and `UnreachableTags`). Chains
//! rooted at a bus signal, or crossing a bus wire of a component, belong to the buses lane (B21).
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");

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

const TypedScope = Pointee("types");
const Typed = Entry(TypedScope);
const TaggedScope = Pointee("tag");
const Tagged = Entry(TaggedScope);

/// One `.name` step of an access chain and the indexes that follow it.
pub const Member = struct { name: api.NameId, indexes: []const api.NodeId };

/// An access `name ([index])* (.member ([index])*)*`, every name canonical and indexes in source order.
pub const Chain = struct {
    root: api.NodeId,
    name: api.NameId,
    before: []const api.NodeId,
    members: []const Member,

    fn last(self: Chain) api.NameId {
        return self.members[self.members.len - 1].name;
    }
};

/// The access chain of `id`, or null when it is not one (its base is a call, for instance).
pub fn chainOf(analyzer: *Analyzer, id: api.NodeId) api.Failure!?Chain {
    var steps: std.ArrayList(api.NodeId) = .empty;
    var current = id;
    while (true) {
        const item = try analyzer.get(current);
        if (steps.items.len >= semantic.max_depth) return analyzer.reject(.capacity, item.span, "access chain exceeds the semantic depth limit");
        switch (item.data) {
            .name => |name| {
                var before: std.ArrayList(api.NodeId) = .empty;
                var members: std.ArrayList(Member) = .empty;
                var indexes: std.ArrayList(api.NodeId) = .empty;
                var index = steps.items.len;
                while (index > 0) {
                    index -= 1;
                    const step = try analyzer.get(steps.items[index]);
                    switch (step.data) {
                        .index => |access| if (members.items.len == 0) try before.append(analyzer.scratch, access.index) else try indexes.append(analyzer.scratch, access.index),
                        .member => |access| {
                            if (members.items.len > 0) members.items[members.items.len - 1].indexes = try indexes.toOwnedSlice(analyzer.scratch);
                            try members.append(analyzer.scratch, .{ .name = try analyzer.canon(access.name, step.span), .indexes = &.{} });
                        },
                        else => unreachable,
                    }
                }
                if (members.items.len > 0) members.items[members.items.len - 1].indexes = try indexes.toOwnedSlice(analyzer.scratch);
                return .{ .root = current, .name = try analyzer.canon(name, item.span), .before = before.items, .members = members.items };
            },
            .index => |access| {
                try steps.append(analyzer.scratch, current);
                current = access.base;
            },
            .member => |access| {
                try steps.append(analyzer.scratch, current);
                current = access.base;
            },
            else => return null,
        }
    }
}

// ------------------------------------------------------------------ lane state

const State = struct {
    /// Every tag name some declaration lists.
    tag_names: std.AutoHashMapUnmanaged(api.NameId, void) = .empty,
    /// Whether the program defines buses, whose field chains the buses lane owns.
    buses: bool = false,
    /// Tag assignments the knownness walk visited, so an enclosing `if` sees those of its branches.
    assignments: u64 = 0,
    main_checked: bool = false,
};

fn stateOf(analyzer: *Analyzer) api.Failure!*State {
    if (analyzer.lanes.get(.tags)) |slot| return @ptrCast(@alignCast(slot));
    const state = try analyzer.scratch.create(State);
    state.* = .{};
    for (analyzer.program.nodes) |item| switch (item.data) {
        .declaration => |declaration| for (declaration.tags) |tag| try state.tag_names.put(analyzer.scratch, try analyzer.canon(tag, item.span), {}),
        else => {},
    };
    for (analyzer.program.roots) |root| {
        if ((try analyzer.get(root)).data == .bus_definition) state.buses = true;
    }
    analyzer.lanes.set(.tags, state);
    return state;
}

/// A chain with two or more members that a walk without a scope treats as a tag access: always when the
/// program defines no buses, otherwise when its last member names a declared tag.
fn untypedTagChain(analyzer: *Analyzer, chain: Chain) api.Failure!bool {
    if (chain.members.len < 2) return false;
    const state = try stateOf(analyzer);
    return !state.buses or state.tag_names.contains(chain.last());
}

// ------------------------------------------------------------------ declarations of a template

/// The input or output declaration named `name` in a template body, as `fill_inputs_and_outputs` finds it.
pub fn wireDeclaration(analyzer: *Analyzer, template: u32, name: api.NameId) api.Failure!?Declaration {
    var found: ?Declaration = null;
    for (analyzer.templates.items[template].body) |item| try findWire(analyzer, item, name, &found);
    return found;
}

fn findWire(analyzer: *Analyzer, id: api.NodeId, name: api.NameId, found: *?Declaration) api.Failure!void {
    const item = try analyzer.get(id);
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| try findWire(analyzer, inner, name, found),
        .if_statement => |branch| {
            try findWire(analyzer, branch.yes, name, found);
            if (branch.no) |no| try findWire(analyzer, no, name, found);
        },
        .declaration => |declaration| if ((declaration.kind == .signal_input or declaration.kind == .signal_output) and try analyzer.canon(declaration.name, item.span) == name) {
            found.* = declaration;
        },
        else => {},
    }
}

fn hasTag(analyzer: *Analyzer, tags: []const api.NameId, name: api.NameId) api.Failure!bool {
    for (tags) |tag| if (try analyzer.canon(tag, null) == name) return true;
    return false;
}

fn declarationOf(analyzer: *Analyzer, id: api.NodeId) api.Failure!?Declaration {
    const item = try analyzer.get(id);
    return if (item.data == .declaration) item.data.declaration else null;
}

// ------------------------------------------------------------------ hook

pub fn node(_: ?*anyopaque, analyzer: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!?Outcome {
    if (visit == .knownness) try checkMain(analyzer);
    const item = try analyzer.get(id);
    switch (item.data) {
        .declaration => |declaration| if (declaration.tags.len > 0 and declaration.bus == null and visit == .shape) {
            try declarationShape(analyzer, item, declaration);
            return .none;
        },
        .assignment => |assignment| return assignmentNode(analyzer, visit, item, assignment),
        .member => return memberNode(analyzer, visit, id, item),
        .if_statement => |branch| if (visit == .knownness and try hasTagAssignment(analyzer, id)) {
            return .{ .exit = try knownIf(analyzer, visit.knownness.scope, visit.knownness.modified, item, branch) };
        },
        else => {},
    }
    return null;
}

/// `statementShape` of a declaration, its tags included.
fn declarationShape(analyzer: *Analyzer, item: api.Node, declaration: Declaration) api.Failure!void {
    _ = try analyzer.canon(declaration.name, item.span);
    for (declaration.tags) |tag| _ = try analyzer.canon(tag, item.span);
    if (declaration.kind == .variable or declaration.kind == .component) return analyzer.malformed(item.span, "only signals carry tags");
    if (declaration.initializer != null) return analyzer.malformed(item.span, "signal declarations carry no initializer");
    for (declaration.dimensions) |dimension| try analyzer.expressionShape(dimension);
}

fn chainShape(analyzer: *Analyzer, chain: Chain) api.Failure!void {
    for (chain.before) |index| try analyzer.expressionShape(index);
    for (chain.members) |member| for (member.indexes) |index| try analyzer.expressionShape(index);
}

fn chainSymbols(analyzer: *Analyzer, scope: *Pointee("symbols"), chain: Chain) api.Failure!void {
    for (chain.before) |index| try analyzer.symbolExpression(scope, index);
    for (chain.members) |member| for (member.indexes) |index| try analyzer.symbolExpression(scope, index);
}

fn memberNode(analyzer: *Analyzer, visit: Visit, id: api.NodeId, item: api.Node) api.Failure!?Outcome {
    const chain = try chainOf(analyzer, id) orelse return null;
    switch (visit) {
        .shape => if (try untypedTagChain(analyzer, chain)) {
            try chainShape(analyzer, chain);
            return .none;
        },
        .types => |scope| {
            const symbol = try typedTagChain(analyzer, scope, chain) orelse return null;
            try typeIndexes(analyzer, scope, chain);
            try checkTag(analyzer, symbol, chain, item.span);
            return .{ .folded = .{ .arithmetic = 0 } };
        },
        // `TypeReduction::Tag` is known.
        .tag => |scope| if (try taggedTagChain(analyzer, scope, chain)) return .{ .knownness = .known },
        .unknown_index => |scope| if (chain.members.len >= 2 and try taggedTagChain(analyzer, scope, chain)) {
            for (chain.before) |index| if (try analyzer.tag(scope, index) == .unknown) return .{ .flag = true };
            for (chain.members) |member| for (member.indexes) |index| if (try analyzer.tag(scope, index) == .unknown) return .{ .flag = true };
            return .{ .flag = false };
        },
        else => {},
    }
    return null;
}

fn assignmentNode(analyzer: *Analyzer, visit: Visit, item: api.Node, assignment: Assignment) api.Failure!?Outcome {
    const target = try analyzer.get(assignment.target);
    if (target.data != .member and target.data != .index) return null;
    const chain = try chainOf(analyzer, assignment.target) orelse return null;
    if (chain.members.len == 0) return null;
    switch (visit) {
        .shape => if (try untypedTagChain(analyzer, chain)) {
            try chainShape(analyzer, chain);
            try analyzer.expressionShape(assignment.value);
            return .none;
        },
        .symbols => |scope| if (try untypedTagChain(analyzer, chain)) {
            try analyzer.symbolExpression(scope, assignment.value);
            if (scope.find(chain.name) == null) return analyzer.reject(.non_existent_symbol, item.span, "T2021: undeclared symbol");
            try chainSymbols(analyzer, scope, chain);
            return .none;
        },
        .infer, .execution => if (try untypedTagChain(analyzer, chain)) return .none,
        .types => |scope| {
            const symbol = try typedTagChain(analyzer, scope, chain) orelse return null;
            try typeTagAssignment(analyzer, scope, item, assignment, symbol, chain);
            return .none;
        },
        .knownness => |state| if (try taggedTagChain(analyzer, state.scope, chain)) return .{ .exit = try knownTagAssignment(analyzer, state.scope, item, assignment) },
        else => {},
    }
    return null;
}

// ------------------------------------------------------------------ type_check.rs

/// The symbol of a chain this lane types: a signal, variable or parameter with members, or a component with
/// a member after its signal. Null leaves the chain to the core or the buses lane.
fn typedTagChain(analyzer: *Analyzer, scope: *TypedScope, chain: Chain) api.Failure!?Typed {
    if (chain.members.len == 0) return null;
    const symbol = (scope.find(chain.name) orelse return null).*;
    if (symbol.bus != null) return null;
    if (symbol.kind == .component) {
        if (chain.members.len < 2) return null;
        if (symbol.template) |template| if (try wireDeclaration(analyzer, template, chain.members[0].name)) |wire| if (wire.bus != null) return null;
    }
    if (symbol.declaration != chain.root) try analyzer.uses.put(analyzer.scratch, chain.root, symbol.declaration);
    return symbol;
}

/// `treat_access`: every index a single arithmetic expression.
fn typeIndexes(analyzer: *Analyzer, scope: *TypedScope, chain: Chain) api.Failure!void {
    for (chain.before) |index| try typeIndex(analyzer, scope, index);
    for (chain.members) |member| for (member.indexes) |index| try typeIndex(analyzer, scope, index);
}

fn typeIndex(analyzer: *Analyzer, scope: *TypedScope, index: api.NodeId) api.Failure!void {
    if (!(try analyzer.typeExpression(scope, index)).single())
        return analyzer.reject(.invalid_array_size, (try analyzer.get(index)).span, "T2033: array indexes must be single arithmetic expressions");
}

/// `check_if_it_is_a_tag` and the tag cases of `apply_access_to_symbol`: returns when the chain is a valid
/// tag access, otherwise reports the reference's error.
fn checkTag(analyzer: *Analyzer, symbol: Typed, chain: Chain, span: api.Span) api.Failure!void {
    switch (symbol.kind) {
        .parameter, .variable => {
            if (chain.before.len > symbol.dimensions or chain.before.len < symbol.dimensions)
                return analyzer.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
            return invalidTag(analyzer, span);
        },
        .signal_input, .signal_output, .signal_intermediate => {
            const declaration = try declarationOf(analyzer, symbol.declaration) orelse return analyzer.malformed(span, "signal without a declaration");
            const accessed = chain.before.len + chain.members[0].indexes.len;
            return tagStep(analyzer, declaration.tags, chain.members[0].name, chain.members.len == 1, accessed, false, span);
        },
        .component => {
            if (chain.before.len != symbol.dimensions) return analyzer.reject(.invalid_partial_array, span, "T2043: only variable arrays can be accessed partially");
            const template = symbol.template orelse return analyzer.unsupported(span, "tags of a component no template is assigned to are not supported (the reference crashes)");
            const wire = try wireDeclaration(analyzer, template, chain.members[0].name) orelse
                return analyzer.reject(.invalid_signal_access, span, "T2046: only accesses to input/output signals of a component are allowed");
            const accessed = chain.members[0].indexes.len + chain.members[1].indexes.len;
            return tagStep(analyzer, wire.tags, chain.members[1].name, chain.members.len == 2, accessed, wire.kind == .signal_input, span);
        },
    }
}

fn tagStep(analyzer: *Analyzer, tags: []const api.NameId, name: api.NameId, last: bool, accessed: usize, input: bool, span: api.Span) api.Failure!void {
    if (!try hasTag(analyzer, tags, name)) return invalidTag(analyzer, span);
    if (last and accessed == 0) {
        if (input) return analyzer.reject(.input_tag_cannot_be_accessed_outside, span, "T2048-C: Input tag from a subcomponent cannot be accessed");
        return;
    }
    if (accessed > 0) return analyzer.reject(.invalid_tag_access_after_array, span, "T2049: Invalid access to the tag of an array element: tags belong to complete arrays, not to individual positions");
    return invalidTag(analyzer, span);
}

fn invalidTag(analyzer: *Analyzer, span: api.Span) api.Failure {
    return analyzer.reject(.invalid_tag_access, span, "T2048: Tag not found in signal: only accesses to tags that appear in the definition of the signal are allowed");
}

/// `Substitution` to a tag: the value typed first, then the target, the operator and the value's type.
fn typeTagAssignment(analyzer: *Analyzer, scope: *TypedScope, item: api.Node, assignment: Assignment, symbol: Typed, chain: Chain) api.Failure!void {
    const folded = try analyzer.typeExpression(scope, assignment.value);
    try typeIndexes(analyzer, scope, chain);
    try checkTag(analyzer, symbol, chain, item.span);
    if (assignment.kind != .variable)
        return analyzer.reject(.assign_non_signal_with_signal_operator, item.span, "T2055: only assignments to signals allow the operators <== and <--, try using = instead");
    if (symbol.kind == .component) {
        // Only an output's tag reaches here: an input's tag already failed as T2048-C.
        const wire = (try wireDeclaration(analyzer, symbol.template.?, chain.members[0].name)).?;
        if (wire.kind == .signal_output) return analyzer.reject(.output_tag_cannot_be_modified_outside, item.span, "T2048-A: Output tag from a subcomponent cannot be modified");
        return analyzer.reject(.input_tag_cannot_be_modified_outside, item.span, "T2048-B: Input tag from a subcomponent cannot be modified");
    }
    switch (folded) {
        .template => return analyzer.reject(.assign_component_to_expression, item.span, "T2060: expected expression but found template"),
        .bus => return analyzer.reject(.wrong_types_in_assign_operation_bus, item.span, "T2059: a bus is assigned to a tag"),
        .arithmetic => |dimensions| if (dimensions != 0) return analyzer.reject(.assign_different_dimensions, item.span, "T2061: assignee and assigned dimensions do not match"),
    }
}

/// `check_main_has_tags`, after every reached template typed: main's template takes no tagged input.
fn checkMain(analyzer: *Analyzer) api.Failure!void {
    const state = try stateOf(analyzer);
    if (state.main_checked) return;
    state.main_checked = true;
    const main = (try analyzer.get(analyzer.main orelse return)).data.main;
    const initializer = try analyzer.get(main.initializer);
    if (initializer.data != .call) return;
    const template = try analyzer.callee(initializer.data.call) orelse return;
    var tagged = false;
    for (analyzer.templates.items[template].body) |item| try taggedInput(analyzer, item, &tagged);
    if (tagged) return analyzer.reject(.main_component_with_tags, initializer.span, "T2051: Main component cannot have inputs with tags");
}

fn taggedInput(analyzer: *Analyzer, id: api.NodeId, tagged: *bool) api.Failure!void {
    const item = try analyzer.get(id);
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| try taggedInput(analyzer, inner, tagged),
        .if_statement => |branch| {
            try taggedInput(analyzer, branch.yes, tagged);
            if (branch.no) |no| try taggedInput(analyzer, no, tagged);
        },
        .declaration => |declaration| if (declaration.kind == .signal_input) {
            if (declaration.tags.len > 0) tagged.* = true;
            if (declaration.bus) |bus| if (try busTagged(analyzer, bus, 0)) {
                tagged.* = true;
            };
        },
        else => {},
    }
}

/// `check_bus_contains_tag_recursive`: whether the bus a bus type node names has a tagged field, at any
/// depth.
fn busTagged(analyzer: *Analyzer, bus: api.NodeId, depth: usize) api.Failure!bool {
    if (depth > analyzer.program.roots.len) return false;
    const item = try analyzer.get(bus);
    const callee = try analyzer.get(switch (item.data) {
        .name => bus,
        .call => |call| call.callee,
        else => return false,
    });
    if (callee.data != .name) return false;
    const name = try analyzer.canon(callee.data.name, callee.span);
    for (analyzer.program.roots) |root| {
        const definition = try analyzer.get(root);
        if (definition.data != .bus_definition or try analyzer.canon(definition.data.bus_definition.name, definition.span) != name) continue;
        return fieldsTagged(analyzer, definition.data.bus_definition.body, depth);
    }
    return false;
}

fn fieldsTagged(analyzer: *Analyzer, id: api.NodeId, depth: usize) api.Failure!bool {
    const item = try analyzer.get(id);
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| if (try fieldsTagged(analyzer, inner, depth)) return true,
        .declaration => |declaration| {
            if (declaration.tags.len > 0) return true;
            if (declaration.bus) |bus| return busTagged(analyzer, bus, depth + 1);
        },
        else => {},
    }
    return false;
}

// ------------------------------------------------------------------ unknown_known_analysis.rs

/// Whether a chain reduces to `TypeReduction::Tag`: a signal with members, or a component's signal with a
/// member. Bus chains are the buses lane's.
fn taggedTagChain(analyzer: *Analyzer, scope: *TaggedScope, chain: Chain) api.Failure!bool {
    if (chain.members.len == 0) return false;
    const symbol = scope.find(chain.name) orelse return false;
    const declaration = try declarationOf(analyzer, symbol.declaration);
    switch (symbol.kind) {
        .signal_input, .signal_output, .signal_intermediate => return declaration != null and declaration.?.bus == null,
        .component => {
            if (chain.members.len < 2) return false;
            const template = analyzer.inferred.get(symbol.declaration) orelse return false;
            const wire = try wireDeclaration(analyzer, template, chain.members[0].name) orelse return false;
            return wire.bus == null;
        },
        .parameter, .variable => return false,
    }
}

/// The knownness walk of a tag assignment (`TypeReduction::Tag` of `Substitution`), also for the buses
/// lane's tags: `NonValidTagAssignment` for an unknown value, then an unknown index of the tag access.
pub fn knownTagAssignment(analyzer: *Analyzer, scope: *TaggedScope, item: api.Node, assignment: Assignment) api.Failure!Exit {
    const chain = try chainOf(analyzer, assignment.target) orelse return analyzer.malformed(item.span, "a tag assignment targets an access chain");
    if (try analyzer.tag(scope, assignment.value) == .unknown)
        return analyzer.reject(.non_valid_tag_assignment, (try analyzer.get(assignment.value)).span, "T2062: tags cannot be assigned to values that can be unknown during the constraint generation phase");
    for (chain.before) |index| if (try analyzer.tag(scope, index) == .unknown)
        return analyzer.reject(.non_valid_tag_assignment, item.span, "T2062: tags cannot be assigned to values that can be unknown during the constraint generation phase");
    for (chain.members) |member| for (member.indexes) |index| if (try analyzer.tag(scope, index) == .unknown)
        return analyzer.reject(.non_valid_tag_assignment, item.span, "T2062: tags cannot be assigned to values that can be unknown during the constraint generation phase");
    try analyzer.recordUses(scope, assignment.target);
    try analyzer.recordUses(scope, assignment.value);
    (try stateOf(analyzer)).assignments += 1;
    return .{};
}

fn hasTagAssignment(analyzer: *Analyzer, id: api.NodeId) api.Failure!bool {
    const item = try analyzer.get(id);
    return switch (item.data) {
        .block, .initialization => |items| for (items) |inner| {
            if (try hasTagAssignment(analyzer, inner)) break true;
        } else false,
        .if_statement => |branch| try hasTagAssignment(analyzer, branch.yes) or (branch.no != null and try hasTagAssignment(analyzer, branch.no.?)),
        .while_statement => |loop| try hasTagAssignment(analyzer, loop.body),
        .for_statement => |loop| try hasTagAssignment(analyzer, loop.body),
        .assignment => |assignment| assignment.kind == .variable and (try analyzer.get(assignment.target)).data == .member,
        else => false,
    };
}

fn join(a: api.Knownness, b: api.Knownness) api.Knownness {
    return if (a == .unknown or b == .unknown) .unknown else .known;
}

/// The core's `IfThenElse` knownness with `UnreachableTags` reported between unreachable constraints and
/// unreachable signals.
fn knownIf(analyzer: *Analyzer, scope: *TaggedScope, modified: *std.ArrayList(api.NameId), item: api.Node, branch: @FieldType(Data, "if_statement")) api.Failure!Exit {
    const state = try stateOf(analyzer);
    var exit: Exit = .{};
    try analyzer.recordUses(scope, branch.condition);
    const condition = try analyzer.tag(scope, branch.condition);
    const start = modified.items.len;
    const assignments = state.assignments;
    const before = try analyzer.scratch.dupe(Tagged, scope.entries.items);
    exit.merge(try analyzer.tagStatement(scope, modified, branch.yes));
    const yes = try analyzer.scratch.dupe(Tagged, scope.entries.items);
    scope.entries.clearRetainingCapacity();
    try scope.entries.appendSlice(analyzer.scratch, before);
    if (branch.no) |no| exit.merge(try analyzer.tagStatement(scope, modified, no));
    if (yes.len != scope.entries.items.len) return analyzer.malformed(item.span, "a branch declared a symbol outside a block");
    for (scope.entries.items, yes) |*entry, other| try analyzer.setTag(entry, join(entry.tag, other.tag));
    if (condition == .unknown) {
        for (modified.items[start..]) |name| if (scope.find(name)) |entry| if (entry.kind == .variable) try analyzer.setTag(entry, .unknown);
        const span = (try analyzer.get(branch.condition)).span;
        if (exit.constraints) return analyzer.reject(.unreachable_constraints, span, "T2005: there are constraints depending on the value of the condition and it can be unknown during the constraint generation phase");
        if (state.assignments != assignments) return analyzer.reject(.unreachable_tags, span, "T2049: there are tag assignments depending on the value of the condition and it can be unknown during the constraint generation phase");
        if (exit.signals) return analyzer.reject(.unreachable_signals, span, "T2050: there are signal, bus or component declarations depending on the value of the condition and it can be unknown during the constraint generation phase");
    }
    return exit;
}
