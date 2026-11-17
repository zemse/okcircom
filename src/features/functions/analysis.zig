//! B16 semantic handler: functions, `return`, `while` and `for` through every analyzer walk, following
//! type_analysis at the pinned revision (functions_free_of_template_elements.rs,
//! functions_all_paths_with_return_statement.rs, signal_declaration_analysis.rs, type_given_function.rs,
//! and the `While` cases of symbol_analysis.rs, type_check.rs and unknown_known_analysis.rs).
//!
//! `for (init; cond; step) body` is the reference's `Block[init, While(cond, Block[body, step])]`
//! (ast_shortcuts::for_into_while), so it opens a scope and runs `step` in the body's scope.
const std = @import("std");
const api = @import("api");
const semantic = @import("semantic");

const Analyzer = semantic.Analyzer;
const Visit = semantic.Visit;
const Outcome = semantic.Outcome;
const Folded = @FieldType(Outcome, "folded");
const Exit = @FieldType(Outcome, "exit");
const Data = @FieldType(api.Node, "data");

fn Pointee(comptime field: []const u8) type {
    return @typeInfo(@FieldType(Visit, field)).pointer.child;
}

fn Entry(comptime Scope: type) type {
    return @typeInfo(@FieldType(@FieldType(Scope, "entries"), "items")).pointer.child;
}

const Named = Pointee("symbols");
const Typed = Pointee("types");
const Tagged = Pointee("tag");
const TaggedEntry = Entry(Tagged);
const KnownnessState = @FieldType(Visit, "knownness");

/// A type-checked function specialization (`CallRegister`): argument dimensions to returned dimensions.
const Instance = struct { function: api.NodeId, dimensions: []const u32, returns: u32 };

/// Per-analysis typing state, reset when the first function definition of an analysis is offered. Only
/// the `types` walk of a program with functions reads it.
const State = struct {
    analyzer: ?*Analyzer = null,
    instances: std.ArrayList(Instance) = .empty,
    /// Dimensions of the function body being typed (`analysis_information.return_type`).
    returning: ?u32 = null,
};

threadlocal var state: State = .{};

pub const handler: semantic.Handler = .{ .definition = definition, .node = node, .phase = phase };

/// A loop as the reference sees it after `for_into_while`.
const Loop = struct {
    initializer: ?api.NodeId,
    condition: api.NodeId,
    step: ?api.NodeId,
    body: api.NodeId,

    fn of(data: Data) ?Loop {
        return switch (data) {
            .while_statement => |loop| .{ .initializer = null, .condition = loop.condition, .step = null, .body = loop.body },
            .for_statement => |loop| .{ .initializer = loop.initializer, .condition = loop.condition, .step = loop.step, .body = loop.body },
            else => null,
        };
    }
};

// ------------------------------------------------------------------ resolution

/// The function root named `name` (canonical), if any.
pub fn functionNamed(analyzer: *Analyzer, name: api.NameId) api.Failure!?api.NodeId {
    for (analyzer.program.roots) |root| {
        const definition_node = try analyzer.get(root);
        if (definition_node.data != .function) continue;
        if (try analyzer.canon(definition_node.data.function.name, definition_node.span) == name) return root;
    }
    return null;
}

/// The function a call resolves to; null for templates and unknown names, which the core reports.
fn callTarget(analyzer: *Analyzer, call: @FieldType(Data, "call")) api.Failure!?api.NodeId {
    const callee = try analyzer.get(call.callee);
    if (callee.data != .name) return null;
    const name = try analyzer.canon(callee.data.name, callee.span);
    if (analyzer.template(name) != null) return null;
    return functionNamed(analyzer, name);
}

fn firstFunction(analyzer: *Analyzer) api.Failure!?api.NodeId {
    for (analyzer.program.roots) |root| {
        if ((try analyzer.get(root)).data == .function) return root;
    }
    return null;
}

// ------------------------------------------------------------------ definitions

/// Accepts a function root and checks its shape and the merger's duplicate callables; its
/// `symbol_analysis`, `free_of_template_elements` and `all_paths_with_return_check` run in `phase`.
fn definition(_: ?*anyopaque, analyzer: *Analyzer, id: api.NodeId) api.Failure!bool {
    const root = try analyzer.get(id);
    if (root.data != .function) return false;
    if (try firstFunction(analyzer) == id) state = .{ .analyzer = analyzer };
    const function = root.data.function;
    const name = try analyzer.canon(function.name, root.span);
    const body = try analyzer.get(function.body);
    if (body.data != .block) return analyzer.malformed(body.span, "function body is not a block");
    try analyzer.statementShape(function.body);
    // `program_merger`: one namespace for templates, functions and buses.
    for (analyzer.program.roots) |other| {
        if (other == id) break;
        const prior = try analyzer.get(other);
        const prior_name = switch (prior.data) {
            .template => |template| template.name,
            .function => |callable| callable.name,
            .bus_definition => |bus| bus.name,
            else => continue,
        };
        if (try analyzer.canon(prior_name, prior.span) == name) return analyzer.rejectDetail(.same_symbol_declared_twice, root.span, "T2008: duplicated callable symbol", .{ .name = analyzer.program.names[function.name.index()] });
    }
    for (analyzer.program.roots) |other| {
        const later = try analyzer.get(other);
        if (later.data == .template and other.index() > id.index() and try analyzer.canon(later.data.template.name, later.span) == name)
            return analyzer.rejectDetail(.same_symbol_declared_twice, later.span, "T2008: duplicated callable symbol", .{ .name = analyzer.program.names[function.name.index()] });
    }
    return true;
}

