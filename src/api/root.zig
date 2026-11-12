const std = @import("std");

pub const version: u32 = 1;
pub const oracle_revision = "ad44e915a12bb047b05745c2884aad9cc8326bc6";
pub const zig_version = "0.17.1";

fn Id(comptime Tag: type) type {
    return enum(u32) {
        _,

        pub const tag = Tag;

        pub fn fromIndex(value: usize) error{CapacityExceeded}!@This() {
            return @fromBackingInt(@intCast(std.math.cast(u32, value) orelse return error.CapacityExceeded));
        }

        pub fn index(self: @This()) usize {
            return @backingInt(self);
        }
    };
}

pub const SourceId = Id(enum { source });
pub const TokenId = Id(enum { token });
pub const NodeId = Id(enum { node });
pub const NameId = Id(enum { name });
pub const SignalId = Id(enum { signal });
pub const WireId = Id(enum { wire });
pub const TemplateId = Id(enum { template });
pub const InstanceId = Id(enum { instance });
pub const ValueId = Id(enum { value });
pub const TypeId = Id(enum { type_id });

pub const Span = struct {
    source: SourceId,
    start: u32,
    end: u32,

    pub fn bytes(self: Span, source: Source) error{InvalidSpan}![]const u8 {
        if (self.source != source.id or self.start > self.end or self.end > source.bytes.len)
            return error.InvalidSpan;
        return source.bytes[self.start..self.end];
    }
};

pub const Source = struct {
    id: SourceId,
    path: []const u8,
    bytes: []const u8,
};

pub const Diagnostic = struct {
    kind: enum { unsupported, invalid_source, capacity, io },
    span: ?Span,
    message: []const u8,
};

pub const Operator = enum {
    add,
    sub,
    mul,
    field_div,
    integer_div,
    remainder,
    power,
    shift_left,
    shift_right,
    bit_and,
    bit_or,
    bit_xor,
    bit_not,
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    logical_and,
    logical_or,
    logical_not,
    negate,
};

pub const Token = struct {
    kind: enum { identifier, number, string, keyword, operator, punctuation, eof },
    span: Span,
};

pub const Node = struct {
    span: Span,
    data: union(enum) {
        number: Span,
        include: Span,
        pragma: Span,
        name: NameId,
        unary: struct { op: Operator, operand: NodeId },
        binary: struct { op: Operator, left: NodeId, right: NodeId },
        conditional: struct { condition: NodeId, yes: NodeId, no: NodeId },
        call: struct { callee: NodeId, arguments: []const NodeId },
        index: struct { base: NodeId, index: NodeId },
        member: struct { base: NodeId, name: NameId },
        block: []const NodeId,
        declaration: struct {
            kind: enum { variable, signal_input, signal_output, signal_internal, component },
            name: NameId,
            dimensions: []const NodeId,
            initializer: ?NodeId,
        },
        assignment: struct {
            kind: enum { variable, witness_left, witness_right, constrain_left, constrain_right },
            target: NodeId,
            value: NodeId,
        },
        constraint: struct { left: NodeId, right: NodeId },
        if_statement: struct { condition: NodeId, yes: NodeId, no: ?NodeId },
        while_statement: struct { condition: NodeId, body: NodeId },
        for_statement: struct { initializer: NodeId, condition: NodeId, step: NodeId, body: NodeId },
        return_statement: ?NodeId,
        assert_statement: NodeId,
        log_statement: []const NodeId,
        template: struct { name: NameId, parameters: []const NameId, body: NodeId },
        function: struct { name: NameId, parameters: []const NameId, body: NodeId },
        main: struct { public_inputs: []const NameId, initializer: NodeId },
    },
};

pub const ParseError = error{ OutOfMemory, CapacityExceeded, InvalidSource, UnsupportedFeature };

pub const AstSink = struct {
    context: *anyopaque,
    appendFn: *const fn (*anyopaque, Node) ParseError!NodeId,

    pub fn append(self: AstSink, node: Node) ParseError!NodeId {
        return self.appendFn(self.context, node);
    }
};

pub const TokenCursor = struct {
    tokens: []const Token,
    position: usize = 0,
};

pub const Names = struct {
    context: *anyopaque,
    internFn: *const fn (*anyopaque, []const u8) ParseError!NameId,
    lookupFn: *const fn (*anyopaque, NameId) []const u8,
};

pub const ParseContext = struct {
    scratch_allocator: std.mem.Allocator,
    cursor: *TokenCursor,
    sink: AstSink,
    sources: []const Source,
    names: Names,
    expression: ?FragmentParser = null,
    statement: ?FragmentParser = null,
    max_depth: u32 = 256,
    depth: u32 = 0,
};

pub const FragmentParser = struct {
    context: *anyopaque,
    parseFn: *const fn (*anyopaque, *ParseContext) ParseError!NodeId,

    pub fn parse(self: FragmentParser, context: *ParseContext) ParseError!NodeId {
        if (context.depth >= context.max_depth) return error.CapacityExceeded;
        context.depth += 1;
        defer context.depth -= 1;
        return self.parseFn(self.context, context);
    }
};

