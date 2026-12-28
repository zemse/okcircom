const std = @import("std");
const builtin = @import("builtin");
pub const witness = @import("witness.zig");
pub const features = @import("features.zig");
/// `OKCIRCOM_PHASES` timing of the `okcircom` command.
pub const phases = @import("phases.zig");
/// The `okcircom` command's progress display on a terminal.
pub const progress = @import("progress.zig");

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
    /// The source each `include` of this file resolved to, in source order (B42: circom's `IncludesGraph`
    /// edges). Null when the caller did not resolve includes.
    includes: ?[]const SourceId = null,
};

pub const Diagnostic = struct {
    kind: enum { unsupported, invalid_source, capacity, io },
    span: ?Span,
    message: []const u8,
    /// Circom's own report of this rejection, when the stage reproduces it (B41).
    reference: ?Reference = null,
    /// The reports circom prints after `reference` when it keeps checking after an error (B41b).
    following: []const Reference = &.{},
    /// Where a stage may allocate `reference`'s strings; the caller keeps it alive past the stage.
    arena: ?std.mem.Allocator = null,
};

/// One of circom's `codespan` reports (B41), rendered by `driver.report`: primary labels before secondary
/// ones, as `Report::to_diagnostic` orders them. Its owner decides how long the strings live.
pub const Reference = struct {
    pub const Severity = enum { @"error", warning };
    pub const Label = struct { primary: bool = true, span: Span, message: []const u8 };

    severity: Severity = .@"error",
    code: []const u8,
    message: []const u8,
    /// A first primary label kept inline, for stages that report without an allocator; before `labels`.
    first: ?Label = null,
    labels: []const Label = &.{},
    notes: []const []const u8 = &.{},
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

pub const DeclarationKind = enum { variable, signal_input, signal_output, signal_internal, component };

/// `=`, `<--`, `-->`, `<==`, `==>`. Right-pointing kinds keep the arrow's target as `target`.
pub const AssignmentKind = enum { variable, witness_left, witness_right, constrain_left, constrain_right };

/// One input of an anonymous component: `name op value` when named, else positional with a null name.
pub const ComponentInput = struct { name: ?NameId, kind: AssignmentKind, value: NodeId };

/// Syntax tree node. Every pinned v2.2.3 construct has a variant; a variant existing does not mean any stage
/// supports it (see docs/contracts/features-v1.md for owners and dispatch).
pub const Node = struct {
    span: Span,
    data: union(enum) {
        number: Span,
        /// A constant the parser synthesizes rather than spells, such as the one of `x++` and `x--`.
        literal: FieldElement,
        /// A whole `log` string argument; the span includes the quotes.
        string: Span,
        include: Span,
        /// `pragma circom V;` holds the version span, `pragma custom_templates;` its `custom_templates` token.
        pragma: Span,
        name: NameId,
        unary: struct { op: Operator, operand: NodeId },
        binary: struct { op: Operator, left: NodeId, right: NodeId },
        conditional: struct { condition: NodeId, yes: NodeId, no: NodeId },
        /// A template, function or bus call; which one is resolved by name after parsing.
        call: struct { callee: NodeId, arguments: []const NodeId },
        index: struct { base: NodeId, index: NodeId },
        /// `.name`: a component signal, bus field or tag, resolved after parsing.
        member: struct { base: NodeId, name: NameId },
        /// `[a, b, ...]`, nonempty.
        array_literal: []const NodeId,
        /// `(a, b, ...)`, at least two elements; also a multiple-substitution target.
        tuple: []const NodeId,
        /// `_`, an ignored multiple-substitution element or anonymous component output.
        underscore,
        /// `parallel e`.
        parallel: NodeId,
        /// `T(arguments)(inputs)`: inputs are all named or all positional. In statement position it is the
        /// anonymous component statement `T(...)(...);`.
        anonymous_component: struct { template: NameId, arguments: []const NodeId, inputs: []const ComponentInput },
        block: []const NodeId,
        declaration: struct {
            kind: DeclarationKind,
            name: NameId,
            dimensions: []const NodeId,
            initializer: ?NodeId,
            /// Signal tags `{a, b}`, in source order.
            tags: []const NameId = &.{},
            /// Bus type (`B` or `B(args)`, a name or call node) of a bus declaration of `kind` signal_*.
            bus: ?NodeId = null,
            /// An anonymous component created inside a loop (`VariableType::AnonymousComponent`), which only
            /// the sugar lowering produces: a one-dimensional component array indexed by the loop's
            /// `anon_var` counter, its single dimension that counter, unevaluated at the declaration. Each
            /// creation at the next index adds a cell.
            anonymous: bool = false,
            /// A `var` starts as zeros before its initializer (`split_declaration_into_single_nodes` adds
            /// `x = 0` without one and for every array); `--no_init` omits that, leaving it `NonQuadratic`.
            zeroed: bool = true,
        },
        /// The nodes one declaration splits into (declarations and their initializing assignments) where no
        /// enclosing block can splice them: a `parseStatement` result or a `for` initializer. No new scope.
        initialization: []const NodeId,
        /// Any target expression: a variable access, or a `tuple`/`underscore` multiple substitution.
        assignment: struct {
            kind: AssignmentKind,
            target: NodeId,
            value: NodeId,
        },
        constraint: struct { left: NodeId, right: NodeId },
        if_statement: struct { condition: NodeId, yes: NodeId, no: ?NodeId },
        while_statement: struct { condition: NodeId, body: NodeId },
        for_statement: struct { initializer: NodeId, condition: NodeId, step: NodeId, body: NodeId },
        return_statement: ?NodeId,
        assert_statement: NodeId,
        /// Expression or `string` arguments.
        log_statement: []const NodeId,
        /// `template custom? extern_c? parallel? Name`; `custom` declares a custom template (B42).
        /// `parameter_span` is circom's `arg_location`: the parentheses, or the gap between name and body.
        /// `original` names the template a lowering copied this one from (the arrays lane's copy of main's).
        template: struct { name: NameId, parameters: []const NameId, body: NodeId, parallel: bool = false, custom: bool = false, extern_c: bool = false, parameter_span: ?Span = null, original: ?NameId = null },
        function: struct { name: NameId, parameters: []const NameId, body: NodeId },
        bus_definition: struct { name: NameId, parameters: []const NameId, body: NodeId },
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
    /// `--no_init`: declarations of `var`s are not `zeroed`.
    no_init: bool = false,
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
            if (comptime switch (@typeInfo(T)) {
                .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "release"),
                else => false,
            }) self.value.release();
            const allocator = self.arena.child_allocator;
            self.arena.deinit();
            allocator.destroy(self.arena);
            self.* = undefined;
        }
    };
}

