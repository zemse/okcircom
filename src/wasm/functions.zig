//! Function instances (`VCF`, compiler/src/hir/merger.rs): one per function name and argument shapes, named
//! `<name>_<index>` in creation order, with the result shape `infer_function_result` (type_inference.rs)
//! finds: the largest shape any `return` of the body yields, recursion through open calls ignored.
const std = @import("std");
const api = @import("api");
const field = @import("field");
const constants = @import("functions").constants;
const ir = @import("ir.zig");

/// `EndlessExpansion`: a constant expands without end; `LengthCall`: an array length calls a function whose
/// compile-time run is outside what `Evaluator` runs; `Unsupported`: anything else outside the subset.
pub const Error = error{ OutOfMemory, Unsupported, EndlessExpansion, LengthCall };

/// What a refusal says for each error, `other` for a plain `Unsupported`.
pub fn refusal(err: error{ EndlessExpansion, LengthCall, Unsupported }, other: []const u8) []const u8 {
    return switch (err) {
        error.EndlessExpansion => "a function constant that expands without end",
        error.LengthCall => "a function array length whose compile-time call is outside the subset",
        error.Unsupported => other,
    };
}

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
    /// An instance of a function whose array lengths vary between runs (`Functions.varying`): what its
    /// runs at generation saw. Null for circom's instances.
    record: ?*Record = null,
};

/// What the generation-time runs of one instance of a function whose array lengths vary saw (`lengths.zig`),
/// by node of the function's expanded body.
pub const Record = struct {
    /// Per variable declaration, the greatest length each dimension took and which dimensions differed.
    lengths: std.AutoHashMapUnmanaged(api.NodeId, Lengths) = .empty,
    /// Per call of such a function, the instance every run resolved it to, or null where runs differed.
    calls: std.AutoHashMapUnmanaged(api.NodeId, ?usize) = .empty,
    /// Per whole read or store of a variable whose lengths vary, the shape every run gave it, or null where
    /// runs differed.
    shapes: std.AutoHashMapUnmanaged(api.NodeId, ?[]const usize) = .empty,

    /// Adds the runs of `other`.
    pub fn merge(self: *Record, arena: std.mem.Allocator, other: *const Record) error{OutOfMemory}!void {
        var lengths = other.lengths.iterator();
        while (lengths.next()) |entry| try self.noteLengths(arena, entry.key_ptr.*, entry.value_ptr.dims, entry.value_ptr.varying);
        var calls = other.calls.iterator();
        while (calls.next()) |entry| try self.noteCall(arena, entry.key_ptr.*, entry.value_ptr.*);
        var shapes = other.shapes.iterator();
        while (shapes.next()) |entry| try self.noteShape(arena, entry.key_ptr.*, entry.value_ptr.*);
    }

    pub fn noteShape(self: *Record, arena: std.mem.Allocator, id: api.NodeId, shape: ?[]const usize) error{OutOfMemory}!void {
        const slot = try self.shapes.getOrPut(arena, id);
        if (!slot.found_existing) {
            slot.value_ptr.* = if (shape) |dims| try arena.dupe(usize, dims) else null;
        } else if (slot.value_ptr.*) |known| {
            if (shape == null or !std.mem.eql(usize, known, shape.?)) slot.value_ptr.* = null;
        }
    }

    pub fn noteLengths(self: *Record, arena: std.mem.Allocator, id: api.NodeId, dims: []const usize, varying: u64) error{OutOfMemory}!void {
        const slot = try self.lengths.getOrPut(arena, id);
        if (!slot.found_existing) {
            slot.value_ptr.* = .{ .dims = try arena.dupe(usize, dims), .varying = varying };
            return;
        }
        slot.value_ptr.varying |= varying;
        for (slot.value_ptr.dims, dims, 0..) |*known, length, k| if (known.* != length) {
            if (k < 64) slot.value_ptr.varying |= @as(u64, 1) << @intCast(k);
            known.* = @max(known.*, length);
        };
    }

    pub fn noteCall(self: *Record, arena: std.mem.Allocator, id: api.NodeId, instance: ?usize) error{OutOfMemory}!void {
        const slot = try self.calls.getOrPut(arena, id);
        if (!slot.found_existing) {
            slot.value_ptr.* = instance;
        } else if (slot.value_ptr.* != instance) slot.value_ptr.* = null;
    }
};

