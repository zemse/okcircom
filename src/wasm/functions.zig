//! Function instances (`VCF`, compiler/src/hir/merger.rs): one per function name and argument shapes, named
//! `<name>_<index>` in creation order, with the result shape `infer_function_result` (type_inference.rs)
//! finds: the largest shape any `return` of the body yields, recursion through open calls ignored.
const std = @import("std");
const api = @import("api");
const field = @import("field");
const constants = @import("functions").constants;
const ir = @import("ir.zig");

pub const Error = error{ OutOfMemory, Unsupported };

pub const Param = struct { name: []const u8, dims: []const usize };

pub const Instance = struct {
    name: []const u8,
    header: []const u8,
    node: api.NodeId,
    params: []const Param,
    returns: []const usize,
    code: []*ir.Inst = &.{},
    var_stack_depth: usize = 0,
    expression_depth: usize = 0,
};

pub const Functions = struct {
    list: std.ArrayList(Instance) = .empty,
    /// Per function definition, its program and body with the constant reads expanded
    /// (`Translator.runFunction`), shared by the definition's instances.
    expanded: std.AutoHashMapUnmanaged(api.NodeId, Expanded) = .empty,

    pub const Expanded = struct { nodes: []const api.Node, body: api.NodeId };

    /// `handle_function_constants`: every read of a constant variable becomes a copy of its initializer,
    /// a node of its own, so `sugar_cleaner` extracts a call, a switch or an array at each read.
    /// The expansion depends only on the definition, so its instances share one copy of the program.
    /// Unsupported where an expansion does not end.
    pub fn expand(self: *Functions, arena: std.mem.Allocator, program: api.Program, node: api.NodeId, no_init: bool) Error!Expanded {
        if (self.expanded.get(node)) |known| return known;
        var expansions: constants.Expansions = .empty;
        try constants.expandOptions(arena, program, node, no_init, &expansions);
        var result: Expanded = .{ .nodes = program.nodes, .body = program.nodes[node.index()].data.function.body };
        if (expansions.count() > 0) {
            var expander: Expander = .{ .arena = arena, .expansions = &expansions };
            try expander.nodes.appendSlice(arena, program.nodes);
            result.body = try expander.copy(result.body);
            result.nodes = expander.nodes.items;
        }
        try self.expanded.put(arena, node, result);
        return result;
    }

    /// `add_instance`: the instance of `name` for these argument shapes, created if new. Its result shape
    /// reads the expanded body, whose dimensions `handle_function_constants` folded.
    pub fn instance(self: *Functions, arena: std.mem.Allocator, program: api.Program, node: api.NodeId, params: []const Param, no_init: bool) Error!usize {
        const definition = program.nodes[node.index()].data.function;
        const name = program.names[definition.name.index()];
        for (self.list.items, 0..) |existing, index| {
            if (!std.mem.eql(u8, existing.name, name) or existing.params.len != params.len) continue;
            const same = for (existing.params, params) |a, b| {
                if (!std.mem.eql(usize, a.dims, b.dims)) break false;
            } else true;
            if (same) return index;
        }
        const expanded = try self.expand(arena, program, node, no_init);
        var inference: Inference = .{ .arena = arena, .program = program, .functions = self, .no_init = no_init };
        inference.program.nodes = expanded.nodes;
        try inference.open.append(arena, name);
        for (params) |p| try inference.scope.append(arena, p);
        const returns = (try inference.statement(expanded.body)) orelse &.{};
        const index = self.list.items.len;
        try self.list.append(arena, .{
            // The program's names end with elaboration; instances outlive it.
            .name = try arena.dupe(u8, name),
            .header = try std.fmt.allocPrint(arena, "{s}_{d}", .{ name, index }),
            .node = node,
            .params = try dupeParams(arena, params),
            .returns = returns,
        });
        return index;
    }
};

fn dupeParams(arena: std.mem.Allocator, params: []const Param) Error![]const Param {
    const out = try arena.alloc(Param, params.len);
    for (out, params) |*slot, p| slot.* = .{ .name = try arena.dupe(u8, p.name), .dims = try arena.dupe(usize, p.dims) };
    return out;
}

/// The function root named `name`, if any.
pub fn find(program: api.Program, name: []const u8) ?api.NodeId {
    for (program.roots) |root| {
        const n = program.nodes[root.index()];
        if (n.data == .function and std.mem.eql(u8, program.names[n.data.function.name.index()], name)) return root;
    }
    return null;
}

