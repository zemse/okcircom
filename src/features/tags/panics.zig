//! What the pinned reference's `run_preprocessing` panics on once constraint generation printed `template
//! instances`, which okcircom refuses there instead (COMPATIBILITY.md section 9). It reads each template
//! instance's code as `clean_dead_code` and `apply_computed` leave it: a statement survives when it was
//! reached, or when nothing dropped it (the body of a `while` without braces, a branch without braces of an
//! `if` that never ran), and an expression survives unless it or an expression around it computed one
//! known number in every run. In that code a tag read finds no type (`merger.rs:668`, `merger.rs:676`), and
//! a call of a function with `_ = value` in its body, or in a function it calls, panics in type inference
//! (`type_inference.rs:44`); a call whose body runs a `log` or an `assert` over an unknown value is kept
//! whatever it computed.
const std = @import("std");
const api = @import("api");
const elaborate = @import("elaborate");

const execute = elaborate.execute;
const Executor = execute.Executor;
const Frame = execute.Frame;
const Value = execute.Value;
const Observer = execute.Observer;

/// The construct each refusal names.
pub const tag_read = "a tag read that constraint generation does not evaluate";
pub const underscore = "'_' in a function";

/// Whether `program` has anything `Watch` looks for: a tag, or `_` assigned in a function.
pub fn needed(allocator: std.mem.Allocator, program: api.Program) error{OutOfMemory}!bool {
    var functions: std.ArrayList(api.Span) = .empty;
    defer functions.deinit(allocator);
    for (program.nodes) |node| switch (node.data) {
        .declaration => |d| if (d.tags.len > 0) return true,
        .function => try functions.append(allocator, node.span),
        else => {},
    };
    if (functions.items.len == 0) return false;
    for (program.nodes) |node| switch (node.data) {
        .assignment => |a| if (program.nodes[a.target.index()].data == .underscore) for (functions.items) |function| {
            if (function.source == node.span.source and function.start <= node.span.start and node.span.end <= function.end) return true;
        },
        else => {},
    };
    return false;
}

const Relation = enum { block, initialization, branch, loop };
const Parent = struct { statement: api.NodeId, relation: Relation };
/// A `confirm` candidate counts only once elaboration read it as a tag (`Watch.watches`).
const Candidate = struct { node: api.NodeId, statement: api.NodeId, path: []const api.NodeId, construct: []const u8, confirm: bool = false };
const Computed = union(enum) { value: u256, top };
/// A plain signal, a bus or a component (by its bus or template), or anything else.
const Declared = union(enum) { plain, bus: []const u8, component: []const u8, other };
const Names = std.StringHashMapUnmanaged(Declared);

fn same(a: Declared, b: Declared) bool {
    return switch (a) {
        .plain => b == .plain,
        .other => b == .other,
        .bus => |name| b == .bus and std.mem.eql(u8, name, b.bus),
        .component => |name| b == .component and std.mem.eql(u8, name, b.component),
    };
}

const State = struct {
    body: api.NodeId,
    reached: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    computed: std.AutoHashMapUnmanaged(api.NodeId, Computed) = .empty,
};

