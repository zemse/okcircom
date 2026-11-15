//! B42 custom templates: the parser's `pragma custom_templates` include-chain check (parser/src/lib.rs,
//! include_logic.rs `IncludesGraph`) and the checks of `custom_gate_analysis.rs` over a custom template body.
const std = @import("std");
const api = @import("api");
const source = @import("source");
const analysis = @import("analysis.zig");

const Analyzer = analysis.Analyzer;

/// Whether source `index` has `pragma custom_templates` (a root `pragma` holding that token).
fn hasPragma(self: *Analyzer, index: usize) api.Failure!bool {
    for (self.program.roots) |id| {
        const node = try self.get(id);
        if (node.data != .pragma or node.span.source.index() != index) continue;
        const text = node.data.pragma.bytes(self.program.sources[index]) catch return self.malformed(node.span, "pragma span outside its source");
        if (std.mem.eql(u8, text, "custom_templates")) return true;
    }
    return false;
}

/// The sources source `index` includes, in include order: the resolver's, or for sources it did not resolve
/// (library callers) the source whose path is the include joined to the includer's directory, or ends with it.
fn includes(self: *Analyzer, index: usize) api.Failure![]const api.SourceId {
    const sources = self.program.sources;
    if (sources[index].includes) |ids| return ids;
    var found: std.ArrayList(api.SourceId) = .empty;
    for (self.program.roots) |id| {
        const node = try self.get(id);
        if (node.data != .include or node.span.source.index() != index) continue;
        const literal = node.data.include;
        const bytes = sources[index].bytes;
        const name = source.lexical.stringValue(self.scratch, bytes, literal.start) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.malformed(node.span, "include literal outside its source"),
        };
        const joined = try source.include.join(self.scratch, source.include.parent(sources[index].path), name);
        for (sources, 0..) |candidate, at| {
            const tail = candidate.path.len > name.len and std.mem.endsWith(u8, candidate.path, name) and candidate.path[candidate.path.len - name.len - 1] == '/';
            if (std.mem.eql(u8, candidate.path, joined) or tail) {
                try found.append(self.scratch, try api.SourceId.fromIndex(at));
                break;
            }
        }
    }
    return found.items;
}

/// `PathBuf::display` of the last path component, as `IncludesGraph::display_path` names each file.
fn baseName(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
}

const Graph = struct {
    pragma: []const bool,
    /// Per source, the sources including it, one entry per include in parse order (`adjacency`).
    includers: []const []const u32,
};

/// `get_problematic_paths`: from every source declaring a custom template, each include chain up to a file
/// without the pragma, depth first, an include edge at most once per chain. Reported as one CG04 each, in
/// that order, after the main component checks; a no-op without custom templates.
pub fn pragmaChains(self: *Analyzer) api.Failure!void {
    const sources = self.program.sources;
    const declares = try self.scratch.alloc(bool, sources.len);
    @memset(declares, false);
    var any = false;
    for (self.program.roots) |id| {
        const node = try self.get(id);
        if (node.data != .template or !node.data.template.custom) continue;
        if (node.span.source.index() >= sources.len) return self.malformed(node.span, "template outside the sources");
        declares[node.span.source.index()] = true;
        any = true;
    }
    if (!any) return;
    const pragma = try self.scratch.alloc(bool, sources.len);
    for (pragma, 0..) |*slot, index| slot.* = try hasPragma(self, index);
    const lists = try self.scratch.alloc(std.ArrayList(u32), sources.len);
    for (lists) |*list| list.* = .empty;
    for (0..sources.len) |index| {
        for (try includes(self, index)) |target| {
            if (target.index() >= sources.len) return self.malformed(null, "include outside the sources");
            try lists[target.index()].append(self.scratch, @intCast(index));
        }
    }
    const includers = try self.scratch.alloc([]const u32, sources.len);
    for (includers, lists) |*slot, list| slot.* = list.items;
    const graph: Graph = .{ .pragma = pragma, .includers = includers };
    self.collecting = true;
    var chain: std.ArrayList(u32) = .empty;
    var edges: std.ArrayList([2]u32) = .empty;
    for (declares, 0..) |declared, index| {
        if (declared) try traverse(self, graph, @intCast(index), &chain, &edges);
    }
    try self.checkpoint();
}

