//! `clean_sugar` (compiler/src/hir/sugar_cleaner.rs) as the reference's witness code runs it: a call that is
//! not the whole expression of its statement (an operand, an argument, an index, an inline switch arm) moves
//! into a fresh variable assigned just before the statement, innermost first. A block takes the moved calls
//! of its own statements, but the body of an `if` or `while` that is not a block hands them to the enclosing
//! statement, so they run once before the loop and whatever the condition. The calls of both arms of an
//! inline switch move too, and its condition stays where it is. A statement's plan lists those calls in the
//! reference's order, with the conditions each depends on (`Guard`); elaboration runs them first.
const std = @import("std");
const api = @import("api");
const elaborate = @import("elaborate");
const constants = @import("constants.zig");

const Executor = elaborate.Executor;

/// A condition a moved call sits under: an `if` branch or an inline switch arm taken when it is true
/// (`yes`) or false (`no`), or a `while` body (`loop`).
pub const Guard = struct { condition: api.NodeId, kind: Kind, arm: bool = false };
pub const Kind = enum { yes, no, loop };

/// `enclosing` lists the expressions around the call, outermost first: the reference drops the call with any
/// of them it replaces by a value (`apply_computed`).
pub const Item = struct { call: api.NodeId, guards: []const Guard, enclosing: []const api.NodeId };

/// Statement to the calls moved before it, for statements with any.
pub const Plans = std.AutoHashMapUnmanaged(api.NodeId, []const Item);