pub const Failure = error{ OutOfMemory, CapacityExceeded, InvalidSource, UnsupportedFeature, InvalidCircuit, NonCanonical, DivisionByZero, Io, InvalidManifest };

pub fn Owned(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!@This() {
            const arena = try allocator.create(std.heap.ArenaAllocator);
            arena.* = std.heap.ArenaAllocator.init(allocator);
            return .{ .arena = arena, .value = undefined };
        }

        pub fn deinit(self: *@This()) void {
            const allocator = self.arena.child_allocator;
            self.arena.deinit();
            allocator.destroy(self.arena);
            self.* = undefined;
        }
    };
}

pub const Program = struct { sources: []const Source, names: []const []const u8, nodes: []const Node, roots: []const NodeId };
pub const Knownness = enum { known, unknown };
pub const Type = union(enum) { field, integer, signal, component: TemplateId, array: struct { element: TypeId, dimensions: []const u32 } };
pub const Binding = struct { node: NodeId, name: NameId, value_type: TypeId, knownness: Knownness };
pub const TypedProgram = struct { program: Program, types: []const Type, bindings: []const Binding };
pub const Elaborated = struct { circuit: RawCircuit, witness: WitnessPlan };
pub const CompileOptions = struct { optimization: enum { O0, O1 } = .O1, field: enum { bn128 } = .bn128, observer: ?Observer = null };
pub const ArtifactKind = enum { r1cs, sym, wtns };
pub const ArtifactMetadata = struct { kind: ArtifactKind, path: []const u8, sha256: [32]u8, byte_length: u64 };
pub const AllocationCounters = struct { allocation_count: u64, allocated_bytes: u64, retained_bytes: u64 };
pub const StageEvent = enum { begin, end, failed };
pub const SourceRequest = struct { entry: []const u8, include_dirs: []const []const u8, max_bytes: u64, max_files: u32 };
pub const ReferenceRequest = struct { manifest_json: []const u8, fixture_root: []const u8, capture_root: []const u8, executable: []const u8 };
pub const DecodedSection = struct { kind: u32, offset: u64, length: u64 };
pub const DecodedHeader = struct { field_bytes: u32, modulus: [32]u8, wires: u32, public_outputs: u32, public_inputs: u32, private_inputs: u32, labels: u64, constraints: u32 };
pub const DecodedTerm = struct { wire: u32, coefficient: [32]u8 };
pub const DecodedRow = struct { a: []const DecodedTerm, b: []const DecodedTerm, c: []const DecodedTerm };
pub const DecodedR1cs = struct { header: DecodedHeader, sections: []const DecodedSection, rows: []const DecodedRow, wire_to_label: []const u64 };
pub const Difference = struct { byte_offset: u64, section: ?u32 = null, row: ?u64 = null, term: ?u64 = null, label: ?u64 = null, symbol: ?u64 = null };

pub const field_modulus: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

pub const FieldElement = struct {
    little_endian: [32]u8,

    pub fn fromCanonical(bytes: [32]u8) error{NonCanonical}!FieldElement {
        if (std.mem.readInt(u256, &bytes, .little) >= field_modulus)
            return error.NonCanonical;
        return .{ .little_endian = bytes };
    }
};

pub const Term = struct {
    signal: SignalId,
    coefficient: FieldElement,
};

pub const LinearCombination = struct {
    terms: []const Term,

    pub fn validate(self: LinearCombination) error{ InvalidCircuit, NonCanonical }!void {
        for (self.terms, 0..) |term, index| {
            _ = try FieldElement.fromCanonical(term.coefficient.little_endian);
            for (self.terms[0..index]) |prior| {
                if (prior.signal == term.signal) return error.InvalidCircuit;
            }
        }
    }
};

pub const QuadraticExpression = struct {
    a: LinearCombination,
    b: LinearCombination,
    c: LinearCombination,
};

pub const Constraint = struct {
    a: LinearCombination,
    b: LinearCombination,
    c: LinearCombination,
    span: ?Span = null,
};

pub const Signal = struct {
    id: SignalId,
    label: u64,
    instance: InstanceId,
    name: []const u8,
    kind: enum { constant, public_output, public_input, private_input, internal },
};

pub const RawCircuit = struct {
    signals: []const Signal,
    constraints: []const Constraint,
    protected_signals: []const SignalId,
    public_outputs: u32,
    public_inputs: u32,
    private_inputs: u32,
    label_count: u64,
};

pub const Substitution = struct {
    signal: SignalId,
    value: LinearCombination,
};

pub const O1Result = struct {
    constraints: []const Constraint,
    substitutions: []const Substitution,
    surviving_signals: []const SignalId,
};

pub const Symbol = struct {
    label: u64,
    wire: ?WireId,
    instance: InstanceId,
    name: []const u8,
};