/// Each function's `analyze_symbols`.
fn functionSymbols(analyzer: *Analyzer, root: api.Node) api.Failure!void {
    const function = root.data.function;
    var scope: Named = .{};
    try scope.push(analyzer.scratch);
    try analyzer.symbolParameters(&scope, function.parameters, root.span);
    for ((try analyzer.get(function.body)).data.block) |item| try analyzer.symbolStatement(&scope, item);
}

/// `free_of_template_elements`, then `all_paths_with_return_check`.
fn functionLevel(analyzer: *Analyzer, root: api.Node) api.Failure!void {
    const function = root.data.function;
    try freeStatement(analyzer, function.body);
    if (!try allPathsReturn(analyzer, function.body))
        try analyzer.note(.function_return_error, root.span, "T2015: there are paths without return in this function", .{ .title = "In {name} there are paths without return", .name = analyzer.program.names[function.name.index()] });
}

fn templateElement(analyzer: *Analyzer, span: api.Span) api.Failure!void {
    return analyzer.note(.undefined_function, span, "T2001: template elements and operators are not allowed inside functions", .{});
}

/// A signal, component or bus declared in a function: T2001 with its declaration texts.
fn templateDeclaration(analyzer: *Analyzer, span: api.Span) api.Failure!void {
    return analyzer.note(.undefined_function, span, "T2001: template elements and operators are not allowed inside functions", .{ .title = "Template elements declared inside the function", .label = "Declaring template element" });
}

/// `functions_free_of_template_elements.rs`.
fn freeStatement(analyzer: *Analyzer, id: api.NodeId) api.Failure!void {
    const item = try analyzer.get(id);
    try analyzer.enter(item.span);
    defer analyzer.leave();
    switch (item.data) {
        .if_statement => |branch| {
            try freeExpression(analyzer, branch.condition);
            try freeStatement(analyzer, branch.yes);
            if (branch.no) |no| try freeStatement(analyzer, no);
        },
        .while_statement, .for_statement => {
            const loop = Loop.of(item.data).?;
            if (loop.initializer) |initializer| try freeStatement(analyzer, initializer);
            try freeExpression(analyzer, loop.condition);
            try freeStatement(analyzer, loop.body);
            if (loop.step) |step| try freeStatement(analyzer, step);
        },
        .block => |items| for (try analyzer.statements(items)) |unit| {
            const first = try analyzer.get(unit[0]);
            if (unit.len > 1 and first.data == .declaration and isSignal(first.data.declaration)) {
                try templateDeclaration(analyzer, first.span);
            } else for (unit) |statement| try freeStatement(analyzer, statement);
        },
        // A signal declaration statement is one report, whatever it declares.
        .initialization => |items| for (items) |statement| {
            const first = try analyzer.get(statement);
            if (first.data == .declaration and isSignal(first.data.declaration)) return templateDeclaration(analyzer, item.span);
            try freeStatement(analyzer, statement);
        },
        .declaration => |declaration| {
            if (declaration.kind != .variable) {
                try templateDeclaration(analyzer, item.span);
                // A component's initializing substitution.
                if (declaration.initializer) |value| try freeExpression(analyzer, value);
                // A bus declaration's `a = B()` substitution: the `BusCall` inside one `UniformArray` per dimension,
                // so the bus type is T2001 again, then the dimensions innermost first.
                const bus = declaration.bus orelse return;
                try templateDeclaration(analyzer, (try analyzer.get(bus)).span);
                var index = declaration.dimensions.len;
                while (index > 0) {
                    index -= 1;
                    try freeExpression(analyzer, declaration.dimensions[index]);
                }
                return;
            }
            for (declaration.dimensions) |dimension| try freeExpression(analyzer, dimension);
            if (declaration.initializer) |value| try freeExpression(analyzer, value);
        },
        .assignment => |assignment| {
            if (assignment.kind != .variable) try templateElement(analyzer, item.span);
            // `analyse_access`: a member of the target is reported at the statement.
            if (semantic.isAccess((try analyzer.get(assignment.target)).data)) {
                const access = try analyzer.path(assignment.target);
                for (access.before) |index| try freeExpression(analyzer, index);
                if (access.member != null) try analyzer.note(.undefined_function, item.span, "T2001: template elements and operators are not allowed inside functions", .{ .title = "Function uses component operators" });
                for (access.after) |index| try freeExpression(analyzer, index);
            } else try freeExpression(analyzer, assignment.target);
            try freeExpression(analyzer, assignment.value);
        },
        .constraint => |constraint| {
            try templateElement(analyzer, item.span);
            try freeExpression(analyzer, constraint.left);
            try freeExpression(analyzer, constraint.right);
        },
        .log_statement => |arguments| for (arguments) |argument| {
            if ((try analyzer.get(argument)).data != .string) try freeExpression(analyzer, argument);
        },
        .assert_statement => |value| try freeExpression(analyzer, value),
        .return_statement => |value| if (value) |expression| try freeExpression(analyzer, expression),
        .anonymous_component => return analyzer.reject(.non_existent_symbol, item.span, "functions cannot contain calls to anonymous templates"),
        else => {},
    }
}