pub const Program = struct { sources: []const Source, names: []const []const u8, nodes: []const Node, roots: []const NodeId };
pub const Knownness = enum { known, unknown };
/// `component` names its template by ordinal among the program's template definitions in root order. An array
/// dimension is null when its length is not a closed compile-time expression; elaboration resolves it per instance.
/// `bus` names a bus by ordinal among the program's bus definitions in root order (B21).
pub const Type = union(enum) { field, integer, signal, component: TemplateId, array: struct { element: TypeId, dimensions: []const ?u32 }, bus: u32 };
pub const Binding = struct { node: NodeId, name: NameId, value_type: TypeId, knownness: Knownness };
pub const TypedProgram = struct { program: Program, types: []const Type, bindings: []const Binding };
pub const Elaborated = struct {
    circuit: RawCircuit,
    witness: witness.Plan,
    /// When set, the arena of `circuit.constraints` and their terms, or of `circuit.rows`, which `release` frees
    /// ahead of the rest.
    rows: ?*std.heap.ArenaAllocator = null,

    /// Frees the raw rows, leaving `circuit.constraints` empty and `circuit.rows` unset.
    pub fn release(self: *Elaborated) void {
        const rows = self.rows orelse return;
        rows.deinit();
        self.rows = null;
        self.circuit.constraints = &.{};
        self.circuit.rows = null;
        settle();
    }
};
pub const CompileOptions = struct {
    optimization: enum { O0, O1, O2 } = .O1,
    field: Prime = .bn128,
    observer: ?Observer = null,
    /// `--O2` rounds (`--O2round N`), the first pass included; O2 only.
    rounds: usize = std.math.maxInt(usize),
    /// `--use_old_simplification_heuristics`; O2 only.
    old_heuristics: bool = false,
    /// `--no_init`: `var` declarations start unset instead of zero.
    no_init: bool = false,
    /// okcircom `--threads N`: the most threads one parallel stage runs, the calling thread included; 0 takes
    /// the CPU count.
    threads: usize = 0,
};
pub const ArtifactKind = enum { r1cs, sym, wtns, json_constraints, json_substitutions, constraints_bin, okcircomsub };
pub const ArtifactMetadata = struct { kind: ArtifactKind, path: []const u8, byte_length: u64 };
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

