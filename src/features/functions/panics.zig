//! What the pinned reference panics on in a program's functions after it printed `template instances`,
//! which okcircom refuses there instead (COMPATIBILITY.md section 9).
const std = @import("std");
const api = @import("api");
const constants = @import("constants.zig");

/// The children of `node` that are expressions or statements, callees excluded.
pub fn children(list: *std.ArrayList(api.NodeId), allocator: std.mem.Allocator, node: api.Node) error{OutOfMemory}!void {
    switch (node.data) {
        .unary => |u| try list.append(allocator, u.operand),
        .binary => |b| try list.appendSlice(allocator, &.{ b.left, b.right }),
        .conditional => |c| try list.appendSlice(allocator, &.{ c.condition, c.yes, c.no }),
        .call => |c| try list.appendSlice(allocator, c.arguments),
        .index => |ix| try list.appendSlice(allocator, &.{ ix.base, ix.index }),
        .member => |m| try list.append(allocator, m.base),
        .array_literal, .tuple, .block, .initialization, .log_statement => |items| try list.appendSlice(allocator, items),
        .parallel, .assert_statement => |value| try list.append(allocator, value),
        .anonymous_component => |a| {
            try list.appendSlice(allocator, a.arguments);
            for (a.inputs) |input| try list.append(allocator, input.value);
        },
        .declaration => |d| {
            try list.appendSlice(allocator, d.dimensions);
            if (d.initializer) |value| try list.append(allocator, value);
            if (d.bus) |bus| try list.append(allocator, bus);
        },
        .assignment => |a| try list.appendSlice(allocator, &.{ a.target, a.value }),
        .constraint => |c| try list.appendSlice(allocator, &.{ c.left, c.right }),
        .if_statement => |b| {
            try list.appendSlice(allocator, &.{ b.condition, b.yes });
            if (b.no) |no| try list.append(allocator, no);
        },
        .while_statement => |l| try list.appendSlice(allocator, &.{ l.condition, l.body }),
        .for_statement => |l| try list.appendSlice(allocator, &.{ l.initializer, l.condition, l.step, l.body }),
        .return_statement => |value| if (value) |v| try list.append(allocator, v),
        else => {},
    }
}

/// The definitions `type_check` reaches from main (check_types.rs keeps only those): every template,
/// function and bus a call, an anonymous component or a bus type in a reached body names.
pub const Reached = struct {
    functions: []const api.NodeId,
    templates: []const api.NodeId,

    pub fn of(arena: std.mem.Allocator, program: api.Program) error{OutOfMemory}!Reached {
        var definitions: std.StringHashMapUnmanaged(api.NodeId) = .empty;
        var main: ?api.NodeId = null;
        for (program.nodes, 0..) |node, position| {
            const id = api.NodeId.fromIndex(position) catch break;
            switch (node.data) {
                .template => |t| try definitions.put(arena, program.names[t.name.index()], id),
                .function => |f| try definitions.put(arena, program.names[f.name.index()], id),
                .bus_definition => |b| try definitions.put(arena, program.names[b.name.index()], id),
                .main => main = id,
                else => {},
            }
        }
        var seen: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty;
        var queue: std.ArrayList(api.NodeId) = .empty;
        var functions: std.ArrayList(api.NodeId) = .empty;
        var templates: std.ArrayList(api.NodeId) = .empty;
        if (main) |found| try queue.append(arena, program.nodes[found.index()].data.main.initializer);
        var walk: std.ArrayList(api.NodeId) = .empty;
        while (queue.pop()) |root| {
            walk.clearRetainingCapacity();
            try walk.append(arena, root);
            while (walk.pop()) |id| {
                const node = program.nodes[id.index()];
                const named: ?api.NameId = switch (node.data) {
                    .call => |c| if (program.nodes[c.callee.index()].data == .name) program.nodes[c.callee.index()].data.name else null,
                    .anonymous_component => |a| a.template,
                    .declaration => |d| if (d.bus) |bus| switch (program.nodes[bus.index()].data) {
                        .name => |name| name,
                        else => null,
                    } else null,
                    else => null,
                };
                if (named) |name| if (definitions.get(program.names[name.index()])) |definition| {
                    if (!(try seen.getOrPut(arena, definition)).found_existing) {
                        const body = switch (program.nodes[definition.index()].data) {
                            .template => |t| t.body,
                            .function => |f| f.body,
                            .bus_definition => |b| b.body,
                            else => unreachable,
                        };
                        switch (program.nodes[definition.index()].data) {
                            .template => try templates.append(arena, definition),
                            .function => try functions.append(arena, definition),
                            else => {},
                        }
                        try queue.append(arena, body);
                    }
                };
                try children(&walk, arena, node);
            }
        }
        return .{ .functions = functions.items, .templates = templates.items };
    }
};