const Planner = struct {
    executor: *Executor,
    expansions: *const constants.Expansions,
    items: std.ArrayList(Item) = .empty,
    guards: std.ArrayList(Guard) = .empty,
    enclosing: std.ArrayList(api.NodeId) = .empty,

    /// A read of a constant variable is its expanded initializer.
    fn resolve(self: *Planner, id: api.NodeId) api.NodeId {
        var current = id;
        for (0..elaborate.execute.max_depth) |_| {
            const expansion = self.expansions.get(current) orelse return current;
            switch (expansion) {
                .zero => return current,
                .node => |value| current = value,
            }
        }
        return current;
    }

    fn calleeKind(self: *Planner, id: api.NodeId) api.Failure!enum { function, template, other } {
        const item = try self.executor.get(id);
        if (item.data != .call) return .other;
        const callee = try self.executor.get(item.data.call.callee);
        if (callee.data != .name) return .other;
        const name = try self.executor.canon(callee.data.name, callee.span);
        for (self.executor.program.roots) |root| {
            const node = try self.executor.get(root);
            switch (node.data) {
                .function => |function| if (try self.executor.canon(function.name, node.span) == name) return .function,
                .template => |template| if (try self.executor.canon(template.name, node.span) == name) return .template,
                else => {},
            }
        }
        return .other;
    }

    fn guarded(self: *Planner, guard: Guard) api.Failure!usize {
        try self.guards.append(self.executor.scratch, guard);
        return self.guards.items.len - 1;
    }

    /// `extend_statement`.
    fn statement(self: *Planner, id: api.NodeId) api.Failure!void {
        const item = try self.executor.get(id);
        switch (item.data) {
            .initialization => |items| for (items) |inner| try self.statement(inner),
            .declaration => |declaration| if (declaration.initializer) |value| if (try self.kept(value)) try self.top(value),
            .assignment => |assignment| {
                // A tag assignment, and a component's, which `component_preprocess` drops.
                if (assignment.kind == .variable and (try self.executor.get(assignment.target)).data == .member) return;
                if (!try self.kept(assignment.value)) return;
                try self.top(assignment.value);
                try self.access(assignment.target);
            },
            .constraint => |equality| {
                try self.top(equality.left);
                try self.top(equality.right);
            },
            .return_statement => |value| if (value) |v| try self.top(v),
            .assert_statement => |argument| try self.top(argument),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.executor.get(argument)).data != .string) try self.top(argument);
            },
            .if_statement => |branch| {
                for ([_]?api.NodeId{ branch.yes, branch.no }, [_]Kind{ .yes, .no }) |arm, kind| {
                    const inner = arm orelse continue;
                    if ((try self.executor.get(inner)).data == .block) continue;
                    const mark = try self.guarded(.{ .condition = branch.condition, .kind = kind });
                    try self.statement(inner);
                    self.guards.shrinkRetainingCapacity(mark);
                }
                try self.top(branch.condition);
                try self.filter(branch.condition);
            },
            .while_statement => |loop| {
                if ((try self.executor.get(loop.body)).data != .block) {
                    const mark = try self.guarded(.{ .condition = loop.condition, .kind = .loop });
                    try self.statement(loop.body);
                    self.guards.shrinkRetainingCapacity(mark);
                }
                try self.top(loop.condition);
                try self.filter(loop.condition);
            },
            // A block, and a `for`, a block holding its `while` (`for_into_while`), keep their calls.
            else => {},
        }
    }

    /// Whether a declaration's or an assignment's value stays: a component's does not.
    fn kept(self: *Planner, value: api.NodeId) api.Failure!bool {
        const item = try self.executor.get(value);
        if (item.data == .anonymous_component) return false;
        return try self.calleeKind(value) != .template;
    }

    /// `extend_expression`: the expression stays, the calls inside it move.
    fn top(self: *Planner, raw: api.NodeId) api.Failure!void {
        const id = self.resolve(raw);
        const item = try self.executor.get(id);
        try self.enclosing.append(self.executor.scratch, id);
        defer _ = self.enclosing.pop();
        switch (item.data) {
            .call => |call| {
                for (call.arguments) |argument| try self.top(argument);
                for (call.arguments) |argument| try self.filter(argument);
            },
            .unary => |unary| {
                try self.top(unary.operand);
                try self.filter(unary.operand);
            },
            .parallel => |operand| {
                try self.top(operand);
                try self.filter(operand);
            },
            .binary => |binary| {
                try self.top(binary.left);
                try self.top(binary.right);
                try self.filter(binary.left);
                try self.filter(binary.right);
            },
            .index, .member => try self.access(id),
            .conditional => |choice| {
                for ([_]api.NodeId{ choice.yes, choice.no }, [_]Kind{ .yes, .no }) |arm, kind| {
                    const mark = try self.guarded(.{ .condition = choice.condition, .kind = kind, .arm = true });
                    try self.top(arm);
                    self.guards.shrinkRetainingCapacity(mark);
                }
                for ([_]api.NodeId{ choice.yes, choice.no }, [_]Kind{ .yes, .no }) |arm, kind| {
                    const mark = try self.guarded(.{ .condition = choice.condition, .kind = kind, .arm = true });
                    try self.filter(arm);
                    self.guards.shrinkRetainingCapacity(mark);
                }
            },
            .array_literal => |elements| {
                for (elements) |element| try self.top(element);
                for (elements) |element| try self.filter(element);
            },
            else => {},
        }
    }

    /// The indexes of an access, from its variable outwards.
    fn access(self: *Planner, id: api.NodeId) api.Failure!void {
        const item = try self.executor.get(id);
        switch (item.data) {
            .index => |index| {
                try self.access(index.base);
                try self.top(index.index);
                try self.filter(index.index);
            },
            .member => |member| try self.access(member.base),
            else => {},
        }
    }

    /// `sugar_filter`: a function call moves.
    fn filter(self: *Planner, raw: api.NodeId) api.Failure!void {
        const id = self.resolve(raw);
        if (try self.calleeKind(id) != .function) return;
        try self.items.append(self.executor.scratch, .{
            .call = id,
            .guards = try self.executor.scratch.dupe(Guard, self.guards.items),
            .enclosing = try self.executor.scratch.dupe(api.NodeId, self.enclosing.items),
        });
    }
};

/// Adds the plans of the statements under statement `id` to `into`.
pub fn plan(executor: *Executor, expansions: *const constants.Expansions, id: api.NodeId, into: *Plans) api.Failure!void {
    var planner: Planner = .{ .executor = executor, .expansions = expansions };
    const item = try executor.get(id);
    // A declaration statement's parts move their calls one by one, each before its own.
    if (item.data != .initialization) {
        try planner.statement(id);
        if (planner.items.items.len > 0) try into.put(executor.scratch, id, planner.items.items);
    }
    switch (item.data) {
        .block, .initialization => |items| for (items) |inner| try plan(executor, expansions, inner, into),
        .if_statement => |branch| {
            try plan(executor, expansions, branch.yes, into);
            if (branch.no) |no| try plan(executor, expansions, no, into);
        },
        .while_statement => |loop| try plan(executor, expansions, loop.body, into),
        .for_statement => |loop| {
            try plan(executor, expansions, loop.initializer, into);
            try plan(executor, expansions, loop.body, into);
            try plan(executor, expansions, loop.step, into);
        },
        else => {},
    }
}
