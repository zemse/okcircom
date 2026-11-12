//! B17 semantic walks: inline arrays (type_check.rs and unknown_known_analysis.rs `ArrayInLine`) and template
//! calls typed once per argument-dimension vector (type_check.rs `type_template` over `registered_calls`), so
//! array template arguments type their parameters as arrays.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");

const Analyzer = semantic.Analyzer;
const Visit = semantic.Visit;
const Outcome = semantic.Outcome;
const TypedScope = std.meta.Child(@FieldType(Visit, "types"));
const Typed = std.meta.Elem(@FieldType(@FieldType(TypedScope, "entries"), "items"));
const Folded = @FieldType(Outcome, "folded");
const Data = @FieldType(api.Node, "data");

/// A typed template instance: the template and the dimension count of each argument.
const Instance = struct { template: u32, dimensions: []const u32 };

/// `registered_calls` of the analysis running on this thread. Handlers carry no per-compilation state, so
/// the registry is keyed by its analyzer and program and restarts when a new analysis begins: every
/// analysis offers the `shape` walk before any `types` walk.
const Registry = struct {
    analyzer: ?*Analyzer = null,
    nodes: ?[*]const api.Node = null,
    typing: bool = false,
    instances: std.ArrayList(Instance) = .empty,
};

threadlocal var registry: Registry = .{};

fn track(analyzer: *Analyzer, visit: Visit) void {
    const stale = registry.analyzer != analyzer or registry.nodes != analyzer.program.nodes.ptr or (visit == .shape and registry.typing);
    // The previous analysis owned the old list's memory; drop it without touching it.
    if (stale) registry = .{ .analyzer = analyzer, .nodes = analyzer.program.nodes.ptr };
    if (visit == .types) registry.typing = true;
}

pub fn node(_: ?*anyopaque, analyzer: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!?Outcome {
    track(analyzer, visit);
    const item = try analyzer.get(id);
    return switch (item.data) {
        .array_literal => |elements| try arrayLiteral(analyzer, visit, item, elements),
        .call => |call| if (visit == .types) try templateCall(analyzer, visit.types, item, call) else null,
        else => null,
    };
}

fn arrayLiteral(analyzer: *Analyzer, visit: Visit, item: api.Node, elements: []const api.NodeId) api.Failure!?Outcome {
    switch (visit) {
        .shape, .symbols, .uses => {
            for (elements) |element| _ = try analyzer.visitExpression(visit, element);
            return .none;
        },
        .types => return .{ .folded = try typeArray(analyzer, visit, item, elements) },
        // `expression_iterator(values, Known, Unknown)`: unknown when any element is.
        .tag => {
            var knownness: api.Knownness = .known;
            for (elements) |element| {
                if ((try analyzer.visitExpression(visit, element)).knownness == .unknown) knownness = .unknown;
            }
            return .{ .knownness = knownness };
        },
        .unknown_index => {
            for (elements) |element| if ((try analyzer.visitExpression(visit, element)).flag) return .{ .flag = true };
            return .{ .flag = false };
        },
        // No template and no closed constant; the core walks answer null for any other expression.
        .inference, .constant => return null,
        .wires, .returns, .infer, .apply_inference, .knownness, .execution => return analyzer.malformed(item.span, "a statement walk visited an expression"),
    }
}

/// `ArrayInLine` of type_check.rs: every element arithmetic of the first element's dimensions.
fn typeArray(analyzer: *Analyzer, visit: Visit, item: api.Node, elements: []const api.NodeId) api.Failure!Folded {
    if (elements.len == 0) return analyzer.reject(.malformed_program, item.span, "T2026: empty inline array");
    var first: ?u32 = null;
    for (elements) |element| {
        const folded = (try analyzer.visitExpression(visit, element)).folded;
        const span = (try analyzer.get(element)).span;
        switch (folded) {
            .template => return analyzer.reject(.assign_component_to_expression, span, "T2034: components can not be elements of an array"),
            .arithmetic => |dimensions| {
                const expected = first orelse dimensions;
                first = expected;
                if (dimensions != expected) return analyzer.reject(.must_be_same_dimension, span, "T2017: all the elements of an inline array must have the same dimensions");
            },
        }
    }
    return .{ .arithmetic = first.? + 1 };
}

/// `Call` of type_check.rs for a template: arguments typed in order, then the template body typed once per
/// argument-dimension vector.
fn templateCall(analyzer: *Analyzer, scope: *TypedScope, item: api.Node, call: @FieldType(Data, "call")) api.Failure!?Outcome {
    const index = (try analyzer.callee(call)) orelse return null;
    const dimensions = try analyzer.scratch.alloc(u32, call.arguments.len);
    for (call.arguments, dimensions) |argument, *slot| switch (try analyzer.typeExpression(scope, argument)) {
        .template => return analyzer.reject(.invalid_argument_in_call, (try analyzer.get(argument)).span, "T2029: components can not be passed as arguments"),
        .arithmetic => |count| slot.* = count,
    };
    if (call.arguments.len != analyzer.templates.items[index].parameters.len)
        return analyzer.reject(.wrong_number_of_arguments, item.span, "T20465: wrong number of template arguments");
    try typeInstance(analyzer, index, dimensions);
    return .{ .folded = .{ .template = index } };
}

fn typeInstance(analyzer: *Analyzer, index: u32, dimensions: []const u32) api.Failure!void {
    for (registry.instances.items) |instance| {
        if (instance.template == index and std.mem.eql(u32, instance.dimensions, dimensions)) return;
    }
    try registry.instances.append(analyzer.scratch, .{ .template = index, .dimensions = dimensions });
    // Parameter bindings record the first instance typed, as the core's `typeTemplate` does.
    const first = !analyzer.reached[index];
    analyzer.reached[index] = true;
    const definition = analyzer.templates.items[index];
    var scope: TypedScope = .{};
    try scope.push(analyzer.scratch);
    for (definition.parameters, dimensions) |name, count| {
        const canonical = try analyzer.canon(name, definition.span);
        try scope.entries.append(analyzer.scratch, .{ .name = canonical, .kind = .parameter, .dimensions = count, .template = null, .declaration = definition.node });
        if (first) try analyzer.bindings.append(analyzer.retained, .{ .node = definition.node, .name = canonical, .value_type = try parameterType(analyzer, count), .knownness = .known });
    }
    for (definition.body) |statement| try analyzer.typeStatement(&scope, statement);
}

fn parameterType(analyzer: *Analyzer, dimensions: u32) api.Failure!api.TypeId {
    if (dimensions == 0) return @fromBackingInt(0);
    const lengths = try analyzer.retained.alloc(?u32, dimensions);
    @memset(lengths, null);
    return analyzer.typeId(.{ .array = .{ .element = @fromBackingInt(0), .dimensions = lengths } });
}
