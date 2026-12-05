const std = @import("std");
const api = @import("api");
const field = @import("field");
const custom = @import("custom.zig");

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
    /// `ParallelOperatorWithWrongTypes`: `parallel` around anything but a template.
    parallel_operator_with_wrong_types,
    invalid_argument_in_call,
    invalid_array_access,
    invalid_array_size,
    /// `InvalidArraySizeB`: a bus as an array length or index.
    invalid_array_size_bus,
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
    undefined_function,
    unable_to_type_function,
    signal_outside_original_scope,
    function_return_error,
    non_homogeneous_array,
    empty_array_inline_declaration,
    invalid_array_type,
    expected_dim_diff_got_dim,
    non_constant_array_length,
    // Tags (B20).
    wrong_signal_tags,
    invalid_signal_tag_access,
    invalid_tag_access,
    invalid_tag_access_after_array,
    output_tag_cannot_be_modified_outside,
    input_tag_cannot_be_modified_outside,
    input_tag_cannot_be_accessed_outside,
    unreachable_tags,
    main_component_with_tags,
    non_valid_tag_assignment,
    // Buses (B21).
    undefined_bus,
    unknown_bus,
    invalid_argument_in_call_bus,
    invalid_array_type_b_and_signal,
    invalid_array_type_different_buses,
    wrong_types_in_assign_operation_array_buses,
    wrong_types_in_assign_operation_bus,
    wrong_types_in_assign_operation_different_bus,
    bus_wrong_number_of_arguments,
    invalid_argument_in_bus_instantiation_t,
    invalid_argument_in_bus_instantiation_b,
    invalid_signal_access_in_bus,
    must_be_same_bus,
    must_be_bus,
    // Custom templates (B42).
    extern_c_outside_custom,
    custom_gate_constraint,
    custom_gate_subcomponent,
    custom_gates_pragma,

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
            .parallel_operator_with_wrong_types => "T2047",
            .invalid_argument_in_call => "T2029",
            .invalid_array_access => "T2032",
            .invalid_array_size => "T2033",
            .invalid_array_size_bus => "T2053",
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
            .undefined_function => "T2001",
            .unable_to_type_function => "T2004",
            .signal_outside_original_scope => "T2011",
            .function_return_error => "T2015",
            .non_homogeneous_array => "T2017",
            .empty_array_inline_declaration => "T2026",
            .invalid_array_type => "T2034",
            .expected_dim_diff_got_dim => "T2045",
            .non_constant_array_length => "T20463",
            .wrong_signal_tags => "T2040",
            .invalid_signal_tag_access => "T2047",
            .invalid_tag_access => "T2048",
            .invalid_tag_access_after_array, .unreachable_tags => "T2049",
            .output_tag_cannot_be_modified_outside => "T2048-A",
            .input_tag_cannot_be_modified_outside => "T2048-B",
            .input_tag_cannot_be_accessed_outside => "T2048-C",
            .main_component_with_tags => "T2051",
            .non_valid_tag_assignment => "T2062",
            .undefined_bus => "T2052",
            .unknown_bus => "T20467",
            .invalid_argument_in_call_bus => "T2029",
            .invalid_array_type_b_and_signal, .invalid_array_type_different_buses => "T2034",
            .wrong_types_in_assign_operation_array_buses => "T2058",
            .wrong_types_in_assign_operation_bus, .wrong_types_in_assign_operation_different_bus => "T2059",
            .bus_wrong_number_of_arguments => "BU01",
            .invalid_argument_in_bus_instantiation_t => "BU02",
            .invalid_argument_in_bus_instantiation_b => "BU03",
            .invalid_signal_access_in_bus => "BU04",
            .must_be_same_bus => "BU05",
            .must_be_bus => "BU06",
            .extern_c_outside_custom => "BU01",
            .custom_gate_constraint => "CG02",
            .custom_gate_subcomponent => "CG03",
            .custom_gates_pragma => "CG04",
        };
    }

    /// Reference phase that reports the error: parsing, type analysis or constraint generation (execution).
    pub fn stage(self: Code) Stage {
        return switch (self) {
            .capacity, .malformed_program, .unsupported_feature => .none,
            .syntax, .no_main, .multiple_main, .custom_gates_pragma => .parse,
            .assignment_input, .assignment_output, .signal_assigned_twice => .constraint_generation,
            else => .type_analysis,
        };
    }
};

/// A rejection: its kind and the diagnostic with the offending span. With `arena`, the diagnostic also carries
/// circom's report, allocated there (B41).
/// `warnings` receives, with `arena`, the warnings circom prints after a successful type analysis (B42's CG01).
pub const Report = struct { code: Code, diagnostic: api.Diagnostic, arena: ?std.mem.Allocator = null, warnings: std.ArrayList(api.Reference) = .empty };

/// A rejection a collecting phase kept (B41b).
pub const Collected = struct { code: Code, diagnostic: api.Diagnostic };

/// What circom formats into a report beyond its code: counts, a symbol name, and replacements for the default
/// header and label texts of `circomText` where one code has several.
pub const Detail = struct {
    values: [2]u64 = .{ 0, 0 },
    name: []const u8 = "",
    title: ?[]const u8 = null,
    label: ?[]const u8 = null,
    /// A label's span when it differs from the diagnostic's.
    span: ?api.Span = null,
    /// Secondary labels after the primary one.
    secondary: []const api.Reference.Label = &.{},
};

/// Circom's header message and primary label for `code` (type_check.rs and unknown_known_analysis.rs
/// `add_report`, symbol_analysis.rs and the other analyzers' reports); `{0}`, `{1}` and `{name}` stand for
/// `Detail` fields. An empty label means the report has none.
pub fn circomText(code: Code) struct { []const u8, []const u8 } {
    const typing = "Typing error found";
    return switch (code) {
        .syntax, .capacity, .malformed_program, .unsupported_feature => .{ "", "" },
        .no_main => .{ "No main specified in the project structure", "" },
        .multiple_main => .{ "Multiple main components in the project structure", "This is a main component" },
        .same_symbol_declared_twice => .{ "Duplicated callable symbol", "{name} is already in use" },
        .non_existent_symbol => .{ "Undeclared symbol", "Using unknown symbol" },
        .function_wrong_number_of_arguments => .{ "Calling function with wrong number of arguments", "Got {1} params, {0} where expected" },
        .template_with_return_statement => .{ "Return found in template", "This return statement is inside a template" },
        .undefined_function => .{ "Function uses template operators", "Template operator found" },
        .signal_outside_original_scope => .{ "Signal, bus or component declaration inside While scope. Signals, buses and components can only be defined in the initial scope or in If scopes with known condition", "Is outside the initial scope" },
        .unable_to_type_function => .{ typing, "Unable to infer the type of this function" },
        .function_return_error => .{ "Function returns from an unknown control flow", "" },
        .uninitialized_symbol_in_expression => .{ typing, "The type of this symbol is not known" },
        .non_compatible_branch_types => .{ typing, "Inline switch operator branches types are non compatible" },
        .prefix_operator_with_wrong_types, .infix_operator_with_wrong_types => .{ typing, "Type not allowed by the operator" },
        .parallel_operator_with_wrong_types => .{ typing, "Type not allowed by the operator parallel (parallel operator can only be applied to templates)" },
        .invalid_argument_in_call => .{ typing, "Components can not be passed as arguments" },
        .invalid_argument_in_call_bus => .{ typing, "Buses can not be passed as arguments" },
        .invalid_array_access => .{ typing, "Array access does not match the dimensions of the expression. \n Expected {0} dimensions, given {1}." },
        .invalid_array_size => .{ typing, "Array indexes and lengths must be single arithmetic expressions.\n Found expression with {0} dimensions." },
        .invalid_array_size_bus => .{ typing, "Array indexes and lengths must be single arithmetic expressions.\n Found bus instead of expression." },
        .invalid_partial_array => .{ typing, "Only variable arrays can be accessed partially" },
        .must_be_single_arithmetic => .{ typing, "Must be a single arithmetic expression.\n Found expression of {0} dimensions" },
        .invalid_signal_access => .{ typing, "Signal not found in component: only accesses to input/output signals are allowed" },
        .must_be_same_dimension => .{ typing, "Must be two arrays of the same dimensions.\n Found {0} and {1} dimensions" },
        .must_be_arithmetic => .{ typing, "Must be a single arithmetic expression or an array of arithmetic expressions. \n Found component" },
        .assign_signal_with_variable_operator => .{ typing, "The operator does not match the types of the assigned elements.\n Assignments to signals do not allow the operator =, try using <== or <-- instead" },
        .assign_non_signal_with_signal_operator => .{ typing, "The operator does not match the types of the assigned elements.\n Only assignments to signals allow the operators <== and <--, try using = instead" },
        .assign_different_templates => .{ typing, "Assignee and assigned types do not match.\n All components of an array must be instances of the same template." },
        .assign_expression_to_component => .{ typing, "Assignee and assigned types do not match.\n Expected template but found expression." },
        .assign_component_to_expression => .{ typing, "Assignee and assigned types do not match.\n Expected expression found template." },
        .assign_different_dimensions => .{ typing, "Assignee and assigned types do not match. \n Expected dimensions: {0}, found {1}" },
        .illegal_main_expression => .{ typing, "Invalid main component: the main component should be a template, not a function call or expression" },
        .wrong_number_of_arguments => .{ typing, "Expecting {0} arguments, {1} where obtained" },
        .uninitialized_component => .{ typing, "Trying to access to a signal of a component that has not been initialized" },
        .unreachable_constraints => .{ typing, "There are constraints depending on the value of the condition and it can be unknown during the constraint generation phase" },
        .unreachable_signals => .{ typing, "There are signal, bus or component declarations depending on the value of the condition and it can be unknown during the constraint generation phase" },
        .unknown_dimension => .{ typing, "The length of every array must be known during the constraint generation phase" },
        .unknown_template => .{ typing, "Every component instantiation must be resolved during the constraint generation phase. This component declaration uses a value that can be unknown during the constraint generation phase." },
        .unknown_template_assignment => .{ typing, "Assigments to signals within an unknown access to an array of components are not allowed" },
        .non_quadratic => .{ typing, "Non-quadratic constraint was detected statically, using unknown index will cause the constraint to be non-quadratic" },
        .assignment_input, .assignment_output, .signal_assigned_twice => .{ "", "" },
        .non_homogeneous_array => .{ typing, "All the elements in a array must have the same type.\n Found elements in the array with {0} and {1} dimensions." },
        .empty_array_inline_declaration => .{ typing, "Empty arrays can not be declared inline" },
        .invalid_array_type => .{ typing, "Components can not be declared inside inline arrays" },
        .expected_dim_diff_got_dim => .{ typing, "All branches of a function should return an element of the same dimensions.\n Found {0} and {1} dimensions" },
        .non_constant_array_length => .{ "Variable array length", "Non constant expression" },
        .wrong_signal_tags => .{ typing, "" },
        .invalid_signal_tag_access => .{ typing, "Invalid tag access: could not find the tag" },
        .invalid_tag_access => .{ typing, "Tag not found in signal: only accesses to tags that appear in the definition of the signal are allowed" },
        .invalid_tag_access_after_array => .{ typing, "Invalid access to the tag of an array element: tags belong to complete arrays, not to individual positions.\n Hint: instead of signal[pos].tag use signal.tag" },
        .output_tag_cannot_be_modified_outside => .{ typing, "Output tag from a subcomponent cannot be modified" },
        .input_tag_cannot_be_modified_outside => .{ typing, "Input tag from a subcomponent cannot be modified" },
        .input_tag_cannot_be_accessed_outside => .{ typing, "Input tag from a subcomponent cannot be accessed" },
        .unreachable_tags => .{ typing, "There are tag assignments depending on the value of the condition and it can be unknown during the constraint generation phase" },
        .main_component_with_tags => .{ typing, "Main component cannot have inputs with tags" },
        .non_valid_tag_assignment => .{ typing, "Tags cannot be assigned to values that can be unknown during the constraint generation phase" },
        .undefined_bus => .{ "", "" },
        .unknown_bus => .{ typing, "Parameters of a bus must be known during the constraint generation phase" },
        .invalid_array_type_b_and_signal => .{ typing, "Signals and Buses cannot be used together inside inline arrays" },
        .invalid_array_type_different_buses => .{ typing, "All buses in an inline array must be the same type" },
        .wrong_types_in_assign_operation_array_buses => .{ typing, "Assignee and assigned types do not match.\n All buses of an array must be the same type." },
        .wrong_types_in_assign_operation_bus => .{ typing, "Assignee and assigned types do not match.\n Expected bus but found a different expression." },
        .wrong_types_in_assign_operation_different_bus => .{ typing, "Assignee and assigned types do not match.\n Expected same type of bus but found different types." },
        .bus_wrong_number_of_arguments => .{ "Instantiating bus with wrong number of arguments", "Got {1} params, {0} where expected" },
        .invalid_argument_in_bus_instantiation_t => .{ typing, "Components can not be passed as arguments" },
        .invalid_argument_in_bus_instantiation_b => .{ typing, "Buses can not be passed as arguments" },
        .invalid_signal_access_in_bus => .{ typing, "Field not defined in bus" },
        .must_be_same_bus => .{ typing, "Both kind of buses must be equals" },
        .must_be_bus => .{ typing, "Expected to be a bus" },
        .extern_c_outside_custom => .{ "", "The extern_c decorator can only be used in custom templates." },
        .custom_gate_constraint => .{ "Added constraint inside custom template", "Added constraint" },
        .custom_gate_subcomponent => .{ "Component inside custom template", "Component {name} declared in custom template" },
        .custom_gates_pragma => .{ "", "" },
    };
}