/// A declaration's lengths: `varying` has bit k set when dimension k differed between runs, which lay the
/// array out at the greatest lengths.
pub const Lengths = struct { dims: []usize, varying: u64 };

pub const Functions = struct {
    list: std.ArrayList(Instance) = .empty,
    /// Per function definition, its program and body with the constant reads expanded
    /// (`Translator.runFunction`), shared by the definition's instances.
    expanded: std.AutoHashMapUnmanaged(api.NodeId, Expanded) = .empty,

    /// Functions whose array lengths vary between runs, or call one that does (B64c), once found.
    varying: ?std.AutoHashMapUnmanaged(api.NodeId, void) = null,

    pub const Expanded = struct { nodes: []const api.Node, body: api.NodeId };

    /// Whether the function at `node` is one whose array lengths vary between runs or that calls one: an array
    /// length still reading a variable once `handle_function_constants` replaced its constants by their
    /// initializers, which `manage_functions` evaluates with nothing in scope and panics on (`execute.rs:978`)
    /// for any program calling the function. okcircom gives each of those functions one instance per
    /// argument and result shape its runs at generation take (`lengths.zig`).
    pub fn isVarying(self: *Functions, arena: std.mem.Allocator, program: api.Program, node: api.NodeId, no_init: bool) error{OutOfMemory}!bool {
        if (self.varying == null) self.varying = try self.findVarying(arena, program, no_init);
        return self.varying.?.contains(node);
    }

    /// Whether any function's lengths vary between runs (`isVarying`).
    pub fn anyVarying(self: *Functions, arena: std.mem.Allocator, program: api.Program, no_init: bool) error{OutOfMemory}!bool {
        if (self.varying == null) self.varying = try self.findVarying(arena, program, no_init);
        return self.varying.?.count() > 0;
    }

    fn findVarying(self: *Functions, arena: std.mem.Allocator, program: api.Program, no_init: bool) error{OutOfMemory}!std.AutoHashMapUnmanaged(api.NodeId, void) {
        var found: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty;
        var roots: std.ArrayList(api.NodeId) = .empty;
        var callees: std.ArrayList([]const api.NodeId) = .empty;
        var walk: std.ArrayList(api.NodeId) = .empty;
        for (program.roots) |root| {
            if (program.nodes[root.index()].data != .function) continue;
            if (!hasVariableLength(program, program.nodes[root.index()].data.function.body)) {
                try roots.append(arena, root);
                try callees.append(arena, try calledFunctions(arena, program, program.nodes[root.index()].data.function.body));
                continue;
            }
            const expanded = self.expand(arena, program, root, no_init) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            var called: std.ArrayList(api.NodeId) = .empty;
            var direct = false;
            walk.clearRetainingCapacity();
            try walk.append(arena, expanded.body);
            while (walk.pop()) |id| {
                const n = expanded.nodes[id.index()];
                switch (n.data) {
                    .declaration => |d| for (d.dimensions) |dim| {
                        if (readsVariable(expanded.nodes, dim, 0)) direct = true;
                    },
                    .call => |c| if (expanded.nodes[c.callee.index()].data == .name) {
                        if (find(program, program.names[expanded.nodes[c.callee.index()].data.name.index()])) |callee| try called.append(arena, callee);
                    },
                    else => {},
                }
                try children(arena, &walk, Data, n.data);
            }
            if (direct) try found.put(arena, root, {});
            try roots.append(arena, root);
            try callees.append(arena, called.items);
        }
        var grew = true;
        while (grew) {
            grew = false;
            for (roots.items, callees.items) |root, called| {
                if (found.contains(root)) continue;
                for (called) |callee| if (found.contains(callee)) {
                    try found.put(arena, root, {});
                    grew = true;
                    break;
                };
            }
        }
        return found;
    }

    /// The instance of a function whose lengths vary (`isVarying`) for these argument shapes and this result
    /// shape, created if new, with the runs of `record` added to it.
    pub fn varyingInstance(self: *Functions, arena: std.mem.Allocator, program: api.Program, node: api.NodeId, params: []const Param, returns: []const usize, record: *const Record) error{OutOfMemory}!usize {
        const definition = program.nodes[node.index()].data.function;
        const name = program.names[definition.name.index()];
        for (self.list.items, 0..) |*existing, index| {
            const known = existing.record orelse continue;
            if (!std.mem.eql(u8, existing.name, name) or existing.params.len != params.len or !std.mem.eql(usize, existing.returns, returns)) continue;
            const same = for (existing.params, params) |a, b| {
                if (!std.mem.eql(usize, a.dims, b.dims)) break false;
            } else true;
            if (!same) continue;
            try known.merge(arena, record);
            return index;
        }
        const kept = try arena.create(Record);
        kept.* = .{};
        try kept.merge(arena, record);
        const index = self.list.items.len;
        try self.list.append(arena, .{
            .name = try arena.dupe(u8, name),
            .header = try std.fmt.allocPrint(arena, "{s}_{d}", .{ name, index }),
            .node = node,
            .params = try dupeParams(arena, params),
            .returns = try arena.dupe(usize, returns),
            .record = kept,
        });
        return index;
    }

    /// `handle_function_constants`: every read of a constant variable becomes a copy of its initializer,
    /// a node of its own, so `sugar_cleaner` extracts a call, a switch or an array at each read.
    /// The expansion depends only on the definition, so its instances share one copy of the program.
    /// `EndlessExpansion` where an expansion does not end.
    pub fn expand(self: *Functions, arena: std.mem.Allocator, program: api.Program, node: api.NodeId, no_init: bool) Error!Expanded {
        if (self.expanded.get(node)) |known| return known;
        var expansions: constants.Expansions = .empty;
        try constants.expandOptions(arena, program, node, no_init, &expansions);
        var result: Expanded = .{ .nodes = program.nodes, .body = program.nodes[node.index()].data.function.body };
        if (expansions.count() > 0) {
            var expander: Expander = .{ .arena = arena, .expansions = &expansions };
            try expander.nodes.appendSlice(arena, program.nodes);
            result.body = expander.copy(result.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => return error.EndlessExpansion,
            };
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
            if (existing.record != null or !std.mem.eql(u8, existing.name, name) or existing.params.len != params.len) continue;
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

/// Whether some declaration of the body has a length reading a name, before any expansion.
fn hasVariableLength(program: api.Program, body: api.NodeId) bool {
    var stack: [256]api.NodeId = undefined;
    var len: usize = 1;
    stack[0] = body;
    while (len > 0) {
        len -= 1;
        const n = program.nodes[stack[len].index()];
        switch (n.data) {
            .declaration => |d| for (d.dimensions) |dim| {
                if (readsVariable(program.nodes, dim, 0)) return true;
            },
            .block, .initialization => |items| for (items) |item| {
                if (len == stack.len) return true;
                stack[len] = item;
                len += 1;
            },
            .if_statement => |b| for ([_]?api.NodeId{ b.yes, b.no }) |child| if (child) |c| {
                if (len == stack.len) return true;
                stack[len] = c;
                len += 1;
            },
            .while_statement => |l| {
                if (len == stack.len) return true;
                stack[len] = l.body;
                len += 1;
            },
            .for_statement => |l| for ([_]api.NodeId{ l.initializer, l.body }) |c| {
                if (len == stack.len) return true;
                stack[len] = c;
                len += 1;
            },
            else => {},
        }
    }
    return false;
}

/// The functions a body calls by name.
fn calledFunctions(arena: std.mem.Allocator, program: api.Program, body: api.NodeId) error{OutOfMemory}![]const api.NodeId {
    var called: std.ArrayList(api.NodeId) = .empty;
    var walk: std.ArrayList(api.NodeId) = .empty;
    try walk.append(arena, body);
    while (walk.pop()) |id| {
        const n = program.nodes[id.index()];
        if (n.data == .call and program.nodes[n.data.call.callee.index()].data == .name) {
            if (find(program, program.names[program.nodes[n.data.call.callee.index()].data.name.index()])) |callee| try called.append(arena, callee);
        }
        try children(arena, &walk, Data, n.data);
    }
    return called.items;
}

/// Whether an expression reads a variable (a name, an index or a member), as an expanded length that
/// `manage_functions` cannot evaluate. One nested deeper than any program is taken as constant.
fn readsVariable(nodes: []const api.Node, id: api.NodeId, depth: usize) bool {
    if (depth > 256) return false;
    return switch (nodes[id.index()].data) {
        .name, .index, .member => true,
        .unary => |u| readsVariable(nodes, u.operand, depth + 1),
        .binary => |b| readsVariable(nodes, b.left, depth + 1) or readsVariable(nodes, b.right, depth + 1),
        .conditional => |c| readsVariable(nodes, c.condition, depth + 1) or readsVariable(nodes, c.yes, depth + 1) or readsVariable(nodes, c.no, depth + 1),
        .parallel => |value| readsVariable(nodes, value, depth + 1),
        .call => |c| for (c.arguments) |argument| {
            if (readsVariable(nodes, argument, depth + 1)) break true;
        } else false,
        .array_literal => |items| for (items) |item| {
            if (readsVariable(nodes, item, depth + 1)) break true;
        } else false,
        else => false,
    };
}

/// Appends every node `value` holds, of any field.
fn children(arena: std.mem.Allocator, list: *std.ArrayList(api.NodeId), comptime T: type, value: T) error{OutOfMemory}!void {
    if (T == api.NodeId) return list.append(arena, value);
    switch (@typeInfo(T)) {
        .@"union" => switch (value) {
            inline else => |payload| try children(arena, list, @TypeOf(payload), payload),
        },
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Inner| try children(arena, list, Inner, @field(value, name)),
        .optional => |optional| if (value) |inner| try children(arena, list, optional.child, inner),
        .pointer => |pointer| if (pointer.size == .slice and pointer.child != u8) for (value) |item| try children(arena, list, pointer.child, item),
        else => {},
    }
}

fn dupeParams(arena: std.mem.Allocator, params: []const Param) error{OutOfMemory}![]const Param {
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
/// holds no variable once `handle_function_constants` checked it. `manage_functions` runs it with no variable
/// in scope, so a call runs its callee at compile time. Unsupported for a value that is no `usize`.
pub fn dimension(functions: *Functions, arena: std.mem.Allocator, program: api.Program, id: api.NodeId, no_init: bool) Error!usize {
    var evaluator: Evaluator = .{ .arena = arena, .program = program, .functions = functions, .no_init = no_init };
    const value = evaluator.scalar(id) catch |err| switch (err) {
        error.Unsupported => return if (evaluator.called) error.LengthCall else error.Unsupported,
        else => return err,
    };
    return std.math.cast(usize, value) orelse error.Unsupported;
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
        .literal => |l| {
            const value = api.readLittle(&l.little_endian);
            return if (value < api.modulus()) value else value % api.modulus();
        },
        .number => |spelling| {
            const source = for (program.sources) |s| {
                if (s.id == spelling.source) break s;
            } else return error.Unsupported;
            const bytes = spelling.bytes(source) catch return error.Unsupported;
            const hex = std.mem.startsWith(u8, bytes, "0x") or std.mem.startsWith(u8, bytes, "0X");
            const digits = if (hex) bytes[2..] else bytes;
            if (digits.len == 0) return 0;
            const value = field.parse(digits, if (hex) 16 else 10) catch return error.Unsupported;
            return api.readLittle(&value.little_endian);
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
                for (d.dimensions) |dim| try dims.append(self.arena, try dimension(self.functions, self.arena, self.program, dim, self.no_init));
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

/// `execute_expression` and `execute_statement` (execute.rs) over known values, as `manage_functions` runs a
/// call in an array length: each callee runs its expanded body in a frame of its own. A cell without a value
/// (`--no_init`), a `log`, which `--verbose` prints, a false `assert`, a failing operator, anything but a
/// variable and a run longer than `max_steps` statements are Unsupported.
const Evaluator = struct {
    arena: std.mem.Allocator,
    program: api.Program,
    functions: *Functions,
    no_init: bool,
    /// The variables of the running frame, innermost last; `frame` is where the frame starts.
    scope: std.ArrayList(Variable) = .empty,
    frame: usize = 0,
    depth: usize = 0,
    steps: usize = 0,
    /// A call was run, so a failure is the call's.
    called: bool = false,

    const max_steps = 1 << 20;
    const max_depth = 128;
    const max_cells = 1 << 20;

    const Value = struct { dims: []const usize, cells: []?u256 };
    const Variable = struct { name: []const u8, value: Value };

    fn node(self: *Evaluator, id: api.NodeId) api.Node {
        return self.program.nodes[id.index()];
    }

    fn lookup(self: *Evaluator, name: api.NameId) Error!*Variable {
        const wanted = self.program.names[name.index()];
        var i = self.scope.items.len;
        while (i > self.frame) {
            i -= 1;
            if (std.mem.eql(u8, self.scope.items[i].name, wanted)) return &self.scope.items[i];
        }
        return error.Unsupported;
    }

    fn scalar(self: *Evaluator, id: api.NodeId) Error!u256 {
        const value = try self.expression(id);
        if (value.dims.len != 0) return error.Unsupported;
        return value.cells[0] orelse error.Unsupported;
    }

    fn single(self: *Evaluator, value: u256) Error!Value {
        const cells = try self.arena.alloc(?u256, 1);
        cells[0] = value;
        return .{ .dims = &.{}, .cells = cells };
    }

    fn expression(self: *Evaluator, id: api.NodeId) Error!Value {
        switch (self.node(id).data) {
            .number, .literal => return self.single(try literal(self.program, id)),
            .name => |name| return (try self.lookup(name)).value,
            .index => |ix| {
                const base = try self.expression(ix.base);
                const at = try self.position(base.dims, ix.index);
                const stride = product(base.dims[1..]);
                return .{ .dims = base.dims[1..], .cells = base.cells[at * stride ..][0..stride] };
            },
            .binary => |b| {
                const l = try self.scalar(b.left);
                const r = try self.scalar(b.right);
                const value = field.binary(b.op, element(l), element(r)) catch return error.Unsupported;
                return self.single(std.mem.readInt(u256, &value.little_endian, .little));
            },
            .unary => |u| {
                const operand = try self.scalar(u.operand);
                const value = field.unary(u.op, element(operand)) catch return error.Unsupported;
                return self.single(std.mem.readInt(u256, &value.little_endian, .little));
            },
            .conditional => |choice| return self.expression(if (try self.scalar(choice.condition) != 0) choice.yes else choice.no),
            .parallel => |value| return self.expression(value),
            .array_literal => |items| {
                const first = try self.expression(items[0]);
                const cells = try self.arena.alloc(?u256, items.len * first.cells.len);
                for (items, 0..) |item, k| {
                    const value = if (k == 0) first else try self.expression(item);
                    if (!std.mem.eql(usize, value.dims, first.dims)) return error.Unsupported;
                    @memcpy(cells[k * first.cells.len ..][0..first.cells.len], value.cells);
                }
                return .{ .dims = try std.mem.concat(self.arena, usize, &.{ &.{items.len}, first.dims }), .cells = cells };
            },
            .call => |c| return self.call(c.callee, c.arguments),
            else => return error.Unsupported,
        }
    }

    fn position(self: *Evaluator, dims: []const usize, index: api.NodeId) Error!usize {
        if (dims.len == 0) return error.Unsupported;
        const at = std.math.cast(usize, try self.scalar(index)) orelse return error.Unsupported;
        if (at >= dims[0]) return error.Unsupported;
        return at;
    }

    /// `execute_function_call`: the arguments, then the callee's expanded body in a new frame.
    fn call(self: *Evaluator, callee: api.NodeId, arguments: []const api.NodeId) Error!Value {
        self.called = true;
        const target = self.node(callee);
        if (target.data != .name) return error.Unsupported;
        const root = find(self.program, self.program.names[target.data.name.index()]) orelse return error.Unsupported;
        const definition = self.node(root).data.function;
        if (definition.parameters.len != arguments.len or self.depth >= max_depth) return error.Unsupported;
        var values: std.ArrayList(Value) = .empty;
        for (arguments) |argument| try values.append(self.arena, try self.expression(argument));
        const expanded = try self.functions.expand(self.arena, self.program, root, self.no_init);
        const nodes = self.program.nodes;
        const frame = self.frame;
        const mark = self.scope.items.len;
        self.program.nodes = expanded.nodes;
        self.frame = mark;
        self.depth += 1;
        defer {
            self.program.nodes = nodes;
            self.frame = frame;
            self.scope.shrinkRetainingCapacity(mark);
            self.depth -= 1;
        }
        for (definition.parameters, values.items) |parameter, value| {
            try self.scope.append(self.arena, .{ .name = self.program.names[parameter.index()], .value = try self.copy(value) });
        }
        return (try self.statement(expanded.body)) orelse error.Unsupported;
    }

    fn copy(self: *Evaluator, value: Value) Error!Value {
        return .{ .dims = value.dims, .cells = try self.arena.dupe(?u256, value.cells) };
    }

    /// The value a `return` gives, null when the statement ends without one.
    fn statement(self: *Evaluator, id: api.NodeId) Error!?Value {
        self.steps += 1;
        if (self.steps > max_steps) return error.Unsupported;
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
                if (d.kind != .variable) return error.Unsupported;
                var dims: std.ArrayList(usize) = .empty;
                var size: usize = 1;
                for (d.dimensions) |dim| {
                    const length = std.math.cast(usize, try self.scalar(dim)) orelse return error.Unsupported;
                    size = std.math.mul(usize, size, length) catch return error.Unsupported;
                    if (size > max_cells) return error.Unsupported;
                    try dims.append(self.arena, length);
                }
                const cells = try self.arena.alloc(?u256, size);
                @memset(cells, if (d.zeroed and !self.no_init) 0 else null);
                try self.scope.append(self.arena, .{ .name = self.program.names[d.name.index()], .value = .{ .dims = dims.items, .cells = cells } });
                if (d.initializer) |value| try self.store(self.scope.items[self.scope.items.len - 1].value, try self.expression(value));
                return null;
            },
            .assignment => |a| {
                if (a.kind != .variable) return error.Unsupported;
                const value = try self.expression(a.value);
                try self.store(try self.place(a.target), value);
                return null;
            },
            .if_statement => |branch| {
                if (try self.scalar(branch.condition) != 0) return self.statement(branch.yes);
                return if (branch.no) |no| self.statement(no) else null;
            },
            .while_statement => |loop| {
                while (try self.scalar(loop.condition) != 0) {
                    if (try self.statement(loop.body)) |value| return value;
                }
                return null;
            },
            .for_statement => |loop| {
                const mark = self.scope.items.len;
                defer self.scope.shrinkRetainingCapacity(mark);
                if (try self.statement(loop.initializer)) |value| return value;
                while (try self.scalar(loop.condition) != 0) {
                    if (try self.statement(loop.body)) |value| return value;
                    if (try self.statement(loop.step)) |value| return value;
                }
                return null;
            },
            .return_statement => |value| return try self.copy(try self.expression(value orelse return error.Unsupported)),
            .assert_statement => |argument| {
                if (try self.scalar(argument) == 0) return error.Unsupported;
                return null;
            },
            else => return error.Unsupported,
        }
    }

    /// The cells an assignment target names.
    fn place(self: *Evaluator, id: api.NodeId) Error!Value {
        switch (self.node(id).data) {
            .name => |name| return (try self.lookup(name)).value,
            .index => |ix| {
                const base = try self.place(ix.base);
                const at = try self.position(base.dims, ix.index);
                const stride = product(base.dims[1..]);
                return .{ .dims = base.dims[1..], .cells = base.cells[at * stride ..][0..stride] };
            },
            else => return error.Unsupported,
        }
    }

    fn store(self: *Evaluator, into: Value, value: Value) Error!void {
        _ = self;
        if (!std.mem.eql(usize, into.dims, value.dims)) return error.Unsupported;
        @memmove(into.cells, value.cells);
    }
};

fn product(dims: []const usize) usize {
    var size: usize = 1;
    for (dims) |d| size *= d;
    return size;
}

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

/// A program built node by node for the tests below.
const TestProgram = struct {
    arena: std.mem.Allocator,
    nodes: std.ArrayList(api.Node) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    roots: std.ArrayList(api.NodeId) = .empty,

    fn add(self: *TestProgram, data: Data) !api.NodeId {
        const id = try api.NodeId.fromIndex(self.nodes.items.len);
        // Spans differ, as a block's statements of one declaration share theirs.
        const at: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.arena, .{ .span = .{ .source = try api.SourceId.fromIndex(0), .start = at, .end = at }, .data = data });
        return id;
    }

    fn name(self: *TestProgram, text: []const u8) !api.NameId {
        for (self.names.items, 0..) |known, k| if (std.mem.eql(u8, known, text)) return api.NameId.fromIndex(k);
        try self.names.append(self.arena, text);
        return api.NameId.fromIndex(self.names.items.len - 1);
    }

    fn number(self: *TestProgram, value: u256) !api.NodeId {
        return self.add(.{ .literal = element(value) });
    }

    fn read(self: *TestProgram, text: []const u8) !api.NodeId {
        return self.add(.{ .name = try self.name(text) });
    }

    fn function(self: *TestProgram, text: []const u8, parameters: []const []const u8, statements: []const api.NodeId) !api.NodeId {
        const ids = try self.arena.alloc(api.NameId, parameters.len);
        for (ids, parameters) |*id, parameter| id.* = try self.name(parameter);
        const body = try self.add(.{ .block = try self.arena.dupe(api.NodeId, statements) });
        const root = try self.add(.{ .function = .{ .name = try self.name(text), .parameters = ids, .body = body } });
        try self.roots.append(self.arena, root);
        return root;
    }

    fn program(self: *TestProgram) api.Program {
        return .{ .sources = &.{}, .names = self.names.items, .nodes = self.nodes.items, .roots = self.roots.items };
    }
};

test "each refusal names its construct" {
    try std.testing.expectEqualStrings("a function constant that expands without end", refusal(error.EndlessExpansion, "other"));
    try std.testing.expectEqualStrings("a function array length whose compile-time call is outside the subset", refusal(error.LengthCall, "other"));
    try std.testing.expectEqualStrings("other", refusal(error.Unsupported, "other"));
}

test "a constant chain deeper than the expander follows expands without end" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestProgram = .{ .arena = arena };
    // var a0 = 1; var a1 = a0; ... var a1100 = a1099; return a1100;
    var statements: std.ArrayList(api.NodeId) = .empty;
    var previous = try t.number(1);
    for (0..1101) |k| {
        const text = try std.fmt.allocPrint(arena, "a{d}", .{k});
        try statements.append(arena, try t.add(.{ .declaration = .{ .kind = .variable, .name = try t.name(text), .dimensions = &.{}, .initializer = previous } }));
        previous = try t.read(text);
    }
    try statements.append(arena, try t.add(.{ .return_statement = previous }));
    const root = try t.function("f", &.{}, statements.items);
    var functions: Functions = .{};
    try std.testing.expectError(error.EndlessExpansion, functions.expand(arena, t.program(), root, false));
    try std.testing.expectError(error.EndlessExpansion, functions.instance(arena, t.program(), root, &.{}, false));
}

test "a function array length runs its call at compile time" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestProgram = .{ .arena = arena };
    // function f(x) { var s = 0; for (var i = 0; i < x; i = i + 1) s = s + i; return s; }
    const s_declared = try t.add(.{ .declaration = .{ .kind = .variable, .name = try t.name("s"), .dimensions = &.{}, .initializer = try t.number(0) } });
    const i_declared = try t.add(.{ .declaration = .{ .kind = .variable, .name = try t.name("i"), .dimensions = &.{}, .initializer = try t.number(0) } });
    const condition = try t.add(.{ .binary = .{ .op = .less, .left = try t.read("i"), .right = try t.read("x") } });
    const step = try t.add(.{ .assignment = .{ .kind = .variable, .target = try t.read("i"), .value = try t.add(.{ .binary = .{ .op = .add, .left = try t.read("i"), .right = try t.number(1) } }) } });
    const sum = try t.add(.{ .assignment = .{ .kind = .variable, .target = try t.read("s"), .value = try t.add(.{ .binary = .{ .op = .add, .left = try t.read("s"), .right = try t.read("i") } }) } });
    const loop = try t.add(.{ .for_statement = .{ .initializer = i_declared, .condition = condition, .step = step, .body = sum } });
    _ = try t.function("f", &.{"x"}, &.{ s_declared, loop, try t.add(.{ .return_statement = try t.read("s") }) });
    // function g(x) { log(x); return x; }
    _ = try t.function("g", &.{"x"}, &.{ try t.add(.{ .log_statement = try arena.dupe(api.NodeId, &.{try t.read("x")}) }), try t.add(.{ .return_statement = try t.read("x") }) });
    const call_f = try t.add(.{ .call = .{ .callee = try t.read("f"), .arguments = try arena.dupe(api.NodeId, &.{try t.number(4)}) } });
    const length = try t.add(.{ .binary = .{ .op = .add, .left = call_f, .right = try t.number(1) } });
    const call_g = try t.add(.{ .call = .{ .callee = try t.read("g"), .arguments = try arena.dupe(api.NodeId, &.{try t.number(2)}) } });
    const variable = try t.read("x");
    var functions: Functions = .{};
    try std.testing.expectEqual(@as(usize, 7), try dimension(&functions, arena, t.program(), length, false));
    try std.testing.expectError(error.LengthCall, dimension(&functions, arena, t.program(), call_g, false));
    try std.testing.expectError(error.Unsupported, dimension(&functions, arena, t.program(), variable, false));
}
