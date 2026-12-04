//! B18 lowering, following parser/src/syntax_sugar_remover.rs (`apply_syntactic_sugar`) at the pinned revision.
//! Per template: the anonymous component checks, anonymous components into hoisted component declarations and
//! substitutions, then the tuple checks and multiple substitutions into single ones. Function bodies get the
//! tuple passes. `parallel` around a template call and `template parallel` only steer code generation, so they
//! are dropped. What remains for the semantic and elaboration handlers is `_` as an assignment target.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");

const Data = @FieldType(api.Node, "data");
const AssignmentKind = api.AssignmentKind;
const Allocator = std.mem.Allocator;

/// Nesting limit of the lowering walks, as the semantic walks bound caller-supplied programs.
const max_depth = semantic.max_depth;

pub fn lower(_: ?*anyopaque, allocator: Allocator, program: api.Program, diagnostic: *api.Diagnostic) api.Failure!?api.Owned(api.Program) {
    if (!hasSugar(program)) return null;
    var owned = try api.Owned(api.Program).init(allocator);
    errdefer owned.deinit();
    const arena = owned.arena.allocator();
    const copy = try semantic.copyProgram(arena, program);
    var lowering: Lowering = .{ .arena = arena, .sources = copy.sources, .diagnostic = diagnostic };
    try lowering.nodes.appendSlice(arena, copy.nodes);
    try lowering.names.appendSlice(arena, copy.names);
    for (copy.names, 0..) |name, index| {
        const entry = try lowering.spellings.getOrPut(arena, name);
        if (!entry.found_existing) entry.value_ptr.* = try api.NameId.fromIndex(index);
    }
    try lowering.run(copy.roots);
    owned.value = .{ .sources = copy.sources, .names = lowering.names.items, .nodes = lowering.nodes.items, .roots = copy.roots };
    return owned;
}

/// Whether any construct this lane lowers appears in the node pool.
pub fn hasSugar(program: api.Program) bool {
    for (program.nodes) |node| switch (node.data) {
        .tuple, .underscore, .parallel, .anonymous_component => return true,
        .template => |template| if (template.parallel) return true,
        .assignment => |assignment| if (assignment.target.index() >= program.nodes.len or !isAccess(program.nodes[assignment.target.index()].data)) return true,
        else => {},
    };
    return false;
}

/// A `Variable` of the reference AST: a name with any index and member accesses.
pub fn isAccess(data: Data) bool {
    return switch (data) {
        .name, .index, .member => true,
        else => false,
    };
}

/// Input and output signals of a template in declaration order (`fill_inputs_and_outputs`), repeats kept.
const Signature = struct {
    inputs: std.ArrayList(api.NameId) = .empty,
    outputs: std.ArrayList(api.NameId) = .empty,
};

/// One input assignment of an anonymous component, keyed by signal name.
const Input = struct { name: api.NameId, kind: AssignmentKind, value: api.NodeId };

/// The counter of one loop; `used` once an anonymous component is created in its body, nested loops included.
const Counter = struct { name: api.NameId, used: bool = false };

