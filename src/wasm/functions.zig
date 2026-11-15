//! Function instances (`VCF`, compiler/src/hir/merger.rs): one per function name and argument shapes, named
//! `<name>_<index>` in creation order, with the result shape `infer_function_result` (type_inference.rs)
//! finds: the largest shape any `return` of the body yields, recursion through open calls ignored.
const std = @import("std");
const api = @import("api");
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

    /// `add_instance`: the instance of `name` for these argument shapes, created if new.
    pub fn instance(self: *Functions, arena: std.mem.Allocator, program: api.Program, node: api.NodeId, params: []const Param) Error!usize {
        const definition = program.nodes[node.index()].data.function;
        const name = program.names[definition.name.index()];
        for (self.list.items, 0..) |existing, index| {
            if (!std.mem.eql(u8, existing.name, name) or existing.params.len != params.len) continue;
            const same = for (existing.params, params) |a, b| {
                if (!std.mem.eql(usize, a.dims, b.dims)) break false;
            } else true;
            if (same) return index;
        }
        var inference: Inference = .{ .arena = arena, .program = program };
        try inference.open.append(arena, name);
        for (params) |p| try inference.scope.append(arena, p);
        const returns = (try inference.statement(definition.body)) orelse &.{};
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

/// A declaration dimension in a function: `execute_constant_expression` over literals only.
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
            return switch (b.op) {
                .add => l + r,
                .mul => l * r,
                .sub => if (l >= r) l - r else null,
                else => null,
            };
        },
        else => return null,
    }
}

pub const modulus: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