/// A declaration dimension in a function: `execute_constant_expression` of the expanded dimension, which
/// holds no variable once `handle_function_constants` checked it; null for a call, which the reference
/// would execute, and for a value that is no `usize`.
pub fn constantDimension(program: api.Program, id: api.NodeId) ?usize {
    const value = constant(program, id) orelse return null;
    return std.math.cast(usize, value);
}

fn constant(program: api.Program, id: api.NodeId) ?u256 {
    const n = program.nodes[id.index()];
    switch (n.data) {
        .number, .literal => return literal(program, id) catch null,
        .binary => |b| {
            const l = constant(program, b.left) orelse return null;
            const r = constant(program, b.right) orelse return null;
            const value = field.binary(b.op, element(l), element(r)) catch return null;
            return std.mem.readInt(u256, &value.little_endian, .little);
        },
        .unary => |u| {
            const operand = constant(program, u.operand) orelse return null;
            const value = field.unary(u.op, element(operand)) catch return null;
            return std.mem.readInt(u256, &value.little_endian, .little);
        },
        .conditional => |choice| {
            const condition = constant(program, choice.condition) orelse return null;
            return constant(program, if (condition != 0) choice.yes else choice.no);
        },
        else => return null,
    }
}

fn element(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

/// A number node's value, reduced modulo the prime as `build_number` does.
pub fn literal(program: api.Program, id: api.NodeId) error{Unsupported}!u256 {
    const n = program.nodes[id.index()];
    switch (n.data) {
        .literal => |l| return @as(u256, @intCast(std.mem.readInt(u256, &l.little_endian, .little) % api.modulus())),
        .number => |spelling| {
            const source = for (program.sources) |s| {
                if (s.id == spelling.source) break s;
            } else return error.Unsupported;
            const bytes = spelling.bytes(source) catch return error.Unsupported;
            const hex = std.mem.startsWith(u8, bytes, "0x") or std.mem.startsWith(u8, bytes, "0X");
            const digits = if (hex) bytes[2..] else bytes;
            const base: u8 = if (hex) 16 else 10;
            var value: u512 = 0;
            for (digits) |c| {
                const d = std.fmt.charToDigit(c, base) catch return error.Unsupported;
                value = (value * base + d) % api.modulus();
            }
            return @intCast(value);
        },
        else => return error.Unsupported,
    }
}

/// `infer_type_stmt` and `infer_type_expresion`.
const Inference = struct {
    arena: std.mem.Allocator,
    program: api.Program,
    functions: *Functions,
    no_init: bool,
    scope: std.ArrayList(Param) = .empty,
    open: std.ArrayList([]const u8) = .empty,

    fn node(self: *Inference, id: api.NodeId) api.Node {
        return self.program.nodes[id.index()];
    }

    fn lookup(self: *Inference, name: []const u8) ?[]const usize {
        var i = self.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.scope.items[i].name, name)) return self.scope.items[i].dims;
        }
        return null;
    }

    fn larger(a: ?[]const usize, b: ?[]const usize) ?[]const usize {
        const x = a orelse return b;
        const y = b orelse return a;
        return if (std.mem.order(usize, x, y) == .lt) y else x;
    }

    fn statement(self: *Inference, id: api.NodeId) Error!?[]const usize {
        const n = self.node(id);
        switch (n.data) {
            .return_statement => |value| return self.expression(value orelse return error.Unsupported),
            .block => |items| {
                const mark = self.scope.items.len;
                defer self.scope.shrinkRetainingCapacity(mark);
                var returns: ?[]const usize = null;
                for (items) |item| returns = larger(try self.statement(item), returns);
                return returns;
            },
            .initialization => |items| {
                for (items) |item| _ = try self.statement(item);
                return null;
            },
            .declaration => |d| {
                var dims: std.ArrayList(usize) = .empty;
                for (d.dimensions) |dim| try dims.append(self.arena, constantDimension(self.program, dim) orelse return error.Unsupported);
                try self.scope.append(self.arena, .{ .name = self.program.names[d.name.index()], .dims = dims.items });
                return null;
            },
            .if_statement => |branch| {
                const yes = try self.statement(branch.yes);
                const no = if (branch.no) |no| try self.statement(no) else null;
                return larger(no, yes);
            },
            .while_statement => |loop| return self.statement(loop.body),
            .for_statement => |loop| {
                const mark = self.scope.items.len;
                defer self.scope.shrinkRetainingCapacity(mark);
                _ = try self.statement(loop.initializer);
                return self.statement(loop.body);
            },
            else => return null,
        }
    }

    fn expression(self: *Inference, id: api.NodeId) Error!?[]const usize {
        const n = self.node(id);
        switch (n.data) {
            .call => |c| {
                const callee = self.node(c.callee);
                if (callee.data != .name) return error.Unsupported;
                const name = self.program.names[callee.data.name.index()];
                for (self.open.items) |o| if (std.mem.eql(u8, o, name)) return null;
                const root = find(self.program, name) orelse return error.Unsupported;
                const definition = self.node(root).data.function;
                var args: std.ArrayList(Param) = .empty;
                for (c.arguments, 0..) |arg, k| {
                    const dims = (try self.expression(arg)) orelse return null;
                    try args.append(self.arena, .{ .name = self.program.names[definition.parameters[k].index()], .dims = dims });
                }
                const expanded = try self.functions.expand(self.arena, self.program, root, self.no_init);
                const nodes = self.program.nodes;
                self.program.nodes = expanded.nodes;
                defer self.program.nodes = nodes;
                try self.open.append(self.arena, name);
                const mark = self.scope.items.len;
                try self.scope.appendSlice(self.arena, args.items);
                const inferred = try self.statement(expanded.body);
                self.scope.shrinkRetainingCapacity(mark);
                _ = self.open.pop();
                return inferred;
            },
            .name, .index => {
                var current = id;
                var count: usize = 0;
                while (self.node(current).data == .index) : (count += 1) current = self.node(current).data.index.base;
                const base = self.node(current);
                if (base.data != .name) return error.Unsupported;
                const dims = self.lookup(self.program.names[base.data.name.index()]) orelse return error.Unsupported;
                if (count > dims.len) return error.Unsupported;
                return dims[count..];
            },
            .array_literal => |values| {
                // `infer_type_array`: the length, then the elements' largest extent per dimension.
                const first = (try self.expression(values[0])) orelse return null;
                const inner = try self.arena.dupe(usize, first);
                for (values[1..]) |value| {
                    const shape = (try self.expression(value)) orelse return null;
                    for (inner, 0..) |*d, k| {
                        if (k >= shape.len) return error.Unsupported;
                        d.* = @max(d.*, shape[k]);
                    }
                }
                return try std.mem.concat(self.arena, usize, &.{ &.{values.len}, inner });
            },
            .conditional => |choice| return self.expression(choice.yes),
            .member => return error.Unsupported,
            else => return &.{},
        }
    }
};