/// The BN128 scalar field modulus, the default prime.
pub const field_modulus: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

/// A prime `circom --prime` accepts (program_structure/src/utils/constants.rs), named as on its command line.
pub const Prime = enum {
    bn128,
    bls12377,
    bls12381,
    goldilocks,
    grumpkin,
    pallas,
    secq256r1,
    vesta,

    pub fn modulus(self: Prime) u256 {
        return switch (self) {
            .bn128 => field_modulus,
            .bls12377 => 8444461749428370424248824938781546531375899335154063827935233455917409239041,
            .bls12381 => 52435875175126190479447740508185965837690552500527637822603658699938581184513,
            .goldilocks => 18446744069414584321,
            .grumpkin => 21888242871839275222246405745257275088696311157297823662689037894645226208583,
            .pallas => 28948022309329048855892746252171976963363056481941560715954676764349967630337,
            .secq256r1 => 115792089210356248762697446949407573530086143415290314195533631308867097853951,
            .vesta => 28948022309329048855892746252171976963363056481941647379679742748393362948097,
        };
    }

    /// Bit length of the modulus.
    pub fn bits(self: Prime) u16 {
        return 256 - @as(u16, @clz(self.modulus()));
    }

    /// Bytes per field element in `.r1cs` and `.wtns`: the modulus rounded up to whole 64-bit words.
    pub fn bytes(self: Prime) u32 {
        return (@as(u32, self.bits()) + 63) / 64 * 8;
    }

    pub fn fromName(name: []const u8) ?Prime {
        return std.meta.stringToEnum(Prime, name);
    }
};

/// The prime of the running compilation or witness run. Entry points that take `CompileOptions` set it
/// and leave it set, so a witness run after the compile computes in the same field; field arithmetic
/// and canonical checks read it. Process-wide rather than `threadlocal`, whose reads cost a call on
/// macOS in the arithmetic hot path and which every stage thread would have to copy, so concurrent
/// compilations must use one prime; an entry point writes it only when it changes, so they only read it.
pub var prime: Prime = .bn128;

/// `CompileOptions.threads` of the compilation running on this thread, so 1 runs every stage on it; 0 takes the
/// CPU count. Entry points that take `CompileOptions` set it, and a thread a compilation spawns to run a stage
/// copies its spawner's. Unlike `prime` it is read once per stage, never in a hot path, so it is `threadlocal`
/// and concurrent compilations keep their own.
pub threadlocal var threads: usize = 0;

/// Brings the footprint up to date after a large unmap. macOS takes unmapped pages off it late, so without this the
/// faults of the next stage can count first and lift the peak `/usr/bin/time -l` reports past what was ever mapped.
pub fn settle() void {
    if (builtin.os.tag != .macos) return;
    var info: std.c.task_vm_info_data_t = undefined;
    var size = std.c.TASK.VM.INFO_COUNT;
    _ = std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &size);
}

/// The threads a stage of at most `max` lanes runs on.
pub fn laneCount(max: usize) usize {
    return @min(max, if (threads == 0) std.Thread.getCpuCount() catch 1 else threads);
}

/// The active prime's modulus.
pub fn modulus() u256 {
    if (prime == .bn128) return field_modulus;
    return prime.modulus();
}

pub const FieldElement = struct {
    little_endian: [32]u8,

    pub fn fromCanonical(bytes: [32]u8) error{NonCanonical}!FieldElement {
        if (readLittle(&bytes) >= modulus())
            return error.NonCanonical;
        return .{ .little_endian = bytes };
    }
};

/// `std.mem.readInt(u256, bytes, .little)` in four 64-bit loads; the compiler reads a `u256` from bytes one byte at
/// a time.
pub inline fn readLittle(bytes: *const [32]u8) u256 {
    var value: u256 = 0;
    inline for (0..4) |word| value |= @as(u256, std.mem.readInt(u64, bytes[word * 8 ..][0..8], .little)) << (word * 64);
    return value;
}

/// `std.mem.writeInt(u256, bytes, value, .little)` in four 64-bit stores.
pub inline fn writeLittle(bytes: *[32]u8, value: u256) void {
    inline for (0..4) |word| std.mem.writeInt(u64, bytes[word * 8 ..][0..8], @truncate(value >> (word * 64)), .little);
}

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