fn freeExpression(analyzer: *Analyzer, id: api.NodeId) api.Failure!void {
    const item = try analyzer.get(id);
    try analyzer.enter(item.span);
    defer analyzer.leave();
    switch (item.data) {
        .number, .literal, .name, .string, .underscore => {},
        .index => |index| {
            try freeExpression(analyzer, index.base);
            try freeExpression(analyzer, index.index);
        },
        .member => |member| {
            try freeExpression(analyzer, member.base);
            try analyzer.note(.undefined_function, item.span, "T2001: template elements and operators are not allowed inside functions", .{ .title = "Function uses component operators" });
        },
        .unary => |unary| try freeExpression(analyzer, unary.operand),
        .binary => |binary| {
            try freeExpression(analyzer, binary.left);
            try freeExpression(analyzer, binary.right);
        },
        .conditional => |conditional| {
            try freeExpression(analyzer, conditional.condition);
            try freeExpression(analyzer, conditional.yes);
            try freeExpression(analyzer, conditional.no);
        },
        .call => |call| {
            const callee = try analyzer.get(call.callee);
            if (callee.data != .name or try functionNamed(analyzer, try analyzer.canon(callee.data.name, callee.span)) == null)
                try analyzer.note(.undefined_function, item.span, "T2001: unknown call in function; it is not a function call", .{ .title = "Unknown call in function", .label = "Is not a function call" });
            for (call.arguments) |argument| try freeExpression(analyzer, argument);
        },
        .array_literal, .tuple => |values| for (values) |value| try freeExpression(analyzer, value),
        .parallel => |value| try freeExpression(analyzer, value),
        .anonymous_component => return analyzer.reject(.non_existent_symbol, item.span, "functions cannot contain calls to anonymous templates"),
        else => {},
    }
}

