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

/// `registered_calls` of one analysis, kept in its `Analyzer.lanes` slot.
const Registry = struct {
    instances: std.ArrayList(Instance) = .empty,
};

fn registryOf(analyzer: *Analyzer) api.Failure!*Registry {
    if (analyzer.lanes.get(.arrays)) |state| return @ptrCast(@alignCast(state));
    const registry = try analyzer.scratch.create(Registry);
    registry.* = .{};
    analyzer.lanes.set(.arrays, registry);
    return registry;
}

pub fn node(_: ?*anyopaque, analyzer: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!?Outcome {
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

/// `ArrayInLine` of type_check.rs: every element of the first element's kind and dimensions, a bus array when
/// the first element is a bus. Every element is typed first; a failed one fails the array, and each
/// mismatched one is reported.
fn typeArray(analyzer: *Analyzer, visit: Visit, item: api.Node, elements: []const api.NodeId) api.Failure!Folded {
    const folded = try analyzer.scratch.alloc(Folded, elements.len);
    var typed = true;
    for (elements, folded) |element, *slot| {
        const outcome = analyzer.visitExpression(visit, element) catch |err| {
            try analyzer.absorb(err);
            typed = false;
            slot.* = .{ .arithmetic = 0 };
            continue;
        };
        slot.* = outcome.folded;
    }
    if (!typed) return analyzer.failed();
    if (elements.len == 0) return analyzer.reject(.empty_array_inline_declaration, item.span, "T2026: empty inline array");
    const first = folded[0].dim();
    // A bus is its bus and dimensions: one of the same bus with other dimensions is a different bus.
    const bus: ?@FieldType(Folded, "bus") = if (folded[0] == .bus) folded[0].bus else null;
    for (elements, folded) |element, kind| {
        const span = (try analyzer.get(element)).span;
        if (kind == .template) {
            try analyzer.note(.invalid_array_type, span, "T2034: components can not be elements of an array", .{});
        } else if ((bus == null) != (kind != .bus)) {
            try analyzer.note(.invalid_array_type_b_and_signal, span, "T2034: signals and buses can not be elements of one inline array", .{});
        } else if (bus != null and (kind.bus.bus != bus.?.bus or kind.bus.dimensions != bus.?.dimensions)) {
            try analyzer.note(.invalid_array_type_different_buses, span, "T2034: buses of an inline array must be of one type", .{});
        } else if (kind.dim() != first) {
            try analyzer.note(.non_homogeneous_array, span, "T2017: all the elements of an inline array must have the same dimensions", .{ .values = .{ first, kind.dim() } });
        }
    }
    if (bus) |found| return .{ .bus = .{ .bus = found.bus, .dimensions = first + 1 } };
    return .{ .arithmetic = first + 1 };
}

/// `Call` of type_check.rs for a template: arguments typed in order, then the template body typed once per
/// argument-dimension vector.
fn templateCall(analyzer: *Analyzer, scope: *TypedScope, item: api.Node, call: @FieldType(Data, "call")) api.Failure!?Outcome {
    const index = (try analyzer.callee(call)) orelse return null;
    // The call types as its template whatever its arguments; its body only when they are all fine.
    const folded = try analyzer.typeArguments(scope, call.arguments) orelse return .{ .folded = .{ .template = index } };
    if (!try analyzer.templateArguments(index, item.span, call.arguments, folded)) return .{ .folded = .{ .template = index } };
    const dimensions = try analyzer.scratch.alloc(u32, call.arguments.len);
    for (folded, dimensions) |kind, *slot| slot.* = kind.dim();
    try typeInstance(analyzer, index, dimensions);
    return .{ .folded = .{ .template = index } };
}

fn typeInstance(analyzer: *Analyzer, index: u32, dimensions: []const u32) api.Failure!void {
    const registry = try registryOf(analyzer);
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