/// B42: the custom gates sections circom writes to `.r1cs` when the main file has `pragma custom_templates`.
/// `gates` are the custom template specializations in DAG node order, each its template name with its
/// parameter values flattened in parameter name order; `uses` are the custom components in tree order, each
/// its gate's index and its signals in declaration order, over original signal IDs.
pub const CustomGates = struct {
    pub const Gate = struct { name: []const u8, parameters: []const FieldElement };
    pub const Use = struct { gate: u32, signals: []const SignalId };

    gates: []const Gate,
    uses: []const Use,
};

pub const RawCircuit = struct {
    /// Empty when `names` is set: `signal` derives each signal from them.
    signals: []const Signal,
    constraints: []const Constraint,
    /// Signals no simplification removes: constant one, the outputs, the public inputs and, B42, every signal
    /// of a custom component.
    protected_signals: []const SignalId,
    public_outputs: u32,
    public_inputs: u32,
    private_inputs: u32,
    label_count: u64,
    custom_gates: ?CustomGates = null,
    /// Set when the signals are left out: their names, built on demand, and what `signal` derives them from.
    names: ?SignalNames = null,
    /// Set when `constraints` is left empty: the raw rows, placed from their nodes' rows on demand.
    rows: ?RawRows = null,

    /// How many raw rows the circuit has.
    pub fn rowCount(self: RawCircuit) usize {
        const rows = self.rows orelse return self.constraints.len;
        return rows.count;
    }

    /// How many signals the circuit has.
    pub fn signalCount(self: RawCircuit) usize {
        const names = self.names orelse return self.signals.len;
        return if (self.signals.len > 0) self.signals.len else names.count;
    }

    /// Signal `index`, held or, without `signals`, derived from `names`: its ID and label are its index, its node
    /// its instance's, its name empty, and main's first signals are its outputs, public inputs, then private inputs.
    pub fn signal(self: RawCircuit, index: usize) Signal {
        if (self.signals.len > 0) return self.signals[index];
        const names = self.names.?;
        const id: SignalId = @fromBackingInt(@intCast(index));
        if (index == 0) return .{ .id = id, .label = 0, .instance = @fromBackingInt(0), .name = "", .kind = .constant };
        const position = index - 1;
        return .{
            .id = id,
            .label = index,
            .instance = @fromBackingInt(names.instances[names.instanceOf(index)].node),
            .name = "",
            .kind = if (position < self.public_outputs) .public_output else if (position < self.public_outputs + self.public_inputs) .public_input else if (position < self.public_outputs + self.public_inputs + self.private_inputs) .private_input else .internal,
        };
    }
};

/// A raw circuit's rows left unmaterialised: each DAG node's own rows over its local signals, and the component
/// instances that place them. Raw row `r` of an instance is row `r - first` of its node's, each signal but the constant
/// one moved up by the instance's `offset`, as `place` does.
pub const RawRows = struct {
    /// Per DAG node.
    flats: []const Flat,
    /// In raw row order, so with ascending `first`; an instance without rows of its own shares its `first`.
    instances: []const Instance,
    count: usize,

    /// A node's rows: their terms in one run, each row's a, b then c terms, and per row where they start and the
    /// three counts.
    pub const Flat = struct { terms: []const Term, starts: []const u32, counts: []const [3]u32 };
    pub const Instance = struct { node: u32, offset: u32, first: u32 };

    /// The signal a node-local `signal` is at `offset`.
    pub inline fn place(signal: SignalId, offset: u32) SignalId {
        return if (signal.index() == 0) signal else @fromBackingInt(@as(u32, @intCast(signal.index())) + offset);
    }

    /// The instance whose rows hold row `index`.
    pub fn instanceOf(self: RawRows, index: usize) usize {
        var low: usize = 0;
        var high: usize = self.instances.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.instances[middle].first <= index) low = middle + 1 else high = middle;
        }
        return low -| 1;
    }
};

