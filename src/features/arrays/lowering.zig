//! B17 lowering: inline-array arguments of the main component. Elaboration runs main through the core, whose
//! template parameters are scalars, so `component main = T(..., [..], ...)` becomes a call of a copy of `T`
//! whose array parameters are array variables initialized to those arguments at the top of its body. The copy
//! is reached only from main and main is never reused as an instance, so constraints, wires and symbols are
//! those of the original instance.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");

const Data = @FieldType(api.Node, "data");

pub fn lower(_: ?*anyopaque, allocator: std.mem.Allocator, program: api.Program, _: *api.Diagnostic) api.Failure!?api.Owned(api.Program) {
    const site = find(program) orelse return null;
    var owned = try api.Owned(api.Program).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const copy = try semantic.copyProgram(arena, program);
    var nodes: std.ArrayList(api.Node) = .fromOwnedSlice(try arena.dupe(api.Node, copy.nodes));
    var names: std.ArrayList([]const u8) = .fromOwnedSlice(try arena.dupe([]const u8, copy.names));

    const template = program.nodes[site.template.index()].data.template;
    const call_node = program.nodes[program.nodes[site.main.index()].data.main.initializer.index()];
    const call = call_node.data.call;
    // A fresh name, `$` appended until no other spells it; the node's `original` maps the copy back.
    const name = try nextId(api.NameId, names.items.len);
    var spelled = try std.fmt.allocPrint(arena, "{s}$main", .{program.names[template.name.index()]});
    while (spelledBefore(names.items, spelled)) spelled = try std.mem.concat(arena, u8, &.{ spelled, "$" });
    try names.append(arena, spelled);

    var parameters: std.ArrayList(api.NameId) = .empty;
    var arguments: std.ArrayList(api.NodeId) = .empty;
    var items: std.ArrayList(api.NodeId) = .empty;
    for (template.parameters, call.arguments) |parameter, argument| {
        const value = program.nodes[argument.index()];
        if (value.data != .array_literal) {
            try parameters.append(arena, parameter);
            try arguments.append(arena, argument);
            continue;
        }
        var lengths: std.ArrayList(usize) = .empty;
        try shape(arena, program, argument, 0, true, &lengths);
        const dimensions = try arena.alloc(api.NodeId, lengths.items.len);
        for (lengths.items, dimensions) |length, *slot| {
            slot.* = try nextId(api.NodeId, nodes.items.len);
            try nodes.append(arena, .{ .span = value.span, .data = .{ .literal = literal(length) } });
        }
        try items.append(arena, try nextId(api.NodeId, nodes.items.len));
        try nodes.append(arena, .{ .span = value.span, .data = .{ .declaration = .{ .kind = .variable, .name = parameter, .dimensions = dimensions, .initializer = argument } } });
    }
    const body = program.nodes[template.body.index()];
    try items.appendSlice(arena, body.data.block);
    const block = try nextId(api.NodeId, nodes.items.len);
    try nodes.append(arena, .{ .span = body.span, .data = .{ .block = items.items } });
    const root = try nextId(api.NodeId, nodes.items.len);
    try nodes.append(arena, .{ .span = program.nodes[site.template.index()].span, .data = .{ .template = .{ .name = name, .parameters = parameters.items, .body = block, .parallel = template.parallel, .custom = template.custom, .extern_c = template.extern_c, .parameter_span = template.parameter_span, .original = template.name } } });
    const callee = try nextId(api.NodeId, nodes.items.len);
    try nodes.append(arena, .{ .span = program.nodes[call.callee.index()].span, .data = .{ .name = name } });
    const initializer = try nextId(api.NodeId, nodes.items.len);
    try nodes.append(arena, .{ .span = call_node.span, .data = .{ .call = .{ .callee = callee, .arguments = arguments.items } } });
    nodes.items[site.main.index()].data.main.initializer = initializer;

    const roots = try arena.alloc(api.NodeId, copy.roots.len + 1);
    @memcpy(roots[0..copy.roots.len], copy.roots);
    roots[copy.roots.len] = root;
    owned.value = .{ .sources = copy.sources, .names = names.items, .nodes = nodes.items, .roots = roots };
    return owned;
}

fn spelledBefore(names: []const []const u8, spelled: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, spelled)) return true;
    return false;
}

const Site = struct { main: api.NodeId, template: api.NodeId };

/// The single main root calling the single template of that name with the right arity and an inline-array
/// argument. Anything else is left for semantic analysis to accept or report.
fn find(program: api.Program) ?Site {
    var main: ?api.NodeId = null;
    for (program.roots) |root| {
        if (!valid(program, root) or program.nodes[root.index()].data != .main) continue;
        if (main != null) return null;
        main = root;
    }
    const initializer = program.nodes[(main orelse return null).index()].data.main.initializer;
    if (!valid(program, initializer) or program.nodes[initializer.index()].data != .call) return null;
    const call = program.nodes[initializer.index()].data.call;
    if (!valid(program, call.callee) or program.nodes[call.callee.index()].data != .name) return null;
    const callee = program.names[program.nodes[call.callee.index()].data.name.index()];
    var template: ?api.NodeId = null;
    for (program.roots) |root| {
        if (!valid(program, root)) continue;
        switch (program.nodes[root.index()].data) {
            .template => |definition| if (std.mem.eql(u8, program.names[definition.name.index()], callee)) {
                if (template != null) return null;
                template = root;
            },
            .function => |definition| if (std.mem.eql(u8, program.names[definition.name.index()], callee)) return null,
            .bus_definition => |definition| if (std.mem.eql(u8, program.names[definition.name.index()], callee)) return null,
            else => {},
        }
    }
    const definition = program.nodes[(template orelse return null).index()].data.template;
    if (definition.parameters.len != call.arguments.len) return null;
    if (!valid(program, definition.body) or program.nodes[definition.body.index()].data != .block) return null;
    for (call.arguments) |argument| {
        if (!valid(program, argument)) return null;
        if (program.nodes[argument.index()].data == .array_literal) return .{ .main = main.?, .template = template.? };
    }
    return null;
}

fn valid(program: api.Program, id: api.NodeId) bool {
    return id.index() < program.nodes.len;
}

/// Dimension lengths of an inline array: its length, then the largest length of its elements in each deeper
/// dimension, as `ArrayInLine` pads them. The first elements decide the depth; type checking rejects others.
fn shape(arena: std.mem.Allocator, program: api.Program, id: api.NodeId, depth: usize, extend: bool, lengths: *std.ArrayList(usize)) error{OutOfMemory}!void {
    if (!valid(program, id)) return;
    const elements = switch (program.nodes[id.index()].data) {
        .array_literal => |elements| elements,
        else => return,
    };
    if (depth == lengths.items.len) {
        if (!extend) return;
        try lengths.append(arena, 0);
    }
    lengths.items[depth] = @max(lengths.items[depth], elements.len);
    for (elements, 0..) |item, position| try shape(arena, program, item, depth + 1, extend and position == 0, lengths);
}

fn nextId(comptime Id: type, index: usize) error{CapacityExceeded}!Id {
    return Id.fromIndex(index);
}

fn literal(value: usize) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}