/// An observer of elaboration (`Report.observer`) that finds the first such construct, forwarding every
/// event to `inner`.
pub const Watch = struct {
    arena: std.mem.Allocator,
    inner: ?Observer = null,
    /// The first construct found and where.
    found: ?struct { construct: []const u8, span: api.Span } = null,

    program: ?api.Program = null,
    /// Member names that only ever name a tag.
    tags: std.StringHashMapUnmanaged(void) = .empty,
    /// Tag names that also name a signal or bus field somewhere.
    shared: std.StringHashMapUnmanaged(void) = .empty,
    /// Per bus, what each name its body declares is.
    fields: std.StringHashMapUnmanaged(Names) = .empty,
    /// Per template, what each name its body declares is.
    wires: std.StringHashMapUnmanaged(Names) = .empty,
    /// The member nodes read as tags: every candidate tag read.
    reads: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    /// Member nodes named like a tag and a signal or bus field whose base this watch cannot type (a
    /// component's wire), and those of them elaboration read as tags.
    unsure: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    confirmed: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    /// Functions whose body, or a function their body calls, assigns `_`.
    underscored: std.StringHashMapUnmanaged(void) = .empty,
    parents: std.AutoHashMapUnmanaged(api.NodeId, Parent) = .empty,
    /// Per template body, its candidates.
    bodies: std.AutoHashMapUnmanaged(api.NodeId, []const Candidate) = .empty,
    /// Every expression on a candidate's path.
    watched: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    frames: std.AutoHashMapUnmanaged(*Frame, *State) = .empty,
    /// What each name the body being scanned declares is.
    declared: Names = .empty,
    /// `assert` arguments, to tell an `assert` over an unknown value.
    asserted: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    /// Template-frame calls under evaluation, innermost last.
    calls: std.ArrayList(Call) = .empty,

    /// `can_be_simplified` of a call (execute.rs `execute_function_call`): false once its body itself, not
    /// a function it calls, runs a `log` or an `assert` over an unknown value, as `wasm/generate.zig` tells.
    const Call = struct { body: ?*Frame = null, dirty: bool = false };

    pub fn observer(self: *Watch) Observer {
        return .{ .context = self, .begin = begin, .finish = finish, .statement = statement, .enter = enter, .expression = expression };
    }

    /// The `Watch` behind `o`, if it is one.
    pub fn of(o: Observer) ?*Watch {
        if (o.begin != &begin) return null;
        return @ptrCast(@alignCast(o.context));
    }

    /// Whether member node `id`, which elaboration reads as a tag, is one this watch refuses when it is left
    /// in an instance's code.
    pub fn watches(self: *Watch, id: api.NodeId) error{OutOfMemory}!bool {
        if (self.reads.contains(id)) return true;
        if (!self.unsure.contains(id)) return false;
        try self.confirmed.put(self.arena, id, {});
        return true;
    }

    fn begin(raw: *anyopaque, executor: *Executor, frame: *Frame) error{OutOfMemory}!void {
        const self: *Watch = @ptrCast(@alignCast(raw));
        if (self.inner) |o| try o.begin(o.context, executor, frame);
        if (self.program == null) try self.prepare(executor.program);
        const body = executor.templates.items[frame.template].body;
        if (!self.bodies.contains(body)) try self.scan(body);
        const state = try self.arena.create(State);
        state.* = .{ .body = body };
        try self.frames.put(self.arena, frame, state);
    }

    /// The innermost template-frame call whose body `frame` runs, if any.
    fn ownCall(self: *Watch, frame: *Frame) ?*Call {
        if (self.frames.contains(frame) or self.calls.items.len == 0) return null;
        const call = &self.calls.items[self.calls.items.len - 1];
        if (call.body == null) call.body = frame;
        return if (call.body == frame) call else null;
    }

    fn statement(raw: *anyopaque, frame: *Frame, id: api.NodeId) error{OutOfMemory}!void {
        const self: *Watch = @ptrCast(@alignCast(raw));
        if (self.inner) |o| try o.statement(o.context, frame, id);
        const own = self.ownCall(frame);
        if (self.program) |program| switch (program.nodes[id.index()].data) {
            .log_statement => if (own) |call| {
                call.dirty = true;
            },
            .assert_statement => |argument| try self.asserted.put(self.arena, argument, {}),
            else => {},
        };
        const state = self.frames.get(frame) orelse return;
        try state.reached.put(self.arena, id, {});
    }

    fn enter(raw: *anyopaque, frame: *Frame, id: api.NodeId) error{OutOfMemory}!void {
        const self: *Watch = @ptrCast(@alignCast(raw));
        if (self.inner) |o| try o.enter(o.context, frame, id);
        const program = self.program orelse return;
        if (program.nodes[id.index()].data == .call and self.frames.contains(frame)) try self.calls.append(self.arena, .{});
    }

    /// `Analysis::computed`: one known number in every run, or top.
    fn expression(raw: *anyopaque, frame: *Frame, id: api.NodeId, value: Value) error{OutOfMemory}!void {
        const self: *Watch = @ptrCast(@alignCast(raw));
        if (self.inner) |o| try o.expression(o.context, frame, id, value);
        if (self.asserted.contains(id) and (value.cells.len != 1 or value.cells[0].value != .number)) if (self.ownCall(frame)) |call| {
            call.dirty = true;
        };
        const program = self.program orelse return;
        var simplifiable = true;
        if (program.nodes[id.index()].data == .call and self.frames.contains(frame)) {
            const call = self.calls.pop() orelse return;
            simplifiable = !call.dirty;
        }
        if (!self.watched.contains(id)) return;
        const state = self.frames.get(frame) orelse return;
        const new: Computed = if (simplifiable and value.dims.len == 0 and value.cells.len == 1 and value.cells[0].value == .number) .{ .value = value.cells[0].value.number } else .top;
        const entry = try state.computed.getOrPut(self.arena, id);
        if (!entry.found_existing) {
            entry.value_ptr.* = new;
        } else if (entry.value_ptr.* == .value and !(new == .value and new.value == entry.value_ptr.value)) {
            entry.value_ptr.* = .top;
        }
    }

    fn finish(raw: *anyopaque, executor: *Executor, frame: *Frame, index: u32) error{OutOfMemory}!void {
        const self: *Watch = @ptrCast(@alignCast(raw));
        if (self.inner) |o| try o.finish(o.context, executor, frame, index);
        const state = self.frames.get(frame) orelse return;
        _ = self.frames.remove(frame);
        if (self.found != null) return;
        for (self.bodies.get(state.body) orelse &.{}) |candidate| {
            if (candidate.confirm and !self.confirmed.contains(candidate.node)) continue;
            if (!self.survives(state, candidate.statement, 0)) continue;
            const replaced = for (candidate.path) |id| {
                if (state.computed.get(id)) |computed| if (computed == .value) break true;
            } else false;
            if (replaced) continue;
            self.found = .{ .construct = candidate.construct, .span = self.program.?.nodes[candidate.node.index()].span };
            return;
        }
    }

    /// Whether `clean_dead_code` keeps the statement in the instance's code.
    fn survives(self: *Watch, state: *const State, id: api.NodeId, depth: usize) bool {
        if (state.reached.contains(id)) return true;
        if (depth > 256) return false;
        const parent = self.parents.get(id) orelse return false;
        return switch (parent.relation) {
            .block => false,
            .initialization, .loop => self.survives(state, parent.statement, depth + 1),
            // An `if` that ran keeps the branch it took, or both when its condition was unknown.
            .branch => !state.reached.contains(parent.statement) and self.survives(state, parent.statement, depth + 1),
        };
    }

    fn prepare(self: *Watch, program: api.Program) error{OutOfMemory}!void {
        self.program = program;
        var others: std.StringHashMapUnmanaged(void) = .empty;
        var callers: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
        for (program.nodes) |node| switch (node.data) {
            .declaration => |d| {
                for (d.tags) |tag| try self.tags.put(self.arena, program.names[tag.index()], {});
                if (d.kind != .variable and d.kind != .component) try others.put(self.arena, program.names[d.name.index()], {});
            },
            else => {},
        };
        var it = others.keyIterator();
        while (it.next()) |name| if (self.tags.remove(name.*)) try self.shared.put(self.arena, name.*, {});
        var walk: std.ArrayList(api.NodeId) = .empty;
        for (program.nodes) |node| switch (node.data) {
            .bus_definition => |definition| {
                var names: Names = .empty;
                try self.declarations(definition.body, &names);
                try self.fields.put(self.arena, program.names[definition.name.index()], names);
            },
            .template => |definition| try self.wires.put(self.arena, program.names[definition.name.index()], .empty),
            else => {},
        };
        for (program.nodes) |node| if (node.data == .template) {
            try self.declarations(node.data.template.body, self.wires.getPtr(program.names[node.data.template.name.index()]).?);
        };
        // Functions assigning `_`, then every function calling one, until none is added.
        var functions: std.ArrayList(struct { name: []const u8, body: api.NodeId }) = .empty;
        for (program.nodes) |node| if (node.data == .function) try functions.append(self.arena, .{ .name = program.names[node.data.function.name.index()], .body = node.data.function.body });
        for (functions.items) |function| {
            walk.clearRetainingCapacity();
            try walk.append(self.arena, function.body);
            while (walk.pop()) |id| {
                const node = program.nodes[id.index()];
                switch (node.data) {
                    .assignment => |a| if (program.nodes[a.target.index()].data == .underscore) try self.underscored.put(self.arena, function.name, {}),
                    .call => |c| if (program.nodes[c.callee.index()].data == .name) {
                        const callee = program.names[program.nodes[c.callee.index()].data.name.index()];
                        const entry = try callers.getOrPut(self.arena, callee);
                        if (!entry.found_existing) entry.value_ptr.* = .empty;
                        try entry.value_ptr.append(self.arena, function.name);
                    },
                    else => {},
                }
                try children(&walk, self.arena, node);
            }
        }
        var pending: std.ArrayList([]const u8) = .empty;
        var marked = self.underscored.keyIterator();
        while (marked.next()) |name| try pending.append(self.arena, name.*);
        while (pending.pop()) |name| for ((callers.get(name) orelse std.ArrayList([]const u8).empty).items) |caller| {
            if (!(try self.underscored.getOrPut(self.arena, caller)).found_existing) try pending.append(self.arena, caller);
        };
    }

    /// The candidates of a template body: tag reads and calls of functions assigning `_`, each with its
    /// innermost statement and the expressions from that statement down to it.
    fn scan(self: *Watch, body: api.NodeId) error{OutOfMemory}!void {
        var found: std.ArrayList(Candidate) = .empty;
        var path: std.ArrayList(api.NodeId) = .empty;
        self.declared.clearRetainingCapacity();
        if (self.shared.count() > 0) try self.declarations(body, &self.declared);
        try self.scanStatement(body, &found, &path);
        try self.bodies.put(self.arena, body, found.items);
    }

    /// What each name `body` declares is into `names`, `other` for a name declared as two different things.
    fn declarations(self: *Watch, body: api.NodeId, names: *Names) error{OutOfMemory}!void {
        const program = self.program.?;
        var walk: std.ArrayList(api.NodeId) = .empty;
        try walk.append(self.arena, body);
        while (walk.pop()) |id| {
            const node = program.nodes[id.index()];
            const named: ?struct { api.NameId, Declared } = switch (node.data) {
                .declaration => |d| switch (d.kind) {
                    .variable => .{ d.name, .other },
                    // A component's template comes from the calls that create it.
                    .component => if (d.initializer) |value| .{ d.name, self.created(value) } else null,
                    else => .{ d.name, if (d.bus) |bus| switch (program.nodes[bus.index()].data) {
                        .name => |name| .{ .bus = program.names[name.index()] },
                        .call => |c| if (program.nodes[c.callee.index()].data == .name) .{ .bus = program.names[program.nodes[c.callee.index()].data.name.index()] } else .other,
                        else => .other,
                    } else .plain },
                },
                .assignment => |a| assigned: {
                    if (a.kind != .variable) break :assigned null;
                    var target = a.target;
                    while (program.nodes[target.index()].data == .index) target = program.nodes[target.index()].data.index.base;
                    if (program.nodes[target.index()].data != .name) break :assigned null;
                    const kind = self.created(a.value);
                    break :assigned if (kind == .component) .{ program.nodes[target.index()].data.name, kind } else null;
                },
                else => null,
            };
            if (named) |entry_of| {
                const name, const kind = entry_of;
                const entry = try names.getOrPut(self.arena, program.names[name.index()]);
                entry.value_ptr.* = if (entry.found_existing and !same(entry.value_ptr.*, kind)) .other else kind;
            }
            try children(&walk, self.arena, node);
        }
    }

    /// The template `value` creates a component of, as a `component`, else `other`.
    fn created(self: *Watch, value: api.NodeId) Declared {
        const program = self.program.?;
        var call = value;
        if (program.nodes[call.index()].data == .parallel) call = program.nodes[call.index()].data.parallel;
        if (program.nodes[call.index()].data != .call) return .other;
        const callee = program.nodes[program.nodes[call.index()].data.call.callee.index()];
        if (callee.data != .name) return .other;
        const name = program.names[callee.data.name.index()];
        return if (self.wires.contains(name)) .{ .component = name } else .other;
    }

    /// Whether `member` reads a tag: its name only ever names a tag, or no field of its base (a plain
    /// signal, or a bus or bus field of the body being scanned) has its name; `unsure` for a name shared
    /// with a signal or bus field on a base not typed here.
    fn tagRead(self: *Watch, member: @FieldType(@FieldType(api.Node, "data"), "member")) enum { yes, no, unsure } {
        const name = self.program.?.names[member.name.index()];
        if (self.tags.contains(name)) return .yes;
        if (!self.shared.contains(name)) return .no;
        return switch (self.resolve(member.base) orelse return .unsure) {
            .plain => .yes,
            .bus => |bus| if (self.fields.get(bus)) |fields| (if (fields.contains(name)) .no else .yes) else .unsure,
            // A component has no tags of its own: its member is a wire, or a name its template does not declare.
            .component => |template| if (self.wires.get(template).?.contains(name)) .no else .unsure,
            .other => .unsure,
        };
    }

    /// What the signal, bus or bus field `id` reads is, null when not known.
    fn resolve(self: *Watch, id: api.NodeId) ?Declared {
        const program = self.program.?;
        return switch (program.nodes[id.index()].data) {
            .name => |name| self.declared.get(program.names[name.index()]),
            .index => |ix| self.resolve(ix.base),
            .member => |m| switch (self.resolve(m.base) orelse return null) {
                .bus => |bus| (self.fields.get(bus) orelse return null).get(program.names[m.name.index()]),
                .component => |template| wire: {
                    const wire = self.wires.get(template).?.get(program.names[m.name.index()]) orelse return null;
                    break :wire if (wire == .plain or wire == .bus) wire else null;
                },
                .plain, .other => null,
            },
            else => null,
        };
    }

    fn child(self: *Watch, id: api.NodeId, parent: api.NodeId, relation: Relation, found: *std.ArrayList(Candidate), path: *std.ArrayList(api.NodeId)) error{OutOfMemory}!void {
        try self.parents.put(self.arena, id, .{ .statement = parent, .relation = relation });
        try self.scanStatement(id, found, path);
    }

    fn scanStatement(self: *Watch, id: api.NodeId, found: *std.ArrayList(Candidate), path: *std.ArrayList(api.NodeId)) error{OutOfMemory}!void {
        const program = self.program.?;
        switch (program.nodes[id.index()].data) {
            .block => |items| for (items) |item| try self.child(item, id, .block, found, path),
            .initialization => |items| for (items) |item| try self.child(item, id, .initialization, found, path),
            .if_statement => |b| {
                try self.scanExpression(b.condition, id, found, path);
                try self.child(b.yes, id, .branch, found, path);
                if (b.no) |no| try self.child(no, id, .branch, found, path);
            },
            .while_statement => |l| {
                try self.scanExpression(l.condition, id, found, path);
                try self.child(l.body, id, .loop, found, path);
            },
            // `For` is `Block[init, While(cond, Block[body, step])]`: its parts are statements of blocks.
            .for_statement => |l| {
                try self.child(l.initializer, id, .block, found, path);
                try self.scanExpression(l.condition, id, found, path);
                try self.child(l.body, id, .block, found, path);
                try self.child(l.step, id, .block, found, path);
            },
            // A target is no read: only its indexes are expressions (a tag assignment leaves no code).
            .assignment => |a| {
                try self.scanTarget(a.target, id, found, path);
                try self.scanExpression(a.value, id, found, path);
            },
            else => {
                var list: std.ArrayList(api.NodeId) = .empty;
                try children(&list, self.arena, program.nodes[id.index()]);
                for (list.items) |expression_id| try self.scanExpression(expression_id, id, found, path);
            },
        }
    }

    fn scanTarget(self: *Watch, id: api.NodeId, statement_id: api.NodeId, found: *std.ArrayList(Candidate), path: *std.ArrayList(api.NodeId)) error{OutOfMemory}!void {
        switch (self.program.?.nodes[id.index()].data) {
            .index => |ix| {
                try self.scanTarget(ix.base, statement_id, found, path);
                try self.scanExpression(ix.index, statement_id, found, path);
            },
            .member => |m| try self.scanTarget(m.base, statement_id, found, path),
            .tuple => |items| for (items) |item| try self.scanTarget(item, statement_id, found, path),
            else => {},
        }
    }

    fn scanExpression(self: *Watch, id: api.NodeId, statement_id: api.NodeId, found: *std.ArrayList(Candidate), path: *std.ArrayList(api.NodeId)) error{OutOfMemory}!void {
        const program = self.program.?;
        const node = program.nodes[id.index()];
        try path.append(self.arena, id);
        defer _ = path.pop();
        var confirm = false;
        const construct: ?[]const u8 = switch (node.data) {
            .member => |m| switch (self.tagRead(m)) {
                .yes => tag_read,
                .no => null,
                .unsure => unsure: {
                    confirm = true;
                    break :unsure tag_read;
                },
            },
            .call => |c| if (program.nodes[c.callee.index()].data == .name and self.underscored.contains(program.names[program.nodes[c.callee.index()].data.name.index()])) underscore else null,
            else => null,
        };
        if (construct) |text| {
            if (node.data == .member) try (if (confirm) &self.unsure else &self.reads).put(self.arena, id, {});
            try found.append(self.arena, .{ .node = id, .statement = statement_id, .path = try self.arena.dupe(api.NodeId, path.items), .construct = text, .confirm = confirm });
            for (path.items) |on| try self.watched.put(self.arena, on, {});
        }
        var list: std.ArrayList(api.NodeId) = .empty;
        try children(&list, self.arena, node);
        for (list.items) |next| try self.scanExpression(next, statement_id, found, path);
    }
};

/// The expressions and statements under `node`, callees excluded.
fn children(list: *std.ArrayList(api.NodeId), allocator: std.mem.Allocator, node: api.Node) error{OutOfMemory}!void {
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
