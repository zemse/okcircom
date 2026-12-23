//! B64c: functions whose array lengths vary between runs (`var n = i + 1; var t[n];` with `i` a loop counter),
//! where circom 2.2.3 panics (`execute.rs:978`) and its IR, which lays out every function variable at one
//! length, has no instance. okcircom runs such a function at generation over what each call site knows of its
//! arguments, an unknown value standing for anything the witness may hold: an unknown condition runs both
//! branches, an unknown loop runs its body until the variables it writes stop changing, and a store there leaves
//! the variables outside it unknown. Each run gives an instance per argument and result shape, as circom
//! instantiates per argument shape, and records into it the lengths each declaration took and the instance each
//! call resolved to (`functions.Record`). A length unknown at generation is refused.
const std = @import("std");
const api = @import("api");
const field = @import("field");
const functions = @import("functions.zig");

pub const Error = error{ OutOfMemory, Unsupported };

/// A value whose cells are null where generation does not know them.
pub const Value = struct { dims: []const usize, cells: []?u256 };

const Variable = struct { name: []const u8, value: Value };

/// Where a store goes: cells of the variable at `variable` in the scope, all of them when an index is unknown.
const Place = struct { variable: usize, dims: []const usize, cells: []?u256, whole: bool = false };

pub const Analyzer = struct {
    arena: std.mem.Allocator,
    program: api.Program,
    functions: *functions.Functions,
    no_init: bool,
    /// Set with `error.Unsupported`.
    reason: *[]const u8,
    scope: std.ArrayList(Variable) = .empty,
    /// Where the running call's variables start.
    frame: usize = 0,
    /// Variables below `floor` were declared outside the innermost branch or loop of unknown condition: a
    /// store to them leaves their cells unknown.
    floor: usize = 0,
    /// Branches and loops of unknown condition around the running statement, in the running call.
    unknown: usize = 0,
    /// The record of the running call's instance, null for a function of circom's instances.
    record: ?*functions.Record = null,
    /// The largest shape a `return` under an unknown condition gave in the running call.
    returned: ?[]const usize = null,
    depth: usize = 0,
    steps: usize = 0,

    const max_steps = 1 << 22;
    const max_depth = 128;
    const max_cells = 1 << 20;

    fn fail(self: *Analyzer, why: []const u8) Error {
        self.reason.* = why;
        return error.Unsupported;
    }

    fn node(self: *Analyzer, id: api.NodeId) api.Node {
        return self.program.nodes[id.index()];
    }

    fn noteShape(self: *Analyzer, id: api.NodeId, dims: []const usize) Error!void {
        if (self.record) |record| try record.noteShape(self.arena, id, dims);
    }

    /// Runs a call of the function at `root` over `arguments` and returns the instance it resolves to.
    pub fn run(self: *Analyzer, root: api.NodeId, arguments: []const Value) Error!usize {
        const called = try self.call(null, root, arguments);
        return called.instance orelse self.fail("a call of a function whose lengths vary");
    }

    const Called = struct { instance: ?usize, value: Value };

    /// `site` is the call in the running body, which the caller's record maps to the callee's instance.
    fn call(self: *Analyzer, site: ?api.NodeId, root: api.NodeId, arguments: []const Value) Error!Called {
        const definition = self.node(root).data.function;
        if (definition.parameters.len != arguments.len) return self.fail("a call with the wrong arity");
        if (self.depth >= max_depth) return self.fail("a recursion too deep to run at generation");
        const varying = try self.functions.isVarying(self.arena, self.program, root, self.no_init);
        const expanded = self.functions.expand(self.arena, self.program, root, self.no_init) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return self.fail(functions.refusal(e, "a function constant that expands without end")),
        };
        var record: functions.Record = .{};
        const saved = .{ self.program.nodes, self.frame, self.floor, self.unknown, self.record, self.returned };
        const mark = self.scope.items.len;
        self.program.nodes = expanded.nodes;
        self.frame = mark;
        self.floor = mark;
        self.unknown = 0;
        self.record = if (varying) &record else null;
        self.returned = null;
        self.depth += 1;
        const params = try self.arena.alloc(functions.Param, arguments.len);
        for (definition.parameters, arguments, params) |parameter, argument, *param| {
            const name = self.program.names[parameter.index()];
            param.* = .{ .name = name, .dims = argument.dims };
            try self.scope.append(self.arena, .{ .name = name, .value = try copy(self.arena, argument) });
        }
        const known = try self.statement(expanded.body);
        var shape = self.returned;
        if (known) |value| shape = larger(shape, value.dims);
        const unknown_return = self.returned != null;
        self.program.nodes, self.frame, self.floor, self.unknown, self.record, self.returned = saved;
        self.scope.shrinkRetainingCapacity(mark);
        self.depth -= 1;
        const dims = shape orelse return self.fail("a function that ends without a return");
        const value = if (known != null and !unknown_return) known.? else try unknownOf(self.arena, dims);
        if (!varying) return .{ .instance = null, .value = value };
        const instance = try self.functions.varyingInstance(self.arena, self.program, root, params, dims, &record);
        if (site) |id| if (self.record) |caller| try caller.noteCall(self.arena, id, instance);
        return .{ .instance = instance, .value = value };
    }

    fn larger(a: ?[]const usize, b: []const usize) []const usize {
        const x = a orelse return b;
        return if (std.mem.order(usize, x, b) == .lt) b else x;
    }

    fn lookup(self: *Analyzer, name: api.NameId) Error!usize {
        const wanted = self.program.names[name.index()];
        var i = self.scope.items.len;
        while (i > self.frame) {
            i -= 1;
            if (std.mem.eql(u8, self.scope.items[i].name, wanted)) return i;
        }
        return self.fail("an unknown variable");
    }

    /// The value a `return` gives outside any unknown condition, null when the statement ends without one.
    fn statement(self: *Analyzer, id: api.NodeId) Error!?Value {
        self.steps += 1;
        if (self.steps > max_steps) return self.fail("a function run too long to follow at generation");
        switch (self.node(id).data) {
            .block => |items| {
                const mark = self.scope.items.len;
                defer self.scope.shrinkRetainingCapacity(mark);
                for (items) |item| if (try self.statement(item)) |value| return value;
                return null;
            },
            .initialization => |items| {
                for (items) |item| if (try self.statement(item)) |value| return value;
                return null;
            },
            .declaration => |d| {
                if (d.kind != .variable) return self.fail("a declaration other than a variable in a function");
                const dims = try self.arena.alloc(usize, d.dimensions.len);
                var size: usize = 1;
                for (d.dimensions, dims) |dim, *length| {
                    const value = try self.scalar(dim) orelse return self.fail("a function array length unknown at generation");
                    length.* = std.math.cast(usize, value) orelse return self.fail("a huge function array length");
                    size = std.math.mul(usize, size, length.*) catch return self.fail("a huge function array length");
                    if (size > max_cells) return self.fail("a huge function array length");
                }
                if (self.record) |record| try record.noteLengths(self.arena, id, dims, 0);
                const cells = try self.arena.alloc(?u256, size);
                @memset(cells, if (d.zeroed and !self.no_init) 0 else null);
                try self.scope.append(self.arena, .{ .name = self.program.names[d.name.index()], .value = .{ .dims = dims, .cells = cells } });
                if (d.initializer) |value| {
                    try self.noteShape(id, dims);
                    const variable = self.scope.items.len - 1;
                    try self.store(.{ .variable = variable, .dims = dims, .cells = cells }, try self.expression(value));
                }
                return null;
            },
            .assignment => |a| {
                if (a.kind != .variable) return self.fail("a signal assignment in a function");
                const value = try self.expression(a.value);
                if (self.node(a.target).data == .underscore) return null;
                const into = try self.place(a.target);
                if (into.dims.len > 0) try self.noteShape(a.target, into.dims);
                try self.store(into, value);
                return null;
            },
            .if_statement => |branch| {
                if (try self.scalar(branch.condition)) |condition| {
                    if (condition != 0) return self.statement(branch.yes);
                    return if (branch.no) |no| self.statement(no) else null;
                }
                const saved = .{ self.floor, self.unknown };
                defer self.floor, self.unknown = saved;
                self.floor = self.scope.items.len;
                self.unknown += 1;
                _ = try self.statement(branch.yes);
                if (branch.no) |no| _ = try self.statement(no);
                return null;
            },
            .while_statement => |loop| return self.repeat(loop.condition, loop.body, null),
            .for_statement => |loop| {
                const mark = self.scope.items.len;
                defer self.scope.shrinkRetainingCapacity(mark);
                if (try self.statement(loop.initializer)) |value| return value;
                return self.repeat(loop.condition, loop.body, loop.step);
            },
            .return_statement => |value| {
                const returned = try self.expression(value orelse return self.fail("a return without a value"));
                if (self.unknown == 0) return try copy(self.arena, returned);
                self.returned = larger(self.returned, returned.dims);
                return null;
            },
            .assert_statement => |argument| {
                _ = try self.expression(argument);
                return null;
            },
            .log_statement => |items| {
                for (items) |item| if (self.node(item).data != .string) {
                    _ = try self.expression(item);
                };
                return null;
            },
            else => return self.fail("a statement outside what generation runs in a function"),
        }
    }

    /// A loop runs while its condition is known; from the first unknown one on, its body and step run as one
    /// unknown branch, again until no variable outside it loses a known cell.
    fn repeat(self: *Analyzer, condition: api.NodeId, body: api.NodeId, step: ?api.NodeId) Error!?Value {
        while (try self.scalar(condition)) |value| {
            if (value == 0) return null;
            if (try self.statement(body)) |returned| return returned;
            if (step) |s| if (try self.statement(s)) |returned| return returned;
        }
        const saved = .{ self.floor, self.unknown };
        defer self.floor, self.unknown = saved;
        self.floor = self.scope.items.len;
        self.unknown += 1;
        var before = self.knownCells();
        while (true) {
            _ = try self.statement(body);
            if (step) |s| _ = try self.statement(s);
            _ = try self.expression(condition);
            const after = self.knownCells();
            if (after == before) return null;
            before = after;
        }
    }

    /// The known cells of the running call's variables below `floor`.
    fn knownCells(self: *Analyzer) usize {
        var count: usize = 0;
        for (self.scope.items[self.frame..self.floor]) |variable| {
            for (variable.value.cells) |cell| count += @intFromBool(cell != null);
        }
        return count;
    }

    fn store(self: *Analyzer, into: Place, value: Value) Error!void {
        const outside = into.variable < self.floor;
        if (into.whole or outside or !std.mem.eql(usize, into.dims, value.dims)) {
            @memset(if (into.whole) self.scope.items[into.variable].value.cells else into.cells, null);
            return;
        }
        @memmove(into.cells, value.cells);
    }

    fn place(self: *Analyzer, id: api.NodeId) Error!Place {
        switch (self.node(id).data) {
            .name => |name| {
                const variable = try self.lookup(name);
                const value = self.scope.items[variable].value;
                return .{ .variable = variable, .dims = value.dims, .cells = value.cells };
            },
            .index => |ix| {
                var base = try self.place(ix.base);
                if (base.dims.len == 0) return self.fail("too many indexes");
                const stride = product(base.dims[1..]);
                if (try self.scalar(ix.index)) |at| if (at < base.dims[0]) {
                    const k: usize = @intCast(at);
                    return .{ .variable = base.variable, .dims = base.dims[1..], .cells = base.cells[k * stride ..][0..stride], .whole = base.whole };
                };
                base.whole = true;
                base.dims = base.dims[1..];
                return base;
            },
            else => return self.fail("an assignment target outside what generation runs"),
        }
    }

    fn scalar(self: *Analyzer, id: api.NodeId) Error!?u256 {
        const value = try self.expression(id);
        if (value.dims.len != 0) return self.fail("an array where a number is wanted");
        return value.cells[0];
    }

    fn single(self: *Analyzer, value: ?u256) Error!Value {
        const cells = try self.arena.alloc(?u256, 1);
        cells[0] = value;
        return .{ .dims = &.{}, .cells = cells };
    }

    fn expression(self: *Analyzer, id: api.NodeId) Error!Value {
        switch (self.node(id).data) {
            .number, .literal => return self.single(functions.literal(self.program, id) catch return self.fail("a malformed number")),
            .name => |name| {
                const value = self.scope.items[try self.lookup(name)].value;
                if (value.dims.len > 0) try self.noteShape(id, value.dims);
                return value;
            },
            .index => |ix| {
                const base = try self.expression(ix.base);
                if (base.dims.len == 0) return self.fail("too many indexes");
                if (base.dims.len > 1) try self.noteShape(id, base.dims[1..]);
                const stride = product(base.dims[1..]);
                if (try self.scalar(ix.index)) |at| if (at < base.dims[0]) {
                    const k: usize = @intCast(at);
                    return .{ .dims = base.dims[1..], .cells = base.cells[k * stride ..][0..stride] };
                };
                return unknownOf(self.arena, base.dims[1..]);
            },
            .binary => |b| {
                const l = try self.scalar(b.left);
                const r = try self.scalar(b.right);
                const x = l orelse return self.single(null);
                const y = r orelse return self.single(null);
                const value = field.binary(b.op, element(x), element(y)) catch return self.single(null);
                return self.single(std.mem.readInt(u256, &value.little_endian, .little));
            },
            .unary => |u| {
                const operand = try self.scalar(u.operand) orelse return self.single(null);
                const value = field.unary(u.op, element(operand)) catch return self.single(null);
                return self.single(std.mem.readInt(u256, &value.little_endian, .little));
            },
            .conditional => |choice| {
                if (try self.scalar(choice.condition)) |condition| return self.expression(if (condition != 0) choice.yes else choice.no);
                const yes = try self.expression(choice.yes);
                _ = try self.expression(choice.no);
                return unknownOf(self.arena, yes.dims);
            },
            .parallel => |value| return self.expression(value),
            .array_literal => |items| {
                var values: std.ArrayList(Value) = .empty;
                var inner: []const usize = &.{};
                var even = true;
                for (items, 0..) |item, k| {
                    const value = try copy(self.arena, try self.expression(item));
                    if (k == 0) {
                        inner = value.dims;
                    } else if (!std.mem.eql(usize, inner, value.dims)) {
                        even = false;
                        if (std.mem.order(usize, inner, value.dims) == .lt) inner = value.dims;
                    }
                    try values.append(self.arena, value);
                }
                const dims = try std.mem.concat(self.arena, usize, &.{ &.{items.len}, inner });
                if (!even) return unknownOf(self.arena, dims);
                const cells = try self.arena.alloc(?u256, product(dims));
                const stride = product(inner);
                for (values.items, 0..) |value, k| @memcpy(cells[k * stride ..][0..stride], value.cells);
                return .{ .dims = dims, .cells = cells };
            },
            .call => |c| {
                const target = self.node(c.callee);
                if (target.data != .name) return self.fail("a call through an expression");
                const root = functions.find(self.program, self.program.names[target.data.name.index()]) orelse return self.fail("a call of a template as a value");
                const arguments = try self.arena.alloc(Value, c.arguments.len);
                for (c.arguments, arguments) |argument, *slot| slot.* = try copy(self.arena, try self.expression(argument));
                return (try self.call(id, root, arguments)).value;
            },
            else => return self.fail("an expression outside what generation runs in a function"),
        }
    }
};

fn copy(arena: std.mem.Allocator, value: Value) error{OutOfMemory}!Value {
    return .{ .dims = value.dims, .cells = try arena.dupe(?u256, value.cells) };
}

pub fn unknownOf(arena: std.mem.Allocator, dims: []const usize) error{OutOfMemory}!Value {
    const cells = try arena.alloc(?u256, product(dims));
    @memset(cells, null);
    return .{ .dims = dims, .cells = cells };
}

fn product(dims: []const usize) usize {
    var size: usize = 1;
    for (dims) |d| size *= d;
    return size;
}

fn element(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}