const Data = @FieldType(api.Node, "data");

/// Copies a body with each expanded read replaced by a fresh copy of its expansion.
const Expander = struct {
    arena: std.mem.Allocator,
    expansions: *const constants.Expansions,
    nodes: std.ArrayList(api.Node) = .empty,
    depth: usize = 0,

    fn copy(self: *Expander, id: api.NodeId) error{ OutOfMemory, Unsupported }!api.NodeId {
        if (self.depth >= 1024) return error.Unsupported;
        self.depth += 1;
        defer self.depth -= 1;
        const original = self.nodes.items[id.index()];
        const data: Data = if (self.expansions.get(id)) |expansion| switch (expansion) {
            .zero => .{ .literal = .{ .little_endian = @splat(0) } },
            .node => |target| return self.copy(target),
        } else try self.value(Data, original.data);
        const new = api.NodeId.fromIndex(self.nodes.items.len) catch return error.Unsupported;
        try self.nodes.append(self.arena, .{ .span = original.span, .data = data });
        return new;
    }

    fn value(self: *Expander, comptime T: type, v: T) error{ OutOfMemory, Unsupported }!T {
        if (T == api.NodeId) return self.copy(v);
        switch (@typeInfo(T)) {
            .@"union" => switch (v) {
                inline else => |payload, tag| return @unionInit(T, @tagName(tag), try self.value(@TypeOf(payload), payload)),
            },
            .@"struct" => |info| {
                var out = v;
                inline for (info.field_names, info.field_types) |name, Inner| @field(out, name) = try self.value(Inner, @field(v, name));
                return out;
            },
            .optional => |optional| return if (v) |inner| try self.value(optional.child, inner) else null,
            .pointer => |pointer| {
                if (pointer.size != .slice or pointer.child == u8) return v;
                const out = try self.arena.alloc(pointer.child, v.len);
                for (out, v) |*slot, item| slot.* = try self.value(pointer.child, item);
                return out;
            },
            else => return v,
        }
    }
};
