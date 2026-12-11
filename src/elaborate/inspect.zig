//! B41: `--inspect`'s signal analysis, dag/src/constraint_correctness_analysis.rs at the pinned revision. For the
//! first node of each template instantiation (name and parameters) that is not a custom template's, in DAG
//! order, every signal the node can reach (its own and its subcomponents'
//! inputs and outputs) that no cleaned constraint and no `_ <==` uses gets a CA01 (own) or CA02 (subcomponent)
//! warning, one per signal or per array. The reference walks a `HashMap` to emit a node's warnings, so their
//! order varies between its runs when a template has several; here they follow the sorted signal names.
const std = @import("std");
const api = @import("api");
const execute = @import("execute.zig");

const Node = execute.Node;

/// Appends the analysis' warnings for `nodes` to `warnings`, allocated in `arena`.
pub fn analyse(arena: std.mem.Allocator, nodes: []const Node, warnings: *std.ArrayList(api.Reference)) error{OutOfMemory}!void {
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    for (nodes) |node| {
        // `analyse` skips custom templates' nodes (B42).
        if (node.custom != null) continue;
        // `instantiation_name`: the template with its argument values, each a `MemorySlice`'s `Display`.
        var name: std.ArrayList(u8) = .empty;
        try name.print(arena, "{s}(", .{node.name});
        var first = true;
        for (node.arguments) |cells| {
            if (!first) try name.append(arena, ',');
            first = false;
            if (cells.len == 1) {
                try name.print(arena, "{d}", .{cells[0]});
                continue;
            }
            try name.append(arena, '[');
            for (cells, 0..) |cell, at| try name.print(arena, "{s}{d}", .{ if (at > 0) "," else "", cell });
            try name.append(arena, ']');
        }
        // A key in no known form, as it is.
        if (node.arguments.len == 0) for (node.params[0 .. std.mem.indexOfScalar(u256, node.params, std.math.maxInt(u256)) orelse node.params.len]) |param| {
            try name.print(arena, "{s}{d}", .{ if (first) "" else ",", param });
            first = false;
        };
        // The input tag values, `null` for a tag without one. The reference walks a `HashMap` of the inputs, so
        // the order of several tagged inputs varies between its runs; here it is their declaration order.
        for (node.tags) |tag| {
            if (!first) try name.append(arena, ',');
            first = false;
            if (tag) |value| try name.print(arena, "{d}", .{value}) else try name.appendSlice(arena, "null");
        }
        try name.append(arena, ')');
        if ((try visited.getOrPut(arena, name.items)).found_existing) continue;
        try visitNode(arena, nodes, node, name.items, warnings);
    }
}

const Stat = struct { name: []const u8, local: bool, count: u32 };

fn visitNode(arena: std.mem.Allocator, nodes: []const Node, node: Node, template: []const u8, warnings: *std.ArrayList(api.Reference)) error{OutOfMemory}!void {
    // Reachable node-local IDs: own locals at 1.., each child's inputs and outputs at its `in_number`.
    var stats: std.ArrayList(Stat) = .empty;
    var index: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (node.locals, 1..) |local, id| {
        try index.put(arena, @intCast(id), @intCast(stats.items.len));
        try stats.append(arena, .{ .name = local.name, .local = true, .count = 0 });
    }
    for (node.edges) |edge| {
        const child = nodes[edge.child];
        for (child.locals[0 .. child.outputs + child.inputs], 1..) |local, id| {
            try index.put(arena, edge.in_number + @as(u32, @intCast(id)), @intCast(stats.items.len));
            try stats.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ edge.label, local.name }), .local = false, .count = 0 });
        }
    }
    for (node.rows) |row| {
        for ([_]@TypeOf(row.a){ row.a, row.b, row.c }) |map| for (map.keys()) |signal| {
            if (index.get(@intCast(signal.index()))) |at| stats.items[at].count += 1;
        };
    }
    for (node.underscored) |signal| if (index.get(signal)) |at| {
        stats.items[at].count += 1;
    };
    std.mem.sort(Stat, stats.items, {}, struct {
        fn less(_: void, a: Stat, b: Stat) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    // `analysis_interpretation`: unused signals grouped by name without the last array index.
    var groups: std.ArrayList(struct { base: []const u8, local: bool, examples: std.ArrayList([]const u8) }) = .empty;
    for (stats.items) |stat| {
        if (stat.count != 0) continue;
        const base = baseName(stat.name);
        const group = for (groups.items) |*group| {
            if (std.mem.eql(u8, group.base, base)) break group;
        } else blk: {
            try groups.append(arena, .{ .base = base, .local = stat.local, .examples = .empty });
            break :blk &groups.items[groups.items.len - 1];
        };
        try group.examples.append(arena, stat.name);
    }
    for (groups.items) |group| {
        const examples = group.examples.items;
        const what = if (group.local) "local signals" else "subcomponent input/output signals";
        const message = if (examples.len == 1)
            try std.fmt.allocPrint(arena, "In template \"{s}\": {s} {s} does not appear in any constraint{s}", .{
                template,
                if (group.local) "Local signal" else "Subcomponent input/output signal",
                examples[0],
                if (group.local) "" else " of the father component",
            })
        else
            try std.fmt.allocPrint(arena, "In template \"{s}\": Array of {s} {s} contains a total of {d} signals that do not appear in any constraint{s}", .{
                template,
                what,
                group.base,
                examples.len,
                if (group.local) "" else " of the father component",
            });
        var notes: []const []const u8 = &.{};
        if (examples.len > 1) {
            const note = try arena.alloc([]const u8, 1);
            note[0] = try std.fmt.allocPrint(arena, "For example: {s}, {s}.", .{ examples[0], examples[1] });
            notes = note;
        }
        try warnings.append(arena, .{ .severity = .warning, .code = if (group.local) "CA01" else "CA02", .message = message, .notes = notes });
    }
}

/// The warnings before the analysis' own, which `analyse` appends last: what circom prints before `export`,
/// where it panics on the constructs okcircom refuses after `template instances`.
pub fn beforeAnalysis(warnings: []const api.Reference) []const api.Reference {
    for (warnings, 0..) |warning, at| {
        if (std.mem.eql(u8, warning.code, "CA01") or std.mem.eql(u8, warning.code, "CA02")) return warnings[0..at];
    }
    return warnings;
}

/// `split_signal_name_index`: the components of a dotted name, the last without its array indexes.
fn baseName(name: []const u8) []const u8 {
    const dot = if (std.mem.lastIndexOfScalar(u8, name, '.')) |at| at + 1 else 0;
    const bracket = std.mem.indexOfScalarPos(u8, name, dot, '[') orelse name.len;
    return name[0..bracket];
}

test "base names drop the last component's indexes" {
    try std.testing.expectEqualStrings("c[1].a", baseName("c[1].a[0][2]"));
    try std.testing.expectEqualStrings("x", baseName("x[3]"));
    try std.testing.expectEqualStrings("y", baseName("y"));
}

test "the warnings before the analysis drop CA01 and CA02" {
    const warnings = [_]api.Reference{
        .{ .severity = .warning, .code = "T3002", .message = "" },
        .{ .severity = .warning, .code = "CA01", .message = "" },
        .{ .severity = .warning, .code = "CA02", .message = "" },
    };
    try std.testing.expectEqual(@as(usize, 1), beforeAnalysis(&warnings).len);
    try std.testing.expectEqual(@as(usize, 1), beforeAnalysis(warnings[0..1]).len);
}