pub const ArtifactCircuit = struct {
    constraints: []const Constraint,
    signal_to_wire: []const ?WireId,
    wire_to_label: []const u64,
    symbols: []const Symbol,
    public_outputs: u32,
    public_inputs: u32,
    private_inputs: u32,
    label_count: u64,
};

pub const WitnessInstruction = union(enum) {
    constant: struct { result: ValueId, value: FieldElement },
    load_signal: struct { result: ValueId, signal: SignalId },
    unary: struct { result: ValueId, op: Operator, operand: ValueId },
    binary: struct { result: ValueId, op: Operator, left: ValueId, right: ValueId },
    store_signal: struct { signal: SignalId, value: ValueId },
    assert_value: ValueId,
};

pub const SignalValue = struct { signal: SignalId, value: FieldElement };

pub const WitnessPlan = struct {
    instructions: []const WitnessInstruction,
    value_count: u32,
    signal_count: u32,
    input_signals: []const SignalId,
};

pub const Stage = enum { source, parse, semantic, elaborate, o1, numbering, output, witness };

pub const Observer = struct {
    context: *anyopaque,
    eventFn: *const fn (*anyopaque, Stage, StageEvent, u64) void,
};

test "IDs are distinct and reject overflow" {
    try std.testing.expect(SourceId != NodeId);
    try std.testing.expect(SignalId != WireId);
    try std.testing.expectEqual(@as(usize, 17), (try SignalId.fromIndex(17)).index());
    if (@bitSizeOf(usize) > 32)
        try std.testing.expectError(error.CapacityExceeded, SignalId.fromIndex(@as(usize, std.math.maxInt(u32)) + 1));
}

test "source spans check identity and bounds" {
    const source: Source = .{ .id = @fromBackingInt(@intCast(0)), .path = "main.circom", .bytes = "abc" };
    const valid: Span = .{ .source = source.id, .start = 1, .end = 3 };
    try std.testing.expectEqualStrings("bc", try valid.bytes(source));
    try std.testing.expectError(error.InvalidSpan, (Span{ .source = @fromBackingInt(@intCast(1)), .start = 0, .end = 1 }).bytes(source));
    try std.testing.expectError(error.InvalidSpan, (Span{ .source = source.id, .start = 2, .end = 1 }).bytes(source));
    try std.testing.expectError(error.InvalidSpan, (Span{ .source = source.id, .start = 0, .end = 4 }).bytes(source));
}

test "field boundary rejects noncanonical residues" {
    const zero = try FieldElement.fromCanonical(@splat(0));
    try std.testing.expectEqual(@as(u8, 0), zero.little_endian[0]);
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, field_modulus - 1, .little);
    _ = try FieldElement.fromCanonical(bytes);
    std.mem.writeInt(u256, &bytes, field_modulus, .little);
    try std.testing.expectError(error.NonCanonical, FieldElement.fromCanonical(bytes));
}

test "linear combination boundary checks preserve map entries without cleanup" {
    const zero = try FieldElement.fromCanonical(@splat(0));
    var one = zero;
    one.little_endian[0] = 1;
    const terms = [_]Term{
        .{ .signal = @fromBackingInt(@intCast(9)), .coefficient = zero },
        .{ .signal = @fromBackingInt(@intCast(0)), .coefficient = zero },
        .{ .signal = @fromBackingInt(@intCast(3)), .coefficient = one },
    };
    const combination: LinearCombination = .{ .terms = &terms };
    try combination.validate();
    try (LinearCombination{ .terms = &.{} }).validate();
    const quadratic: QuadraticExpression = .{ .a = combination, .b = combination, .c = combination };
    const raw_row: Constraint = .{ .a = quadratic.a, .b = quadratic.b, .c = quadratic.c };
    const artifact_row = raw_row;
    try raw_row.a.validate();
    try artifact_row.c.validate();
    try std.testing.expectEqual(@as(usize, 3), artifact_row.c.terms.len);
    try std.testing.expectEqual(@as(usize, 9), artifact_row.c.terms[0].signal.index());
    try std.testing.expectEqual(@as(u8, 0), artifact_row.c.terms[0].coefficient.little_endian[0]);
    const duplicates = [_]Term{ terms[0], .{ .signal = terms[0].signal, .coefficient = one } };
    try std.testing.expectError(error.InvalidCircuit, (LinearCombination{ .terms = &duplicates }).validate());
    var invalid = terms;
    std.mem.writeInt(u256, &invalid[2].coefficient.little_endian, field_modulus, .little);
    try std.testing.expectError(error.NonCanonical, (LinearCombination{ .terms = &invalid }).validate());
}

test "owned results have stable allocator context and propagate allocation failures" {
    var owner = try Owned([]const u8).init(std.testing.allocator);
    defer owner.deinit();
    owner.value = try owner.arena.allocator().dupe(u8, "owned");
    try std.testing.expectEqualStrings("owned", owner.value);
    var buffer: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&buffer);
    try std.testing.expectError(error.OutOfMemory, Owned(u32).init(allocator.allocator()));
}
