//! `handle_function_constants` (type_analysis/src/decorators/constants_handler.rs) as the reference runs it:
//! a scalar `var` initialized where it is declared (to 0 without an initializer), never assigned again and
//! initialized from constants is constant, and every read of it without an access becomes its expanded
//! initializer. The reference executes the expanded body, so its values follow the expansion even where it
//! differs from what the variable holds:
//! - the holder keeps constants only, so a read past a shadowing variable that is not constant finds an
//!   outer constant of that name (`expand_variable`);
//! - an initializer is evaluated where the read is, after its variables may have changed;
//! - `apply_inference` reads the flags once the whole block was inferred, so an initializer reading a name
//!   the rest of the block redeclares takes that declaration's flag;
//! - a declaration that is not a statement of a block (`if (c) var k = x;`) keeps the parser's
//!   `is_constant: true` and joins the enclosing holder block.
const std = @import("std");
const api = @import("api");

/// What a read becomes: the zero of a zero initialization, or the initializer node evaluated at the read.
pub const Expansion = union(enum) { zero, node: api.NodeId };

pub const Expansions = std.AutoHashMapUnmanaged(api.NodeId, Expansion);

/// Adds the expansions of the reads of function `root` to `into`, keyed by read.
pub fn expand(allocator: std.mem.Allocator, program: api.Program, root: api.NodeId, into: *Expansions) error{OutOfMemory}!void {
    return expandOptions(allocator, program, root, false, into);
}

/// `expand`; under `--no_init` a declaration without an initializer is not initialized, so never constant.
pub fn expandOptions(allocator: std.mem.Allocator, program: api.Program, root: api.NodeId, no_init: bool, into: *Expansions) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const definition = program.nodes[root.index()].data.function;
    var pass: Pass = .{ .arena = arena_state.allocator(), .allocator = allocator, .program = program, .no_init = no_init, .expansions = into };
    for (definition.parameters) |parameter| try pass.flags.append(pass.arena, .{ .name = program.names[parameter.index()], .constant = false });
    const body = program.nodes[definition.body.index()];
    if (body.data != .block) return;
    try pass.inferBlock(body.data.block);
    try pass.expandStatement(definition.body);
}

const Declaration = @FieldType(@FieldType(api.Node, "data"), "declaration");

