//! Feature lanes and the stage-independent part of their contract (docs/contracts/features-v1.md):
//! which lane owns each feature construct, and the optional program lowering a lane runs before semantic
//! analysis. Semantic and elaboration handlers are declared by the stages they extend
//! (`semantic.Handler`, `elaborate.Handler`).
const std = @import("std");
const api = @import("root.zig");

const Data = @FieldType(api.Node, "data");

/// Feature lanes in dispatch order. Tags precede arrays so the tags lane is offered every statement and
/// member read of the bodies it follows before the arrays lane takes them.
pub const Lane = enum {
    /// B16: functions, calls and returns, `while` and `for`.
    functions,
    /// B20: signal tags and tag access.
    tags,
    /// B17: inline arrays and array semantics the core leaves unsupported.
    arrays,
    /// B18: tuples, `_`, anonymous components, `parallel` and multiple substitutions.
    sugar,
    /// B21: bus definitions, bus signals and field access.
    buses,
};

/// The lane owning a feature node, or null for a core node. An `assignment` whose target is not a variable
/// access is a sugar multiple substitution, and a `call` names a function or template only by resolution;
/// neither is visible from the node alone.
pub fn owner(data: Data) ?Lane {
    return switch (data) {
        .function, .return_statement, .while_statement, .for_statement => .functions,
        .array_literal => .arrays,
        .tuple, .underscore, .parallel, .anonymous_component => .sugar,
        .template => |template| if (template.parallel) .sugar else null,
        .declaration => |declaration| if (declaration.bus != null) .buses else if (declaration.tags.len > 0) .tags else null,
        .bus_definition => .buses,
        else => null,
    };
}

/// Diagnostic for a construct of `lane` no handler accepted.
pub fn unsupported(lane: Lane) []const u8 {
    return switch (lane) {
        .functions => "functions, returns and loops are not supported",
        .arrays => "this array construct is not supported",
        .sugar => "tuples, '_', anonymous components and parallel are not supported",
        .tags => "signal tags are not supported",
        .buses => "buses are not supported",
    };
}

/// A program rewrite run after parsing and before semantic analysis, in lane order. It returns null when
/// it changes nothing, or a standalone owned program (`core-v1` ownership: it borrows nothing from the
/// input). A failure sets `diagnostic` and aborts the compilation.
pub const Lowering = struct {
    context: ?*anyopaque = null,
    lowerFn: ?*const fn (?*anyopaque, std.mem.Allocator, api.Program, *api.Diagnostic) api.Failure!?api.Owned(api.Program) = null,
};

test "every feature variant has an owner and core variants have none" {
    const at: api.Span = .{ .source = @fromBackingInt(0), .start = 0, .end = 0 };
    const id: api.NodeId = @fromBackingInt(0);
    const name: api.NameId = @fromBackingInt(0);
    try std.testing.expectEqual(Lane.functions, owner(.{ .while_statement = .{ .condition = id, .body = id } }).?);
    try std.testing.expectEqual(Lane.arrays, owner(.{ .array_literal = &.{id} }).?);
    try std.testing.expectEqual(Lane.sugar, owner(.underscore).?);
    try std.testing.expectEqual(Lane.sugar, owner(.{ .template = .{ .name = name, .parameters = &.{}, .body = id, .parallel = true } }).?);
    try std.testing.expectEqual(Lane.tags, owner(.{ .declaration = .{ .kind = .signal_input, .name = name, .dimensions = &.{}, .initializer = null, .tags = &.{name} } }).?);
    try std.testing.expectEqual(Lane.buses, owner(.{ .declaration = .{ .kind = .signal_input, .name = name, .dimensions = &.{}, .initializer = null, .bus = id } }).?);
    try std.testing.expectEqual(@as(?Lane, null), owner(.{ .declaration = .{ .kind = .signal_input, .name = name, .dimensions = &.{}, .initializer = null } }));
    try std.testing.expectEqual(@as(?Lane, null), owner(.{ .number = at }));
    for (std.enums.values(Lane)) |lane| try std.testing.expect(unsupported(lane).len > 0);
}