/// A number node's value, reduced modulo the prime as `build_number` does.
pub fn literal(program: api.Program, id: api.NodeId) error{Unsupported}!u256 {
    const n = program.nodes[id.index()];
    switch (n.data) {
        .literal => |l| return @as(u256, @intCast(std.mem.readInt(u256, &l.little_endian, .little) % modulus)),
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
                value = (value * base + d) % modulus;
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
                try self.open.append(self.arena, name);
                const mark = self.scope.items.len;
                try self.scope.appendSlice(self.arena, args.items);
                const inferred = try self.statement(definition.body);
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

/// What a read of a constant function variable becomes (`expand_variable`): its initializer, or the zero of
/// its zero initialization. `unsound`: circom's expansion may compute another value than the variable holds,
/// which execution (okcircom's elaboration runs the body as written) would not follow: the read resolves to
/// an outer constant past a shadowing variable, or the initializer reads a variable the rest of its scope
/// assigns or redeclares.
pub const Expansion = union(enum) { zero, node: api.NodeId, unsound };

pub const Expansions = std.AutoHashMapUnmanaged(api.NodeId, Expansion);

/// `handle_function_constants` (constants_handler.rs) on a function body: a scalar `var` initialized where it
/// is declared (to 0 without an initializer unless `--no_init`), never assigned again and initialized from
/// constants is constant, and every read of it without an access becomes its initializer. Keyed by read.
pub fn constants(arena: std.mem.Allocator, program: api.Program, root: api.NodeId, no_init: bool) Error!Expansions {
    const definition = program.nodes[root.index()].data.function;
    var pass: Constants = .{ .arena = arena, .program = program, .no_init = no_init };
    for (definition.parameters) |parameter| {
        try pass.flags.append(arena, .{ .name = program.names[parameter.index()], .constant = false });
        try pass.holder.append(arena, .{ .name = program.names[parameter.index()], .value = null });
    }
    try pass.inferBlock(program.nodes[definition.body.index()].data.block);
    try pass.expandStatement(definition.body);
    return pass.expansions;
}

const Declaration = @FieldType(@FieldType(api.Node, "data"), "declaration");

const Constants = struct {
    arena: std.mem.Allocator,
    program: api.Program,
    no_init: bool,
    /// `statement_constant_inference`'s environment, innermost last.
    flags: std.ArrayList(Flag) = .empty,
    /// Declarations by whether `apply_inference` found them constant.
    constant: std.AutoHashMapUnmanaged(api.NodeId, bool) = .empty,
    /// `expand_statement`'s `ExpressionHolder` (constant variables) with the other variables in scope, which
    /// hold no expansion, innermost last.
    holder: std.ArrayList(Held) = .empty,
    expansions: Expansions = .empty,

    const Flag = struct { name: []const u8, constant: bool };
    const Held = struct { name: []const u8, value: ?Expansion };

    fn node(self: *Constants, id: api.NodeId) api.Node {
        return self.program.nodes[id.index()];
    }

    fn text(self: *Constants, name: api.NameId) []const u8 {
        return self.program.names[name.index()];
    }

    fn findFlag(self: *Constants, name: []const u8) ?*Flag {
        var i = self.flags.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.flags.items[i].name, name)) return &self.flags.items[i];
        }
        return null;
    }

    /// A block's statements: a declaration and the declarations and assignments with its span that follow
    /// it are one declaration statement.
    fn units(self: *Constants, items: []const api.NodeId) Error![]const []const api.NodeId {
        var list: std.ArrayList([]const api.NodeId) = .empty;
        var start: usize = 0;
        while (start < items.len) {
            var end = start + 1;
            const first = self.node(items[start]);
            if (first.data == .declaration) while (end < items.len) : (end += 1) {
                const next = self.node(items[end]);
                if ((next.data != .declaration and next.data != .assignment) or !std.meta.eql(next.span, first.span)) break;
            };
            try list.append(self.arena, items[start..end]);
            start = end;
        }
        return list.items;
    }

    fn group(self: *Constants, id: api.NodeId) Error![]const api.NodeId {
        return switch (self.node(id).data) {
            .initialization => |items| items,
            .declaration => try self.arena.dupe(api.NodeId, &.{id}),
            else => &.{},
        };
    }

    fn targetName(self: *Constants, target: api.NodeId) ?[]const u8 {
        var current = target;
        while (true) switch (self.node(current).data) {
            .name => |name| return self.text(name),
            .index => |ix| current = ix.base,
            .member => |m| current = m.base,
            else => return null,
        };
    }

    fn declareGroup(self: *Constants, items: []const api.NodeId) Error!void {
        const tuple = for (items) |other| {
            const n = self.node(other);
            if (n.data == .assignment and self.node(n.data.assignment.target).data == .tuple) break true;
        } else false;
        for (items) |declared| {
            const n = self.node(declared);
            if (n.data != .declaration) continue;
            const d: Declaration = n.data.declaration;
            // Only a declaration its statement initializes (`initialized_signals`) can be constant.
            const initialized = d.initializer != null or !self.no_init;
            try self.flags.append(self.arena, .{ .name = self.text(d.name), .constant = d.dimensions.len == 0 and d.kind == .variable and !tuple and initialized });
        }
    }

    fn inferBlock(self: *Constants, items: []const api.NodeId) Error!void {
        const all = try self.units(items);
        const mark = self.flags.items.len;
        for (all) |unit| if (unit.len > 1) try self.declareGroup(unit) else try self.infer(unit[0]);
        for (all) |unit| try self.applyGroup(if (unit.len > 1) unit else try self.group(unit[0]));
        self.flags.shrinkRetainingCapacity(mark);
    }

    fn infer(self: *Constants, id: api.NodeId) Error!void {
        switch (self.node(id).data) {
            .if_statement => |branch| {
                try self.infer(branch.yes);
                if (branch.no) |no| try self.infer(no);
            },
            .assignment => |assignment| {
                const target = self.node(assignment.target);
                const targets: []const api.NodeId = if (target.data == .tuple) target.data.tuple else &.{assignment.target};
                for (targets) |t| {
                    const name = self.targetName(t) orelse continue;
                    if (self.findFlag(name)) |flag| flag.constant = false;
                }
            },
            .declaration, .initialization => try self.declareGroup(try self.group(id)),
            .while_statement => |loop| try self.infer(loop.body),
            .for_statement => |loop| {
                const mark = self.flags.items.len;
                try self.infer(loop.initializer);
                try self.inferBlock(&.{ loop.body, loop.step });
                try self.applyGroup(try self.group(loop.initializer));
                self.flags.shrinkRetainingCapacity(mark);
            },
            .block => |items| try self.inferBlock(items),
            else => {},
        }
    }

    /// `apply_inference` on a declaration statement once its block was inferred.
    fn applyGroup(self: *Constants, items: []const api.NodeId) Error!void {
        for (items) |member| switch (self.node(member).data) {
            .declaration => |d| if (d.initializer) |value| {
                const flag = self.findFlag(self.text(d.name)) orelse continue;
                flag.constant = flag.constant and self.constantValue(value);
            },
            .assignment => |assignment| {
                const flag = self.findFlag(self.targetName(assignment.target) orelse continue) orelse continue;
                flag.constant = flag.constant and self.constantValue(assignment.value);
            },
            else => {},
        };
        for (items) |member| {
            const n = self.node(member);
            if (n.data != .declaration) continue;
            const flag = self.findFlag(self.text(n.data.declaration.name)) orelse continue;
            try self.constant.put(self.arena, member, flag.constant);
        }
    }

    /// `has_constant_value`.
    fn constantValue(self: *Constants, id: api.NodeId) bool {
        return switch (self.node(id).data) {
            .number, .literal => true,
            .call => |call| for (call.arguments) |argument| {
                if (!self.constantValue(argument)) break false;
            } else true,
            .binary => |b| self.constantValue(b.left) and self.constantValue(b.right),
            .unary => |u| self.constantValue(u.operand),
            .parallel => |value| self.constantValue(value),
            .conditional => |c| self.constantValue(c.condition) and self.constantValue(c.yes) and self.constantValue(c.no),
            .name, .index, .member => if (self.findFlag(self.targetName(id) orelse return false)) |flag| flag.constant else false,
            else => false,
        };
    }

    fn expandStatement(self: *Constants, id: api.NodeId) Error!void {
        switch (self.node(id).data) {
            .if_statement => |branch| {
                try self.expand(branch.condition);
                try self.expandStatement(branch.yes);
                if (branch.no) |no| try self.expandStatement(no);
            },
            .while_statement => |loop| {
                try self.expand(loop.condition);
                try self.expandStatement(loop.body);
            },
            .for_statement => |loop| {
                // `Block[init, While(cond, Block[body, step])]`.
                const mark = self.holder.items.len;
                switch (self.node(loop.initializer).data) {
                    .declaration, .initialization => try self.expandGroup(try self.group(loop.initializer), &.{ loop.body, loop.step }),
                    else => try self.expandStatement(loop.initializer),
                }
                try self.expand(loop.condition);
                try self.expandStatement(loop.body);
                try self.expandStatement(loop.step);
                self.holder.shrinkRetainingCapacity(mark);
            },
            .return_statement => |value| if (value) |v| try self.expand(v),
            .declaration, .initialization => try self.expandGroup(try self.group(id), &.{}),
            .assignment => |assignment| {
                try self.expandTarget(assignment.target);
                try self.expand(assignment.value);
            },
            .constraint => |c| {
                try self.expand(c.left);
                try self.expand(c.right);
            },
            .log_statement => |args| for (args) |arg| try self.expand(arg),
            .assert_statement => |arg| try self.expand(arg),
            .block => |items| {
                const mark = self.holder.items.len;
                var position: usize = 0;
                for (try self.units(items)) |unit| {
                    position += unit.len;
                    const rest = items[position..];
                    switch (self.node(unit[0]).data) {
                        .declaration, .initialization => try self.expandGroup(if (unit.len > 1) unit else try self.group(unit[0]), rest),
                        else => try self.expandStatement(unit[0]),
                    }
                }
                self.holder.shrinkRetainingCapacity(mark);
            },
            else => {},
        }
    }

    /// `expand_initialization_block`: every statement expanded, then its variables join the holder, the
    /// constants with their expansions; `rest` is the remainder of their scope.
    fn expandGroup(self: *Constants, items: []const api.NodeId, rest: []const api.NodeId) Error!void {
        for (items) |member| switch (self.node(member).data) {
            .declaration => |d| {
                for (d.dimensions) |dim| try self.expand(dim);
                if (d.initializer) |value| try self.expand(value);
            },
            .assignment => |assignment| {
                try self.expandTarget(assignment.target);
                try self.expand(assignment.value);
            },
            else => {},
        };
        for (items) |member| {
            const n = self.node(member);
            if (n.data != .declaration) continue;
            const d: Declaration = n.data.declaration;
            const value: ?Expansion = if (!(self.constant.get(member) orelse false)) null else if (d.initializer) |initializer| blk: {
                var names: std.ArrayList([]const u8) = .empty;
                try self.reads(initializer, &names);
                for (rest) |later| if (self.touches(later, names.items)) break :blk .unsound;
                break :blk .{ .node = initializer };
            } else .zero;
            try self.holder.append(self.arena, .{ .name = self.text(d.name), .value = value });
        }
    }

    /// The variables an expression reads.
    fn reads(self: *Constants, id: api.NodeId, names: *std.ArrayList([]const u8)) Error!void {
        switch (self.node(id).data) {
            .name => |name| try names.append(self.arena, self.text(name)),
            .index => |ix| {
                try self.reads(ix.base, names);
                try self.reads(ix.index, names);
            },
            .member => |m| try self.reads(m.base, names),
            .call => |call| for (call.arguments) |argument| try self.reads(argument, names),
            .binary => |b| {
                try self.reads(b.left, names);
                try self.reads(b.right, names);
            },
            .unary => |u| try self.reads(u.operand, names),
            .parallel => |value| try self.reads(value, names),
            .conditional => |c| {
                try self.reads(c.condition, names);
                try self.reads(c.yes, names);
                try self.reads(c.no, names);
            },
            .array_literal => |items| for (items) |item| try self.reads(item, names),
            else => {},
        }
    }

    /// Whether a statement assigns or declares one of `names`.
    fn touches(self: *Constants, id: api.NodeId, names: []const []const u8) bool {
        const listed = struct {
            fn has(list: []const []const u8, name: []const u8) bool {
                for (list) |item| if (std.mem.eql(u8, item, name)) return true;
                return false;
            }
        }.has;
        return switch (self.node(id).data) {
            .assignment => |assignment| blk: {
                const target = self.node(assignment.target);
                const targets: []const api.NodeId = if (target.data == .tuple) target.data.tuple else &.{assignment.target};
                for (targets) |t| if (listed(names, self.targetName(t) orelse continue)) break :blk true;
                break :blk false;
            },
            .declaration => |d| listed(names, self.text(d.name)),
            .block, .initialization => |items| for (items) |item| {
                if (self.touches(item, names)) break true;
            } else false,
            .if_statement => |branch| self.touches(branch.yes, names) or (if (branch.no) |no| self.touches(no, names) else false),
            .while_statement => |loop| self.touches(loop.body, names),
            .for_statement => |loop| self.touches(loop.initializer, names) or self.touches(loop.body, names) or self.touches(loop.step, names),
            else => false,
        };
    }

    /// The indexes of an access.
    fn expandTarget(self: *Constants, id: api.NodeId) Error!void {
        switch (self.node(id).data) {
            .index => |ix| {
                try self.expandTarget(ix.base);
                try self.expand(ix.index);
            },
            .member => |m| try self.expandTarget(m.base),
            .tuple => |items| for (items) |item| try self.expandTarget(item),
            else => {},
        }
    }

    fn expand(self: *Constants, id: api.NodeId) Error!void {
        switch (self.node(id).data) {
            .name => |name| {
                const wanted = self.text(name);
                var shadowed = false;
                var i = self.holder.items.len;
                while (i > 0) {
                    i -= 1;
                    if (!std.mem.eql(u8, self.holder.items[i].name, wanted)) continue;
                    // The holder has constants only: a read past a variable that is not one finds an outer one.
                    const value = self.holder.items[i].value orelse {
                        shadowed = true;
                        continue;
                    };
                    try self.expansions.put(self.arena, id, if (shadowed) .unsound else value);
                    return;
                }
            },
            .index, .member => try self.expandTarget(id),
            .call => |call| for (call.arguments) |argument| try self.expand(argument),
            .binary => |b| {
                try self.expand(b.left);
                try self.expand(b.right);
            },
            .unary => |u| try self.expand(u.operand),
            .parallel => |value| try self.expand(value),
            .conditional => |c| {
                try self.expand(c.condition);
                try self.expand(c.yes);
                try self.expand(c.no);
            },
            .array_literal => |items| for (items) |item| try self.expand(item),
            else => {},
        }
    }
};