const Pass = struct {
    arena: std.mem.Allocator,
    /// Allocates `expansions`.
    allocator: std.mem.Allocator,
    program: api.Program,
    no_init: bool,
    /// `statement_constant_inference`'s environment, innermost last.
    flags: std.ArrayList(Flag) = .empty,
    /// Declarations by whether `apply_inference` found them constant; any other keeps `is_constant: true`.
    constant: std.AutoHashMapUnmanaged(api.NodeId, bool) = .empty,
    /// `expand_statement`'s `ExpressionHolder`, innermost last; parameters and variables that are not
    /// constant are not in it.
    holder: std.ArrayList(Held) = .empty,
    expansions: *Expansions,

    const Flag = struct { name: []const u8, constant: bool };
    const Held = struct { name: []const u8, value: Expansion };

    fn node(self: *Pass, id: api.NodeId) api.Node {
        return self.program.nodes[id.index()];
    }

    fn text(self: *Pass, name: api.NameId) []const u8 {
        return self.program.names[name.index()];
    }

    fn findFlag(self: *Pass, name: []const u8) ?*Flag {
        var i = self.flags.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.flags.items[i].name, name)) return &self.flags.items[i];
        }
        return null;
    }

    /// A block's statements: a declaration and the declarations and assignments with its span that follow
    /// it are one declaration statement.
    fn units(self: *Pass, items: []const api.NodeId) error{OutOfMemory}![]const []const api.NodeId {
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

    fn group(self: *Pass, id: api.NodeId) error{OutOfMemory}![]const api.NodeId {
        return switch (self.node(id).data) {
            .initialization => |items| items,
            .declaration => try self.arena.dupe(api.NodeId, &.{id}),
            else => &.{},
        };
    }

    fn targetName(self: *Pass, target: api.NodeId) ?[]const u8 {
        var current = target;
        while (true) switch (self.node(current).data) {
            .name => |name| return self.text(name),
            .index => |ix| current = ix.base,
            .member => |m| current = m.base,
            else => return null,
        };
    }

    /// `initialization_block_constant_inference`: a tuple initializer is no `Substitution`.
    fn declareGroup(self: *Pass, items: []const api.NodeId) error{OutOfMemory}!void {
        const tuple = for (items) |other| {
            const n = self.node(other);
            if (n.data == .assignment and self.node(n.data.assignment.target).data == .tuple) break true;
        } else false;
        for (items) |declared| {
            const n = self.node(declared);
            if (n.data != .declaration) continue;
            const d: Declaration = n.data.declaration;
            // Only a declaration its statement initializes (`initialized_signals`) can be constant.
            const initialized = d.initializer != null or (!self.no_init and d.zeroed);
            try self.flags.append(self.arena, .{ .name = self.text(d.name), .constant = d.dimensions.len == 0 and d.kind == .variable and !tuple and initialized });
        }
    }

    /// `block_constant_inference`.
    fn inferBlock(self: *Pass, items: []const api.NodeId) error{OutOfMemory}!void {
        const all = try self.units(items);
        const mark = self.flags.items.len;
        for (all) |unit| if (unit.len > 1) try self.declareGroup(unit) else try self.infer(unit[0]);
        for (all) |unit| try self.applyGroup(if (unit.len > 1) unit else try self.group(unit[0]));
        self.flags.shrinkRetainingCapacity(mark);
    }

    /// `statement_constant_inference`; `for` is `Block[init, While(cond, Block[body, step])]`.
    fn infer(self: *Pass, id: api.NodeId) error{OutOfMemory}!void {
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
    fn applyGroup(self: *Pass, items: []const api.NodeId) error{OutOfMemory}!void {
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
    fn constantValue(self: *Pass, id: api.NodeId) bool {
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

    fn expandStatement(self: *Pass, id: api.NodeId) error{OutOfMemory}!void {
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
                const mark = self.holder.items.len;
                switch (self.node(loop.initializer).data) {
                    .declaration, .initialization => try self.expandGroup(try self.group(loop.initializer)),
                    else => try self.expandStatement(loop.initializer),
                }
                try self.expand(loop.condition);
                try self.expandStatement(loop.body);
                try self.expandStatement(loop.step);
                self.holder.shrinkRetainingCapacity(mark);
            },
            .return_statement => |value| if (value) |v| try self.expand(v),
            .declaration, .initialization => try self.expandGroup(try self.group(id)),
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
                for (try self.units(items)) |unit| switch (self.node(unit[0]).data) {
                    .declaration, .initialization => try self.expandGroup(if (unit.len > 1) unit else try self.group(unit[0])),
                    else => try self.expandStatement(unit[0]),
                };
                self.holder.shrinkRetainingCapacity(mark);
            },
            else => {},
        }
    }

    /// `expand_initialization_block`: every statement expanded, then its constants join the holder.
    fn expandGroup(self: *Pass, items: []const api.NodeId) error{OutOfMemory}!void {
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
            if (!(self.constant.get(member) orelse true)) continue;
            const d: Declaration = n.data.declaration;
            if (d.kind != .variable) continue;
            const value: Expansion = if (d.initializer) |initializer| .{ .node = initializer } else .zero;
            try self.holder.append(self.arena, .{ .name = self.text(d.name), .value = value });
        }
    }

    /// The indexes of an access.
    fn expandTarget(self: *Pass, id: api.NodeId) error{OutOfMemory}!void {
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

    /// `expand_expression`.
    fn expand(self: *Pass, id: api.NodeId) error{OutOfMemory}!void {
        switch (self.node(id).data) {
            .name => |name| {
                const wanted = self.text(name);
                var i = self.holder.items.len;
                while (i > 0) {
                    i -= 1;
                    if (!std.mem.eql(u8, self.holder.items[i].name, wanted)) continue;
                    try self.expansions.put(self.allocator, id, self.holder.items[i].value);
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