/// `template` with `{0}`, `{1}` and `{name}` replaced from `detail`.
pub fn substitute(arena: std.mem.Allocator, template: []const u8, detail: Detail) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, template, '{') == null) return template;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < template.len) {
        const rest = template[at..];
        if (std.mem.startsWith(u8, rest, "{0}") or std.mem.startsWith(u8, rest, "{1}")) {
            try out.print(arena, "{d}", .{detail.values[rest[1] - '0']});
            at += 3;
        } else if (std.mem.startsWith(u8, rest, "{name}")) {
            try out.appendSlice(arena, detail.name);
            at += 6;
        } else {
            try out.append(arena, template[at]);
            at += 1;
        }
    }
    return out.items;
}

/// The T2021 texts of a call to an undefined callable.
pub const calling: Detail = .{ .title = "Calling symbol", .label = "Calling unknown symbol" };

/// `MustBeSingleArithmetic(dim)`, or its component and bus variants.
pub fn singleArithmetic(folded: Folded) Detail {
    return switch (folded) {
        .arithmetic => |dimensions| .{ .values = .{ dimensions, 0 } },
        .template => .{ .label = "Must be a single arithmetic expression.\n Found component" },
        .bus => .{ .label = "Must be a single arithmetic expression.\n Found bus" },
    };
}

/// `InvalidArraySize(dim)`, or its component and bus variants.
pub fn arraySize(folded: Folded) Detail {
    return switch (folded) {
        .arithmetic => |dimensions| .{ .values = .{ dimensions, 0 } },
        .template => .{ .label = "Array indexes and lengths must be single arithmetic expressions.\n Found component instead of expression." },
        .bus => .{ .label = "Array indexes and lengths must be single arithmetic expressions.\n Found bus instead of expression." },
    };
}

/// Circom's report for `code` at `span` with `detail`, allocated in `arena`; null when circom has no such
/// report or the span is unknown where circom labels one.
pub fn circomReport(arena: std.mem.Allocator, code: Code, span: ?api.Span, detail: Detail) error{OutOfMemory}!?api.Reference {
    const reference = code.reference();
    if (reference.len == 0) return null;
    const title, const label = circomText(code);
    const header = detail.title orelse title;
    const text = detail.label orelse label;
    if (header.len == 0 and text.len == 0) return null;
    var labels: std.ArrayList(api.Reference.Label) = .empty;
    if (text.len > 0) {
        const at = detail.span orelse span orelse return null;
        try labels.append(arena, .{ .span = at, .message = try substitute(arena, text, detail) });
    }
    try labels.appendSlice(arena, detail.secondary);
    return .{ .code = reference, .message = try substitute(arena, header, detail), .labels = labels.items };
}

/// Nesting limit for statement and expression walks over a caller-supplied program.
pub const max_depth = 4096;

pub const Kind = enum { parameter, variable, signal_input, signal_output, signal_intermediate, component };

pub const Wire = struct { name: api.NameId, output: bool, dimensions: u32 };

pub const Template = struct {
    node: api.NodeId,
    span: api.Span,
    name: api.NameId,
    parameters: []const api.NameId,
    body: []const api.NodeId,
    wires: []const Wire,

    pub fn wire(self: Template, name: api.NameId) ?Wire {
        var index = self.wires.len;
        while (index > 0) {
            index -= 1;
            if (self.wires[index].name == name) return self.wires[index];
        }
        return null;
    }
};

/// A variable access: `name ([index])* (.member ([index])*)?`; indexes in source order.
pub const Path = struct {
    root: api.NodeId,
    name: api.NameId,
    before: []const api.NodeId,
    member: ?api.NameId,
    after: []const api.NodeId,
};

/// Block-structured symbol table; lookups see every open block, innermost first.
pub fn Scope(comptime Entry: type) type {
    return struct {
        entries: std.ArrayList(Entry) = .empty,
        marks: std.ArrayList(usize) = .empty,

        const Self = @This();

        pub fn push(self: *Self, gpa: std.mem.Allocator) error{OutOfMemory}!void {
            try self.marks.append(gpa, self.entries.items.len);
        }

        pub fn pop(self: *Self) void {
            self.entries.shrinkRetainingCapacity(self.marks.pop() orelse 0);
        }

        pub fn find(self: *Self, name: api.NameId) ?*Entry {
            var index = self.entries.items.len;
            while (index > 0) {
                index -= 1;
                if (self.entries.items[index].name == name) return &self.entries.items[index];
            }
            return null;
        }

        pub fn inInnermost(self: *const Self, name: api.NameId) bool {
            const start = if (self.marks.items.len == 0) 0 else self.marks.items[self.marks.items.len - 1];
            for (self.entries.items[start..]) |entry| if (entry.name == name) return true;
            return false;
        }
    };
}

/// `bus` is the bus a bus signal declaration instantiates, by ordinal among bus definitions in root order (B21).
pub const Typed = struct { name: api.NameId, kind: Kind, dimensions: u32, template: ?u32, declaration: api.NodeId, bus: ?u32 = null };
pub const Tagged = struct { name: api.NameId, kind: Kind, tag: api.Knownness, array: bool, declaration: api.NodeId };
pub const Named = struct { name: api.NameId };

/// Folded type of an expression: an arithmetic value or array of `dimensions`, a component of a template,
/// or a bus (by ordinal among bus definitions in root order) or array of `dimensions` buses, which only the
/// buses lane (B21) produces.
pub const Folded = union(enum) {
    arithmetic: u32,
    template: u32,
    bus: struct { bus: u32, dimensions: u32 },

    pub fn single(self: Folded) bool {
        return self == .arithmetic and self.arithmetic == 0;
    }

    /// `FoldedType::dim`: a component has none.
    pub fn dim(self: Folded) u32 {
        return switch (self) {
            .arithmetic => |dimensions| dimensions,
            .template => 0,
            .bus => |bus| bus.dimensions,
        };
    }

    pub fn same(self: Folded, other: Folded) bool {
        return switch (self) {
            .arithmetic => |dimensions| other == .arithmetic and other.arithmetic == dimensions,
            .template => |index| other == .template and other.template == index,
            .bus => |bus| other == .bus and other.bus.bus == bus.bus and other.bus.dimensions == bus.dimensions,
        };
    }
};

/// What an access designates (`SymbolInformation` of type_check.rs) and how `unknown_known_analysis`
/// reduces it.
pub const Designated = union(enum) {
    variable: u32,
    signal: u32,
    component: ?u32,
};

/// Whether an assignment target is a variable access rather than a multiple substitution.
pub fn isAccess(data: Data) bool {
    return switch (data) {
        .name, .index, .member => true,
        else => false,
    };
}

pub fn join(a: api.Knownness, b: api.Knownness) api.Knownness {
    return if (a == .unknown or b == .unknown) .unknown else .known;
}

/// Per-statement summary of `unknown_known_analysis::ExitInformation`.
pub const Exit = struct {
    constraints: bool = false,
    /// A tag was assigned (`tags_modified`).
    tags: bool = false,
    signals: bool = false,

    pub fn merge(self: *Exit, other: Exit) void {
        self.constraints = self.constraints or other.constraints;
        self.tags = self.tags or other.tags;
        self.signals = self.signals or other.signals;
    }
};