/// `functions_all_paths_with_return_statement.rs`: a loop never counts.
fn allPathsReturn(analyzer: *Analyzer, id: api.NodeId) api.Failure!bool {
    const item = try analyzer.get(id);
    try analyzer.enter(item.span);
    defer analyzer.leave();
    return switch (item.data) {
        .return_statement => true,
        .if_statement => |branch| if (branch.no) |no| try allPathsReturn(analyzer, no) and try allPathsReturn(analyzer, branch.yes) else false,
        .block => |items| blk: {
            for (items) |statement| if (try allPathsReturn(analyzer, statement)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

// ------------------------------------------------------------------ constants_handler.rs

/// Functions in root order; the reference walks a hash map, so its order among functions is random.
fn phase(_: ?*anyopaque, analyzer: *Analyzer, which: semantic.Phase, subject: ?api.NodeId) api.Failure!void {
    if (which == .template_level) {
        for ((try analyzer.get((try analyzer.get(subject.?)).data.template.body)).data.block) |item| try signalsOutsideScope(analyzer, item, true);
        return;
    }
    for (analyzer.program.roots) |root| {
        const item = try analyzer.get(root);
        if (item.data != .function) continue;
        switch (which) {
            .symbols => try functionSymbols(analyzer, item),
            .function_level => try functionLevel(analyzer, item),
            .function_decorators => {
                var constants: Constants = .{ .analyzer = analyzer };
                try constants.function(item);
            },
            .template_level => unreachable,
            .bus_level, .bus_decorators, .types, .bus_knownness => return,
        }
    }
}

fn isSignal(declaration: @FieldType(Data, "declaration")) bool {
    return declaration.kind != .variable and declaration.kind != .component and declaration.bus == null;
}

/// `check_signal_correctness`: T2011 for each signal, bus or component declaration statement in a loop.
fn signalsOutsideScope(analyzer: *Analyzer, id: api.NodeId, allowed: bool) api.Failure!void {
    const item = try analyzer.get(id);
    try analyzer.enter(item.span);
    defer analyzer.leave();
    switch (item.data) {
        .if_statement => |branch| {
            try signalsOutsideScope(analyzer, branch.yes, allowed);
            if (branch.no) |no| try signalsOutsideScope(analyzer, no, allowed);
        },
        .while_statement => |loop| try signalsOutsideScope(analyzer, loop.body, false),
        .for_statement => |loop| {
            try signalsOutsideScope(analyzer, loop.initializer, allowed);
            try signalsOutsideScope(analyzer, loop.body, false);
            try signalsOutsideScope(analyzer, loop.step, false);
        },
        .block => |items| for (try analyzer.statements(items)) |unit| try signalsOutsideScope(analyzer, unit[0], allowed),
        .declaration, .initialization => {
            if (allowed) return;
            const first = try analyzer.get(if (item.data == .initialization) (if (item.data.initialization.len > 0) item.data.initialization[0] else return) else id);
            if (first.data != .declaration) return;
            const declaration = first.data.declaration;
            if (declaration.kind == .variable or declaration.anonymous) return;
            try analyzer.note(.signal_outside_original_scope, item.span, "T2011: signal, bus or component declaration inside a loop; these can only be declared in the initial scope or in if scopes with a known condition", .{});
        },
        else => {},
    }
}

/// `handle_function_constants`: `statement_constant_inference` marks each declaration constant when it is
/// a scalar `var` initialized where it is declared, never assigned again and initialized from constants;
/// `statement_invariant_check` then reports T20463 for every array length that is not constant. Parameters
/// are never constant. `for` is `Block[init, While(cond, Block[body, step])]`.
const Constants = struct {
    analyzer: *Analyzer,
    scope: semantic.Scope(Flag) = .{},
    /// Declarations `apply_inference` set; any other keeps the parser's `is_constant: true`.
    constant: std.AutoHashMapUnmanaged(api.NodeId, bool) = .empty,

    const Flag = struct { name: api.NameId, constant: bool };

    fn function(self: *Constants, root: api.Node) api.Failure!void {
        const definition_node = root.data.function;
        const body = (try self.analyzer.get(definition_node.body)).data.block;
        try self.parameters(root);
        try self.inferBlock(body);
        self.scope = .{};
        try self.parameters(root);
        try self.checkBlock(body);
    }

    fn parameters(self: *Constants, root: api.Node) api.Failure!void {
        try self.scope.push(self.analyzer.scratch);
        for (root.data.function.parameters) |parameter| try self.declare(try self.analyzer.canon(parameter, root.span), false);
    }

    fn declare(self: *Constants, name: api.NameId, constant: bool) api.Failure!void {
        try self.scope.entries.append(self.analyzer.scratch, .{ .name = name, .constant = constant });
    }

    /// The declarations of a declaration statement: itself, or the items of its `initialization`.
    fn group(self: *Constants, id: api.NodeId) api.Failure![]const api.NodeId {
        const item = try self.analyzer.get(id);
        return switch (item.data) {
            .initialization => |items| items,
            .declaration => (try self.analyzer.scratch.dupe(api.NodeId, &.{id})),
            else => &.{},
        };
    }

    /// Names an assignment stores to: its target's, or each of a tuple's.
    fn targets(self: *Constants, target: api.NodeId) api.Failure![]const api.NodeId {
        const item = try self.analyzer.get(target);
        return if (item.data == .tuple) item.data.tuple else try self.analyzer.scratch.dupe(api.NodeId, &.{target});
    }

    fn targetName(self: *Constants, target: api.NodeId) api.Failure!?api.NameId {
        const item = try self.analyzer.get(target);
        return switch (item.data) {
            .name, .index, .member => (try self.analyzer.path(target)).name,
            else => null,
        };
    }

    /// A block's statements: a declaration statement a block splices is one unit.
    fn inferBlock(self: *Constants, items: []const api.NodeId) api.Failure!void {
        const units = try self.analyzer.statements(items);
        try self.scope.push(self.analyzer.scratch);
        for (units) |unit| if (unit.len > 1) try self.declareGroup(unit) else try self.infer(unit[0]);
        for (units) |unit| try self.applyGroup(if (unit.len > 1) unit else try self.group(unit[0]));
        self.scope.pop();
    }

    fn infer(self: *Constants, id: api.NodeId) api.Failure!void {
        const item = try self.analyzer.get(id);
        try self.analyzer.enter(item.span);
        defer self.analyzer.leave();
        switch (item.data) {
            .if_statement => |branch| {
                try self.infer(branch.yes);
                if (branch.no) |no| try self.infer(no);
            },
            .assignment => |assignment| for (try self.targets(assignment.target)) |target| {
                const name = try self.targetName(target) orelse continue;
                if (self.scope.find(name)) |entry| entry.constant = false;
            },
            .declaration, .initialization => try self.declareGroup(try self.group(id)),
            .while_statement => |loop| try self.infer(loop.body),
            .for_statement => |loop| {
                try self.scope.push(self.analyzer.scratch);
                try self.infer(loop.initializer);
                try self.inferBlock(&.{ loop.body, loop.step });
                try self.applyGroup(try self.group(loop.initializer));
                self.scope.pop();
            },
            .block => |items| try self.inferBlock(items),
            else => {},
        }
    }

    /// Every scalar `var` is initialized in its block (to 0 without an initializer unless `--no_init`), except
    /// by a tuple initializer, which is no `Substitution`.
    fn declareGroup(self: *Constants, items: []const api.NodeId) api.Failure!void {
        const tuple = for (items) |other| {
            const assigned = try self.analyzer.get(other);
            if (assigned.data == .assignment and (try self.analyzer.get(assigned.data.assignment.target)).data == .tuple) break true;
        } else false;
        for (items) |declared| {
            const declaration_node = try self.analyzer.get(declared);
            if (declaration_node.data != .declaration) continue;
            const declaration = declaration_node.data.declaration;
            try self.declare(try self.analyzer.canon(declaration.name, declaration_node.span), declaration.dimensions.len == 0 and declaration.kind == .variable and !tuple and (declaration.zeroed or declaration.initializer != null));
        }
    }

    /// `apply_inference` on a declaration statement of a block, once the whole block was inferred.
    fn applyGroup(self: *Constants, items: []const api.NodeId) api.Failure!void {
        for (items) |member| {
            const item = try self.analyzer.get(member);
            switch (item.data) {
                .declaration => |declaration| if (declaration.initializer) |value| {
                    const entry = self.scope.find(try self.analyzer.canon(declaration.name, item.span)) orelse continue;
                    entry.constant = entry.constant and try self.constantValue(value);
                },
                .assignment => |assignment| {
                    const name = try self.targetName(assignment.target) orelse continue;
                    const entry = self.scope.find(name) orelse continue;
                    entry.constant = entry.constant and try self.constantValue(assignment.value);
                },
                else => {},
            }
        }
        for (items) |member| {
            const item = try self.analyzer.get(member);
            if (item.data != .declaration) continue;
            const entry = self.scope.find(try self.analyzer.canon(item.data.declaration.name, item.span)) orelse continue;
            try self.constant.put(self.analyzer.scratch, member, entry.constant);
        }
    }

    fn checkBlock(self: *Constants, items: []const api.NodeId) api.Failure!void {
        try self.scope.push(self.analyzer.scratch);
        for (try self.analyzer.statements(items)) |unit| if (unit.len > 1) try self.checkGroup(unit) else try self.check(unit[0]);
        self.scope.pop();
    }

    fn check(self: *Constants, id: api.NodeId) api.Failure!void {
        const item = try self.analyzer.get(id);
        try self.analyzer.enter(item.span);
        defer self.analyzer.leave();
        switch (item.data) {
            .declaration, .initialization => try self.checkGroup(try self.group(id)),
            .if_statement => |branch| {
                try self.check(branch.yes);
                if (branch.no) |no| try self.check(no);
            },
            .while_statement => |loop| try self.check(loop.body),
            .for_statement => |loop| {
                try self.scope.push(self.analyzer.scratch);
                try self.check(loop.initializer);
                try self.checkBlock(&.{loop.body});
                self.scope.pop();
            },
            .block => |items| try self.checkBlock(items),
            else => {},
        }
    }

    fn checkGroup(self: *Constants, items: []const api.NodeId) api.Failure!void {
        for (items) |member| {
            const declared = try self.analyzer.get(member);
            if (declared.data != .declaration) continue;
            for (declared.data.declaration.dimensions) |dimension| if (!try self.constantValue(dimension))
                try self.analyzer.note(.non_constant_array_length, (try self.analyzer.get(dimension)).span, "T20463: array lengths in functions must be constant expressions", .{});
        }
        for (items) |member| {
            const declared = try self.analyzer.get(member);
            if (declared.data != .declaration) continue;
            try self.declare(try self.analyzer.canon(declared.data.declaration.name, declared.span), self.constant.get(member) orelse true);
        }
    }

    /// `has_constant_value`: literals, and operators and calls over constants and constant variables.
    fn constantValue(self: *Constants, id: api.NodeId) api.Failure!bool {
        const item = try self.analyzer.get(id);
        try self.analyzer.enter(item.span);
        defer self.analyzer.leave();
        return switch (item.data) {
            .number, .literal => true,
            .call => |call| for (call.arguments) |argument| {
                if (!try self.constantValue(argument)) break false;
            } else true,
            .binary => |binary| try self.constantValue(binary.left) and try self.constantValue(binary.right),
            .unary => |unary| try self.constantValue(unary.operand),
            .parallel => |value| try self.constantValue(value),
            .conditional => |conditional| try self.constantValue(conditional.condition) and try self.constantValue(conditional.yes) and try self.constantValue(conditional.no),
            .name, .index, .member => if (self.scope.find((try self.analyzer.path(id)).name)) |entry| entry.constant else false,
            else => false,
        };
    }
};

// ------------------------------------------------------------------ walks

fn node(_: ?*anyopaque, analyzer: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!?Outcome {
    const item = try analyzer.get(id);
    if (Loop.of(item.data)) |loop| return try loopStatement(analyzer, visit, loop);
    switch (item.data) {
        .return_statement => |value| if (visit == .types and state.analyzer == analyzer) {
            const returning = state.returning orelse return null;
            const folded = try analyzer.typeExpression(visit.types, value orelse return analyzer.malformed(item.span, "return without a value"));
            if (folded == .template) return analyzer.reject(.must_be_arithmetic, item.span, "T2047: functions return arithmetic expressions, not components");
            if (folded.arithmetic != returning)
                return analyzer.rejectDetail(.expected_dim_diff_got_dim, item.span, "T2045: all branches of a function should return an element of the same dimensions", .{ .values = .{ returning, folded.arithmetic } });
            return .none;
        },
        .call => |call| {
            const function = try callTarget(analyzer, call) orelse return null;
            return try callExpression(analyzer, visit, item, call, function);
        },
        else => {},
    }
    return null;
}

fn callExpression(analyzer: *Analyzer, visit: Visit, item: api.Node, call: @FieldType(Data, "call"), function: api.NodeId) api.Failure!?Outcome {
    switch (visit) {
        .symbols => |scope| {
            const definition_node = try analyzer.get(function);
            if (call.arguments.len != definition_node.data.function.parameters.len)
                return analyzer.rejectDetail(.function_wrong_number_of_arguments, item.span, "T2012: calling a function with the wrong number of arguments", .{ .values = .{ definition_node.data.function.parameters.len, call.arguments.len } });
            for (call.arguments) |argument| try analyzer.symbolExpression(scope, argument);
            return .none;
        },
        .types => |scope| {
            // Every argument typed, then a T2029 for each component or bus one; either fails the call.
            const folded = try analyzer.typeArguments(scope, call.arguments) orelse return analyzer.failed();
            const dimensions = try analyzer.scratch.alloc(u32, call.arguments.len);
            var passed = true;
            for (call.arguments, folded, dimensions) |argument, kind, *slot| switch (kind) {
                .template => {
                    try analyzer.note(.invalid_argument_in_call, (try analyzer.get(argument)).span, "T2029: components can not be passed as arguments", .{});
                    passed = false;
                },
                .arithmetic => |count| slot.* = count,
                .bus => {
                    try analyzer.note(.invalid_argument_in_call_bus, (try analyzer.get(argument)).span, "T2029: buses can not be passed as arguments", .{});
                    passed = false;
                },
            };
            if (!passed) return analyzer.failed();
            return .{ .folded = .{ .arithmetic = try typeFunction(analyzer, function, dimensions, item.span) } };
        },
        // Every other walk treats a function call like the core treats any call.
        else => return null,
    }
}

/// `type_function`: each argument-dimension specialization is registered before its body is checked,
/// which ends recursion.
fn typeFunction(analyzer: *Analyzer, function: api.NodeId, dimensions: []const u32, span: api.Span) api.Failure!u32 {
    if (state.analyzer != analyzer) return analyzer.malformed(span, "function typing state belongs to another analysis");
    for (state.instances.items) |instance| {
        if (instance.function == function and std.mem.eql(u32, instance.dimensions, dimensions)) return instance.returns;
    }
    var explored: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty;
    const returns = try givenStart(analyzer, function, dimensions, &explored) orelse
        return analyzer.reject(.unable_to_type_function, span, "T2004: unable to infer the type of this function");
    try state.instances.append(analyzer.scratch, .{ .function = function, .dimensions = dimensions, .returns = returns });
    const root = try analyzer.get(function);
    const definition_node = root.data.function;
    var scope: Typed = .{};
    try scope.push(analyzer.scratch);
    for (definition_node.parameters, dimensions) |parameter, count| {
        try scope.entries.append(analyzer.scratch, .{ .name = try analyzer.canon(parameter, root.span), .kind = .variable, .dimensions = count, .template = null, .declaration = function });
    }
    const previous = state.returning;
    state.returning = returns;
    defer state.returning = previous;
    for ((try analyzer.get(definition_node.body)).data.block) |statement| try analyzer.typeStatement(&scope, statement);
    return returns;
}

// ------------------------------------------------------------------ type_given_function.rs

const Given = struct {
    analyzer: *Analyzer,
    explored: *std.AutoHashMapUnmanaged(api.NodeId, void),
    names: std.ArrayList(struct { name: api.NameId, dimensions: u32 }) = .empty,
    marks: std.ArrayList(usize) = .empty,

    fn declare(self: *Given, name: api.NameId, dimensions: u32) api.Failure!void {
        try self.names.append(self.analyzer.scratch, .{ .name = name, .dimensions = dimensions });
    }

    fn lookup(self: *Given, name: api.NameId) ?u32 {
        var index = self.names.items.len;
        while (index > 0) {
            index -= 1;
            if (self.names.items[index].name == name) return self.names.items[index].dimensions;
        }
        return null;
    }

    fn push(self: *Given) api.Failure!void {
        try self.marks.append(self.analyzer.scratch, self.names.items.len);
    }

    fn pop(self: *Given) void {
        self.names.shrinkRetainingCapacity(self.marks.pop() orelse 0);
    }

    fn statement(self: *Given, id: api.NodeId) api.Failure!?u32 {
        const analyzer = self.analyzer;
        const item = try analyzer.get(id);
        try analyzer.enter(item.span);
        defer analyzer.leave();
        switch (item.data) {
            .if_statement => |branch| {
                if (try self.statement(branch.yes)) |found| return found;
                return if (branch.no) |no| self.statement(no) else null;
            },
            .while_statement => |loop| return self.statement(loop.body),
            .for_statement => |loop| {
                try self.push();
                defer self.pop();
                if (try self.statement(loop.initializer)) |found| return found;
                try self.push();
                defer self.pop();
                if (try self.statement(loop.body)) |found| return found;
                return self.statement(loop.step);
            },
            .return_statement => |value| return self.expression(value orelse return null),
            .initialization => |items| {
                for (items) |initialization| _ = try self.statement(initialization);
                return null;
            },
            .declaration => |declaration| {
                try self.declare(try analyzer.canon(declaration.name, item.span), @intCast(declaration.dimensions.len));
                return null;
            },
            .block => |items| {
                try self.push();
                defer self.pop();
                for (items) |statement_id| if (try self.statement(statement_id)) |found| return found;
                return null;
            },
            else => return null,
        }
    }

    fn expression(self: *Given, id: api.NodeId) api.Failure!?u32 {
        const analyzer = self.analyzer;
        const item = try analyzer.get(id);
        try analyzer.enter(item.span);
        defer analyzer.leave();
        switch (item.data) {
            .binary => |binary| return try self.expression(binary.left) orelse try self.expression(binary.right),
            .unary => |unary| return self.expression(unary.operand),
            .parallel => |value| return self.expression(value),
            .conditional => |conditional| return try self.expression(conditional.yes) orelse try self.expression(conditional.no),
            .name, .index, .member => {
                const access = try analyzer.path(id);
                // The reference panics on a name missing from its environment.
                const dimensions = self.lookup(access.name) orelse return analyzer.unsupported(item.span, "a returned name the reference cannot type");
                const count: u32 = @intCast(access.before.len + access.after.len + @intFromBool(access.member != null));
                return if (count > dimensions) null else dimensions - count;
            },
            .number, .literal => return 0,
            .array_literal => |values| return if (try self.expression(values[0])) |inner| inner + 1 else null,
            .call => |call| {
                const callee = try analyzer.get(call.callee);
                if (callee.data != .name) return null;
                const function = try functionNamed(analyzer, try analyzer.canon(callee.data.name, callee.span)) orelse return null;
                if (self.explored.contains(function)) return null;
                const dimensions = try analyzer.scratch.alloc(u32, call.arguments.len);
                for (call.arguments, dimensions) |argument, *slot| slot.* = try self.expression(argument) orelse return null;
                return givenStart(analyzer, function, dimensions, self.explored);
            },
            else => return analyzer.unsupported(item.span, "a returned expression the reference cannot type"),
        }
    }
};

fn givenStart(analyzer: *Analyzer, function: api.NodeId, dimensions: []const u32, explored: *std.AutoHashMapUnmanaged(api.NodeId, void)) api.Failure!?u32 {
    const root = try analyzer.get(function);
    const definition_node = root.data.function;
    try explored.put(analyzer.scratch, function, {});
    var given: Given = .{ .analyzer = analyzer, .explored = explored };
    try given.push();
    for (definition_node.parameters, dimensions) |parameter, count| try given.declare(try analyzer.canon(parameter, root.span), count);
    for ((try analyzer.get(definition_node.body)).data.block) |statement| {
        if (try given.statement(statement)) |found| return found;
    }
    return null;
}

// ------------------------------------------------------------------ loops

fn loopStatement(analyzer: *Analyzer, visit: Visit, loop: Loop) api.Failure!?Outcome {
    switch (visit) {
        .shape => {
            if (loop.initializer) |initializer| try analyzer.statementShape(initializer);
            try analyzer.expressionShape(loop.condition);
            if (loop.step) |step| try analyzer.statementShape(step);
            try analyzer.statementShape(loop.body);
            return .none;
        },
        .wires => |wires| {
            if (loop.initializer) |initializer| try analyzer.collectWires(initializer, wires);
            try analyzer.collectWires(loop.body, wires);
            return .none;
        },
        .symbols => |scope| {
            if (loop.initializer) |initializer| {
                try scope.push(analyzer.scratch);
                try analyzer.symbolStatement(scope, initializer);
            }
            try analyzer.symbolExpression(scope, loop.condition);
            if (loop.step) |step| {
                try scope.push(analyzer.scratch);
                try analyzer.symbolStatement(scope, loop.body);
                try analyzer.symbolStatement(scope, step);
                scope.pop();
                scope.pop();
            } else try analyzer.symbolStatement(scope, loop.body);
            return .none;
        },
        .returns => {
            try analyzer.returns(loop.body);
            return .none;
        },
        .infer => |infer| {
            if (loop.initializer) |initializer| try analyzer.inferStatement(initializer, infer.components, infer.assigned);
            try analyzer.inferStatement(loop.body, infer.components, infer.assigned);
            if (loop.step) |step| try analyzer.inferStatement(step, infer.components, infer.assigned);
            return .none;
        },
        .apply_inference => |assigned| {
            if (loop.initializer) |initializer| try analyzer.applyInference(initializer, assigned);
            try analyzer.applyInference(loop.body, assigned);
            if (loop.step) |step| try analyzer.applyInference(step, assigned);
            return .none;
        },
        .types => |scope| {
            if (loop.initializer) |initializer| {
                try scope.push(analyzer.scratch);
                try analyzer.typeStatement(scope, initializer);
            }
            const condition = try analyzer.typeOrNull(scope, loop.condition);
            if (loop.step) |step| {
                try scope.push(analyzer.scratch);
                try analyzer.typeStatement(scope, loop.body);
                try analyzer.typeStatement(scope, step);
                scope.pop();
            } else try analyzer.typeStatement(scope, loop.body);
            if (condition) |folded| try analyzer.checkCondition(loop.condition, folded);
            if (loop.initializer != null) scope.pop();
            return .none;
        },
        .knownness => |walk| {
            var exit: Exit = .{};
            if (loop.initializer) |initializer| {
                try walk.scope.push(analyzer.scratch);
                exit.merge(try analyzer.tagStatement(walk.scope, walk.modified, initializer));
            }
            exit.merge(try knownWhile(analyzer, walk, loop));
            if (loop.initializer != null) walk.scope.pop();
            return .{ .exit = exit };
        },
        // Statements inside loops may run any number of times; elaboration reports their errors.
        .execution => return .none,
        .inference, .tag, .unknown_index, .uses, .constant => return null,
    }
}

/// One pass over the loop body; a `for` body and step share a block.
fn knownBody(analyzer: *Analyzer, walk: KnownnessState, loop: Loop) api.Failure!Exit {
    var exit: Exit = .{};
    try analyzer.recordUses(walk.scope, loop.condition);
    if (loop.step) |step| {
        try walk.scope.push(analyzer.scratch);
        exit.merge(try analyzer.tagStatement(walk.scope, walk.modified, loop.body));
        exit.merge(try analyzer.tagStatement(walk.scope, walk.modified, step));
        walk.scope.pop();
    } else exit = try analyzer.tagStatement(walk.scope, walk.modified, loop.body);
    return exit;
}

/// The `While` case of unknown_known_analysis.rs: rerun the body until no variable it modifies turns
/// unknown, then reject constraints and declarations under an unknown condition. The loop's modified
/// variables are not passed on to an enclosing statement.
fn knownWhile(analyzer: *Analyzer, walk: KnownnessState, loop: Loop) api.Failure!Exit {
    const start = walk.modified.items.len;
    // Only the last pass's reports count (`exit` is replaced each pass).
    const reported = analyzer.collected.items.len;
    var exit: Exit = undefined;
    while (true) {
        walk.modified.shrinkRetainingCapacity(start);
        analyzer.collected.shrinkRetainingCapacity(reported);
        const before = try analyzer.scratch.dupe(TaggedEntry, walk.scope.entries.items);
        exit = try knownBody(analyzer, walk, loop);
        if (!try checkModified(analyzer, before, walk.scope, walk.modified.items[start..])) break;
    }
    const condition = try analyzer.tag(walk.scope, loop.condition);
    if (condition == .unknown) {
        for (walk.modified.items[start..]) |name| if (walk.scope.find(name)) |entry| if (entry.kind == .variable) try analyzer.setTag(entry, .unknown);
    }
    walk.modified.shrinkRetainingCapacity(start);
    if (condition == .unknown) try analyzer.unknownCondition(exit, (try analyzer.get(loop.condition)).span);
    return exit;
}

/// `check_modified`: a modified variable that turned unknown asks for another pass; one that turned
/// known keeps its earlier unknown tag.
fn checkModified(analyzer: *Analyzer, before: []const TaggedEntry, scope: *Tagged, names: []const api.NameId) api.Failure!bool {
    var modified = false;
    for (names) |name| {
        const initial = initialEntry(before, name) orelse continue;
        const final = scope.find(name) orelse continue;
        if (initial.kind != .variable or final.kind != .variable) continue;
        if (initial.tag == final.tag) continue;
        if (final.tag == .unknown) modified = true;
        try analyzer.setTag(final, .unknown);
    }
    return modified;
}

fn initialEntry(entries: []const TaggedEntry, name: api.NameId) ?TaggedEntry {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (entries[index].name == name) return entries[index];
    }
    return null;
}
