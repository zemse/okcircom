const std = @import("std");
const api = @import("api");
const field = @import("field");

// Passes follow type_analysis/src/check_types.rs at the pinned revision, restricted to the core subset:
// program structure (parser/src/lib.rs, program_merger.rs), symbol_analysis.rs, no_returns_in_template.rs,
// component_type_inference.rs, type_check.rs from main, then unknown_known_analysis.rs on reached templates.
// A last pass rejects the constraint-generation assignment errors of execute.rs that are certain statically.

const Data = @FieldType(api.Node, "data");
const DeclarationKind = @FieldType(@FieldType(Data, "declaration"), "kind");
const AssignmentKind = @FieldType(@FieldType(Data, "assignment"), "kind");
const DiagnosticKind = @FieldType(api.Diagnostic, "kind");

/// Error kinds with the reference report code they mirror. Codes without one are this compiler's own.
pub const Code = enum {
    syntax,
    capacity,
    malformed_program,
    unsupported_feature,
    no_main,
    multiple_main,
    same_symbol_declared_twice,
    non_existent_symbol,
    function_wrong_number_of_arguments,
    template_with_return_statement,
    uninitialized_symbol_in_expression,
    non_compatible_branch_types,
    prefix_operator_with_wrong_types,
    infix_operator_with_wrong_types,
    invalid_argument_in_call,
    invalid_array_access,
    invalid_array_size,
    invalid_partial_array,
    must_be_single_arithmetic,
    invalid_signal_access,
    must_be_same_dimension,
    must_be_arithmetic,
    assign_signal_with_variable_operator,
    assign_non_signal_with_signal_operator,
    assign_different_templates,
    assign_expression_to_component,
    assign_component_to_expression,
    assign_different_dimensions,
    illegal_main_expression,
    wrong_number_of_arguments,
    uninitialized_component,
    unreachable_constraints,
    unreachable_signals,
    unknown_dimension,
    unknown_template,
    unknown_template_assignment,
    non_quadratic,
    assignment_input,
    assignment_output,
    signal_assigned_twice,

    pub const Stage = enum { none, parse, type_analysis, constraint_generation };

    /// The reference report code, or "" when the reference has no matching report.
    pub fn reference(self: Code) []const u8 {
        return switch (self) {
            .syntax, .capacity, .malformed_program, .unsupported_feature => "",
            .no_main => "P1001",
            .multiple_main => "P1002",
            .same_symbol_declared_twice => "T2008",
            .non_existent_symbol => "T2021",
            .function_wrong_number_of_arguments => "T2012",
            .template_with_return_statement => "T2024",
            .uninitialized_symbol_in_expression => "T2003",
            .non_compatible_branch_types => "T2019",
            .prefix_operator_with_wrong_types => "T2027",
            .infix_operator_with_wrong_types => "T2028",
            .invalid_argument_in_call => "T2029",
            .invalid_array_access => "T2032",
            .invalid_array_size => "T2033",
            .invalid_partial_array => "T2043",
            .must_be_single_arithmetic => "T2044",
            .invalid_signal_access, .must_be_same_dimension => "T2046",
            .must_be_arithmetic => "T2047",
            .assign_signal_with_variable_operator => "T2054",
            .assign_non_signal_with_signal_operator => "T2055",
            .assign_different_templates => "T2056",
            .assign_expression_to_component => "T2057",
            .assign_component_to_expression => "T2060",
            .assign_different_dimensions => "T2061",
            .illegal_main_expression => "T2063",
            .wrong_number_of_arguments => "T20465",
            .uninitialized_component => "T20466",
            .unreachable_constraints => "T2005",
            .unreachable_signals => "T2050",
            .unknown_dimension => "T20460",
            .unknown_template => "T20461",
            .unknown_template_assignment => "T2O461-A",
            .non_quadratic => "T20462",
            .assignment_input, .assignment_output, .signal_assigned_twice => "T3001",
        };
    }

    /// Reference phase that reports the error: parsing, type analysis or constraint generation (execution).
    pub fn stage(self: Code) Stage {
        return switch (self) {
            .capacity, .malformed_program, .unsupported_feature => .none,
            .syntax, .no_main, .multiple_main => .parse,
            .assignment_input, .assignment_output, .signal_assigned_twice => .constraint_generation,
            else => .type_analysis,
        };
    }
};

/// A rejection: its kind and the diagnostic with the offending span.
pub const Report = struct { code: Code, diagnostic: api.Diagnostic };

/// Nesting limit for statement and expression walks over a caller-supplied program.
pub const max_depth = 4096;

const Kind = enum { parameter, variable, signal_input, signal_output, signal_intermediate, component };

const Wire = struct { name: api.NameId, output: bool, dimensions: u32 };

const Template = struct {
    node: api.NodeId,
    span: api.Span,
    name: api.NameId,
    parameters: []const api.NameId,
    body: []const api.NodeId,
    wires: []const Wire,

    fn wire(self: Template, name: api.NameId) ?Wire {
        var index = self.wires.len;
        while (index > 0) {
            index -= 1;
            if (self.wires[index].name == name) return self.wires[index];
        }
        return null;
    }
};

/// A variable access: `name ([index])* (.member ([index])*)?`; indexes in source order.
const Path = struct {
    root: api.NodeId,
    name: api.NameId,
    before: []const api.NodeId,
    member: ?api.NameId,
    after: []const api.NodeId,
};

/// Block-structured symbol table; lookups see every open block, innermost first.
fn Scope(comptime Entry: type) type {
    return struct {
        entries: std.ArrayList(Entry) = .empty,
        marks: std.ArrayList(usize) = .empty,

        const Self = @This();

        fn push(self: *Self, gpa: std.mem.Allocator) error{OutOfMemory}!void {
            try self.marks.append(gpa, self.entries.items.len);
        }

        fn pop(self: *Self) void {
            self.entries.shrinkRetainingCapacity(self.marks.pop() orelse 0);
        }

        fn find(self: *Self, name: api.NameId) ?*Entry {
            var index = self.entries.items.len;
            while (index > 0) {
                index -= 1;
                if (self.entries.items[index].name == name) return &self.entries.items[index];
            }
            return null;
        }

        fn inInnermost(self: *const Self, name: api.NameId) bool {
            const start = if (self.marks.items.len == 0) 0 else self.marks.items[self.marks.items.len - 1];
            for (self.entries.items[start..]) |entry| if (entry.name == name) return true;
            return false;
        }
    };
}

const Typed = struct { name: api.NameId, kind: Kind, dimensions: u32, template: ?u32, declaration: api.NodeId };
const Tagged = struct { name: api.NameId, kind: Kind, tag: api.Knownness, array: bool, declaration: api.NodeId };
const Named = struct { name: api.NameId };

/// Folded type of an expression: an arithmetic value or array of `dimensions`, or a component of a template.
const Folded = union(enum) {
    arithmetic: u32,
    template: u32,

    fn single(self: Folded) bool {
        return self == .arithmetic and self.arithmetic == 0;
    }

    fn same(self: Folded, other: Folded) bool {
        return switch (self) {
            .arithmetic => |dimensions| other == .arithmetic and other.arithmetic == dimensions,
            .template => |index| other == .template and other.template == index,
        };
    }
};