/// The walk a feature handler is offered a node in, with that walk's state. Handlers recurse through
/// `Analyzer.visitStatement`/`visitExpression` with the same value.
pub const Visit = union(enum) {
    /// `structure`: shape checks over every template body and main.
    shape,
    /// Input and output declarations of a template body.
    wires: *std.ArrayList(Wire),
    /// `symbol_analysis.rs`.
    symbols: *Scope(Named),
    /// `no_returns_in_template.rs`.
    returns,
    /// `component_type_inference.rs`, collecting the last template assigned to each component name.
    infer: struct { components: *std.AutoHashMapUnmanaged(api.NameId, void), assigned: *std.AutoHashMapUnmanaged(api.NameId, u32) },
    /// The template an expression instantiates, if any.
    inference,
    /// Attaching inferred templates to component declarations.
    apply_inference: *std.AutoHashMapUnmanaged(api.NameId, u32),
    /// `type_check.rs` over reached templates.
    types: *Scope(Typed),
    /// `unknown_known_analysis.rs` statements.
    knownness: struct { scope: *Scope(Tagged), modified: *std.ArrayList(api.NameId) },
    /// Knownness of an expression.
    tag: *Scope(Tagged),
    /// Whether an expression uses an unknown index.
    unknown_index: *Scope(Tagged),
    /// Recording the knownness of every name use.
    uses: *Scope(Tagged),
    /// Statically certain constraint-generation assignment errors.
    execution: struct { scope: *Scope(Typed), assigned: *std.StringHashMapUnmanaged(api.Span), pending: *std.ArrayList(u32) },
    /// Value of a closed constant expression.
    constant,
};

/// A handled node's result for its `Visit`: `none` for statement walks, `shape`, `wires`, `symbols`,
/// `returns`, `infer`, `apply_inference`, `uses` and `execution`; the named field otherwise.
pub const Outcome = union(enum) {
    none,
    template: ?u32,
    folded: Folded,
    exit: Exit,
    knownness: api.Knownness,
    flag: bool,
    constant: ?api.FieldElement,
};

/// The check_types.rs passes a lane runs over the definitions it owns, offered by `Analyzer.run` in the
/// reference's order. Reports collect through `Analyzer.note`; the phase fails once every lane has run.
pub const Phase = enum {
    /// `check_naming_correctness` after main and the templates: every function's symbols.
    symbols,
    /// `template_level_analyses` of one template, after its `free_of_returns`: `check_signal_correctness`.
    template_level,
    /// `function_level_analyses`: `free_of_template_elements` then `all_paths_with_return_check`.
    function_level,
    /// `bus_level_analyses`: `free_of_invalid_statements` on every bus (T2052).
    bus_level,
    /// `function_level_decorators`: constants_handler.rs on every function (T20463).
    function_decorators,
    /// `bus_level_decorators`: constants_handler.rs on every bus (T20463).
    bus_decorators,
    /// The end of `type_check`, after main's template is typed: `check_main_has_tags`.
    types,
    /// `semantic_analyses`: unknown_known_analysis.rs on every reached bus, before the templates.
    bus_knownness,
};

/// One feature lane's semantic handler. Every hook is optional; a null hook declines.
pub const Handler = struct {
    context: ?*anyopaque = null,
    /// A `function` or `bus_definition` root, or a `parallel` template, offered once during `structure`.
    /// True accepts it: the lane owns a function or bus from then on; a parallel template continues as core.
    definition: ?*const fn (?*anyopaque, *Analyzer, api.NodeId) api.Failure!bool = null,
    /// Every lane's hook runs at each `Phase`, in lane order, with `Analyzer.note` collecting; the node is
    /// the template root of a `template_level` phase, null otherwise.
    phase: ?*const fn (?*anyopaque, *Analyzer, Phase, ?api.NodeId) api.Failure!void = null,
    /// Offered every statement and expression node of every walk before the core handles it. Null declines.
    node: ?*const fn (?*anyopaque, *Analyzer, Visit, api.NodeId) api.Failure!?Outcome = null,
};

/// Handlers by lane, offered in lane order; the first to accept wins.
pub const Extensions = std.EnumArray(api.features.Lane, Handler);

/// No feature support: every feature construct fails as `UnsupportedFeature`.
pub const no_extensions: Extensions = .initFill(.{});