/// The full `.sym` names of a raw circuit's signals, kept as the component instance tree and its templates' local
/// names: signal `i` is local `i - first` of its instance, the last one with `first` at most `i`, whose `node` is the
/// signal's `instance`.
pub const SignalNames = struct {
    /// In signal order: each instance's own signals come before those of the instances after it, and its parent
    /// before it.
    instances: []const Instance,
    /// How many signals the circuit has.
    count: u32,
    /// Per DAG node, its locals' names in local order.
    locals: []const []const []const u8,

    /// A component instance: its parent (unused for main, the first), first signal and DAG node, and the label its
    /// parent gives it, `main` for main. Its path is its ancestors' labels and its own joined by dots.
    pub const Instance = struct { parent: u32 = 0, first: u32, node: u32 = 0, label: []const u8 };

    /// The instance of signal `index`; zero for the constant one.
    pub fn instanceOf(self: SignalNames, index: usize) u32 {
        var low: usize = 0;
        var high: usize = self.instances.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.instances[middle].first <= index) low = middle + 1 else high = middle;
        }
        return @intCast(low -| 1);
    }

    /// The instances of ascending signals, each found from the one before, and the path of the last one, built
    /// from the part it shares with the one before.
    pub const Seek = struct {
        instance: ?u32 = null,
        /// The instance whose path `path` holds.
        built: ?u32 = null,
        path: std.ArrayList(u8) = .empty,
        /// The instances `path` goes through, main first, each with where its label ends in `path`.
        chain: std.ArrayList([2]u32) = .empty,
        /// The instances `build` adds to `chain`, deepest first.
        pending: std.ArrayList(u32) = .empty,

        pub fn deinit(self: *Seek, gpa: std.mem.Allocator) void {
            self.path.deinit(gpa);
            self.chain.deinit(gpa);
            self.pending.deinit(gpa);
        }

        pub fn find(self: *Seek, names: SignalNames, index: usize) u32 {
            var at = self.instance orelse names.instanceOf(index);
            while (at + 1 < names.instances.len and names.instances[at + 1].first <= index) at += 1;
            self.instance = at;
            return at;
        }

        /// The instance path and the local name that `name` joins with a dot, the path valid until the next call.
        pub fn parts(self: *Seek, gpa: std.mem.Allocator, names: SignalNames, index: usize) error{ OutOfMemory, InvalidCircuit }![2][]const u8 {
            const at = self.find(names, index);
            if (self.built != at) try self.build(gpa, names, at);
            const found = names.instances[at];
            return .{ self.path.items, names.locals[found.node][index - found.first] };
        }

        /// Makes `path` instance `at`'s: back to its deepest ancestor on `chain`, then down to it. Rejects a parent
        /// that does not come first.
        fn build(self: *Seek, gpa: std.mem.Allocator, names: SignalNames, at: u32) error{ OutOfMemory, InvalidCircuit }!void {
            self.built = null;
            self.pending.clearRetainingCapacity();
            var up = at;
            var kept = self.chain.items.len;
            while (true) {
                while (kept > 0 and self.chain.items[kept - 1][0] > up) kept -= 1;
                if (kept > 0 and self.chain.items[kept - 1][0] == up) break;
                try self.pending.append(gpa, up);
                if (up == 0) break;
                const parent = names.instances[up].parent;
                if (parent >= up) return error.InvalidCircuit;
                up = parent;
            }
            self.chain.shrinkRetainingCapacity(kept);
            self.path.shrinkRetainingCapacity(if (kept > 0) self.chain.items[kept - 1][1] else 0);
            var pending = self.pending.items.len;
            while (pending > 0) {
                pending -= 1;
                const instance = self.pending.items[pending];
                if (self.path.items.len > 0) try self.path.append(gpa, '.');
                try self.path.appendSlice(gpa, names.instances[instance].label);
                try self.chain.append(gpa, .{ instance, @intCast(self.path.items.len) });
            }
            self.built = at;
        }
    };

    /// The name of signal `index`, allocated in `arena`.
    pub fn name(self: SignalNames, arena: std.mem.Allocator, index: usize) error{ OutOfMemory, InvalidCircuit }![]const u8 {
        var seek: Seek = .{};
        defer seek.deinit(arena);
        const prefix, const local = try seek.parts(arena, self, index);
        return std.mem.concat(arena, u8, &.{ prefix, ".", local });
    }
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
    /// The raw circuit's, over original signal IDs; the writer maps them to wires.
    custom_gates: ?CustomGates = null,
};

pub const SignalValue = struct { signal: SignalId, value: FieldElement };

pub const Stage = enum { source, parse, semantic, elaborate, o1, numbering, output, witness };

pub const Observer = struct {
    context: *anyopaque,
    eventFn: *const fn (*anyopaque, Stage, StageEvent, u64) void,
};

test {
    _ = witness;
    _ = features;
    _ = phases;
    _ = progress;
}