/// What an access designates (`SymbolInformation` of type_check.rs) and how `unknown_known_analysis`
/// reduces it.
const Designated = union(enum) {
    variable: u32,
    signal: u32,
    component: ?u32,
};

/// Whether an assignment target is a variable access rather than a multiple substitution.
fn isAccess(data: Data) bool {
    return switch (data) {
        .name, .index, .member => true,
        else => false,
    };
}

fn join(a: api.Knownness, b: api.Knownness) api.Knownness {
    return if (a == .unknown or b == .unknown) .unknown else .known;
}

/// Per-statement summary of `unknown_known_analysis::ExitInformation`.
const Exit = struct {
    constraints: bool = false,
    signals: bool = false,

    fn merge(self: *Exit, other: Exit) void {
        self.constraints = self.constraints or other.constraints;
        self.signals = self.signals or other.signals;
    }
};

pub const Analyzer = struct {
    scratch: std.mem.Allocator,
    retained: std.mem.Allocator,
    program: api.Program,
    report: ?*Report,
    depth: u32 = 0,
    canonical: []api.NameId = &.{},
    templates: std.ArrayList(Template) = .empty,
    by_name: std.AutoHashMapUnmanaged(api.NameId, u32) = .empty,
    main: ?api.NodeId = null,
    /// Component declaration node to the template `component_type_inference` assigns it.
    inferred: std.AutoHashMapUnmanaged(api.NodeId, u32) = .empty,
    reached: []bool = &.{},
    types: std.ArrayList(api.Type) = .empty,
    component_types: []?api.TypeId = &.{},
    declared: std.AutoHashMapUnmanaged(api.NodeId, api.TypeId) = .empty,
    uses: std.AutoHashMapUnmanaged(api.NodeId, api.NodeId) = .empty,
    use_knownness: std.AutoHashMapUnmanaged(api.NodeId, api.Knownness) = .empty,
    declared_knownness: std.AutoHashMapUnmanaged(api.NodeId, api.Knownness) = .empty,
    bindings: std.ArrayList(api.Binding) = .empty,

    // ------------------------------------------------------------------ support

    fn reject(self: *Analyzer, code: Code, span: ?api.Span, message: []const u8) api.Failure {
        const kind: DiagnosticKind, const err: api.Failure = switch (code) {
            .unsupported_feature => .{ .unsupported, error.UnsupportedFeature },
            .capacity => .{ .capacity, error.CapacityExceeded },
            else => .{ .invalid_source, error.InvalidSource },
        };
        if (self.report) |out| out.* = .{ .code = code, .diagnostic = .{ .kind = kind, .span = span, .message = message } };
        return err;
    }

    fn malformed(self: *Analyzer, span: ?api.Span, message: []const u8) api.Failure {
        return self.reject(.malformed_program, span, message);
    }

    fn unsupported(self: *Analyzer, span: ?api.Span, message: []const u8) api.Failure {
        return self.reject(.unsupported_feature, span, message);
    }

    fn get(self: *Analyzer, id: api.NodeId) api.Failure!api.Node {
        if (id.index() >= self.program.nodes.len) return self.malformed(null, "node ID outside the node pool");
        return self.program.nodes[id.index()];
    }

    fn canon(self: *Analyzer, id: api.NameId, span: ?api.Span) api.Failure!api.NameId {
        if (id.index() >= self.canonical.len) return self.malformed(span, "name ID outside the name table");
        return self.canonical[id.index()];
    }

    fn enter(self: *Analyzer, span: ?api.Span) api.Failure!void {
        if (self.depth >= max_depth) return self.reject(.capacity, span, "program nesting exceeds the semantic depth limit");
        self.depth += 1;
    }

    fn leave(self: *Analyzer) void {
        self.depth -= 1;
    }

    fn template(self: *Analyzer, name: api.NameId) ?u32 {
        return self.by_name.get(name);
    }

    /// Template named by a call's callee, or null when the callee names no template.
    fn callee(self: *Analyzer, call: @FieldType(Data, "call")) api.Failure!?u32 {
        const node = try self.get(call.callee);
        if (node.data != .name) return self.malformed(node.span, "call target is not a name");
        return self.template(try self.canon(node.data.name, node.span));
    }

    fn path(self: *Analyzer, id: api.NodeId) api.Failure!Path {
        var accesses: std.ArrayList(api.NodeId) = .empty;
        var member: ?api.NameId = null;
        var split: usize = 0;
        var current = id;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            const node = try self.get(current);
            if (steps >= max_depth) return self.reject(.capacity, node.span, "access chain exceeds the semantic depth limit");
            switch (node.data) {
                .name => |name| {
                    std.mem.reverse(api.NodeId, accesses.items);
                    const before = if (member == null) accesses.items.len else accesses.items.len - split;
                    return .{
                        .root = current,
                        .name = try self.canon(name, node.span),
                        .before = accesses.items[0..before],
                        .member = member,
                        .after = accesses.items[before..],
                    };
                },
                .index => |index| {
                    try accesses.append(self.scratch, index.index);
                    current = index.base;
                },
                .member => |access| {
                    if (member != null) return self.unsupported(node.span, "tag and bus field accesses are not supported");
                    member = try self.canon(access.name, node.span);
                    split = accesses.items.len;
                    current = access.base;
                },
                else => return self.malformed(node.span, "expected a variable access"),
            }
        }
    }

    fn numberValue(self: *Analyzer, span: api.Span) api.Failure!api.FieldElement {
        const index = span.source.index();
        if (index >= self.program.sources.len) return self.malformed(span, "number names an unknown source");
        const bytes = span.bytes(self.program.sources[index]) catch return self.malformed(span, "number span outside its source");
        const hex = std.mem.startsWith(u8, bytes, "0x");
        return field.parse(if (hex) bytes[2..] else bytes, if (hex) 16 else 10) catch self.malformed(span, "invalid number literal");
    }

    /// Value of a closed compile-time expression of literals and operators, or null.
    fn constant(self: *Analyzer, id: api.NodeId) api.Failure!?api.FieldElement {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        return switch (node.data) {
            .number => |span| try self.numberValue(span),
            .literal => |value| value,
            .unary => |unary| field.unary(unary.op, (try self.constant(unary.operand)) orelse return null) catch null,
            .binary => |binary| field.binary(
                binary.op,
                (try self.constant(binary.left)) orelse return null,
                (try self.constant(binary.right)) orelse return null,
            ) catch null,
            else => null,
        };
    }

    // ------------------------------------------------------------------ structure

    /// Rejects unsupported and malformed constructs anywhere in the program, then mirrors the parser's main
    /// count checks and the merger's duplicate-callable check.
    fn structure(self: *Analyzer) api.Failure!void {
        var mains: usize = 0;
        for (self.program.roots) |id| {
            const node = try self.get(id);
            switch (node.data) {
                .pragma, .include => {},
                .function => return self.unsupported(node.span, "function definitions are not supported"),
                .bus_definition => return self.unsupported(node.span, "bus definitions are not supported"),
                .template => |definition| {
                    if (definition.parallel) return self.unsupported(node.span, "parallel templates are not supported");
                    for (definition.parameters) |name| _ = try self.canon(name, node.span);
                    const body = try self.get(definition.body);
                    if (body.data != .block) return self.malformed(body.span, "template body is not a block");
                    try self.statementShape(definition.body);
                },
                .main => |main| {
                    for (main.public_inputs) |name| _ = try self.canon(name, node.span);
                    try self.expressionShape(main.initializer);
                    mains += 1;
                    if (mains == 1) self.main = id;
                },
                else => return self.malformed(node.span, "expected a pragma, include, definition or main component"),
            }
        }
        if (mains == 0) return self.reject(.no_main, null, "P1001: no main specified in the project structure");
        if (mains > 1) return self.reject(.multiple_main, (try self.get(self.main.?)).span, "P1002: multiple main components in the project structure");
        for (self.program.roots) |id| {
            const node = try self.get(id);
            if (node.data != .template) continue;
            const definition = node.data.template;
            const name = try self.canon(definition.name, node.span);
            const entry = try self.by_name.getOrPut(self.scratch, name);
            if (entry.found_existing) return self.reject(.same_symbol_declared_twice, node.span, "T2008: duplicated callable symbol");
            entry.value_ptr.* = @intCast(self.templates.items.len);
            var wires: std.ArrayList(Wire) = .empty;
            try self.collectWires(definition.body, &wires);
            try self.templates.append(self.scratch, .{
                .node = id,
                .span = node.span,
                .name = name,
                .parameters = definition.parameters,
                .body = (try self.get(definition.body)).data.block,
                .wires = wires.items,
            });
        }
    }

    fn statementShape(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.statementShape(item),
            .declaration => |declaration| {
                _ = try self.canon(declaration.name, node.span);
                if (declaration.tags.len > 0) return self.unsupported(node.span, "signal tags are not supported");
                if (declaration.bus != null) return self.unsupported(node.span, "bus declarations are not supported");
                for (declaration.dimensions) |dimension| try self.expressionShape(dimension);
                if (declaration.initializer) |value| {
                    if (declaration.kind != .variable and declaration.kind != .component)
                        return self.malformed(node.span, "signal declarations carry no initializer");
                    try self.expressionShape(value);
                }
            },
            .assignment => |assignment| {
                if (!isAccess((try self.get(assignment.target)).data))
                    return self.unsupported(node.span, "multiple substitutions are not supported");
                _ = try self.path(assignment.target);
                try self.accessShape(assignment.target);
                try self.expressionShape(assignment.value);
            },
            .constraint => |constraint| {
                try self.expressionShape(constraint.left);
                try self.expressionShape(constraint.right);
            },
            .if_statement => |statement| {
                try self.expressionShape(statement.condition);
                try self.statementShape(statement.yes);
                if (statement.no) |no| try self.statementShape(no);
            },
            .while_statement, .for_statement => return self.unsupported(node.span, "loops are not supported"),
            .return_statement => |value| if (value) |expression| try self.expressionShape(expression),
            .assert_statement => |value| try self.expressionShape(value),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.get(argument)).data != .string) try self.expressionShape(argument);
            },
            .anonymous_component => return self.unsupported(node.span, "anonymous components are not supported"),
            else => return self.malformed(node.span, "expected a statement"),
        }
    }

    /// Index expressions of an access chain.
    fn accessShape(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const access = try self.path(id);
        for (access.before) |index| try self.expressionShape(index);
        for (access.after) |index| try self.expressionShape(index);
    }

    fn expressionShape(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .number => |span| _ = try self.numberValue(span),
            .literal => {},
            .name, .index, .member => try self.accessShape(id),
            .unary => |unary| try self.expressionShape(unary.operand),
            .binary => |binary| {
                try self.expressionShape(binary.left);
                try self.expressionShape(binary.right);
            },
            .conditional => |conditional| {
                try self.expressionShape(conditional.condition);
                try self.expressionShape(conditional.yes);
                try self.expressionShape(conditional.no);
            },
            .call => |call| {
                const target = try self.get(call.callee);
                if (target.data != .name) return self.malformed(target.span, "call target is not a name");
                _ = try self.canon(target.data.name, target.span);
                for (call.arguments) |argument| try self.expressionShape(argument);
            },
            .array_literal => return self.unsupported(node.span, "inline arrays are not supported"),
            .tuple => return self.unsupported(node.span, "tuples are not supported"),
            .underscore => return self.unsupported(node.span, "'_' is not supported"),
            .parallel => return self.unsupported(node.span, "parallel expressions are not supported"),
            .anonymous_component => return self.unsupported(node.span, "anonymous components are not supported"),
            else => return self.malformed(node.span, "expected an expression"),
        }
    }

    /// Input and output declarations anywhere in a template body (`fill_inputs_and_outputs`).
    fn collectWires(self: *Analyzer, id: api.NodeId, wires: *std.ArrayList(Wire)) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.collectWires(item, wires),
            .if_statement => |statement| {
                try self.collectWires(statement.yes, wires);
                if (statement.no) |no| try self.collectWires(no, wires);
            },
            .declaration => |declaration| switch (declaration.kind) {
                .signal_input, .signal_output => try wires.append(self.scratch, .{
                    .name = try self.canon(declaration.name, node.span),
                    .output = declaration.kind == .signal_output,
                    .dimensions = @intCast(declaration.dimensions.len),
                }),
                else => {},
            },
            else => {},
        }
    }

    // ------------------------------------------------------------------ symbol_analysis.rs

    fn symbols(self: *Analyzer) api.Failure!void {
        var scope: Scope(Named) = .{};
        const main = (try self.get(self.main.?)).data.main;
        const initializer = try self.get(main.initializer);
        if (initializer.data == .call) if (try self.callee(initializer.data.call)) |index| {
            const target = self.templates.items[index];
            for (main.public_inputs) |name| {
                const wire = target.wire(try self.canon(name, initializer.span));
                if (wire == null or wire.?.output)
                    return self.reject(.same_symbol_declared_twice, initializer.span, "T2008: invalid public list; a public name is not an input signal of the main template");
            }
        };
        try self.symbolExpression(&scope, main.initializer);
        for (self.templates.items) |definition| {
            scope = .{};
            try scope.push(self.scratch);
            for (definition.parameters) |name| {
                const canonical = try self.canon(name, definition.span);
                if (scope.inInnermost(canonical)) return self.reject(.same_symbol_declared_twice, definition.span, "T2008: symbol declared twice");
                try scope.entries.append(self.scratch, .{ .name = canonical });
            }
            for (definition.body) |item| try self.symbolStatement(&scope, item);
        }
    }

    fn declareSymbol(self: *Analyzer, scope: *Scope(Named), name: api.NameId, span: api.Span) api.Failure!void {
        if (scope.inInnermost(name)) return self.reject(.same_symbol_declared_twice, span, "T2008: symbol declared twice");
        try scope.entries.append(self.scratch, .{ .name = name });
    }

    fn symbolStatement(self: *Analyzer, scope: *Scope(Named), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block => |items| {
                try scope.push(self.scratch);
                for (items) |item| try self.symbolStatement(scope, item);
                scope.pop();
            },
            .initialization => |items| for (items) |item| try self.symbolStatement(scope, item),
            .declaration => |declaration| {
                for (declaration.dimensions) |dimension| try self.symbolExpression(scope, dimension);
                try self.declareSymbol(scope, try self.canon(declaration.name, node.span), node.span);
                if (declaration.initializer) |value| try self.symbolExpression(scope, value);
            },
            .assignment => |assignment| {
                try self.symbolExpression(scope, assignment.value);
                const access = try self.path(assignment.target);
                if (scope.find(access.name) == null) return self.reject(.non_existent_symbol, node.span, "T2021: undeclared symbol");
                for (access.before) |index| try self.symbolExpression(scope, index);
                for (access.after) |index| try self.symbolExpression(scope, index);
            },
            .constraint => |constraint| {
                try self.symbolExpression(scope, constraint.left);
                try self.symbolExpression(scope, constraint.right);
            },
            .if_statement => |statement| {
                try self.symbolExpression(scope, statement.condition);
                try self.symbolStatement(scope, statement.yes);
                if (statement.no) |no| try self.symbolStatement(scope, no);
            },
            .return_statement => |value| if (value) |expression| try self.symbolExpression(scope, expression),
            .assert_statement => |value| try self.symbolExpression(scope, value),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.get(argument)).data != .string) try self.symbolExpression(scope, argument);
            },
            else => return self.malformed(node.span, "expected a statement"),
        }
    }

    fn symbolExpression(self: *Analyzer, scope: *Scope(Named), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .number, .literal => {},
            .name => |name| if (scope.find(try self.canon(name, node.span)) == null)
                return self.reject(.non_existent_symbol, node.span, "T2021: undeclared symbol"),
            .index => |index| {
                try self.symbolExpression(scope, index.base);
                try self.symbolExpression(scope, index.index);
            },
            .member => |member| try self.symbolExpression(scope, member.base),
            .unary => |unary| try self.symbolExpression(scope, unary.operand),
            .binary => |binary| {
                try self.symbolExpression(scope, binary.left);
                try self.symbolExpression(scope, binary.right);
            },
            .conditional => |conditional| {
                try self.symbolExpression(scope, conditional.condition);
                try self.symbolExpression(scope, conditional.yes);
                try self.symbolExpression(scope, conditional.no);
            },
            .call => |call| {
                const index = (try self.callee(call)) orelse return self.reject(.non_existent_symbol, node.span, "T2021: calling unknown symbol");
                if (call.arguments.len != self.templates.items[index].parameters.len)
                    return self.reject(.function_wrong_number_of_arguments, node.span, "T2012: calling a template with the wrong number of arguments");
                for (call.arguments) |argument| try self.symbolExpression(scope, argument);
            },
            else => return self.malformed(node.span, "expected an expression"),
        }
    }

    // ------------------------------------------------------------------ no_returns_in_template.rs

    fn returns(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.returns(item),
            .if_statement => |statement| {
                try self.returns(statement.yes);
                if (statement.no) |no| try self.returns(no);
            },
            .return_statement => return self.reject(.template_with_return_statement, node.span, "T2024: return found in template"),
            else => {},
        }
    }

    // ------------------------------------------------------------------ component_type_inference.rs

    /// Per template, the last template call assigned to each component name, attached to the first
    /// declaration of that name.
    fn infer(self: *Analyzer) api.Failure!void {
        for (self.templates.items) |definition| {
            var components: std.AutoHashMapUnmanaged(api.NameId, void) = .empty;
            var assigned: std.AutoHashMapUnmanaged(api.NameId, u32) = .empty;
            for (definition.body) |item| try self.inferStatement(item, &components, &assigned);
            for (definition.body) |item| try self.applyInference(item, &assigned);
        }
    }

    fn inferStatement(self: *Analyzer, id: api.NodeId, components: *std.AutoHashMapUnmanaged(api.NameId, void), assigned: *std.AutoHashMapUnmanaged(api.NameId, u32)) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.inferStatement(item, components, assigned),
            .if_statement => |statement| {
                try self.inferStatement(statement.yes, components, assigned);
                if (statement.no) |no| try self.inferStatement(no, components, assigned);
            },
            .declaration => |declaration| if (declaration.kind == .component) {
                const name = try self.canon(declaration.name, node.span);
                try components.put(self.scratch, name, {});
                if (declaration.initializer) |value| if (try self.inference(value)) |index| try assigned.put(self.scratch, name, index);
            },
            .assignment => |assignment| {
                const name = (try self.path(assignment.target)).name;
                if (components.contains(name)) if (try self.inference(assignment.value)) |index| try assigned.put(self.scratch, name, index);
            },
            else => {},
        }
    }

    fn inference(self: *Analyzer, id: api.NodeId) api.Failure!?u32 {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        return switch (node.data) {
            .conditional => |conditional| (try self.inference(conditional.yes)) orelse try self.inference(conditional.no),
            .call => |call| try self.callee(call),
            else => null,
        };
    }

    fn applyInference(self: *Analyzer, id: api.NodeId, assigned: *std.AutoHashMapUnmanaged(api.NameId, u32)) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.applyInference(item, assigned),
            .if_statement => |statement| {
                try self.applyInference(statement.yes, assigned);
                if (statement.no) |no| try self.applyInference(no, assigned);
            },
            .declaration => |declaration| if (declaration.kind == .component) {
                if (assigned.fetchRemove(try self.canon(declaration.name, node.span))) |entry| try self.inferred.put(self.scratch, id, entry.value);
            },
            else => {},
        }
    }

    // ------------------------------------------------------------------ type_check.rs

    fn typeId(self: *Analyzer, value: api.Type) api.Failure!api.TypeId {
        const id = try api.TypeId.fromIndex(self.types.items.len);
        try self.types.append(self.retained, value);
        return id;
    }

    /// Null for a component no template call is ever assigned to, which the reference cannot type either.
    fn declarationType(self: *Analyzer, id: api.NodeId, declaration: @FieldType(Data, "declaration")) api.Failure!?api.TypeId {
        const element: api.TypeId = switch (declaration.kind) {
            .variable => @fromBackingInt(0),
            .signal_input, .signal_output, .signal_internal => @fromBackingInt(1),
            .component => blk: {
                const index = self.inferred.get(id) orelse return null;
                if (self.component_types[index]) |existing| break :blk existing;
                const created = try self.typeId(.{ .component = try api.TemplateId.fromIndex(index) });
                self.component_types[index] = created;
                break :blk created;
            },
        };
        if (declaration.dimensions.len == 0) return element;
        const lengths = try self.retained.alloc(?u32, declaration.dimensions.len);
        for (declaration.dimensions, lengths) |dimension, *length| {
            const value = try self.constant(dimension);
            length.* = null;
            if (value) |known| length.* = std.math.cast(u32, std.mem.readInt(u256, &known.little_endian, .little));
        }
        return try self.typeId(.{ .array = .{ .element = element, .dimensions = lengths } });
    }

    fn typeMain(self: *Analyzer) api.Failure!void {
        try self.types.appendSlice(self.retained, &.{ .field, .signal });
        self.reached = try self.scratch.alloc(bool, self.templates.items.len);
        @memset(self.reached, false);
        self.component_types = try self.scratch.alloc(?api.TypeId, self.templates.items.len);
        @memset(self.component_types, null);
        var scope: Scope(Typed) = .{};
        const main = (try self.get(self.main.?)).data.main;
        _ = try self.typeExpression(&scope, main.initializer);
        const initializer = try self.get(main.initializer);
        if (initializer.data != .call or try self.callee(initializer.data.call) == null)
            return self.reject(.illegal_main_expression, initializer.span, "T2063: the main component should be a template");
    }

    fn typeTemplate(self: *Analyzer, index: u32) api.Failure!void {
        if (self.reached[index]) return;
        self.reached[index] = true;
        const definition = self.templates.items[index];
        var scope: Scope(Typed) = .{};
        try scope.push(self.scratch);
        for (definition.parameters) |name| {
            const canonical = try self.canon(name, definition.span);
            try scope.entries.append(self.scratch, .{ .name = canonical, .kind = .parameter, .dimensions = 0, .template = null, .declaration = definition.node });
            try self.bindings.append(self.retained, .{ .node = definition.node, .name = canonical, .value_type = @fromBackingInt(0), .knownness = .known });
        }
        for (definition.body) |item| try self.typeStatement(&scope, item);
    }

    fn typeStatement(self: *Analyzer, scope: *Scope(Typed), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block => |items| {
                try scope.push(self.scratch);
                for (items) |item| try self.typeStatement(scope, item);
                scope.pop();
            },
            .initialization => |items| for (items) |item| try self.typeStatement(scope, item),
            .declaration => |declaration| {
                for (declaration.dimensions) |dimension| {
                    const folded = try self.typeExpression(scope, dimension);
                    if (!folded.single()) return self.reject(.invalid_array_size, (try self.get(dimension)).span, "T2033: array lengths must be single arithmetic expressions");
                }
                const name = try self.canon(declaration.name, node.span);
                try scope.entries.append(self.scratch, .{
                    .name = name,
                    .kind = switch (declaration.kind) {
                        .variable => .variable,
                        .signal_input => .signal_input,
                        .signal_output => .signal_output,
                        .signal_internal => .signal_intermediate,
                        .component => .component,
                    },
                    .dimensions = @intCast(declaration.dimensions.len),
                    .template = self.inferred.get(id),
                    .declaration = id,
                });
                if (try self.declarationType(id, declaration)) |value_type| try self.declared.put(self.scratch, id, value_type);
                if (declaration.initializer) |value| {
                    const target: Path = .{ .root = id, .name = name, .before = &.{}, .member = null, .after = &.{} };
                    try self.typeAssignment(scope, node.span, .variable, target, value);
                }
            },
            .assignment => |assignment| try self.typeAssignment(scope, node.span, assignment.kind, try self.path(assignment.target), assignment.value),
            .constraint => |constraint| {
                const left = try self.typeExpression(scope, constraint.left);
                const right = try self.typeExpression(scope, constraint.right);
                if (left == .template) return self.reject(.must_be_arithmetic, (try self.get(constraint.left)).span, "T2047: constraints relate arithmetic expressions, not components");
                if (right == .template) return self.reject(.must_be_arithmetic, (try self.get(constraint.right)).span, "T2047: constraints relate arithmetic expressions, not components");
                if (left.arithmetic != right.arithmetic) return self.reject(.must_be_same_dimension, (try self.get(constraint.right)).span, "T2046: constrained arrays must have the same dimensions");
            },
            .if_statement => |statement| {
                const condition = try self.typeExpression(scope, statement.condition);
                try self.typeStatement(scope, statement.yes);
                if (statement.no) |no| try self.typeStatement(scope, no);
                if (!condition.single()) return self.reject(.must_be_single_arithmetic, (try self.get(statement.condition)).span, "T2044: a condition must be a single arithmetic expression");
            },
            .assert_statement => |value| if (!(try self.typeExpression(scope, value)).single())
                return self.reject(.must_be_single_arithmetic, node.span, "T2044: assert takes a single arithmetic expression"),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.get(argument)).data == .string) continue;
                if (!(try self.typeExpression(scope, argument)).single())
                    return self.reject(.must_be_single_arithmetic, (try self.get(argument)).span, "T2044: log takes single arithmetic expressions");
            },
            .return_statement => return self.reject(.template_with_return_statement, node.span, "T2024: return found in template"),
            else => return self.malformed(node.span, "expected a statement"),
        }
    }

    fn typeAssignment(self: *Analyzer, scope: *Scope(Typed), span: api.Span, kind: AssignmentKind, target: Path, value: api.NodeId) api.Failure!void {
        const folded = try self.typeExpression(scope, value);
        try self.typeIndexes(scope, target);
        const designated = try self.designate(scope, target, span);
        const signal_operator = kind != .variable;
        switch (designated) {
            .signal => if (!signal_operator)
                return self.reject(.assign_signal_with_variable_operator, span, "T2054: assignments to signals do not allow the operator =, try using <== or <-- instead"),
            .variable, .component => if (signal_operator)
                return self.reject(.assign_non_signal_with_signal_operator, span, "T2055: only assignments to signals allow the operators <== and <--, try using = instead"),
        }
        switch (designated) {
            .component => |known| switch (folded) {
                .template => |index| if (known) |existing| {
                    if (existing != index) return self.reject(.assign_different_templates, span, "T2056: all components of an array must be instances of the same template");
                } else {
                    scope.find(target.name).?.template = index;
                },
                .arithmetic => return self.reject(.assign_expression_to_component, span, "T2057: expected template but found expression"),
            },
            .variable, .signal => |dimensions| switch (folded) {
                .template => return self.reject(.assign_component_to_expression, span, "T2060: expected expression but found template"),
                .arithmetic => |found| if (found != dimensions)
                    return self.reject(.assign_different_dimensions, span, "T2061: assignee and assigned dimensions do not match"),
            },
        }
    }

    fn typeIndexes(self: *Analyzer, scope: *Scope(Typed), access: Path) api.Failure!void {
        for ([_][]const api.NodeId{ access.before, access.after }) |indexes| for (indexes) |index| {
            if (!(try self.typeExpression(scope, index)).single())
                return self.reject(.invalid_array_size, (try self.get(index)).span, "T2033: array indexes must be single arithmetic expressions");
        };
    }

    /// `apply_access_to_symbol` for the core subset: array accesses, then at most one component member.
    fn designate(self: *Analyzer, scope: *Scope(Typed), access: Path, span: api.Span) api.Failure!Designated {
        const symbol = (scope.find(access.name) orelse return self.reject(.non_existent_symbol, span, "T2021: undeclared symbol")).*;
        if (symbol.declaration != access.root) try self.uses.put(self.scratch, access.root, symbol.declaration);
        if (access.before.len > symbol.dimensions)
            return self.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
        const remaining: u32 = symbol.dimensions - @as(u32, @intCast(access.before.len));
        if (access.member) |member| {
            if (remaining > 0) return self.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
            if (symbol.kind != .component) return self.unsupported(span, "signal tag accesses are not supported");
            const index = symbol.template orelse return self.reject(.uninitialized_component, span, "T20466: accessing a signal of a component that has not been initialized");
            const wire = self.templates.items[index].wire(member) orelse
                return self.reject(.invalid_signal_access, span, "T2046: only accesses to input/output signals of a component are allowed");
            if (access.after.len > wire.dimensions)
                return self.reject(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression");
            return .{ .signal = wire.dimensions - @as(u32, @intCast(access.after.len)) };
        }
        return switch (symbol.kind) {
            .parameter, .variable => .{ .variable = remaining },
            .signal_input, .signal_output, .signal_intermediate => .{ .signal = remaining },
            .component => if (remaining == 0) .{ .component = symbol.template } else self.reject(.invalid_partial_array, span, "T2043: only variable arrays can be accessed partially"),
        };
    }

    fn typeExpression(self: *Analyzer, scope: *Scope(Typed), id: api.NodeId) api.Failure!Folded {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .number, .literal => return .{ .arithmetic = 0 },
            .name, .index, .member => {
                const access = try self.path(id);
                try self.typeIndexes(scope, access);
                return switch (try self.designate(scope, access, node.span)) {
                    .component => |known| .{ .template = known orelse
                        return self.reject(.uninitialized_symbol_in_expression, node.span, "T2003: the type of this symbol is not known") },
                    .variable, .signal => |dimensions| .{ .arithmetic = dimensions },
                };
            },
            .unary => |unary| {
                if (!(try self.typeExpression(scope, unary.operand)).single())
                    return self.reject(.prefix_operator_with_wrong_types, (try self.get(unary.operand)).span, "T2027: type not allowed by the operator");
                return .{ .arithmetic = 0 };
            },
            .binary => |binary| {
                const left = try self.typeExpression(scope, binary.left);
                const right = try self.typeExpression(scope, binary.right);
                if (!left.single()) return self.reject(.infix_operator_with_wrong_types, (try self.get(binary.left)).span, "T2028: type not allowed by the operator");
                if (!right.single()) return self.reject(.infix_operator_with_wrong_types, (try self.get(binary.right)).span, "T2028: type not allowed by the operator");
                return .{ .arithmetic = 0 };
            },
            .conditional => |conditional| {
                const condition = try self.typeExpression(scope, conditional.condition);
                const yes = try self.typeExpression(scope, conditional.yes);
                const no = try self.typeExpression(scope, conditional.no);
                if (!condition.single()) return self.reject(.must_be_single_arithmetic, (try self.get(conditional.condition)).span, "T2044: a condition must be a single arithmetic expression");
                if (!yes.same(no)) return self.reject(.non_compatible_branch_types, (try self.get(conditional.no)).span, "T2019: inline switch operator branches types are non compatible");
                return yes;
            },
            .call => |call| {
                const index = (try self.callee(call)) orelse return self.reject(.non_existent_symbol, node.span, "T2021: calling unknown symbol");
                for (call.arguments) |argument| switch (try self.typeExpression(scope, argument)) {
                    .template => return self.reject(.invalid_argument_in_call, (try self.get(argument)).span, "T2029: components can not be passed as arguments"),
                    .arithmetic => |dimensions| if (dimensions > 0) return self.unsupported((try self.get(argument)).span, "array arguments to templates are not supported"),
                };
                if (call.arguments.len != self.templates.items[index].parameters.len)
                    return self.reject(.wrong_number_of_arguments, node.span, "T20465: wrong number of template arguments");
                try self.typeTemplate(index);
                return .{ .template = index };
            },
            else => return self.malformed(node.span, "expected an expression"),
        }
    }

    // ------------------------------------------------------------------ unknown_known_analysis.rs

    fn knownness(self: *Analyzer) api.Failure!void {
        for (self.templates.items, 0..) |definition, index| {
            if (!self.reached[index]) continue;
            var scope: Scope(Tagged) = .{};
            try scope.push(self.scratch);
            for (definition.parameters) |name|
                try scope.entries.append(self.scratch, .{ .name = try self.canon(name, definition.span), .kind = .parameter, .tag = .known, .array = true, .declaration = definition.node });
            var modified: std.ArrayList(api.NameId) = .empty;
            for (definition.body) |item| _ = try self.tagStatement(&scope, &modified, item);
        }
    }

    fn setTag(self: *Analyzer, entry: *Tagged, value: api.Knownness) api.Failure!void {
        entry.tag = value;
        if (value == .unknown and entry.kind == .variable) try self.declared_knownness.put(self.scratch, entry.declaration, .unknown);
    }

    fn tagStatement(self: *Analyzer, scope: *Scope(Tagged), modified: *std.ArrayList(api.NameId), id: api.NodeId) api.Failure!Exit {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        var exit: Exit = .{};
        switch (node.data) {
            .block => |items| {
                try scope.push(self.scratch);
                for (items) |item| exit.merge(try self.tagStatement(scope, modified, item));
                scope.pop();
            },
            .initialization => |items| for (items) |item| exit.merge(try self.tagStatement(scope, modified, item)),
            .declaration => |declaration| {
                const name = try self.canon(declaration.name, node.span);
                const kind: Kind = switch (declaration.kind) {
                    .variable => .variable,
                    .signal_input => .signal_input,
                    .signal_output => .signal_output,
                    .signal_internal => .signal_intermediate,
                    .component => .component,
                };
                try scope.entries.append(self.scratch, .{
                    .name = name,
                    .kind = kind,
                    .tag = if (kind == .variable) .known else .unknown,
                    .array = declaration.dimensions.len > 0,
                    .declaration = id,
                });
                if (kind == .variable) try modified.append(self.scratch, name) else exit.signals = true;
                for (declaration.dimensions) |dimension| {
                    try self.recordUses(scope, dimension);
                    if (try self.tag(scope, dimension) == .unknown)
                        return self.reject(.unknown_dimension, (try self.get(dimension)).span, "T20460: the length of every array must be known during the constraint generation phase");
                }
                if (declaration.initializer) |value| {
                    try self.recordUses(scope, value);
                    const target: Path = .{ .root = id, .name = name, .before = &.{}, .member = null, .after = &.{} };
                    exit.merge(try self.tagAssignment(scope, modified, node.span, .variable, target, value));
                }
            },
            .assignment => |assignment| {
                try self.recordUses(scope, assignment.target);
                try self.recordUses(scope, assignment.value);
                exit = try self.tagAssignment(scope, modified, node.span, assignment.kind, try self.path(assignment.target), assignment.value);
            },
            .constraint => |constraint| {
                try self.recordUses(scope, constraint.left);
                try self.recordUses(scope, constraint.right);
                exit.constraints = true;
                for ([_]api.NodeId{ constraint.left, constraint.right }) |side| if (try self.unknownIndex(scope, side))
                    return self.reject(.non_quadratic, (try self.get(side)).span, "T20462: using an unknown index makes the constraint non-quadratic");
            },
            .if_statement => |statement| {
                try self.recordUses(scope, statement.condition);
                const condition = try self.tag(scope, statement.condition);
                const start = modified.items.len;
                const before = try self.scratch.dupe(Tagged, scope.entries.items);
                exit.merge(try self.tagStatement(scope, modified, statement.yes));
                const yes = try self.scratch.dupe(Tagged, scope.entries.items);
                scope.entries.clearRetainingCapacity();
                try scope.entries.appendSlice(self.scratch, before);
                if (statement.no) |no| exit.merge(try self.tagStatement(scope, modified, no));
                if (yes.len != scope.entries.items.len) return self.malformed(node.span, "a branch declared a symbol outside a block");
                for (scope.entries.items, yes) |*entry, other| try self.setTag(entry, join(entry.tag, other.tag));
                if (condition == .unknown) {
                    for (modified.items[start..]) |name| if (scope.find(name)) |entry| if (entry.kind == .variable) try self.setTag(entry, .unknown);
                    const span = (try self.get(statement.condition)).span;
                    if (exit.constraints) return self.reject(.unreachable_constraints, span, "T2005: there are constraints depending on the value of the condition and it can be unknown during the constraint generation phase");
                    if (exit.signals) return self.reject(.unreachable_signals, span, "T2050: there are signal, bus or component declarations depending on the value of the condition and it can be unknown during the constraint generation phase");
                }
            },
            .assert_statement => |value| try self.recordUses(scope, value),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.get(argument)).data != .string) try self.recordUses(scope, argument);
            },
            .return_statement => {},
            else => return self.malformed(node.span, "expected a statement"),
        }
        return exit;
    }

    fn tagAssignment(self: *Analyzer, scope: *Scope(Tagged), modified: *std.ArrayList(api.NameId), span: api.Span, kind: AssignmentKind, target: Path, value: api.NodeId) api.Failure!Exit {
        var exit: Exit = .{};
        const expression = try self.tag(scope, value);
        var access: api.Knownness = .known;
        for ([_][]const api.NodeId{ target.before, target.after }) |indexes| for (indexes) |index| {
            access = join(access, try self.tag(scope, index));
        };
        const entry = scope.find(target.name) orelse return self.malformed(span, "assignment to an unresolved symbol");
        const value_span = (try self.get(value)).span;
        switch (entry.kind) {
            .parameter, .variable => {
                if (!entry.array or entry.tag == .known) try self.setTag(entry, join(expression, access));
                try modified.append(self.scratch, target.name);
            },
            .component => if (target.member == null) {
                exit.constraints = true;
                if (expression == .unknown) return self.reject(.unknown_template, value_span, "T20461: every component instantiation must be resolved during the constraint generation phase");
                if (access == .unknown) return self.reject(.unknown_template, span, "T20461: every component instantiation must be resolved during the constraint generation phase");
            } else try self.tagSignalAssignment(scope, &exit, span, kind, value, access, true),
            .signal_input, .signal_output, .signal_intermediate => try self.tagSignalAssignment(scope, &exit, span, kind, value, access, false),
        }
        return exit;
    }

    fn tagSignalAssignment(self: *Analyzer, scope: *Scope(Tagged), exit: *Exit, span: api.Span, kind: AssignmentKind, value: api.NodeId, access: api.Knownness, component: bool) api.Failure!void {
        if (kind == .constrain_left or kind == .constrain_right) {
            exit.constraints = true;
            if (try self.unknownIndex(scope, value))
                return self.reject(.non_quadratic, (try self.get(value)).span, "T20462: using an unknown index makes the constraint non-quadratic");
            if (access == .unknown) return self.reject(.non_quadratic, span, "T20462: using an unknown index makes the constraint non-quadratic");
        } else if (component and access == .unknown) {
            return self.reject(.unknown_template_assignment, span, "T2O461-A: assignments to signals within an unknown access to an array of components are not allowed");
        }
    }

    /// `tag` of unknown_known_analysis.rs: variable arrays are known whatever their elements hold.
    fn tag(self: *Analyzer, scope: *Scope(Tagged), id: api.NodeId) api.Failure!api.Knownness {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        return switch (node.data) {
            .number, .literal => .known,
            .name, .index, .member => {
                const access = try self.path(id);
                const entry = scope.find(access.name) orelse return self.malformed(node.span, "use of an unresolved symbol");
                return switch (entry.kind) {
                    .parameter => .known,
                    .variable => if (entry.array) .known else entry.tag,
                    .signal_input, .signal_output, .signal_intermediate, .component => .unknown,
                };
            },
            .unary => |unary| self.tag(scope, unary.operand),
            .binary => |binary| join(try self.tag(scope, binary.left), try self.tag(scope, binary.right)),
            .conditional => |conditional| join(try self.tag(scope, conditional.condition), join(try self.tag(scope, conditional.yes), try self.tag(scope, conditional.no))),
            .call => |call| {
                for (call.arguments) |argument| if (try self.tag(scope, argument) == .unknown) return .unknown;
                return .known;
            },
            else => self.malformed(node.span, "expected an expression"),
        };
    }

    /// `unknown_index`: whether any access in the expression uses an unknown index.
    fn unknownIndex(self: *Analyzer, scope: *Scope(Tagged), id: api.NodeId) api.Failure!bool {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        return switch (node.data) {
            .number, .literal => false,
            .name, .index, .member => {
                const access = try self.path(id);
                for ([_][]const api.NodeId{ access.before, access.after }) |indexes| for (indexes) |index| {
                    if (try self.tag(scope, index) == .unknown) return true;
                };
                return false;
            },
            .unary => |unary| self.unknownIndex(scope, unary.operand),
            .binary => |binary| try self.unknownIndex(scope, binary.left) or try self.unknownIndex(scope, binary.right),
            .conditional => |conditional| try self.unknownIndex(scope, conditional.condition) or
                try self.unknownIndex(scope, conditional.yes) or try self.unknownIndex(scope, conditional.no),
            .call => |call| {
                for (call.arguments) |argument| if (try self.unknownIndex(scope, argument)) return true;
                return false;
            },
            else => self.malformed(node.span, "expected an expression"),
        };
    }

    /// Knownness of every name use in an expression, before the statement takes effect. Unlike `tag`, a
    /// variable array that ever held an unknown element is unknown.
    fn recordUses(self: *Analyzer, scope: *Scope(Tagged), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .number, .literal => {},
            .name => |name| {
                const entry = scope.find(try self.canon(name, node.span)) orelse return self.malformed(node.span, "use of an unresolved symbol");
                try self.use_knownness.put(self.scratch, id, switch (entry.kind) {
                    .parameter, .variable => entry.tag,
                    else => .unknown,
                });
            },
            .index => |index| {
                try self.recordUses(scope, index.base);
                try self.recordUses(scope, index.index);
            },
            .member => |member| try self.recordUses(scope, member.base),
            .unary => |unary| try self.recordUses(scope, unary.operand),
            .binary => |binary| {
                try self.recordUses(scope, binary.left);
                try self.recordUses(scope, binary.right);
            },
            .conditional => |conditional| {
                try self.recordUses(scope, conditional.condition);
                try self.recordUses(scope, conditional.yes);
                try self.recordUses(scope, conditional.no);
            },
            .call => |call| for (call.arguments) |argument| try self.recordUses(scope, argument),
            else => return self.malformed(node.span, "expected an expression"),
        }
    }

    // ------------------------------------------------------------------ execute.rs, statically certain

    /// Assignment errors constraint generation raises in every execution: statements outside any `if` of
    /// templates instantiated outside any `if`, starting at main. Indexed targets count only with literal
    /// indexes; anything less certain is left to elaboration.
    fn executed(self: *Analyzer) api.Failure!void {
        const visited = try self.scratch.alloc(bool, self.templates.items.len);
        @memset(visited, false);
        var pending: std.ArrayList(u32) = .empty;
        const main = (try self.get(self.main.?)).data.main;
        try pending.append(self.scratch, (try self.callee((try self.get(main.initializer)).data.call)).?);
        while (pending.pop()) |index| {
            if (visited[index]) continue;
            visited[index] = true;
            var scope: Scope(Typed) = .{};
            try scope.push(self.scratch);
            var assigned: std.StringHashMapUnmanaged(void) = .empty;
            for (self.templates.items[index].body) |item| try self.executeStatement(&scope, &assigned, &pending, item);
        }
    }

    fn executeStatement(self: *Analyzer, scope: *Scope(Typed), assigned: *std.StringHashMapUnmanaged(void), pending: *std.ArrayList(u32), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block => |items| {
                try scope.push(self.scratch);
                for (items) |item| try self.executeStatement(scope, assigned, pending, item);
                scope.pop();
            },
            .initialization => |items| for (items) |item| try self.executeStatement(scope, assigned, pending, item),
            .declaration => |declaration| {
                try scope.entries.append(self.scratch, .{
                    .name = try self.canon(declaration.name, node.span),
                    .kind = switch (declaration.kind) {
                        .variable => .variable,
                        .signal_input => .signal_input,
                        .signal_output => .signal_output,
                        .signal_internal => .signal_intermediate,
                        .component => .component,
                    },
                    .dimensions = @intCast(declaration.dimensions.len),
                    .template = self.inferred.get(id),
                    .declaration = id,
                });
                if (declaration.kind == .component) if (declaration.initializer) |value| try self.instantiate(pending, value);
            },
            .assignment => |assignment| {
                const target = try self.path(assignment.target);
                const symbol = (scope.find(target.name) orelse return self.malformed(node.span, "assignment to an unresolved symbol")).*;
                if (assignment.kind == .variable) {
                    if (symbol.kind == .component and target.member == null) try self.instantiate(pending, assignment.value);
                    return;
                }
                if (target.member) |member| {
                    if (symbol.kind != .component) return;
                    const index = symbol.template orelse return;
                    const wire = self.templates.items[index].wire(member) orelse return;
                    if (wire.output) return self.reject(.assignment_output, node.span, "T3001: trying to assign a value to an output signal of a component");
                } else if (symbol.kind == .signal_input) {
                    return self.reject(.assignment_input, node.span, "T3001: input signals of a template already have a value when the template is executed and cannot be re-assigned");
                }
                var key: std.ArrayList(u8) = .empty;
                try key.appendSlice(self.scratch, std.mem.asBytes(&@as(u32, @intCast(symbol.declaration.index()))));
                try key.appendSlice(self.scratch, std.mem.asBytes(&@as(u32, if (target.member) |member| @intCast(member.index()) else std.math.maxInt(u32))));
                for ([_][]const api.NodeId{ target.before, target.after }) |indexes| for (indexes) |index| {
                    const literal = try self.get(index);
                    if (literal.data != .number) return;
                    try key.appendSlice(self.scratch, &(try self.numberValue(literal.data.number)).little_endian);
                };
                const entry = try assigned.getOrPut(self.scratch, key.items);
                if (entry.found_existing) return self.reject(.signal_assigned_twice, node.span, "T3001: signal has been already assigned");
            },
            else => {},
        }
    }

    fn instantiate(self: *Analyzer, pending: *std.ArrayList(u32), value: api.NodeId) api.Failure!void {
        const node = try self.get(value);
        if (node.data != .call) return;
        if (try self.callee(node.data.call)) |index| try pending.append(self.scratch, index);
    }

    // ------------------------------------------------------------------ driver

    pub fn run(self: *Analyzer) api.Failure!api.TypedProgram {
        self.canonical = try self.scratch.alloc(api.NameId, self.program.names.len);
        var first: std.StringHashMapUnmanaged(api.NameId) = .empty;
        for (self.program.names, self.canonical, 0..) |spelling, *canonical, index| {
            const entry = try first.getOrPut(self.scratch, spelling);
            if (!entry.found_existing) entry.value_ptr.* = try api.NameId.fromIndex(index);
            canonical.* = entry.value_ptr.*;
        }
        try self.structure();
        try self.symbols();
        for (self.templates.items) |definition| for (definition.body) |item| try self.returns(item);
        try self.infer();
        try self.typeMain();
        try self.knownness();
        try self.executed();
        return self.finish();
    }

    fn finish(self: *Analyzer) api.Failure!api.TypedProgram {
        var declarations = self.declared.iterator();
        while (declarations.next()) |entry| {
            const declaration = (try self.get(entry.key_ptr.*)).data.declaration;
            const known: api.Knownness = switch (declaration.kind) {
                .variable => self.declared_knownness.get(entry.key_ptr.*) orelse .known,
                else => .unknown,
            };
            try self.bindings.append(self.retained, .{ .node = entry.key_ptr.*, .name = try self.canon(declaration.name, null), .value_type = entry.value_ptr.*, .knownness = known });
        }
        var uses = self.uses.iterator();
        while (uses.next()) |entry| {
            const declaration = entry.value_ptr.*;
            const node = try self.get(entry.key_ptr.*);
            try self.bindings.append(self.retained, .{
                .node = entry.key_ptr.*,
                .name = try self.canon(node.data.name, node.span),
                .value_type = self.declared.get(declaration) orelse @fromBackingInt(0),
                .knownness = self.use_knownness.get(entry.key_ptr.*) orelse .unknown,
            });
        }
        std.mem.sort(api.Binding, self.bindings.items, {}, less);
        return .{ .program = self.program, .types = self.types.items, .bindings = self.bindings.items };
    }

    fn less(_: void, a: api.Binding, b: api.Binding) bool {
        if (a.node != b.node) return a.node.index() < b.node.index();
        return a.name.index() < b.name.index();
    }
};