pub const Analyzer = struct {
    scratch: std.mem.Allocator,
    retained: std.mem.Allocator,
    program: api.Program,
    report: ?*Report,
    extensions: *const Extensions = &no_extensions,
    depth: u32 = 0,
    /// The whole `Variable` (name and accesses) whose name symbol analysis is checking: its T2021 span.
    variable_span: ?api.Span = null,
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
    /// Stores into a member of a component `type_reduction.rs` still reduces to `Component(None)`.
    unreduced: std.AutoHashMapUnmanaged(api.NodeId, void) = .empty,
    bindings: std.ArrayList(api.Binding) = .empty,
    /// During `executed`: the template whose body is checked, and each visited template's instantiator.
    executing: ?u32 = null,
    callers: []u32 = &.{},
    /// Per-analysis state of each feature lane, null until its handler sets it; allocate it from `scratch`.
    lanes: std.EnumArray(api.features.Lane, ?*anyopaque) = .initFill(null),
    /// While a phase that keeps checking after an error runs: rejections with a circom report collect here
    /// in report order instead of ending the analysis (B41b).
    collecting: bool = false,
    collected: std.ArrayList(Collected) = .empty,
    /// The last rejection was collected, so a walk may continue past it where circom does.
    recoverable: bool = false,

    // ------------------------------------------------------------------ support

    pub fn reject(self: *Analyzer, code: Code, span: ?api.Span, message: []const u8) api.Failure {
        return self.rejectDetail(code, span, message, .{});
    }

    /// `reject` with what circom formats into its report.
    pub fn rejectDetail(self: *Analyzer, code: Code, span: ?api.Span, message: []const u8, detail: Detail) api.Failure {
        const kind: DiagnosticKind, const err: api.Failure = switch (code) {
            .unsupported_feature => .{ .unsupported, error.UnsupportedFeature },
            .capacity => .{ .capacity, error.CapacityExceeded },
            else => .{ .invalid_source, error.InvalidSource },
        };
        var diagnostic: api.Diagnostic = .{ .kind = kind, .span = span, .message = message };
        if (self.report) |out| if (out.arena) |arena| {
            diagnostic.reference = if (code.stage() == .constraint_generation and span != null)
                self.executionReport(arena, code, span.?, detail) catch return error.OutOfMemory
            else
                circomReport(arena, code, span, detail) catch return error.OutOfMemory;
        };
        self.recoverable = self.collecting and err == error.InvalidSource and code != .malformed_program;
        if (self.recoverable) {
            try self.collected.append(self.scratch, .{ .code = code, .diagnostic = diagnostic });
        } else if (self.report) |out| {
            out.code = code;
            out.diagnostic = diagnostic;
        }
        return err;
    }

    /// circom's `add_report`: `rejectDetail` that goes on while a phase collects.
    pub fn note(self: *Analyzer, code: Code, span: ?api.Span, message: []const u8, detail: Detail) api.Failure!void {
        const err = self.rejectDetail(code, span, message, detail);
        if (!self.recoverable) return err;
    }

    /// Continues past `err` where circom goes on after an `add_report_and_end`: when it was collected.
    pub fn absorb(self: *Analyzer, err: api.Failure) api.Failure!void {
        if (err == error.InvalidSource and self.recoverable) return;
        return err;
    }

    /// A block's items by source statement: a declaration statement the block spliced (its declarations
    /// and initializing assignments, all spanning the statement) is one unit, as circom's
    /// `InitializationBlock`; any other item is a unit of its own.
    pub fn statements(self: *Analyzer, items: []const api.NodeId) api.Failure![]const []const api.NodeId {
        var units: std.ArrayList([]const api.NodeId) = .empty;
        var start: usize = 0;
        while (start < items.len) {
            var end = start + 1;
            const first = try self.get(items[start]);
            if (first.data == .declaration) while (end < items.len) : (end += 1) {
                const next = try self.get(items[end]);
                if ((next.data != .declaration and next.data != .assignment) or !std.meta.eql(next.span, first.span)) break;
            };
            try units.append(self.scratch, items[start..end]);
            start = end;
        }
        return units.items;
    }

    /// Ends a collecting phase: fails with every collected report when there is one, the first as the
    /// rejection and the rest as its `following` reports.
    pub fn checkpoint(self: *Analyzer) api.Failure!void {
        self.collecting = false;
        self.recoverable = false;
        if (self.collected.items.len == 0) return;
        const first = self.collected.items[0];
        if (self.report) |out| {
            out.code = first.code;
            out.diagnostic = first.diagnostic;
            if (out.arena) |arena| if (first.diagnostic.reference != null) {
                var following: std.ArrayList(api.Reference) = .empty;
                for (self.collected.items[1..]) |entry| if (entry.diagnostic.reference) |reference| try following.append(arena, reference);
                out.diagnostic.following = following.items;
            };
        }
        return error.InvalidSource;
    }

    /// Runs every lane's `phase` hook with reports collecting, then fails with them.
    pub fn runPhase(self: *Analyzer, phase: Phase) api.Failure!void {
        self.collecting = true;
        try self.offerPhase(phase, null);
        try self.checkpoint();
    }

    pub fn offerPhase(self: *Analyzer, phase: Phase, subject: ?api.NodeId) api.Failure!void {
        for (&self.extensions.values) |*handler| {
            const hook = handler.phase orelse continue;
            try hook(handler.context, self, phase, subject);
        }
    }

    /// P1002 as `produce_report_with_main_components` gives it: each main's initializer, the first primary.
    fn multipleMain(self: *Analyzer) api.Failure {
        const err = self.reject(.multiple_main, (try self.get(self.main.?)).span, "P1002: multiple main components in the project structure");
        const out = self.report orelse return err;
        const arena = out.arena orelse return err;
        var labels: std.ArrayList(api.Reference.Label) = .empty;
        for (self.program.roots) |id| {
            const node = try self.get(id);
            if (node.data != .main) continue;
            const at = (try self.get(node.data.main.initializer)).span;
            try labels.append(arena, if (labels.items.len == 0) .{ .span = at, .message = "This is a main component" } else .{ .primary = false, .span = at, .message = "Here it is another main component" });
        }
        out.diagnostic.reference = .{ .code = "P1002", .message = "Multiple main components in the project structure", .labels = labels.items };
        return err;
    }

    /// Formatted text for a report, in the report's arena; empty without one.
    pub fn reportPrint(self: *Analyzer, comptime format: []const u8, args: anytype) []const u8 {
        const arena = (self.report orelse return "").arena orelse return "";
        return std.fmt.allocPrint(arena, format, args) catch "";
    }

    /// A name's text for a report, copied into the report's arena (the program copy dies with the analysis).
    pub fn reportName(self: *Analyzer, name: api.NameId) []const u8 {
        const arena = (self.report orelse return "").arena orelse return "";
        return arena.dupe(u8, self.program.names[name.index()]) catch "";
    }

    pub fn malformed(self: *Analyzer, span: ?api.Span, message: []const u8) api.Failure {
        return self.reject(.malformed_program, span, message);
    }

    /// A node no handler and no core walk accepts: unsupported when a feature lane owns it.
    pub fn unhandled(self: *Analyzer, node: api.Node, message: []const u8) api.Failure {
        if (api.features.owner(node.data)) |lane| return self.reject(.unsupported_feature, node.span, api.features.unsupported(lane));
        return self.malformed(node.span, message);
    }

    /// Offers `id` under `visit` to the feature handlers in lane order.
    pub fn offer(self: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!?Outcome {
        if (self.extensions == &no_extensions) return null;
        for (&self.extensions.values) |*handler| {
            const hook = handler.node orelse continue;
            if (try hook(handler.context, self, visit, id)) |result| return result;
        }
        return null;
    }

    pub fn offerDefinition(self: *Analyzer, id: api.NodeId) api.Failure!bool {
        for (&self.extensions.values) |*handler| {
            const hook = handler.definition orelse continue;
            if (try hook(handler.context, self, id)) return true;
        }
        return false;
    }

    /// The `tag` field of a handler's outcome; a mismatched outcome is a malformed handler.
    pub fn outcome(self: *Analyzer, comptime want: std.meta.Tag(Outcome), value: Outcome) api.Failure!@FieldType(Outcome, @tagName(want)) {
        if (value != want) return self.malformed(null, "a feature handler returned the wrong outcome for its walk");
        return @field(value, @tagName(want));
    }

    /// Runs `visit` over a statement, as the core walks do for nested statements.
    pub fn visitStatement(self: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!Outcome {
        switch (visit) {
            .shape => try self.statementShape(id),
            .wires => |wires| try self.collectWires(id, wires),
            .symbols => |scope| try self.symbolStatement(scope, id),
            .returns => try self.returns(id),
            .infer => |state| try self.inferStatement(id, state.components, state.assigned),
            .apply_inference => |assigned| try self.applyInference(id, assigned),
            .types => |scope| try self.typeStatement(scope, id),
            .knownness => |state| return .{ .exit = try self.tagStatement(state.scope, state.modified, id) },
            .execution => |state| try self.executeStatement(state.scope, state.assigned, state.pending, id),
            .inference, .tag, .unknown_index, .uses, .constant => return self.malformed((try self.get(id)).span, "an expression walk visited a statement"),
        }
        return .none;
    }

    /// Runs `visit` over an expression, as the core walks do for subexpressions.
    pub fn visitExpression(self: *Analyzer, visit: Visit, id: api.NodeId) api.Failure!Outcome {
        return switch (visit) {
            .shape => blk: {
                try self.expressionShape(id);
                break :blk .none;
            },
            .symbols => |scope| blk: {
                try self.symbolExpression(scope, id);
                break :blk .none;
            },
            .inference => .{ .template = try self.inference(id) },
            .types => |scope| .{ .folded = try self.typeExpression(scope, id) },
            .tag => |scope| .{ .knownness = try self.tag(scope, id) },
            .unknown_index => |scope| .{ .flag = try self.unknownIndex(scope, id) },
            .uses => |scope| blk: {
                try self.recordUses(scope, id);
                break :blk .none;
            },
            .constant => .{ .constant = try self.constant(id) },
            .wires, .returns, .infer, .apply_inference, .knownness, .execution => self.malformed((try self.get(id)).span, "a statement walk visited an expression"),
        };
    }

    pub fn unsupported(self: *Analyzer, span: ?api.Span, message: []const u8) api.Failure {
        return self.reject(.unsupported_feature, span, message);
    }

    pub fn get(self: *Analyzer, id: api.NodeId) api.Failure!api.Node {
        if (id.index() >= self.program.nodes.len) return self.malformed(null, "node ID outside the node pool");
        return self.program.nodes[id.index()];
    }

    pub fn canon(self: *Analyzer, id: api.NameId, span: ?api.Span) api.Failure!api.NameId {
        if (id.index() >= self.canonical.len) return self.malformed(span, "name ID outside the name table");
        return self.canonical[id.index()];
    }

    pub fn enter(self: *Analyzer, span: ?api.Span) api.Failure!void {
        if (self.depth >= max_depth) return self.reject(.capacity, span, "program nesting exceeds the semantic depth limit");
        self.depth += 1;
    }

    pub fn leave(self: *Analyzer) void {
        self.depth -= 1;
    }

    pub fn template(self: *Analyzer, name: api.NameId) ?u32 {
        return self.by_name.get(name);
    }

    /// Template named by a call's callee, or null when the callee names no template.
    pub fn callee(self: *Analyzer, call: @FieldType(Data, "call")) api.Failure!?u32 {
        const node = try self.get(call.callee);
        if (node.data != .name) return self.malformed(node.span, "call target is not a name");
        return self.template(try self.canon(node.data.name, node.span));
    }

    pub fn path(self: *Analyzer, id: api.NodeId) api.Failure!Path {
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

    pub fn numberValue(self: *Analyzer, span: api.Span) api.Failure!api.FieldElement {
        const index = span.source.index();
        if (index >= self.program.sources.len) return self.malformed(span, "number names an unknown source");
        const bytes = span.bytes(self.program.sources[index]) catch return self.malformed(span, "number span outside its source");
        const hex = std.mem.startsWith(u8, bytes, "0x");
        return field.parse(if (hex) bytes[2..] else bytes, if (hex) 16 else 10) catch self.malformed(span, "invalid number literal");
    }

    /// Value of a closed compile-time expression of literals and operators, or null.
    pub fn constant(self: *Analyzer, id: api.NodeId) api.Failure!?api.FieldElement {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.constant, id)) |result| return self.outcome(.constant, result);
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
    pub fn structure(self: *Analyzer) api.Failure!void {
        var mains: usize = 0;
        for (self.program.roots) |id| {
            const node = try self.get(id);
            switch (node.data) {
                .pragma, .include => {},
                .function => if (!try self.offerDefinition(id)) return self.unsupported(node.span, "function definitions are not supported"),
                .bus_definition => if (!try self.offerDefinition(id)) return self.unsupported(node.span, "bus definitions are not supported"),
                .template => |definition| {
                    if (definition.parallel and !try self.offerDefinition(id))
                        return self.unsupported(node.span, "parallel templates are not supported");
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
        if (mains > 1) return self.multipleMain();
        try custom.pragmaChains(self);
        for (self.program.roots) |id| {
            const node = try self.get(id);
            if (node.data != .template) continue;
            const definition = node.data.template;
            const name = try self.canon(definition.name, node.span);
            const entry = try self.by_name.getOrPut(self.scratch, name);
            if (entry.found_existing) return self.rejectDetail(.same_symbol_declared_twice, node.span, "T2008: duplicated callable symbol", .{ .name = self.program.names[definition.name.index()] });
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

    pub fn statementShape(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.shape, id)) |_| return;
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
            else => return self.unhandled(node, "expected a statement"),
        }
    }

    /// Index expressions of an access chain.
    pub fn accessShape(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const access = try self.path(id);
        for (access.before) |index| try self.expressionShape(index);
        for (access.after) |index| try self.expressionShape(index);
    }

    pub fn expressionShape(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.shape, id)) |_| return;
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
            // `_` outside a substitution target is a variable named `_`, which symbol analysis reports.
            .underscore => {},
            // Sugar removal drops `parallel` around a template call; type checking rejects any other operand.
            .parallel => |operand| try self.expressionShape(operand),
            // Only main's arguments get here: sugar removal takes them in templates, TAC01 in functions.
            .anonymous_component => return self.unsupported(node.span, "an anonymous component in main's arguments crashes the reference"),
            else => return self.unhandled(node, "expected an expression"),
        }
    }

    /// Input and output declarations anywhere in a template body (`fill_inputs_and_outputs`).
    pub fn collectWires(self: *Analyzer, id: api.NodeId, wires: *std.ArrayList(Wire)) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .wires = wires }, id)) |_| return;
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

    pub fn symbols(self: *Analyzer) api.Failure!void {
        var scope: Scope(Named) = .{};
        const main = (try self.get(self.main.?)).data.main;
        const initializer = try self.get(main.initializer);
        if (initializer.data == .call) if (try self.callee(initializer.data.call)) |index| {
            const target = self.templates.items[index];
            for (main.public_inputs) |name| {
                const wire = target.wire(try self.canon(name, initializer.span));
                if (wire == null or wire.?.output)
                    try self.note(.same_symbol_declared_twice, initializer.span, "T2008: invalid public list; a public name is not an input signal of the main template", .{ .title = "Invalid public list", .label = "{name} is not an input signal", .name = self.program.names[name.index()] });
            }
        };
        try self.symbolExpression(&scope, main.initializer);
        for (self.templates.items) |definition| {
            if (self.copied(definition)) continue;
            scope = .{};
            try scope.push(self.scratch);
            try self.symbolParameters(&scope, definition.parameters, definition.span);
            for (definition.body) |item| try self.symbolStatement(&scope, item);
        }
    }

    /// `analyze_symbols`' parameters: one T2008 however many collide.
    pub fn symbolParameters(self: *Analyzer, scope: *Scope(Named), parameters: []const api.NameId, span: api.Span) api.Failure!void {
        var collision = false;
        for (parameters) |name| {
            const canonical = try self.canon(name, span);
            if (scope.inInnermost(canonical)) {
                collision = true;
            } else try scope.entries.append(self.scratch, .{ .name = canonical });
        }
        if (collision) try self.note(.same_symbol_declared_twice, span, "T2008: symbol declared twice", .{ .title = "Symbol declared twice", .label = "Declaring same symbol twice", .span = self.parameterSpan(span) });
    }

    /// The parenthesized parameter list of a definition spanning `span`, circom's `param_location`.
    fn parameterSpan(self: *Analyzer, span: api.Span) ?api.Span {
        const index = span.source.index();
        if (index >= self.program.sources.len) return null;
        const bytes = span.bytes(self.program.sources[index]) catch return null;
        const open = std.mem.indexOfScalar(u8, bytes, '(') orelse return null;
        const close = std.mem.indexOfScalarPos(u8, bytes, open, ')') orelse return null;
        return .{ .source = span.source, .start = span.start + @as(u32, @intCast(open)), .end = span.start + @as(u32, @intCast(close + 1)) };
    }

    /// The call's own span where a dropped `parallel` left the operator's span on it (`parallel H(x)`, also
    /// parenthesized): from the callee through its argument list's `)`, as circom's `Call` meta.
    fn callSpan(self: *Analyzer, span: api.Span, target: api.Span) api.Span {
        if (target.start == span.start or target.source != span.source) return span;
        const index = span.source.index();
        if (index >= self.program.sources.len) return span;
        const bytes = self.program.sources[index].bytes;
        if (span.end > bytes.len) return span;
        var depth: usize = 0;
        var at: usize = target.end;
        while (at < span.end) : (at += 1) {
            if (std.mem.startsWith(u8, bytes[at..span.end], "//")) {
                at = std.mem.indexOfScalarPos(u8, bytes[0..span.end], at, '\n') orelse return span;
            } else if (std.mem.startsWith(u8, bytes[at..span.end], "/*")) {
                at = (std.mem.indexOfPos(u8, bytes[0..span.end], at + 2, "*/") orelse return span) + 1;
            } else if (bytes[at] == '(') {
                depth += 1;
            } else if (bytes[at] == ')') {
                if (depth == 0) return span;
                depth -= 1;
                if (depth == 0) return .{ .source = span.source, .start = target.start, .end = @intCast(at + 1) };
            }
        }
        return span;
    }

    pub fn declareSymbol(self: *Analyzer, scope: *Scope(Named), name: api.NameId, span: api.Span) api.Failure!void {
        if (scope.inInnermost(name)) return self.note(.same_symbol_declared_twice, span, "T2008: symbol declared twice", .{ .title = "Symbol declared twice", .label = "Declaring same symbol twice" });
        try scope.entries.append(self.scratch, .{ .name = name });
    }

    pub fn symbolStatement(self: *Analyzer, scope: *Scope(Named), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .symbols = scope }, id)) |_| return;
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
                // A `var` array's implicit initialization to zeros: its lengths again, innermost first.
                if (declaration.kind == .variable and declaration.zeroed) {
                    var index = declaration.dimensions.len;
                    while (index > 0) {
                        index -= 1;
                        try self.symbolExpression(scope, declaration.dimensions[index]);
                    }
                }
                if (declaration.initializer) |value| try self.symbolExpression(scope, value);
            },
            .assignment => |assignment| {
                try self.symbolExpression(scope, assignment.value);
                const access = try self.path(assignment.target);
                if (scope.find(access.name) == null) try self.note(.non_existent_symbol, node.span, "T2021: undeclared symbol", .{});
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
            else => return self.unhandled(node, "expected a statement"),
        }
    }

    pub fn symbolExpression(self: *Analyzer, scope: *Scope(Named), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .symbols = scope }, id)) |_| return;
        switch (node.data) {
            .number, .literal => {},
            .name => |name| if (scope.find(try self.canon(name, node.span)) == null)
                try self.note(.non_existent_symbol, self.variable_span orelse node.span, "T2021: undeclared symbol", .{}),
            .underscore => try self.note(.non_existent_symbol, node.span, "T2021: undeclared symbol", .{}),
            .index => |index| {
                const outer = self.variable_span;
                if (outer == null) self.variable_span = node.span;
                try self.symbolExpression(scope, index.base);
                self.variable_span = null;
                try self.symbolExpression(scope, index.index);
                self.variable_span = outer;
            },
            .member => |member| {
                const outer = self.variable_span;
                if (outer == null) self.variable_span = node.span;
                defer self.variable_span = outer;
                try self.symbolExpression(scope, member.base);
            },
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
                // An unknown callee or a wrong argument count ends the call's analysis.
                const span = self.callSpan(node.span, (try self.get(call.callee)).span);
                const index = (try self.callee(call)) orelse return self.note(.non_existent_symbol, span, "T2021: calling unknown symbol", calling);
                if (call.arguments.len != self.templates.items[index].parameters.len)
                    return self.note(.function_wrong_number_of_arguments, span, "T2012: calling a template with the wrong number of arguments", .{ .values = .{ self.templates.items[index].parameters.len, call.arguments.len } });
                for (call.arguments) |argument| try self.symbolExpression(scope, argument);
            },
            .parallel => |operand| try self.symbolExpression(scope, operand),
            else => return self.unhandled(node, "expected an expression"),
        }
    }

    // ------------------------------------------------------------------ no_returns_in_template.rs

    pub fn returns(self: *Analyzer, id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.returns, id)) |_| return;
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.returns(item),
            .if_statement => |statement| {
                try self.returns(statement.yes);
                if (statement.no) |no| try self.returns(no);
            },
            .return_statement => try self.note(.template_with_return_statement, node.span, "T2024: return found in template", .{}),
            else => {},
        }
    }

    // ------------------------------------------------------------------ type_reduction.rs

    /// `reduce_template` over every template body, reached or not: a component's member that is neither
    /// an input nor an output of the template last stored to it, in program order, is T2046. Its
    /// environment has no blocks.
    /// The arrays lowering's copy of main's template, whose original the per-definition passes already check.
    pub fn copied(self: *Analyzer, definition: Template) bool {
        return self.program.nodes[definition.node.index()].data.template.original != null;
    }

    pub fn reduce(self: *Analyzer) api.Failure!void {
        for (self.templates.items) |definition| {
            if (self.copied(definition)) continue;
            var scope: Scope(Reduced) = .{};
            for (definition.parameters) |name| try scope.entries.append(self.scratch, .{ .name = try self.canon(name, definition.span), .reduction = .variable });
            for (definition.body) |item| try self.reduceStatement(&scope, item);
        }
    }

    pub const Reduction = union(enum) { variable, wire, component: ?u32 };
    pub const Reduced = struct { name: api.NameId, reduction: Reduction };

    fn reduceStatement(self: *Analyzer, scope: *Scope(Reduced), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .block, .initialization => |items| for (items) |item| try self.reduceStatement(scope, item),
            .declaration => |declaration| {
                const name = try self.canon(declaration.name, node.span);
                try scope.entries.append(self.scratch, .{ .name = name, .reduction = switch (declaration.kind) {
                    .variable => .variable,
                    .component => .{ .component = null },
                    else => .wire,
                } });
                for (declaration.dimensions) |dimension| _ = try self.reduceExpression(scope, dimension);
                // A `var` array's implicit initialization to zeros repeats its lengths.
                if (declaration.kind == .variable and declaration.zeroed) for (declaration.dimensions) |dimension| {
                    _ = try self.reduceExpression(scope, dimension);
                };
                if (declaration.initializer) |value| try self.reduceStore(scope, name, false, value);
            },
            .assignment => |assignment| {
                const target = try self.get(assignment.target);
                if (!isAccess(target.data)) {
                    _ = try self.reduceExpression(scope, assignment.target);
                    _ = try self.reduceExpression(scope, assignment.value);
                    return;
                }
                const access = try self.reduceAccess(scope, assignment.target, node.span);
                if (access.member and access.reduction == .component) try self.unreduced.put(self.scratch, id, {});
                try self.reduceStore(scope, access.name, access.member, assignment.value);
            },
            .constraint => |constraint| {
                _ = try self.reduceExpression(scope, constraint.left);
                _ = try self.reduceExpression(scope, constraint.right);
            },
            .if_statement => |statement| {
                _ = try self.reduceExpression(scope, statement.condition);
                try self.reduceStatement(scope, statement.yes);
                if (statement.no) |no| try self.reduceStatement(scope, no);
            },
            .while_statement => |loop| {
                _ = try self.reduceExpression(scope, loop.condition);
                try self.reduceStatement(scope, loop.body);
            },
            .for_statement => |loop| {
                try self.reduceStatement(scope, loop.initializer);
                _ = try self.reduceExpression(scope, loop.condition);
                try self.reduceStatement(scope, loop.body);
                try self.reduceStatement(scope, loop.step);
            },
            .return_statement => |value| if (value) |expression| {
                _ = try self.reduceExpression(scope, expression);
            },
            .assert_statement => |value| _ = try self.reduceExpression(scope, value),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.get(argument)).data != .string) _ = try self.reduceExpression(scope, argument);
            },
            else => {},
        }
    }

    /// `reduce_types_in_substitution` after the target: a store to a whole component, indexes aside, gives
    /// it the value's reduction when the value has one.
    fn reduceStore(self: *Analyzer, scope: *Scope(Reduced), name: api.NameId, member: bool, value: api.NodeId) api.Failure!void {
        const reduction = try self.reduceExpression(scope, value);
        if (member) return;
        const entry = scope.find(name) orelse return;
        if (entry.reduction != .component) return;
        if (reduction) |found| entry.reduction = found;
    }

    /// The reduction an expression's meta carries: of a variable access, a call or a parallel call; null
    /// for any other expression.
    fn reduceExpression(self: *Analyzer, scope: *Scope(Reduced), id: api.NodeId) api.Failure!?Reduction {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        switch (node.data) {
            .name, .index, .member => return (try self.reduceAccess(scope, id, node.span)).reduction,
            .unary => |unary| _ = try self.reduceExpression(scope, unary.operand),
            .binary => |binary| {
                _ = try self.reduceExpression(scope, binary.left);
                _ = try self.reduceExpression(scope, binary.right);
            },
            .conditional => |conditional| {
                _ = try self.reduceExpression(scope, conditional.condition);
                _ = try self.reduceExpression(scope, conditional.yes);
                _ = try self.reduceExpression(scope, conditional.no);
            },
            .call => |call| {
                for (call.arguments) |argument| _ = try self.reduceExpression(scope, argument);
                return .{ .component = try self.callee(call) };
            },
            // type_reduction.rs copies the operand's reduction, which only an access or a call sets: circom
            // panics on any other operand.
            .parallel => |value| return (try self.reduceExpression(scope, value)) orelse
                return self.unsupported(node.span, "circom panics on a parallel operator over an expression"),
            .array_literal, .tuple => |values| for (values) |value| {
                _ = try self.reduceExpression(scope, value);
            },
            .anonymous_component => |anonymous| {
                for (anonymous.arguments) |argument| _ = try self.reduceExpression(scope, argument);
                for (anonymous.inputs) |input| _ = try self.reduceExpression(scope, input.value);
            },
            else => {},
        }
        return null;
    }

    /// `reduce_types_in_variable`: its indexes reduced in order, and T2046 at `span` for a member a
    /// component's template lacks, after which the rest of the access is not reduced.
    fn reduceAccess(self: *Analyzer, scope: *Scope(Reduced), id: api.NodeId, span: api.Span) api.Failure!struct { name: api.NameId, member: bool, reduction: Reduction } {
        // Innermost first: the root name, then each index or member outwards.
        var chain: std.ArrayList(api.NodeId) = .empty;
        var current = id;
        while (true) {
            if (chain.items.len >= max_depth) return self.reject(.capacity, span, "access chain exceeds the semantic depth limit");
            try chain.append(self.scratch, current);
            const node = try self.get(current);
            current = switch (node.data) {
                .index => |index| index.base,
                .member => |member| member.base,
                .name => break,
                else => return self.malformed(node.span, "expected a variable access"),
            };
        }
        std.mem.reverse(api.NodeId, chain.items);
        const root = try self.get(chain.items[0]);
        const name = try self.canon(root.data.name, root.span);
        var reduction: Reduction = if (scope.find(name)) |entry| entry.reduction else .variable;
        var member = false;
        for (chain.items[1..]) |step| switch ((try self.get(step)).data) {
            .index => |index| _ = try self.reduceExpression(scope, index.index),
            .member => |access| {
                member = true;
                switch (reduction) {
                    .component => |known| if (known) |template_index| {
                        const wanted = try self.canon(access.name, span);
                        if (self.templates.items[template_index].wire(wanted) == null) {
                            try self.note(.invalid_signal_access, span, "T2046: only accesses to input/output signals of a component are allowed", .{
                                .title = "Bus or signal not defined in component",
                                .label = self.reportPrint("{s} is not defined in {s}", .{ self.program.names[access.name.index()], self.program.names[root.data.name.index()] }),
                            });
                            return .{ .name = name, .member = member, .reduction = reduction };
                        }
                        reduction = .wire;
                    },
                    .variable, .wire => {},
                }
            },
            else => {},
        };
        return .{ .name = name, .member = member, .reduction = reduction };
    }

    // ------------------------------------------------------------------ component_type_inference.rs

    /// Per template, the last template call assigned to each component name, attached to the first
    /// declaration of that name.
    pub fn infer(self: *Analyzer) api.Failure!void {
        for (self.templates.items) |definition| {
            var components: std.AutoHashMapUnmanaged(api.NameId, void) = .empty;
            var assigned: std.AutoHashMapUnmanaged(api.NameId, u32) = .empty;
            for (definition.body) |item| try self.inferStatement(item, &components, &assigned);
            for (definition.body) |item| try self.applyInference(item, &assigned);
        }
    }

    pub fn inferStatement(self: *Analyzer, id: api.NodeId, components: *std.AutoHashMapUnmanaged(api.NameId, void), assigned: *std.AutoHashMapUnmanaged(api.NameId, u32)) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .infer = .{ .components = components, .assigned = assigned } }, id)) |_| return;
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

    pub fn inference(self: *Analyzer, id: api.NodeId) api.Failure!?u32 {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.inference, id)) |result| return self.outcome(.template, result);
        return switch (node.data) {
            .conditional => |conditional| (try self.inference(conditional.yes)) orelse try self.inference(conditional.no),
            .call => |call| try self.callee(call),
            else => null,
        };
    }

    pub fn applyInference(self: *Analyzer, id: api.NodeId, assigned: *std.AutoHashMapUnmanaged(api.NameId, u32)) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .apply_inference = assigned }, id)) |_| return;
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

    pub fn typeId(self: *Analyzer, value: api.Type) api.Failure!api.TypeId {
        const id = try api.TypeId.fromIndex(self.types.items.len);
        try self.types.append(self.retained, value);
        return id;
    }

    /// Null for a component no template call is ever assigned to, which the reference cannot type either.
    pub fn declarationType(self: *Analyzer, id: api.NodeId, declaration: @FieldType(Data, "declaration")) api.Failure!?api.TypeId {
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

    pub fn typeMain(self: *Analyzer) api.Failure!void {
        try self.types.appendSlice(self.retained, &.{ .field, .signal });
        self.reached = try self.scratch.alloc(bool, self.templates.items.len);
        @memset(self.reached, false);
        self.component_types = try self.scratch.alloc(?api.TypeId, self.templates.items.len);
        @memset(self.component_types, null);
        var scope: Scope(Typed) = .{};
        const main = (try self.get(self.main.?)).data.main;
        const initializer = try self.get(main.initializer);
        // `parallel` types as its template operand, then main is not a call.
        if (initializer.data == .parallel) {
            const operand = initializer.data.parallel;
            if (try self.typeExpression(&scope, operand) != .template)
                return self.reject(.parallel_operator_with_wrong_types, (try self.get(operand)).span, "T2047: the parallel operator applies to templates only");
            return self.reject(.illegal_main_expression, initializer.span, "T2063: the main component should be a template");
        }
        _ = try self.typeExpression(&scope, main.initializer);
        if (initializer.data != .call or try self.callee(initializer.data.call) == null)
            return self.reject(.illegal_main_expression, initializer.span, "T2063: the main component should be a template");
    }

    pub fn typeTemplate(self: *Analyzer, index: u32) api.Failure!void {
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

    /// One statement of `type_statement`: circom ends a statement at its first `add_report_and_end` and
    /// types the next, so a collected rejection stops here.
    pub fn typeStatement(self: *Analyzer, scope: *Scope(Typed), id: api.NodeId) api.Failure!void {
        self.typeStatementOnce(scope, id) catch |err| try self.absorb(err);
    }

    /// `typeExpression`, or null after a collected rejection (`Result::Err(())`).
    pub fn typeOrNull(self: *Analyzer, scope: *Scope(Typed), id: api.NodeId) api.Failure!?Folded {
        return self.typeExpression(scope, id) catch |err| {
            try self.absorb(err);
            return null;
        };
    }

    /// Fails as an expression whose operand failed with a collected report, adding none.
    pub fn failed(self: *Analyzer) api.Failure {
        _ = self;
        return error.InvalidSource;
    }

    fn typeStatementOnce(self: *Analyzer, scope: *Scope(Typed), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .types = scope }, id)) |_| return;
        switch (node.data) {
            .block => |items| {
                try scope.push(self.scratch);
                for (items) |item| try self.typeStatement(scope, item);
                scope.pop();
            },
            .initialization => |items| for (items) |item| try self.typeStatement(scope, item),
            .declaration => |declaration| {
                // `type_array_of_expressions`: every length typed; checked only when all typed.
                const lengths = try self.scratch.alloc(Folded, declaration.dimensions.len);
                var typed = true;
                for (declaration.dimensions, lengths) |dimension, *length| {
                    length.* = try self.typeOrNull(scope, dimension) orelse blk: {
                        typed = false;
                        break :blk .{ .arithmetic = 0 };
                    };
                }
                if (typed) for (declaration.dimensions, lengths) |dimension, folded| {
                    if (!folded.single()) try self.note(if (folded == .bus) .invalid_array_size_bus else .invalid_array_size, (try self.get(dimension)).span, "T2033: array lengths must be single arithmetic expressions", arraySize(folded));
                };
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
                if (declaration.kind == .variable and declaration.zeroed and declaration.dimensions.len > 0)
                    self.typeZeros(scope, node.span, declaration.dimensions) catch |err| try self.absorb(err);
                if (declaration.initializer) |value| {
                    // The initialization block's own substitution, a statement of its own.
                    const target: Path = .{ .root = id, .name = name, .before = &.{}, .member = null, .after = &.{} };
                    self.typeAssignment(scope, node.span, .variable, target, value) catch |err| try self.absorb(err);
                }
            },
            .assignment => |assignment| try self.typeAssignment(scope, node.span, assignment.kind, try self.path(assignment.target), assignment.value),
            .constraint => |constraint| {
                const left = try self.typeOrNull(scope, constraint.left);
                const right = try self.typeOrNull(scope, constraint.right);
                try self.typeConstraint(constraint.left, left orelse return, constraint.right, right orelse return);
            },
            .if_statement => |statement| {
                const condition = try self.typeOrNull(scope, statement.condition);
                try self.typeStatement(scope, statement.yes);
                if (statement.no) |no| try self.typeStatement(scope, no);
                try self.checkCondition(statement.condition, condition orelse return);
            },
            .assert_statement => |value| {
                const folded = try self.typeExpression(scope, value);
                if (!folded.single()) try self.note(.must_be_single_arithmetic, node.span, "T2044: assert takes a single arithmetic expression", singleArithmetic(folded));
            },
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.get(argument)).data == .string) continue;
                const folded = try self.typeExpression(scope, argument);
                if (!folded.single())
                    try self.note(.must_be_single_arithmetic, node.span, "T2044: log takes single arithmetic expressions", singleArithmetic(folded));
            },
            .return_statement => return self.reject(.template_with_return_statement, node.span, "T2024: return found in template"),
            else => return self.unhandled(node, "expected a statement"),
        }
    }

    /// A `var` array's implicit `x = 0` (`split_declaration_into_single_nodes`): nested `UniformArray`s, the
    /// innermost over the last length, each length typed again and reported at the declaration.
    fn typeZeros(self: *Analyzer, scope: *Scope(Typed), span: api.Span, dimensions: []const api.NodeId) api.Failure!void {
        var index = dimensions.len;
        while (index > 0) {
            index -= 1;
            switch (try self.typeExpression(scope, dimensions[index])) {
                .template => try self.note(.invalid_array_type, span, "T2034: an array length is a component", .{}),
                .bus => try self.note(.invalid_array_type, span, "T2034: an array length is a bus", .{ .label = "Buses can not be declared inside inline arrays" }),
                .arithmetic => |count| if (count != 0) try self.note(.invalid_array_type, span, "T2034: an array length is an array", .{}),
            }
        }
    }

    /// The `ConstraintEquality` checks once both sides typed: T2047 for each component side, then T2046.
    pub fn typeConstraint(self: *Analyzer, left_id: api.NodeId, left: Folded, right_id: api.NodeId, right: Folded) api.Failure!void {
        if (left == .template) try self.note(.must_be_arithmetic, (try self.get(left_id)).span, "T2047: constraints relate arithmetic expressions, not components", .{});
        if (right == .template) try self.note(.must_be_arithmetic, (try self.get(right_id)).span, "T2047: constraints relate arithmetic expressions, not components", .{});
        if (left.dim() != right.dim()) try self.note(.must_be_same_dimension, (try self.get(right_id)).span, "T2046: constrained arrays must have the same dimensions", .{ .values = .{ right.dim(), left.dim() } });
    }

    /// The condition check of `IfThenElse` and `While`, after their bodies typed.
    pub fn checkCondition(self: *Analyzer, condition_id: api.NodeId, condition: Folded) api.Failure!void {
        if (!condition.single()) try self.note(.must_be_single_arithmetic, (try self.get(condition_id)).span, "T2044: a condition must be a single arithmetic expression", singleArithmetic(condition));
    }

    pub fn typeAssignment(self: *Analyzer, scope: *Scope(Typed), span: api.Span, kind: AssignmentKind, target: Path, value: api.NodeId) api.Failure!void {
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
                .arithmetic, .bus => return self.reject(.assign_expression_to_component, span, "T2057: expected template but found expression"),
            },
            .variable, .signal => |dimensions| switch (folded) {
                .template => return self.reject(.assign_component_to_expression, span, "T2060: expected expression but found template"),
                .arithmetic => |found| if (found != dimensions)
                    return self.rejectDetail(.assign_different_dimensions, span, "T2061: assignee and assigned dimensions do not match", .{ .values = .{ dimensions, found } }),
                .bus => return self.reject(.wrong_types_in_assign_operation_bus, span, "T2059: a bus is assigned to a signal or variable"),
            },
        }
    }

    pub fn typeIndexes(self: *Analyzer, scope: *Scope(Typed), access: Path) api.Failure!void {
        // `treat_access` never fails: an index that does not type is skipped.
        for ([_][]const api.NodeId{ access.before, access.after }) |indexes| for (indexes) |index| {
            const folded = try self.typeOrNull(scope, index) orelse continue;
            if (!folded.single())
                try self.note(if (folded == .bus) .invalid_array_size_bus else .invalid_array_size, (try self.get(index)).span, "T2033: array indexes must be single arithmetic expressions", arraySize(folded));
        };
    }

    /// `apply_access_to_symbol` for the core subset: array accesses, then at most one component member.
    pub fn designate(self: *Analyzer, scope: *Scope(Typed), access: Path, span: api.Span) api.Failure!Designated {
        const symbol = (scope.find(access.name) orelse return self.reject(.non_existent_symbol, span, "T2021: undeclared symbol")).*;
        if (symbol.declaration != access.root) try self.uses.put(self.scratch, access.root, symbol.declaration);
        const access_values: Detail = .{ .values = .{ symbol.dimensions, access.before.len } };
        // `check_if_it_is_a_tag` comes first: a component member needs every index (more wrap around).
        if (access.member != null and symbol.kind == .component and access.before.len != symbol.dimensions)
            return self.reject(.invalid_partial_array, span, "T2043: only variable arrays can be accessed partially");
        if (access.before.len > symbol.dimensions)
            return self.rejectDetail(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression", access_values);
        const remaining: u32 = symbol.dimensions - @as(u32, @intCast(access.before.len));
        if (access.member) |member| {
            if (remaining > 0) return self.rejectDetail(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression", access_values);
            if (symbol.kind != .component) return self.unsupported(span, "signal tag accesses are not supported");
            const index = symbol.template orelse return self.reject(.uninitialized_component, span, "T20466: accessing a signal of a component that has not been initialized");
            const wire = self.templates.items[index].wire(member) orelse
                return self.reject(.invalid_signal_access, span, "T2046: only accesses to input/output signals of a component are allowed");
            if (access.after.len > wire.dimensions)
                return self.rejectDetail(.invalid_array_access, span, "T2032: array access does not match the dimensions of the expression", .{ .values = .{ wire.dimensions, access.after.len } });
            return .{ .signal = wire.dimensions - @as(u32, @intCast(access.after.len)) };
        }
        return switch (symbol.kind) {
            .parameter, .variable => .{ .variable = remaining },
            .signal_input, .signal_output, .signal_intermediate => .{ .signal = remaining },
            .component => if (remaining == 0) .{ .component = symbol.template } else self.reject(.invalid_partial_array, span, "T2043: only variable arrays can be accessed partially"),
        };
    }

    pub fn typeExpression(self: *Analyzer, scope: *Scope(Typed), id: api.NodeId) api.Failure!Folded {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .types = scope }, id)) |result| return self.outcome(.folded, result);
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
                // Both sides typed before either result is used, then a T2028 for each wrong side.
                const left = try self.typeOrNull(scope, binary.left) orelse {
                    _ = try self.typeOrNull(scope, binary.right);
                    return self.failed();
                };
                const right = try self.typeOrNull(scope, binary.right) orelse return self.failed();
                if (!left.single()) try self.note(.infix_operator_with_wrong_types, (try self.get(binary.left)).span, "T2028: type not allowed by the operator", .{});
                if (!right.single()) try self.note(.infix_operator_with_wrong_types, (try self.get(binary.right)).span, "T2028: type not allowed by the operator", .{});
                if (!left.single() or !right.single()) return self.failed();
                return .{ .arithmetic = 0 };
            },
            .conditional => |conditional| {
                // `InlineSwitchOp`: the true branch's type, whatever else failed or mismatched.
                const condition = try self.typeOrNull(scope, conditional.condition);
                const yes = try self.typeOrNull(scope, conditional.yes);
                const no = try self.typeOrNull(scope, conditional.no);
                const chosen = yes orelse return self.failed();
                const tested = condition orelse return chosen;
                if (!tested.single()) try self.note(.must_be_single_arithmetic, (try self.get(conditional.condition)).span, "T2044: a condition must be a single arithmetic expression", singleArithmetic(tested));
                const other = no orelse return chosen;
                if (!chosen.same(other)) try self.note(.non_compatible_branch_types, (try self.get(conditional.no)).span, "T2019: inline switch operator branches types are non compatible", .{});
                return chosen;
            },
            .call => |call| {
                const index = (try self.callee(call)) orelse return self.rejectDetail(.non_existent_symbol, node.span, "T2021: calling unknown symbol", calling);
                // A template call types as its template whatever its arguments (type_check.rs `Call`).
                const arguments = try self.typeArguments(scope, call.arguments) orelse return .{ .template = index };
                for (call.arguments, arguments) |argument, folded| if (folded == .arithmetic and folded.arithmetic > 0)
                    return self.unsupported((try self.get(argument)).span, "array arguments to templates are not supported");
                if (!try self.templateArguments(index, node.span, call.arguments, arguments)) return .{ .template = index };
                try self.typeTemplate(index);
                return .{ .template = index };
            },
            .parallel => |operand| {
                const folded = try self.typeExpression(scope, operand);
                if (folded == .template) return folded;
                return self.reject(.parallel_operator_with_wrong_types, (try self.get(operand)).span, "T2047: the parallel operator applies to templates only");
            },
            else => return self.unhandled(node, "expected an expression"),
        }
    }

    /// `type_array_of_expressions` over call arguments: every one typed, null when any failed.
    pub fn typeArguments(self: *Analyzer, scope: *Scope(Typed), arguments: []const api.NodeId) api.Failure!?[]const Folded {
        const folded = try self.scratch.alloc(Folded, arguments.len);
        var typed = true;
        for (arguments, folded) |argument, *slot| slot.* = try self.typeOrNull(scope, argument) orelse blk: {
            typed = false;
            break :blk .{ .arithmetic = 0 };
        };
        return if (typed) folded else null;
    }

    /// A T2029 for every component or bus argument, then T20465 for a template's argument count; false
    /// when any was reported, where circom types the call as the template without typing its body.
    pub fn templateArguments(self: *Analyzer, index: u32, span: api.Span, arguments: []const api.NodeId, folded: []const Folded) api.Failure!bool {
        var passed = true;
        for (arguments, folded) |argument, kind| switch (kind) {
            .template => {
                try self.note(.invalid_argument_in_call, (try self.get(argument)).span, "T2029: components can not be passed as arguments", .{});
                passed = false;
            },
            .bus => {
                try self.note(.invalid_argument_in_call_bus, (try self.get(argument)).span, "T2029: buses can not be passed as arguments", .{});
                passed = false;
            },
            .arithmetic => {},
        };
        if (!passed) return false;
        const expected = self.templates.items[index].parameters.len;
        if (arguments.len != expected) {
            try self.note(.wrong_number_of_arguments, span, "T20465: wrong number of template arguments", .{ .values = .{ expected, arguments.len } });
            return false;
        }
        return true;
    }

    // ------------------------------------------------------------------ unknown_known_analysis.rs

    pub fn knownness(self: *Analyzer) api.Failure!void {
        try self.offerPhase(.bus_knownness, null);
        for (self.templates.items, 0..) |definition, index| {
            if (!self.reached[index]) continue;
            var scope: Scope(Tagged) = .{};
            try scope.push(self.scratch);
            for (definition.parameters) |name|
                try scope.entries.append(self.scratch, .{ .name = try self.canon(name, definition.span), .kind = .parameter, .tag = .known, .array = true, .declaration = definition.node });
            var modified: std.ArrayList(api.NameId) = .empty;
            for (definition.body) |item| _ = try self.tagStatement(&scope, &modified, item);
            try custom.analyse(self, definition);
        }
    }

    /// `Substitution` of unknown_known_analysis.rs into a member of a `Component(None)`: an unknown value or
    /// index is an unknown template.
    fn tagUnreduced(self: *Analyzer, scope: *Scope(Tagged), node: api.Node) api.Failure!Exit {
        const assignment = node.data.assignment;
        try self.recordUses(scope, assignment.target);
        try self.recordUses(scope, assignment.value);
        const expression = try self.tag(scope, assignment.value);
        var access: api.Knownness = .known;
        var current = assignment.target;
        while (true) {
            const item = try self.get(current);
            switch (item.data) {
                .index => |index| {
                    access = join(access, try self.tag(scope, index.index));
                    current = index.base;
                },
                .member => |member| current = member.base,
                else => break,
            }
        }
        if (expression == .unknown) try self.note(.unknown_template, (try self.get(assignment.value)).span, "T20461: every component instantiation must be resolved during the constraint generation phase", .{});
        if (access == .unknown) try self.note(.unknown_template, node.span, "T20461: every component instantiation must be resolved during the constraint generation phase", .{});
        return .{ .constraints = true };
    }

    pub fn setTag(self: *Analyzer, entry: *Tagged, value: api.Knownness) api.Failure!void {
        entry.tag = value;
        if (value == .unknown and entry.kind == .variable) try self.declared_knownness.put(self.scratch, entry.declaration, .unknown);
    }

    pub fn tagStatement(self: *Analyzer, scope: *Scope(Tagged), modified: *std.ArrayList(api.NameId), id: api.NodeId) api.Failure!Exit {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (self.unreduced.contains(id)) return self.tagUnreduced(scope, node);
        if (try self.offer(.{ .knownness = .{ .scope = scope, .modified = modified } }, id)) |result| return self.outcome(.exit, result);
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
                        try self.note(.unknown_dimension, (try self.get(dimension)).span, "T20460: the length of every array must be known during the constraint generation phase", .{});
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
                    try self.note(.non_quadratic, (try self.get(side)).span, "T20462: using an unknown index makes the constraint non-quadratic", .{});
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
                    try self.unknownCondition(exit, (try self.get(statement.condition)).span);
                }
            },
            .assert_statement => |value| try self.recordUses(scope, value),
            .log_statement => |arguments| for (arguments) |argument| {
                if ((try self.get(argument)).data != .string) try self.recordUses(scope, argument);
            },
            .return_statement => {},
            else => return self.unhandled(node, "expected a statement"),
        }
        return exit;
    }

    pub fn tagAssignment(self: *Analyzer, scope: *Scope(Tagged), modified: *std.ArrayList(api.NameId), span: api.Span, kind: AssignmentKind, target: Path, value: api.NodeId) api.Failure!Exit {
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
                if (expression == .unknown) try self.note(.unknown_template, value_span, "T20461: every component instantiation must be resolved during the constraint generation phase", .{});
                if (access == .unknown) try self.note(.unknown_template, span, "T20461: every component instantiation must be resolved during the constraint generation phase", .{});
            } else try self.tagSignalAssignment(scope, &exit, span, kind, value, access, true),
            .signal_input, .signal_output, .signal_intermediate => try self.tagSignalAssignment(scope, &exit, span, kind, value, access, false),
        }
        return exit;
    }

    pub fn tagSignalAssignment(self: *Analyzer, scope: *Scope(Tagged), exit: *Exit, span: api.Span, kind: AssignmentKind, value: api.NodeId, access: api.Knownness, component: bool) api.Failure!void {
        if (kind == .constrain_left or kind == .constrain_right) {
            exit.constraints = true;
            if (try self.unknownIndex(scope, value))
                try self.note(.non_quadratic, (try self.get(value)).span, "T20462: using an unknown index makes the constraint non-quadratic", .{});
            if (access == .unknown) try self.note(.non_quadratic, span, "T20462: using an unknown index makes the constraint non-quadratic", .{});
        } else if (component and access == .unknown) {
            try self.note(.unknown_template_assignment, span, "T2O461-A: assignments to signals within an unknown access to an array of components are not allowed", .{});
        }
    }

    /// The reports of an `IfThenElse` or `While` under an unknown condition, in circom's order.
    pub fn unknownCondition(self: *Analyzer, exit: Exit, span: api.Span) api.Failure!void {
        if (exit.constraints) try self.note(.unreachable_constraints, span, "T2005: there are constraints depending on the value of the condition and it can be unknown during the constraint generation phase", .{});
        if (exit.tags) try self.note(.unreachable_tags, span, "T2049: there are tag assignments depending on the value of the condition and it can be unknown during the constraint generation phase", .{});
        if (exit.signals) try self.note(.unreachable_signals, span, "T2050: there are signal, bus or component declarations depending on the value of the condition and it can be unknown during the constraint generation phase", .{});
    }

    /// `tag` of unknown_known_analysis.rs: variable arrays are known whatever their elements hold.
    pub fn tag(self: *Analyzer, scope: *Scope(Tagged), id: api.NodeId) api.Failure!api.Knownness {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .tag = scope }, id)) |result| return self.outcome(.knownness, result);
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
            .parallel => |operand| self.tag(scope, operand),
            else => self.unhandled(node, "expected an expression"),
        };
    }

    /// `unknown_index`: whether any access in the expression uses an unknown index.
    pub fn unknownIndex(self: *Analyzer, scope: *Scope(Tagged), id: api.NodeId) api.Failure!bool {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .unknown_index = scope }, id)) |result| return self.outcome(.flag, result);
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
            else => self.unhandled(node, "expected an expression"),
        };
    }

    /// Knownness of every name use in an expression, before the statement takes effect. Unlike `tag`, a
    /// variable array that ever held an unknown element is unknown.
    pub fn recordUses(self: *Analyzer, scope: *Scope(Tagged), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .uses = scope }, id)) |_| return;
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
            .parallel => |operand| try self.recordUses(scope, operand),
            else => return self.unhandled(node, "expected an expression"),
        }
    }

    // ------------------------------------------------------------------ execute.rs, statically certain

    /// Assignment errors constraint generation raises in every execution: statements outside any `if` of
    /// templates instantiated outside any `if`, starting at main. Indexed targets count only with literal
    /// indexes; anything less certain is left to elaboration.
    pub fn executed(self: *Analyzer) api.Failure!void {
        const visited = try self.scratch.alloc(bool, self.templates.items.len);
        @memset(visited, false);
        var pending: std.ArrayList(u32) = .empty;
        // The template that instantiated each pending one, for the call trace of a report.
        var origins: std.ArrayList(u32) = .empty;
        self.callers = try self.scratch.alloc(u32, self.templates.items.len);
        const main = (try self.get(self.main.?)).data.main;
        try pending.append(self.scratch, (try self.callee((try self.get(main.initializer)).data.call)).?);
        try origins.append(self.scratch, std.math.maxInt(u32));
        while (pending.pop()) |index| {
            const origin = origins.pop().?;
            if (visited[index]) continue;
            visited[index] = true;
            self.callers[index] = origin;
            self.executing = index;
            const before = pending.items.len;
            var scope: Scope(Typed) = .{};
            try scope.push(self.scratch);
            var assigned: std.StringHashMapUnmanaged(api.Span) = .empty;
            for (self.templates.items[index].body) |item| try self.executeStatement(&scope, &assigned, &pending, item);
            try origins.appendNTimes(self.scratch, index, pending.items.len - before);
        }
        self.executing = null;
    }

    /// Circom's T3001 report for an assignment error `executed` finds in `self.executing`, with the call trace
    /// from main through the templates that instantiated it.
    fn executionReport(self: *Analyzer, arena: std.mem.Allocator, code: Code, span: api.Span, detail: Detail) error{OutOfMemory}!api.Reference {
        const message = switch (code) {
            .assignment_output => "Exception caused by invalid assignment: trying to assign a value to an output signal of a component",
            .assignment_input => try std.fmt.allocPrint(arena, "Invalid assignment: input signals of a template already have a value when the template is executed and cannot be re-assigned. \n Problematic input signal: {s}", .{detail.name}),
            else => "Exception caused by invalid assignment\n Signal has been already assigned",
        };
        var chain: std.ArrayList(u32) = .empty;
        var at = self.executing orelse 0;
        while (at != std.math.maxInt(u32)) : (at = self.callers[at]) try chain.append(arena, at);
        var trace: std.ArrayList(u8) = .empty;
        try trace.appendSlice(arena, "call trace:\n");
        var depth: usize = 0;
        while (chain.pop()) |index| : (depth += 1) {
            try trace.appendNTimes(arena, ' ', depth);
            try trace.print(arena, "->{s}\n", .{self.program.names[self.templates.items[index].name.index()]});
        }
        var labels: std.ArrayList(api.Reference.Label) = .empty;
        try labels.append(arena, .{ .span = span, .message = "found here" });
        try labels.appendSlice(arena, detail.secondary);
        const notes = try arena.alloc([]const u8, 1);
        notes[0] = trace.items;
        return .{ .code = "T3001", .message = message, .labels = labels.items, .notes = notes };
    }

    pub fn executeStatement(self: *Analyzer, scope: *Scope(Typed), assigned: *std.StringHashMapUnmanaged(api.Span), pending: *std.ArrayList(u32), id: api.NodeId) api.Failure!void {
        const node = try self.get(id);
        try self.enter(node.span);
        defer self.leave();
        if (try self.offer(.{ .execution = .{ .scope = scope, .assigned = assigned, .pending = pending } }, id)) |_| return;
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
                // A template parameter is a variable the body may assign; the scope holds only declarations.
                if (assignment.kind == .variable and scope.find(target.name) == null) return;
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
                    return self.rejectDetail(.assignment_input, node.span, "T3001: input signals of a template already have a value when the template is executed and cannot be re-assigned", .{ .name = self.program.names[target.name.index()] });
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
                if (entry.found_existing) return self.rejectDetail(.signal_assigned_twice, node.span, "T3001: signal has been already assigned", .{ .secondary = &.{.{ .primary = false, .span = entry.value_ptr.*, .message = "This is the previous assignment to the variable" }} });
                entry.value_ptr.* = node.span;
            },
            else => {},
        }
    }

    pub fn instantiate(self: *Analyzer, pending: *std.ArrayList(u32), value: api.NodeId) api.Failure!void {
        const node = try self.get(value);
        if (node.data != .call) return;
        if (try self.callee(node.data.call)) |index| try pending.append(self.scratch, index);
    }

    // ------------------------------------------------------------------ driver

    pub fn run(self: *Analyzer) api.Failure!api.TypedProgram {
        return self.passes() catch |err| {
            // A failure without a report of its own after collected reports: circom rejects with those.
            if (err != error.OutOfMemory and self.collected.items.len > 0) try self.checkpoint();
            return err;
        };
    }

    fn passes(self: *Analyzer) api.Failure!api.TypedProgram {
        self.canonical = try self.scratch.alloc(api.NameId, self.program.names.len);
        var first: std.StringHashMapUnmanaged(api.NameId) = .empty;
        for (self.program.names, self.canonical, 0..) |spelling, *canonical, index| {
            const entry = try first.getOrPut(self.scratch, spelling);
            if (!entry.found_existing) entry.value_ptr.* = try api.NameId.fromIndex(index);
            canonical.* = entry.value_ptr.*;
        }
        // check_types.rs: each analysis reports every error it finds, and the next one runs only when none
        // did. Circom walks templates, functions and buses in hash map order; these walks use root order.
        try self.structure();
        self.collecting = true;
        try self.symbols();
        try self.offerPhase(.symbols, null);
        try self.checkpoint();
        self.collecting = true;
        for (self.templates.items) |definition| {
            if (self.copied(definition)) continue;
            try custom.externCheck(self, definition);
            for (definition.body) |item| try self.returns(item);
            try self.offerPhase(.template_level, definition.node);
        }
        try self.checkpoint();
        try self.runPhase(.function_level);
        try self.runPhase(.bus_level);
        try self.infer();
        self.collecting = true;
        try self.reduce();
        try self.checkpoint();
        try self.runPhase(.function_decorators);
        try self.runPhase(.bus_decorators);
        self.collecting = true;
        try self.typeMain();
        try self.offerPhase(.types, null);
        try self.checkpoint();
        self.collecting = true;
        try self.knownness();
        try self.checkpoint();
        try self.executed();
        return self.finish();
    }

    pub fn finish(self: *Analyzer) api.Failure!api.TypedProgram {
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

    pub fn less(_: void, a: api.Binding, b: api.Binding) bool {
        if (a.node != b.node) return a.node.index() < b.node.index();
        return a.name.index() < b.name.index();
    }
};