fn traverse(self: *Analyzer, graph: Graph, from: u32, chain: *std.ArrayList(u32), edges: *std.ArrayList([2]u32)) api.Failure!void {
    try chain.append(self.scratch, from);
    defer _ = chain.pop();
    if (!graph.pragma[from]) try report(self, chain.items);
    for (graph.includers[from]) |to| {
        const edge: [2]u32 = .{ from, to };
        const seen = for (edges.items) |prior| {
            if (std.mem.eql(u32, &prior, &edge)) break true;
        } else false;
        if (seen) continue;
        try edges.append(self.scratch, edge);
        defer _ = edges.pop();
        try traverse(self, graph, to, chain, edges);
    }
}

fn report(self: *Analyzer, chain: []const u32) api.Failure!void {
    const sources = self.program.sources;
    var text: std.ArrayList(u8) = .empty;
    for (chain, 0..) |index, position| {
        if (position > 0) try text.appendSlice(self.scratch, " -> ");
        try text.appendSlice(self.scratch, baseName(sources[index].path));
    }
    const last = sources[chain[chain.len - 1]].path;
    const message = self.reportPrint("Missing custom templates pragma in file {s} because of the following chain of includes {s}", .{ last, text.items });
    try self.note(.custom_gates_pragma, null, "CG04: missing custom templates pragma", .{ .title = message });
}

/// `check_types.rs` template-level: `extern_c` only on a custom template (BU01 at the parameter list).
pub fn externCheck(self: *Analyzer, definition: analysis.Template) api.Failure!void {
    const node = try self.get(definition.node);
    const template = node.data.template;
    if (!template.extern_c or template.custom) return;
    try self.note(.extern_c_outside_custom, template.parameter_span orelse node.span, "BU01: extern_c outside a custom template", .{});
}

/// `custom_gate_analysis` of a reached custom template: a CG01 warning per intermediate signal or bus, CG02
/// per `<==`, `==>` and `===`, CG03 per component, in statement order. Errors collect; warnings go to the
/// report and count only when the analysis passes.
pub fn analyse(self: *Analyzer, definition: analysis.Template) api.Failure!void {
    const node = try self.get(definition.node);
    if (!node.data.template.custom) return;
    const full = self.program.names[definition.name.index()];
    // A lowering's copy (`T$main`) is checked as its original when that is not reached itself.
    const name = if (std.mem.indexOfScalar(u8, full, '$')) |dollar| blk: {
        for (self.templates.items, 0..) |other, index| {
            if (self.reached[index] and std.mem.eql(u8, self.program.names[other.name.index()], full[0..dollar])) return;
        }
        break :blk full[0..dollar];
    } else full;
    for (definition.body) |item| try statement(self, name, item);
}

fn statement(self: *Analyzer, template: []const u8, id: api.NodeId) api.Failure!void {
    const node = try self.get(id);
    try self.enter(node.span);
    defer self.leave();
    switch (node.data) {
        .block, .initialization => |items| for (items) |item| try statement(self, template, item),
        .if_statement => |branch| {
            try statement(self, template, branch.yes);
            if (branch.no) |no| try statement(self, template, no);
        },
        .while_statement => |loop| try statement(self, template, loop.body),
        .for_statement => |loop| {
            try statement(self, template, loop.initializer);
            try statement(self, template, loop.body);
        },
        .declaration => |declaration| switch (declaration.kind) {
            .signal_internal => try warn(self, template, declaration, node.span),
            .component => try self.note(.custom_gate_subcomponent, node.span, "CG03: component inside a custom template", .{
                .label = self.reportPrint("Component {s} declared in custom template {s}", .{ self.program.names[declaration.name.index()], template }),
            }),
            else => {},
        },
        .assignment => |assignment| switch (assignment.kind) {
            .constrain_left, .constrain_right => try self.note(.custom_gate_constraint, node.span, "CG02: constraint inside a custom template", .{}),
            else => {},
        },
        .constraint => try self.note(.custom_gate_constraint, node.span, "CG02: constraint inside a custom template", .{}),
        else => {},
    }
}

fn warn(self: *Analyzer, template: []const u8, declaration: @FieldType(@FieldType(api.Node, "data"), "declaration"), span: api.Span) api.Failure!void {
    const out = self.report orelse return;
    const arena = out.arena orelse return;
    const what = if (declaration.bus != null) "bus" else "signal";
    const labels = try arena.alloc(api.Reference.Label, 1);
    labels[0] = .{ .span = span, .message = try std.fmt.allocPrint(arena, "Intermediate {s} {s} declared in custom template {s}", .{ what, self.program.names[declaration.name.index()], template }) };
    try out.warnings.append(arena, .{ .severity = .warning, .code = "CG01", .message = try std.fmt.allocPrint(arena, "Intermediate {s} inside custom template", .{what}), .labels = labels });
}