test "IDs are distinct and reject overflow" {
    try std.testing.expect(SourceId != NodeId);
    try std.testing.expect(SignalId != WireId);
    try std.testing.expectEqual(@as(usize, 17), (try SignalId.fromIndex(17)).index());
    if (@bitSizeOf(usize) > 32)
        try std.testing.expectError(error.CapacityExceeded, SignalId.fromIndex(@as(usize, std.math.maxInt(u32)) + 1));
}

test "a signal's instance is the last one starting at or before it" {
    // Main owns 1 and 2; the next instance has no signals of its own, its child owns 3 to 6, the last owns 7.
    const instances = [_]SignalNames.Instance{
        .{ .first = 1, .node = 3, .label = "main" },
        .{ .parent = 0, .first = 3, .node = 0, .label = "a" },
        .{ .parent = 1, .first = 3, .node = 1, .label = "b" },
        .{ .parent = 0, .first = 7, .node = 2, .label = "c[2]" },
    };
    const names: SignalNames = .{ .instances = &instances, .count = 8, .locals = &.{ &.{}, &.{ "x", "y", "z", "w" }, &.{"v"}, &.{ "out", "in" } } };
    const expected = [_]u32{ 0, 0, 0, 2, 2, 2, 2, 3 };
    var seek: SignalNames.Seek = .{};
    for (expected, 0..) |instance, index| {
        try std.testing.expectEqual(instance, names.instanceOf(index));
        try std.testing.expectEqual(instance, seek.find(names, index));
    }
    var late: SignalNames.Seek = .{};
    try std.testing.expectEqual(@as(u32, 2), late.find(names, 5));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("main.a.b.z", try names.name(arena.allocator(), 5));
    try std.testing.expectEqualStrings("main.c[2].v", try names.name(arena.allocator(), 7));
    try std.testing.expectEqualStrings("main.out", try names.name(arena.allocator(), 1));
    var looped = instances;
    looped[2].parent = 2;
    const broken: SignalNames = .{ .instances = &looped, .count = 8, .locals = names.locals };
    try std.testing.expectError(error.InvalidCircuit, broken.name(arena.allocator(), 5));
    const circuit: RawCircuit = .{ .signals = &.{}, .constraints = &.{}, .protected_signals = &.{}, .public_outputs = 1, .public_inputs = 0, .private_inputs = 1, .label_count = 8, .names = names };
    try std.testing.expectEqual(@as(usize, 8), circuit.signalCount());
    try std.testing.expectEqual(.constant, circuit.signal(0).kind);
    try std.testing.expectEqual(.public_output, circuit.signal(1).kind);
    try std.testing.expectEqual(.private_input, circuit.signal(2).kind);
    try std.testing.expectEqual(.internal, circuit.signal(3).kind);
    try std.testing.expectEqual(@as(usize, 1), circuit.signal(6).instance.index());
    try std.testing.expectEqual(@as(u64, 7), circuit.signal(7).label);
}

test "source spans check identity and bounds" {
    const source: Source = .{ .id = @fromBackingInt(@intCast(0)), .path = "main.circom", .bytes = "abc" };
    const valid: Span = .{ .source = source.id, .start = 1, .end = 3 };
    try std.testing.expectEqualStrings("bc", try valid.bytes(source));
    try std.testing.expectError(error.InvalidSpan, (Span{ .source = @fromBackingInt(@intCast(1)), .start = 0, .end = 1 }).bytes(source));
    try std.testing.expectError(error.InvalidSpan, (Span{ .source = source.id, .start = 2, .end = 1 }).bytes(source));
    try std.testing.expectError(error.InvalidSpan, (Span{ .source = source.id, .start = 0, .end = 4 }).bytes(source));
}

test "prime widths follow the reference r1cs writer" {
    try std.testing.expectEqual(@as(u32, 32), Prime.bn128.bytes());
    try std.testing.expectEqual(@as(u16, 254), Prime.bn128.bits());
    try std.testing.expectEqual(@as(u32, 8), Prime.goldilocks.bytes());
    try std.testing.expectEqual(@as(u16, 256), Prime.secq256r1.bits());
    try std.testing.expectEqual(@as(u32, 32), Prime.secq256r1.bytes());
    try std.testing.expectEqual(Prime.vesta, Prime.fromName("vesta").?);
    try std.testing.expectEqual(@as(?Prime, null), Prime.fromName("bn254"));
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