const Lowering = struct {
    arena: Allocator,
    sources: []const api.Source,
    diagnostic: *api.Diagnostic,
    nodes: std.ArrayList(api.Node) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    spellings: std.StringHashMapUnmanaged(api.NameId) = .empty,
    signatures: std.StringHashMapUnmanaged(Signature) = .empty,
    /// Component declarations hoisted to the front of the template being lowered, in reference order.
    components: std.ArrayList(api.NodeId) = .empty,
    /// `anon_var_{line}_{offset}` counters of the enclosing loops, innermost last. Inside a loop the reference
    /// builds an anonymous component array indexed by the innermost counter.
    loops: std.ArrayList(Counter) = .empty,
    /// Counter declarations and their `= 0` resets, hoisted around `components` in reference order.
    counters: std.ArrayList(api.NodeId) = .empty,
    resets: std.ArrayList(api.NodeId) = .empty,
    depth: u32 = 0,

    fn run(self: *Lowering, roots: []const api.NodeId) api.Failure!void {
        for (roots) |root| {
            const node = try self.get(root);
            if (node.data == .template) try self.collect(node.data.template);
        }
        for (roots) |root| {
            const node = try self.get(root);
            if (node.data != .main) continue;
            const initializer = try self.get(node.data.main.initializer);
            if (initializer.data == .anonymous_component) return self.reject(initializer.span, "The main component cannot contain an anonymous call");
        }
        for (roots) |root| {
            const node = try self.get(root);
            if (node.data == .template and node.data.template.original == null) try self.lowerTemplate(root);
        }
        for (roots) |root| {
            const node = try self.get(root);
            if (node.data == .template and node.data.template.original != null) try self.lowerCopy(roots, root);
        }
        for (roots) |root| if ((try self.get(root)).data == .function) try self.lowerFunction(root);
        // `type_check.rs` (T2063): main is a template call, never a parallel operation, so its `parallel` stays
        // for type checking to report after symbol analysis.
        var kept: ?api.NodeId = null;
        for (roots) |root| {
            const node = try self.get(root);
            if (node.data == .main) kept = node.data.main.initializer;
        }
        try self.dropParallel(kept);
    }

    // ------------------------------------------------------------------ support

    fn get(self: *Lowering, id: api.NodeId) api.Failure!api.Node {
        if (id.index() >= self.nodes.items.len) return self.malformed(null, "node ID outside the node pool");
        return self.nodes.items[id.index()];
    }

    fn append(self: *Lowering, span: api.Span, data: Data) api.Failure!api.NodeId {
        const id = try api.NodeId.fromIndex(self.nodes.items.len);
        try self.nodes.append(self.arena, .{ .span = span, .data = data });
        return id;
    }

    fn spelling(self: *Lowering, id: api.NameId) api.Failure![]const u8 {
        if (id.index() >= self.names.items.len) return self.malformed(null, "name ID outside the name table");
        return self.names.items[id.index()];
    }

    fn intern(self: *Lowering, bytes: []const u8) api.Failure!api.NameId {
        const entry = try self.spellings.getOrPut(self.arena, bytes);
        if (entry.found_existing) return entry.value_ptr.*;
        const id = try api.NameId.fromIndex(self.names.items.len);
        const copy = try self.arena.dupe(u8, bytes);
        entry.key_ptr.* = copy;
        entry.value_ptr.* = id;
        try self.names.append(self.arena, copy);
        return id;
    }

    /// `anonymous_general_error` with a message naming the template, in the diagnostic's arena (without one, `fallback`).
    fn rejectNamed(self: *Lowering, span: api.Span, fallback: []const u8, comptime format: []const u8, args: anytype) api.Failure {
        const arena = self.diagnostic.arena orelse return self.reject(span, fallback);
        const message = try std.fmt.allocPrint(arena, format, args);
        self.diagnostic.* = .{ .kind = .invalid_source, .span = span, .message = message, .arena = arena };
        self.diagnostic.reference = .{ .code = "TAC01", .message = message, .first = .{ .span = span, .message = "This is the anonymous component whose use is not allowed" } };
        return error.InvalidSource;
    }

    fn reject(self: *Lowering, span: ?api.Span, message: []const u8) api.Failure {
        const arena = self.diagnostic.arena;
        self.diagnostic.* = .{ .kind = .invalid_source, .span = span, .message = message, .arena = arena };
        // `tuple_general_error`, `anonymous_inside_condition_error` and `anonymous_general_error` (ast.rs).
        if (span) |at| if (!std.mem.startsWith(u8, message, "Invalid main component")) {
            const tuple = std.mem.indexOf(u8, message, "tuple") != null;
            const label = if (tuple)
                "This is the tuple whose use is not allowed"
            else if (std.mem.eql(u8, message, "An anonymous component cannot be used inside a condition "))
                "This is an anonymous component used inside a condition"
            else
                "This is the anonymous component whose use is not allowed";
            self.diagnostic.reference = .{ .code = if (tuple) "TAC02" else "TAC01", .message = message, .first = .{ .span = at, .message = label } };
        };
        return error.InvalidSource;
    }

    fn malformed(self: *Lowering, span: ?api.Span, message: []const u8) api.Failure {
        self.diagnostic.* = .{ .kind = .invalid_source, .span = span, .message = message };
        return error.InvalidSource;
    }

    fn enter(self: *Lowering, span: api.Span) api.Failure!void {
        if (self.depth >= max_depth) {
            self.diagnostic.* = .{ .kind = .capacity, .span = span, .message = "program nesting exceeds the lowering depth limit" };
            return error.CapacityExceeded;
        }
        self.depth += 1;
    }

    fn leave(self: *Lowering) void {
        self.depth -= 1;
    }

    // ------------------------------------------------------------------ template_data.rs

    fn collect(self: *Lowering, template: @FieldType(Data, "template")) api.Failure!void {
        const entry = try self.signatures.getOrPut(self.arena, try self.spelling(template.name));
        // The merger rejects duplicate definitions later; the first one names the signature.
        if (entry.found_existing) return;
        entry.value_ptr.* = .{};
        try self.wires(template.body, entry.value_ptr);
    }

    fn wires(self: *Lowering, id: api.NodeId, signature: *Signature) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.wires(item, signature),
            .if_statement => |statement| {
                try self.wires(statement.yes, signature);
                if (statement.no) |no| try self.wires(no, signature);
            },
            .while_statement => |loop| try self.wires(loop.body, signature),
            .for_statement => |loop| {
                try self.wires(loop.initializer, signature);
                try self.wires(loop.body, signature);
            },
            .declaration => |declaration| switch (declaration.kind) {
                .signal_input => try signature.inputs.append(self.arena, declaration.name),
                .signal_output => try signature.outputs.append(self.arena, declaration.name),
                else => {},
            },
            else => {},
        }
    }

    // ------------------------------------------------------------------ apply_syntactic_sugar

    /// The arrays lane's copy of main's template: its array parameter declarations, then the lowered body of
    /// the template it copies, whose nodes the wasm and C producers translate for it.
    fn lowerCopy(self: *Lowering, roots: []const api.NodeId, root: api.NodeId) api.Failure!void {
        const definition = (try self.get(root)).data.template;
        const original = for (roots) |other| {
            const node = try self.get(other);
            if (node.data != .template or node.data.template.original != null) continue;
            if (std.mem.eql(u8, self.names.items[node.data.template.name.index()], self.names.items[definition.original.?.index()])) break node.data.template;
        } else return self.lowerTemplate(root);
        const body = (try self.get(definition.body)).data;
        const lowered = (try self.get(original.body)).data;
        const leading = std.math.sub(usize, original.parameters.len, definition.parameters.len) catch return self.lowerTemplate(root);
        if (body != .block or lowered != .block or leading > body.block.len) return self.lowerTemplate(root);
        const items = try std.mem.concat(self.arena, api.NodeId, &.{ body.block[0..leading], lowered.block });
        self.nodes.items[root.index()].data.template.body = try self.append((try self.get(definition.body)).span, .{ .block = items });
        self.nodes.items[root.index()].data.template.parallel = false;
    }

    fn lowerTemplate(self: *Lowering, root: api.NodeId) api.Failure!void {
        const definition = (try self.get(root)).data.template;
        const body = try self.get(definition.body);
        if (body.data != .block) return self.malformed(body.span, "template body is not a block");
        try self.checkAnonymousStatement(definition.body);
        self.components.clearRetainingCapacity();
        self.counters.clearRetainingCapacity();
        self.resets.clearRetainingCapacity();
        const rewritten = try self.anonymousStatement(definition.body);
        const items = (try self.get(rewritten)).data.block;
        const merged = try std.mem.concat(self.arena, api.NodeId, &.{ self.counters.items, self.components.items, self.resets.items, items });
        const hoisted = if (self.components.items.len == 0) rewritten else try self.append(body.span, .{ .block = merged });
        try self.checkTuplesStatement(hoisted);
        const lowered = try self.tuplesStatement(hoisted);
        self.nodes.items[root.index()].data.template.body = lowered;
        self.nodes.items[root.index()].data.template.parallel = false;
    }

    fn lowerFunction(self: *Lowering, root: api.NodeId) api.Failure!void {
        const definition = (try self.get(root)).data.function;
        if (try self.contains(definition.body, .anonymous)) return self.reject((try self.get(definition.body)).span, "Functions cannot contain calls to anonymous templates");
        try self.checkTuplesStatement(definition.body);
        const lowered = try self.tuplesStatement(definition.body);
        self.nodes.items[root.index()].data.function.body = lowered;
    }

    /// `parallel` around a template call becomes the call; any other operand, and main's initializer `kept`,
    /// is left for type checking.
    fn dropParallel(self: *Lowering, kept: ?api.NodeId) api.Failure!void {
        for (self.nodes.items, 0..) |*node, index| {
            if (kept != null and kept.?.index() == index) continue;
            const operand_id = switch (node.data) {
                .parallel => |operand| operand,
                else => continue,
            };
            const operand = try self.get(operand_id);
            if (operand.data != .call) continue;
            const callee = try self.get(operand.data.call.callee);
            if (callee.data != .name) continue;
            if (!self.signatures.contains(try self.spelling(callee.data.name))) continue;
            node.data = operand.data;
        }
    }

    const Sought = enum { anonymous, tuple };

    /// `contains_anonymous_comp` and `contains_tuple` over a statement or an expression.
    fn contains(self: *Lowering, id: api.NodeId, comptime sought: Sought) api.Failure!bool {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        return switch (node.data) {
            .number, .literal, .string, .include, .pragma, .name, .underscore => false,
            .anonymous_component => |anonymous| sought == .anonymous or try self.containsAny(anonymous.arguments, sought) or blk: {
                for (anonymous.inputs) |input| if (try self.contains(input.value, sought)) break :blk true;
                break :blk false;
            },
            .tuple => |items| sought == .tuple or try self.containsAny(items, sought),
            .array_literal, .block, .initialization, .log_statement => |items| self.containsAny(items, sought),
            .unary => |unary| self.contains(unary.operand, sought),
            .binary => |binary| try self.contains(binary.left, sought) or try self.contains(binary.right, sought),
            .conditional => |conditional| try self.contains(conditional.condition, sought) or try self.contains(conditional.yes, sought) or try self.contains(conditional.no, sought),
            .call => |call| self.containsAny(call.arguments, sought),
            .index => |index| try self.contains(index.base, sought) or try self.contains(index.index, sought),
            .member => |member| self.contains(member.base, sought),
            .parallel => |operand| self.contains(operand, sought),
            .declaration => |declaration| try self.containsAny(declaration.dimensions, sought) or
                (if (declaration.initializer) |value| try self.contains(value, sought) else false),
            .assignment => |assignment| try self.contains(assignment.target, sought) or try self.contains(assignment.value, sought),
            .constraint => |constraint| try self.contains(constraint.left, sought) or try self.contains(constraint.right, sought),
            .if_statement => |statement| try self.contains(statement.condition, sought) or try self.contains(statement.yes, sought) or
                (if (statement.no) |no| try self.contains(no, sought) else false),
            .while_statement => |loop| try self.contains(loop.condition, sought) or try self.contains(loop.body, sought),
            .for_statement => |loop| try self.contains(loop.initializer, sought) or try self.contains(loop.condition, sought) or
                try self.contains(loop.step, sought) or try self.contains(loop.body, sought),
            .return_statement => |value| if (value) |expression| self.contains(expression, sought) else false,
            .assert_statement => |value| self.contains(value, sought),
            .template, .function, .bus_definition, .main => false,
        };
    }

    fn containsAny(self: *Lowering, items: []const api.NodeId, comptime sought: Sought) api.Failure!bool {
        for (items) |item| if (try self.contains(item, sought)) return true;
        return false;
    }

    /// Whether an assignment target is a `Variable` (`Substitution`) or `_` (`UnderscoreSubstitution`)
    /// rather than a multiple substitution.
    fn single(self: *Lowering, target: api.NodeId) api.Failure!bool {
        const data = (try self.get(target)).data;
        return isAccess(data) or data == .underscore;
    }

    /// Index expressions of a `Variable` access chain.
    fn indexes(self: *Lowering, id: api.NodeId, out: *std.ArrayList(api.NodeId)) api.Failure!void {
        var current = id;
        while (true) {
            const node = try self.get(current);
            switch (node.data) {
                .index => |index| {
                    try out.append(self.arena, index.index);
                    current = index.base;
                },
                .member => |member| current = member.base,
                else => return,
            }
        }
    }

    fn indexesContain(self: *Lowering, target: api.NodeId, comptime sought: Sought) api.Failure!bool {
        var list: std.ArrayList(api.NodeId) = .empty;
        try self.indexes(target, &list);
        return self.containsAny(list.items, sought);
    }

    // ------------------------------------------------------------------ check_anonymous_components_*

    fn checkAnonymousStatement(self: *Lowering, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .assignment => |assignment| {
                if (!try self.single(assignment.target)) {
                    if (try self.contains(assignment.target, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used in the left side of an assignment");
                } else if (try self.indexesContain(assignment.target, .anonymous)) {
                    return self.reject(node.span, "An anonymous component cannot be used to define a dimension of an array");
                }
                try self.checkAnonymousValue(node.span, assignment.kind, assignment.value);
            },
            // `build_anonymous_component_statement`: `() <== T(...)(...)`.
            .anonymous_component => try self.checkAnonymousExpression(id),
            .if_statement => |statement| {
                if (try self.contains(statement.condition, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used inside a condition ");
                try self.checkAnonymousStatement(statement.yes);
                if (statement.no) |no| try self.checkAnonymousStatement(no);
            },
            .while_statement => |loop| {
                if (try self.contains(loop.condition, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used inside a condition ");
                try self.checkAnonymousStatement(loop.body);
            },
            // `for_into_while`: `{ initializer; while (condition) { body; step; } }`.
            .for_statement => |loop| {
                try self.checkAnonymousStatement(loop.initializer);
                if (try self.contains(loop.condition, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used inside a condition ");
                try self.checkAnonymousStatement(loop.body);
                try self.checkAnonymousStatement(loop.step);
            },
            .log_statement => |arguments| if (try self.containsAny(arguments, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used inside a log"),
            .assert_statement => |value| if (try self.contains(value, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used inside an assert"),
            .return_statement => |value| if (value) |expression| if (try self.contains(expression, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used inside a function "),
            .constraint => |constraint| if (try self.contains(constraint.left, .anonymous) or try self.contains(constraint.right, .anonymous))
                return self.reject(node.span, "An anonymous component cannot be used with operator === "),
            .declaration => |declaration| {
                if (try self.containsAny(declaration.dimensions, .anonymous)) return self.reject(node.span, "An anonymous component cannot be used to define a dimension of an array");
                // A var or component initializer is the reference's `Substitution` with `=`.
                if (declaration.initializer) |value| try self.checkAnonymousValue(node.span, .variable, value);
            },
            .block, .initialization => |items| for (items) |item| try self.checkAnonymousStatement(item),
            else => {},
        }
    }

    fn checkAnonymousValue(self: *Lowering, span: api.Span, kind: AssignmentKind, value: api.NodeId) api.Failure!void {
        if ((kind == .witness_left or kind == .witness_right) and try self.contains(value, .anonymous))
            return self.reject(span, "Anonymous components only admit the use of the operator <==");
        try self.checkAnonymousExpression(value);
    }

    fn checkAnonymousExpression(self: *Lowering, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .name, .index, .member => if (try self.indexesContain(id, .anonymous))
                return self.reject(node.span, "An anonymous component cannot be used to define a dimension of an array"),
            .binary => |binary| if (try self.contains(binary.left, .anonymous) or try self.contains(binary.right, .anonymous))
                return self.reject(node.span, "An anonymous component cannot be used in the middle of an operation "),
            .unary => |unary| if (try self.contains(unary.operand, .anonymous))
                return self.reject(node.span, "An anonymous component cannot be used in the middle of an operation "),
            .conditional => if (try self.contains(id, .anonymous))
                return self.reject(node.span, "An anonymous component cannot be used inside an inline switch "),
            .call => |call| if (try self.containsAny(call.arguments, .anonymous))
                return self.reject(node.span, "An anonymous component cannot be used as a parameter in a template call "),
            .anonymous_component => |anonymous| {
                if (try self.containsAny(anonymous.arguments, .anonymous))
                    return self.reject(node.span, "An anonymous component cannot be used as a parameter in a template call ");
                for (anonymous.inputs) |input| try self.checkAnonymousExpression(input.value);
            },
            .tuple, .array_literal => |items| for (items) |item| try self.checkAnonymousExpression(item),
            .parallel => |operand_id| {
                const operand = try self.get(operand_id);
                const call = operand.data == .call;
                if (!call and operand.data != .anonymous_component and try self.contains(operand_id, .anonymous))
                    return self.reject(node.span, "Bad use of parallel operator in combination with anonymous components ");
                if (call and try self.contains(operand_id, .anonymous))
                    return self.reject(node.span, "An anonymous component cannot be used as a parameter in a template call ");
            },
            else => {},
        }
    }

    // ------------------------------------------------------------------ remove_anonymous_from_*

    fn anonymousStatement(self: *Lowering, id: api.NodeId) api.Failure!api.NodeId {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .assignment => |assignment| {
                var statements: std.ArrayList(api.NodeId) = .empty;
                const value = try self.anonymousExpression(assignment.value, &statements);
                if (value == assignment.value) return id;
                var rewritten = assignment;
                rewritten.value = value;
                try statements.append(self.arena, try self.append(node.span, .{ .assignment = rewritten }));
                return self.append(node.span, .{ .block = statements.items });
            },
            .anonymous_component => {
                // `() <== outputs`, left for the tuple passes as the reference does.
                var statements: std.ArrayList(api.NodeId) = .empty;
                const value = try self.anonymousExpression(id, &statements);
                const target = try self.append(node.span, .{ .tuple = &.{} });
                try statements.append(self.arena, try self.append(node.span, .{ .assignment = .{ .kind = .constrain_left, .target = target, .value = value } }));
                return self.append(node.span, .{ .block = statements.items });
            },
            .declaration => |declaration| {
                const value = declaration.initializer orelse return id;
                if (!try self.contains(value, .anonymous)) return id;
                // `split_declaration_into_single_nodes`: the declaration, then `name = value`.
                var bare = declaration;
                bare.initializer = null;
                const declared = try self.append(node.span, .{ .declaration = bare });
                const target = try self.append(node.span, .{ .name = declaration.name });
                const assigned = try self.append(node.span, .{ .assignment = .{ .kind = .variable, .target = target, .value = value } });
                const items = try self.arena.dupe(api.NodeId, &.{ declared, try self.anonymousStatement(assigned) });
                return self.append(node.span, .{ .initialization = items });
            },
            .if_statement => |statement| {
                var rewritten = statement;
                rewritten.yes = try self.anonymousStatement(statement.yes);
                if (statement.no) |no| rewritten.no = try self.anonymousStatement(no);
                if (rewritten.yes == statement.yes and rewritten.no == statement.no) return id;
                return self.append(node.span, .{ .if_statement = rewritten });
            },
            .block => |items| return self.anonymousItems(id, node.span, items, false),
            .initialization => |items| return self.anonymousItems(id, node.span, items, true),
            .while_statement => |loop| {
                var rewritten = loop;
                rewritten.body = try self.loopBody(node.span, loop.body);
                if (rewritten.body == loop.body) return id;
                return self.append(node.span, .{ .while_statement = rewritten });
            },
            .for_statement => |loop| {
                // `for_into_while`: the loop is a `while` at the `for` statement's position.
                // An anonymous component in the step: the reference's form, the step after the body under a `while`.
                if (try self.contains(loop.step, .anonymous)) {
                    const body = try self.append((try self.get(loop.body)).span, .{ .block = try self.arena.dupe(api.NodeId, &.{ loop.body, loop.step }) });
                    const looped = try self.append(node.span, .{ .while_statement = .{ .condition = loop.condition, .body = body } });
                    return self.anonymousStatement(try self.append(node.span, .{ .block = try self.arena.dupe(api.NodeId, &.{ loop.initializer, looped }) }));
                }
                var rewritten = loop;
                rewritten.initializer = try self.anonymousStatement(loop.initializer);
                rewritten.body = try self.loopBody(node.span, loop.body);
                if (std.meta.eql(rewritten, loop)) return id;
                return self.append(node.span, .{ .for_statement = rewritten });
            },
            else => return id,
        }
    }

    /// The `While` case of `remove_anonymous_from_statement`: a body creating anonymous components gets the
    /// loop's counter, declared and reset to zero before the template body and incremented after each pass.
    fn loopBody(self: *Lowering, span: api.Span, body: api.NodeId) api.Failure!api.NodeId {
        if (span.source.index() >= self.sources.len) return self.malformed(span, "span names an unknown source");
        const bytes = self.sources[span.source.index()].bytes;
        if (span.start > bytes.len) return self.malformed(span, "span outside its source");
        const line = std.mem.count(u8, bytes[0..span.start], "\n") + 1;
        const name = try self.intern(try std.fmt.allocPrint(self.arena, "anon_var_{d}_{d}", .{ line, span.start }));
        try self.loops.append(self.arena, .{ .name = name });
        // The reference declares a loop's counter before those of the loops inside it.
        const before = self.counters.items.len;
        const rewritten = self.anonymousStatement(body) catch |err| {
            _ = self.loops.pop();
            return err;
        };
        const counter = self.loops.pop().?;
        if (!counter.used) return rewritten;
        if (self.loops.items.len > 0) self.loops.items[self.loops.items.len - 1].used = true;
        // The reference declares the counter with `build_declaration`, without the parser's zero store.
        try self.counters.insert(self.arena, before, try self.append(span, .{ .declaration = .{ .kind = .variable, .name = name, .dimensions = &.{}, .initializer = null } }));
        const zero = try self.append(span, .{ .literal = .{ .little_endian = @splat(0) } });
        try self.resets.append(self.arena, try self.append(span, .{ .assignment = .{ .kind = .variable, .target = try self.append(span, .{ .name = name }), .value = zero } }));
        var one: [32]u8 = @splat(0);
        one[0] = 1;
        const read = try self.append(span, .{ .name = name });
        const sum = try self.append(span, .{ .binary = .{ .op = .add, .left = read, .right = try self.append(span, .{ .literal = .{ .little_endian = one } }) } });
        const increment = try self.append(span, .{ .assignment = .{ .kind = .variable, .target = try self.append(span, .{ .name = name }), .value = sum } });
        return self.append(span, .{ .block = try self.arena.dupe(api.NodeId, &.{ rewritten, increment }) });
    }

    fn anonymousItems(self: *Lowering, id: api.NodeId, span: api.Span, items: []const api.NodeId, initialization: bool) api.Failure!api.NodeId {
        const rewritten = try self.arena.alloc(api.NodeId, items.len);
        var changed = false;
        for (items, rewritten) |item, *out| {
            out.* = try self.anonymousStatement(item);
            changed = changed or out.* != item;
        }
        if (!changed) return id;
        return self.append(span, if (initialization) .{ .initialization = rewritten } else .{ .block = rewritten });
    }

    /// The expression with its anonymous components replaced by their outputs; the statements creating them
    /// go to `statements` and their declarations to `components`.
    fn anonymousExpression(self: *Lowering, id: api.NodeId, statements: *std.ArrayList(api.NodeId)) api.Failure!api.NodeId {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .array_literal, .tuple => |items| {
                const rewritten = try self.arena.alloc(api.NodeId, items.len);
                var changed = false;
                for (items, rewritten) |item, *out| {
                    out.* = try self.anonymousExpression(item, statements);
                    changed = changed or out.* != item;
                }
                if (!changed) return id;
                return self.append(node.span, if (node.data == .tuple) .{ .tuple = rewritten } else .{ .array_literal = rewritten });
            },
            .anonymous_component => |anonymous| return self.instantiate(node.span, anonymous, statements),
            // `make_anonymous_parallel`: the flag only reaches code generation.
            .parallel => |operand| {
                const inner = try self.get(operand);
                if (inner.data != .anonymous_component) return id;
                return self.instantiate(inner.span, inner.data.anonymous_component, statements);
            },
            else => return id,
        }
    }

    fn instantiate(self: *Lowering, span: api.Span, anonymous_data: @FieldType(Data, "anonymous_component"), statements: *std.ArrayList(api.NodeId)) api.Failure!api.NodeId {
        const template_name = try self.spelling(anonymous_data.template);
        const signature = self.signatures.getPtr(template_name) orelse
            return self.rejectNamed(span, "The template of this anonymous component does not exist", "The template {s} does not exist", .{template_name});

        // `{template}_{line}_{offset}`, the line one-based and the offset in bytes from the start of the file.
        if (span.source.index() >= self.sources.len) return self.malformed(span, "span names an unknown source");
        const bytes = self.sources[span.source.index()].bytes;
        if (span.start > bytes.len) return self.malformed(span, "span outside its source");
        const line = std.mem.count(u8, bytes[0..span.start], "\n") + 1;
        const instance = try self.intern(try std.fmt.allocPrint(self.arena, "{s}_{d}_{d}", .{ template_name, line, span.start }));

        // Inside a loop, `{instance}[anon_var]` of an anonymous component array; otherwise a plain component.
        const counter: ?api.NameId = if (self.loops.items.len == 0) null else blk: {
            const innermost = &self.loops.items[self.loops.items.len - 1];
            innermost.used = true;
            break :blk innermost.name;
        };
        const dimensions: []const api.NodeId = if (counter) |name| try self.arena.dupe(api.NodeId, &.{try self.append(span, .{ .name = name })}) else &.{};
        try self.components.append(self.arena, try self.append(span, .{ .declaration = .{ .kind = .component, .name = instance, .dimensions = dimensions, .initializer = null, .anonymous = counter != null } }));
        var sequence: std.ArrayList(api.NodeId) = .empty;
        const callee = try self.append(span, .{ .name = anonymous_data.template });
        const call = try self.append(span, .{ .call = .{ .callee = callee, .arguments = anonymous_data.arguments } });
        try sequence.append(self.arena, try self.append(span, .{ .assignment = .{ .kind = .variable, .target = try self.cell(span, instance, counter), .value = call } }));

        // Inputs go through a map ordered by signal name (a `BTreeMap`), a later repeat replacing an earlier one.
        var inputs: std.ArrayList(Input) = .empty;
        const named = anonymous_data.inputs.len > 0 and anonymous_data.inputs[0].name != null;
        if (named) {
            const distinct = try self.countDistinct(signature.inputs.items);
            if (distinct != anonymous_data.inputs.len) return self.reject(span, "The number of template input signals must coincide with the number of input parameters ");
            for (anonymous_data.inputs) |input| {
                if (input.kind != .constrain_left) return self.reject(span, "Anonymous components only admit the use of the operator <==");
                const name = input.name orelse return self.malformed(span, "anonymous component inputs mix named and positional ones");
                if (!try self.declares(signature.inputs.items, name))
                    return self.rejectNamed(span, "The template does not have an input signal with this name", "The template {s} does not have an input signal named {s}", .{ template_name, try self.spelling(name) });
                try self.insert(&inputs, .{ .name = name, .kind = input.kind, .value = input.value });
            }
            if (distinct != inputs.items.len) return self.reject(span, "The number of template input signals must coincide with the number of input parameters ");
        } else {
            if (signature.inputs.items.len != anonymous_data.inputs.len) return self.reject(span, "The number of template input signals must coincide with the number of input parameters ");
            for (anonymous_data.inputs, signature.inputs.items) |input, name|
                try self.insert(&inputs, .{ .name = name, .kind = .constrain_left, .value = input.value });
        }
        const Order = struct {
            lowering: *Lowering,
            fn less(context: @This(), a: Input, b: Input) bool {
                return std.mem.order(u8, context.lowering.names.items[a.name.index()], context.lowering.names.items[b.name.index()]) == .lt;
            }
        };
        std.mem.sort(Input, inputs.items, Order{ .lowering = self }, Order.less);
        for (inputs.items) |input| {
            const value = try self.anonymousExpression(input.value, &sequence);
            const target = try self.access(span, instance, counter, input.name);
            try sequence.append(self.arena, try self.append(span, .{ .assignment = .{ .kind = input.kind, .target = target, .value = value } }));
        }
        try statements.append(self.arena, try self.append(span, .{ .block = sequence.items }));

        // One output is its access; any other count is the tuple of them.
        const outputs = signature.outputs.items;
        if (outputs.len == 1) return self.access(span, instance, counter, outputs[0]);
        const values = try self.arena.alloc(api.NodeId, outputs.len);
        for (outputs, values) |output, *value| value.* = try self.access(span, instance, counter, output);
        return self.append(span, .{ .tuple = values });
    }

    /// `instance`, or `instance[counter]` inside a loop.
    fn cell(self: *Lowering, span: api.Span, instance: api.NameId, counter: ?api.NameId) api.Failure!api.NodeId {
        const base = try self.append(span, .{ .name = instance });
        const name = counter orelse return base;
        return self.append(span, .{ .index = .{ .base = base, .index = try self.append(span, .{ .name = name }) } });
    }

    fn access(self: *Lowering, span: api.Span, instance: api.NameId, counter: ?api.NameId, signal: api.NameId) api.Failure!api.NodeId {
        return self.append(span, .{ .member = .{ .base = try self.cell(span, instance, counter), .name = signal } });
    }

    fn same(self: *Lowering, a: api.NameId, b: api.NameId) api.Failure!bool {
        return std.mem.eql(u8, try self.spelling(a), try self.spelling(b));
    }

    fn declares(self: *Lowering, names: []const api.NameId, name: api.NameId) api.Failure!bool {
        for (names) |candidate| if (try self.same(candidate, name)) return true;
        return false;
    }

    fn countDistinct(self: *Lowering, names: []const api.NameId) api.Failure!usize {
        var count: usize = 0;
        for (names, 0..) |name, index| {
            if (!try self.declares(names[0..index], name)) count += 1;
        }
        return count;
    }

    fn insert(self: *Lowering, inputs: *std.ArrayList(Input), input: Input) api.Failure!void {
        for (inputs.items) |*existing| if (try self.same(existing.name, input.name)) {
            existing.* = input;
            return;
        };
        try inputs.append(self.arena, input);
    }

    // ------------------------------------------------------------------ check_tuples_*

    fn checkTuplesStatement(self: *Lowering, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .assignment => |assignment| {
                if (!try self.single(assignment.target)) {
                    try self.checkTuplesExpression(assignment.target);
                } else if (try self.indexesContain(assignment.target, .tuple)) {
                    return self.reject(node.span, "A tuple cannot be used to define a dimension of an array");
                }
                try self.checkTuplesExpression(assignment.value);
            },
            .if_statement => |statement| {
                if (try self.contains(statement.condition, .tuple)) return self.reject(node.span, "A tuple cannot be used inside a condition ");
                try self.checkTuplesStatement(statement.yes);
                if (statement.no) |no| try self.checkTuplesStatement(no);
            },
            .while_statement => |loop| {
                if (try self.contains(loop.condition, .tuple)) return self.reject(node.span, "A tuple cannot be used inside a condition ");
                try self.checkTuplesStatement(loop.body);
            },
            .for_statement => |loop| {
                try self.checkTuplesStatement(loop.initializer);
                if (try self.contains(loop.condition, .tuple)) return self.reject(node.span, "A tuple cannot be used inside a condition ");
                try self.checkTuplesStatement(loop.body);
                try self.checkTuplesStatement(loop.step);
            },
            .log_statement => |arguments| for (arguments) |argument| try self.checkTuplesExpression(argument),
            .assert_statement => |value| if (try self.contains(value, .tuple)) return self.reject(node.span, "A tuple cannot be used in a return "),
            .return_statement => |value| if (value) |expression| if (try self.contains(expression, .tuple)) return self.reject(node.span, "A tuple cannot be used inside a function "),
            .constraint => |constraint| if (try self.contains(constraint.left, .tuple) or try self.contains(constraint.right, .tuple))
                return self.reject(node.span, "A tuple cannot be used with the operator === "),
            .declaration => |declaration| {
                if (try self.containsAny(declaration.dimensions, .tuple)) return self.reject(node.span, "A tuple cannot be used to define a dimension of an array ");
                if (declaration.initializer) |value| try self.checkTuplesExpression(value);
            },
            .block, .initialization => |items| for (items) |item| try self.checkTuplesStatement(item),
            else => {},
        }
    }

    fn checkTuplesExpression(self: *Lowering, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .array_literal => |items| if (try self.containsAny(items, .tuple)) return self.reject(node.span, "A tuple cannot be used to define a dimension of an array "),
            .name, .index, .member => if (try self.indexesContain(id, .tuple)) return self.reject(node.span, "A tuple cannot be used to define a dimension of an array"),
            .binary => |binary| if (try self.contains(binary.left, .tuple) or try self.contains(binary.right, .tuple))
                return self.reject(node.span, "A tuple cannot be used in the middle of an operation"),
            .unary => |unary| if (try self.contains(unary.operand, .tuple)) return self.reject(node.span, "A tuple cannot be used in the middle of an operation"),
            .conditional => if (try self.contains(id, .tuple)) return self.reject(node.span, "A tuple cannot be used inside an inline switch"),
            .call => |call| if (try self.containsAny(call.arguments, .tuple)) return self.reject(node.span, "A tuple cannot be used as a parameter of a function call"),
            .anonymous_component => return self.malformed(node.span, "an anonymous component survived its lowering"),
            .tuple => |items| for (items) |item| try self.checkTuplesExpression(item),
            .parallel => |operand| if (try self.contains(operand, .tuple)) return self.reject(node.span, "A tuple cannot be used in a parallel operator "),
            else => {},
        }
    }

    // ------------------------------------------------------------------ remove_tuples_from_*

    fn tuplesStatement(self: *Lowering, id: api.NodeId) api.Failure!api.NodeId {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .assignment => |assignment| {
                if (try self.single(assignment.target)) {
                    if ((try self.get(try self.flatten(assignment.value))).data == .tuple) return self.reject(node.span, "Left-side of the statement is not a tuple");
                    return id;
                }
                const left_id = try self.flatten(assignment.target);
                const right_id = try self.flatten(assignment.value);
                const left = try self.get(left_id);
                const right = try self.get(right_id);
                if (left.data == .tuple and right.data == .tuple) {
                    const targets = left.data.tuple;
                    const values = right.data.tuple;
                    if (targets.len != values.len) {
                        if (targets.len > 0) return self.reject(node.span, "The number of elements in both tuples does not coincide");
                        return self.reject(node.span, "This expression must be in the right side of an assignment");
                    }
                    const singles = try self.arena.alloc(api.NodeId, targets.len);
                    for (targets, values, singles) |target, value, *out| {
                        const element = try self.get(target);
                        if (!isAccess(element.data) and element.data != .underscore) return self.reject(node.span, "The elements of the receiving tuple must be signals or variables.");
                        out.* = try self.append(element.span, .{ .assignment = .{ .kind = assignment.kind, .target = target, .value = value } });
                    }
                    return self.append(node.span, .{ .block = singles });
                }
                if (left.data == .tuple or isAccess(left.data)) return self.reject(right.span, "This expression must be a tuple or an anonymous component");
                return self.reject(left.span, "This expression must be a tuple, a component, a signal or a variable ");
            },
            .declaration => |declaration| {
                const value = declaration.initializer orelse return id;
                if ((try self.get(try self.flatten(value))).data == .tuple) return self.reject(node.span, "Left-side of the statement is not a tuple");
                return id;
            },
            .if_statement => |statement| {
                var rewritten = statement;
                rewritten.yes = try self.tuplesStatement(statement.yes);
                if (statement.no) |no| rewritten.no = try self.tuplesStatement(no);
                if (rewritten.yes == statement.yes and rewritten.no == statement.no) return id;
                return self.append(node.span, .{ .if_statement = rewritten });
            },
            .while_statement => |loop| {
                var rewritten = loop;
                rewritten.body = try self.tuplesStatement(loop.body);
                if (rewritten.body == loop.body) return id;
                return self.append(node.span, .{ .while_statement = rewritten });
            },
            .for_statement => |loop| {
                var rewritten = loop;
                rewritten.initializer = try self.tuplesStatement(loop.initializer);
                rewritten.body = try self.tuplesStatement(loop.body);
                rewritten.step = try self.tuplesStatement(loop.step);
                if (std.meta.eql(rewritten, loop)) return id;
                return self.append(node.span, .{ .for_statement = rewritten });
            },
            .log_statement => |arguments| {
                var expanded: std.ArrayList(api.NodeId) = .empty;
                for (arguments) |argument| try self.logArgument(argument, &expanded);
                if (std.mem.eql(api.NodeId, expanded.items, arguments)) return id;
                return self.append(node.span, .{ .log_statement = expanded.items });
            },
            .block, .initialization => |items| {
                const rewritten = try self.arena.alloc(api.NodeId, items.len);
                var changed = false;
                for (items, rewritten) |item, *out| {
                    out.* = try self.tuplesStatement(item);
                    changed = changed or out.* != item;
                }
                if (!changed) return id;
                return self.append(node.span, if (node.data == .block) .{ .block = rewritten } else .{ .initialization = rewritten });
            },
            else => return id,
        }
    }

    /// `remove_tuple_from_expression`: nested tuples spliced into one.
    fn flatten(self: *Lowering, id: api.NodeId) api.Failure!api.NodeId {
        const node = try self.get(id);
        if (node.data != .tuple) return id;
        try self.enter(node.span);
        defer self.leave();
        var items: std.ArrayList(api.NodeId) = .empty;
        var changed = false;
        for (node.data.tuple) |item| {
            const flat = try self.flatten(item);
            const inner = try self.get(flat);
            if (inner.data == .tuple) {
                try items.appendSlice(self.arena, inner.data.tuple);
                changed = true;
            } else {
                try items.append(self.arena, flat);
                changed = changed or flat != item;
            }
        }
        if (!changed) return id;
        return self.append(node.span, .{ .tuple = items.items });
    }

    /// `separate_tuple_for_logcall`: a tuple argument prints as `(`, its elements, `)`.
    fn logArgument(self: *Lowering, id: api.NodeId, out: *std.ArrayList(api.NodeId)) api.Failure!void {
        const node = try self.get(id);
        if (node.data != .tuple) return out.append(self.arena, id);
        try self.enter(node.span);
        defer self.leave();
        try out.append(self.arena, try self.text(node.span, node.span.start));
        for (node.data.tuple) |item| try self.logArgument(item, out);
        try out.append(self.arena, try self.text(node.span, node.span.end - 1));
    }

    /// A `string` node printing the one source byte at `at` (a tuple's parenthesis): log strings print their
    /// span without its first and last byte.
    fn text(self: *Lowering, span: api.Span, at: u32) api.Failure!api.NodeId {
        if (span.source.index() >= self.sources.len or at == 0 or at + 2 > self.sources[span.source.index()].bytes.len or span.end <= span.start)
            return self.malformed(span, "tuple span outside its source");
        return self.append(span, .{ .string = .{ .source = span.source, .start = at - 1, .end = at + 2 } });
    }
};