/// `manage_functions` (compute_constants.rs) evaluates every array length of every reached function with no
/// variable in scope, after `handle_function_constants` replaced each read of a constant by its
/// initializer: a length still reading a variable then, such as a constant set from a loop counter
/// (`var n = i + 1; var t[n];`), panics (`execute.rs:978`). The first such length, if any.
pub fn dimensionPanic(allocator: std.mem.Allocator, program: api.Program, no_init: bool) error{OutOfMemory}!?api.Span {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reached = try Reached.of(arena, program);
    var walk: std.ArrayList(api.NodeId) = .empty;
    var lengths: std.ArrayList(api.NodeId) = .empty;
    const none: constants.Expansions = .empty;
    for (reached.functions) |function| {
        // Only the lengths reading a name need the expansion.
        lengths.clearRetainingCapacity();
        walk.clearRetainingCapacity();
        try walk.append(arena, program.nodes[function.index()].data.function.body);
        while (walk.pop()) |id| {
            const node = program.nodes[id.index()];
            if (node.data == .declaration) for (node.data.declaration.dimensions) |dimension| {
                if (readsVariable(program, &none, dimension, 0)) try lengths.append(arena, dimension);
            };
            switch (node.data) {
                .block, .initialization, .if_statement, .while_statement, .for_statement => try children(&walk, arena, node),
                else => {},
            }
        }
        if (lengths.items.len == 0) continue;
        var expansions: constants.Expansions = .empty;
        try constants.expandOptions(arena, program, function, no_init, &expansions);
        for (lengths.items) |dimension| if (readsVariable(program, &expansions, dimension, 0)) return program.nodes[dimension.index()].span;
    }
    return null;
}

/// Whether `id`, its constants expanded, reads a variable. An expansion deeper than any program nests
/// is taken as constant.
fn readsVariable(program: api.Program, expansions: *const constants.Expansions, id: api.NodeId, depth: usize) bool {
    if (depth > 256) return false;
    const node = program.nodes[id.index()];
    return switch (node.data) {
        .name => if (expansions.get(id)) |expansion| switch (expansion) {
            .zero => false,
            .node => |initializer| readsVariable(program, expansions, initializer, depth + 1),
        } else true,
        .index, .member => true,
        .unary => |u| readsVariable(program, expansions, u.operand, depth + 1),
        .binary => |b| readsVariable(program, expansions, b.left, depth + 1) or readsVariable(program, expansions, b.right, depth + 1),
        .conditional => |c| readsVariable(program, expansions, c.condition, depth + 1) or readsVariable(program, expansions, c.yes, depth + 1) or readsVariable(program, expansions, c.no, depth + 1),
        .parallel => |value| readsVariable(program, expansions, value, depth + 1),
        .call => |c| for (c.arguments) |argument| {
            if (readsVariable(program, expansions, argument, depth + 1)) break true;
        } else false,
        .array_literal => |items| for (items) |item| {
            if (readsVariable(program, expansions, item, depth + 1)) break true;
        } else false,
        else => false,
    };
}
