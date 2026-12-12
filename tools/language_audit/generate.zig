//! Seeded generator of small Circom programs. The same seed and options always give the same bytes.
//! Programs are valid by construction except for one deliberate mutation in an `invalid_percent` share of
//! seeds, and except where generated compile-time values reach a rejection the reference also reports
//! (a false `assert`, a non-quadratic product of folded signals). One statement per line, so a line-based
//! reducer keeps the syntax intact as long as it removes whole statements.
const std = @import("std");
const parallel = @import("parallel");

pub const Options = struct {
    /// Share of seeds, in percent, that carry one deliberate mutation.
    invalid_percent: u8 = 25,
    /// Upper bound on the generated statements of the main template body.
    max_statements: u8 = 14,
    /// Share of seeds, in percent, that also declare buses and tagged templates and use them in the main body.
    /// Their draws come from a stream of their own, so with 0 every seed gives the bytes it gave before.
    bus_percent: u8 = 0,
    /// Share of seeds, in percent, that also declare two to four unused definitions that each carry an error of
    /// their own, so the reference reports several at once in its hash map order. Their draws come from a stream
    /// of their own, so with 0 every seed gives the bytes it gave before.
    multi_error_percent: u8 = 0,
    /// Share of seeds, in percent, whose `===` and signal `assert` statements hold for every input, so a witness run
    /// computes values instead of failing a check. Drawn from a stream of its own, so with 0 every seed gives the
    /// bytes it gave before.
    satisfiable_percent: u8 = 0,
    /// Share of seeds, in percent, that also use what the main statements leave out: `**` over signals and their
    /// elements (one access to the power of another of the same array) in `<--` and inline switch arms, calls with
    /// signal arguments of functions that return early under an unknown condition or return arrays (code after such a
    /// return that would fail, arrays of one length returned into variables, rows and signals), and inline arrays of
    /// buses. Drawn from a stream of its own, so with 0 every seed gives the bytes it gave before.
    feature_percent: u8 = 0,
    /// Share of seeds, in percent, that also declare functions whose long or endless known loops (`while (1)`, bounds
    /// up to a million) return or branch under an unknown condition, call them with signal and known arguments, and
    /// write long chains of branches on unknown conditions in the main body. Every loop a generated input reaches ends
    /// within a few hundred iterations (`x % K` bounds the condition), so witness runs stay fast. Drawn from a stream of
    /// its own, so with 0 every seed gives the bytes it gave before.
    loop_percent: u8 = 0,
};

pub const Mutation = enum {
    none,
    cubic_constraint,
    signal_assigned_twice,
    undeclared_symbol,
    missing_semicolon,
    input_assigned,
    signal_var_assignment,
    template_arity,
    unknown_branch_constraint,
    symbol_declared_twice,
    false_assert,
    unknown_template_parameter,
    output_read_before_inputs,
    /// Two or more sibling components of the main body with an input left unwired, which circom reports in its hash
    /// map order (`reruns.unassigned_variants`). Drawn from a stream of its own (`invalid_percent / 6` of seeds), so
    /// every other seed gives the bytes it gave before; keep it and the two below last, out of the main draw.
    partly_wired_components,
    /// `partly_wired_components` with five to twenty-four partly wired siblings, so the reference runs often miss the
    /// one okcircom names and the differential's `someUnassigned` fallback decides. A third of that stream's seeds.
    many_partly_wired_components,
    /// A component of `W`, a template of twelve to twenty-four scalar inputs, whose output is read with at most three
    /// of them wired, so circom's `Missing input` names one of many and the differential's `someMissing` fallback
    /// decides. A third of `partly_wired_components`'s stream.
    many_missing_inputs,
};

/// A deliberate bus or tag error, drawn only for a seed with buses and no other mutation.
pub const BusMutation = enum {
    none,
    tag_after_signal,
    tag_assigned_twice,
    missing_input_tag,
    bus_type_mismatch,
    unknown_bus_field,
    bus_field_assigned_twice,
    input_tag_assigned,
    main_input_tag,
    bus_arity,
    unknown_tag,
    unknown_bus_dimension,
    bus_and_field_assigned,
    array_element_tag,
    bus_input_tag_read,
};

/// An error in a definition that nothing instantiates, so circom's per-definition analyses report it.
pub const ExtraError = enum {
    template_undeclared,
    template_unknown_call,
    template_unknown_template,
    template_declared_twice,
    template_return,
    function_undeclared,
    function_unknown_call,
    function_declared_twice,
    function_no_return,
    function_signal,
    function_template_operator,
    bus_unknown_bus,
    bus_declared_twice,
    bus_io_signal,
    bus_undeclared,
};

pub const Program = struct {
    source: []u8,
    mutation: Mutation,
    bus_mutation: BusMutation = .none,
    /// Kinds of the extra failing definitions, in source order (`multi_error_percent`).
    extra_errors: std.EnumSet(ExtraError) = .empty,
    extra_count: u8 = 0,
    /// Whether its checks hold for every input (`Options.satisfiable_percent`).
    satisfiable: bool = false,
    /// Whether it uses the features of `Options.feature_percent`.
    features: bool = false,
    /// Whether it uses the loops and branch chains of `Options.loop_percent`.
    loops: bool = false,
};

const prime = "21888242871839275222246405745257275088548364400416034343698204186575808495617";
const big_literals = [_][]const u8{
    "21888242871839275222246405745257275088548364400416034343698204186575808495616",
    "10944121435919637611123202872628637544274182200208017171849102093287904247808",
    "10944121435919637611123202872628637544274182200208017171849102093287904247809",
    "0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF",
    "0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000000",
    prime,
};
const binary_known = [_][]const u8{ "+", "-", "*", "/", "\\", "%", "**", "<<", ">>", "&", "|", "^", "<", ">", "<=", ">=", "==", "!=", "&&", "||" };
const compound = [_][]const u8{ "+=", "-=", "*=", "/=", "\\=", "%=", "<<=", ">>=", "&=", "|=", "^=", "**=" };
const witness_binary = [_][]const u8{ "+", "-", "*", "\\", "%", "<<", ">>", "&", "|", "^", "<", "==", "!=" };

const Generator = struct {
    random: std.Random,
    out: *std.Io.Writer,
    /// Known variables of the main template body, by index (`v{d}`).
    vars: u32 = 0,
    /// Readable signals of the main body as names, inputs first.
    signals: std.ArrayList([]const u8) = .empty,
    arena: std.mem.Allocator,
    next: u32 = 0,
    mutation: Mutation = .none,
    has_function: bool = false,
    /// Draws for the template family alone, so a seed without one gives the bytes it gave before.
    family_random: std.Random,
    /// Extra templates `K{d}` that each call `kf`, instantiated once each at the end of the main body.
    family: u8 = 0,
    /// Draws for buses and tags alone; `random` is swapped for it while a bus statement is written.
    bus_random: std.Random,
    buses: bool = false,
    bus_mutation: BusMutation = .none,
    /// Readable `Pt` buses of the main body, for whole-bus wiring.
    points: std.ArrayList([]const u8) = .empty,
    /// Draws for the extra failing definitions alone.
    extra_random: std.Random,
    extra_count: u8 = 0,
    extra_errors: std.EnumSet(ExtraError) = .empty,
    /// Writes `===` and signal `assert` statements that hold for every input (`Options.satisfiable_percent`).
    satisfiable: bool = false,
    /// Draws for the `Options.feature_percent` statements alone.
    feature_random: std.Random,
    features: bool = false,
    /// Draws for the `Options.loop_percent` definitions and statements alone.
    loop_random: std.Random,
    loops: bool = false,
    /// Scalar inputs of the template `W`, declared only for `many_missing_inputs`.
    wide: u8 = 0,

    fn chance(self: *Generator, percent: u8) bool {
        return self.random.uintLessThan(u8, 100) < percent;
    }

    fn pick(self: *Generator, comptime T: type, items: []const T) T {
        return items[self.random.uintLessThan(usize, items.len)];
    }

    fn fresh(self: *Generator, prefix: []const u8) ![]const u8 {
        defer self.next += 1;
        return std.fmt.allocPrint(self.arena, "{s}{d}", .{ prefix, self.next });
    }

    fn signal(self: *Generator) []const u8 {
        return self.pick([]const u8, self.signals.items);
    }

    /// A compile-time value: literals, the parameter `n`, known variables and every operator.
    fn known(self: *Generator, depth: u8) std.Io.Writer.Error!void {
        const w = self.out;
        if (depth == 0 or self.chance(30)) {
            switch (self.random.uintLessThan(u8, 10)) {
                0 => try w.writeAll("n"),
                1 => if (self.vars > 0) try w.print("v{d}", .{self.random.uintLessThan(u32, self.vars)}) else try w.writeAll("n"),
                2 => try w.writeAll(self.pick([]const u8, &big_literals)),
                3 => try w.print("0x{x}", .{self.random.uintAtMost(u32, 0xFFFF)}),
                4 => if (self.has_function) {
                    try w.writeAll("f(");
                    try self.known(depth -| 1);
                    try w.writeAll(")");
                } else try w.print("{d}", .{self.random.uintAtMost(u8, 9)}),
                else => try w.print("{d}", .{self.random.uintAtMost(u8, 20)}),
            }
            return;
        }
        switch (self.random.uintLessThan(u8, 8)) {
            0 => {
                try w.writeAll(self.pick([]const u8, &.{ "-", "!", "~" }));
                try w.writeAll("(");
                try self.known(depth - 1);
                try w.writeAll(")");
            },
            1 => {
                try w.writeAll("(");
                try self.known(depth - 1);
                try w.writeAll(" ? ");
                try self.known(depth - 1);
                try w.writeAll(" : ");
                try self.known(depth - 1);
                try w.writeAll(")");
            },
            else => {
                const op = self.pick([]const u8, &binary_known);
                try w.writeAll("(");
                try self.known(depth - 1);
                try w.print(" {s} ", .{op});
                try self.rightOperand(op, depth - 1);
                try w.writeAll(")");
            },
        }
    }

    /// Divisors stay nonzero literals and exponents small, so most seeds fold without a division by zero.
    fn rightOperand(self: *Generator, op: []const u8, depth: u8) std.Io.Writer.Error!void {
        const w = self.out;
        if (std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "\\") or std.mem.eql(u8, op, "%")) {
            if (self.chance(15)) try w.writeAll("-");
            return w.print("{d}", .{self.random.intRangeAtMost(u8, 1, 9)});
        }
        if (std.mem.eql(u8, op, "**")) return w.print("{d}", .{self.random.uintAtMost(u8, 5)});
        if (std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>")) {
            return w.writeAll(self.pick([]const u8, &.{ "0", "1", "3", "64", "252", "253", "254", "300", "-1", "-3" }));
        }
        return self.known(depth);
    }

    /// `coefficient * signal + constant`, or a bare signal.
    fn linear(self: *Generator) std.Io.Writer.Error!void {
        const w = self.out;
        switch (self.random.uintLessThan(u8, 4)) {
            0 => try w.writeAll(self.signal()),
            1 => {
                try w.print("{s} * ", .{self.signal()});
                try self.known(1);
                try w.writeAll(" + ");
                try self.known(1);
            },
            2 => try w.print("{s} - {s}", .{ self.signal(), self.signal() }),
            else => {
                try w.print("{s} + ", .{self.signal()});
                try self.known(1);
            },
        }
    }

    /// A quadratic signal expression: `(linear) * (linear) + linear`, occasionally divided by a known value.
    fn quadratic(self: *Generator) std.Io.Writer.Error!void {
        const w = self.out;
        try w.writeAll("(");
        try self.linear();
        try w.writeAll(") * (");
        try self.linear();
        try w.writeAll(")");
        if (self.chance(50)) {
            try w.writeAll(" + ");
            try self.linear();
        }
        if (self.chance(10)) try w.print(" / {d}", .{self.random.intRangeAtMost(u8, 2, 7)});
    }

    /// Any expression over signals, only for `<--`.
    fn witness(self: *Generator, depth: u8) std.Io.Writer.Error!void {
        const w = self.out;
        if (depth == 0 or self.chance(35)) {
            if (self.chance(70)) return w.writeAll(self.signal());
            return self.known(1);
        }
        if (self.chance(15)) {
            try w.writeAll("(");
            try self.witness(depth - 1);
            try w.writeAll(" ? ");
            try self.witness(depth - 1);
            try w.writeAll(" : ");
            try self.witness(depth - 1);
            return w.writeAll(")");
        }
        const op = self.pick([]const u8, &witness_binary);
        try w.writeAll("(");
        try self.witness(depth - 1);
        try w.print(" {s} ", .{op});
        if (std.mem.eql(u8, op, "\\") or std.mem.eql(u8, op, "%")) {
            try w.print("{d}", .{self.random.intRangeAtMost(u8, 1, 9)});
        } else {
            try self.witness(depth - 1);
        }
        try w.writeAll(")");
    }

    fn addSignal(self: *Generator, name: []const u8) !void {
        try self.signals.append(self.arena, name);
    }

    fn statement(self: *Generator) !void {
        const w = self.out;
        switch (self.random.uintLessThan(u8, 22)) {
            15 => {
                const name = try self.fresh("cs");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                try w.print("    component {s}[{d}];\n", .{ name, length });
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}[{s}] = H({s} + ", .{ index, index, length, index, name, index, index });
                try self.known(1);
                try w.print("); {s}[{s}].x <== {s}; {s}[{s}].y <== {s}; }}\n", .{ name, index, self.signal(), name, index, self.signal() });
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}[{d}].z", .{ name, length - 1 }));
            },
            16 => {
                // Linear chains and aliases, which O1 eliminates.
                const first = try self.fresh("l");
                const second = try self.fresh("l");
                try w.print("    signal {s};\n    {s} <== {s} + ", .{ first, first, self.signal() });
                try self.known(1);
                try w.print(";\n    signal {s};\n    {s} <== {s} * ", .{ second, second, first });
                try self.known(1);
                try w.print(" - {s};\n", .{self.signal()});
                if (self.chance(40)) try w.print("    {s} === {s} + {s} - {s};\n", .{ second, second, first, first });
                try self.addSignal(first);
                try self.addSignal(second);
            },
            17 => {
                const array = try self.fresh("arr");
                const out = try self.fresh("sa");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 4);
                try w.print("    var {s}[{d}] = [", .{ array, length });
                for (0..length) |item| {
                    if (item > 0) try w.writeAll(", ");
                    try self.known(1);
                }
                try w.print("];\n    signal {s}[{d}];\n", .{ out, length });
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}[{s}] <== {s} * {s}[{s}]; }}\n", .{ index, index, length, index, out, index, self.signal(), array, index });
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ out, self.random.uintLessThan(u8, length) }));
            },
            18 => {
                const first = try self.fresh("p");
                const second = try self.fresh("p");
                try w.print("    signal ({s}, {s}) <== ({s} * ", .{ first, second, self.signal() });
                try self.known(1);
                try w.print(", {s} + ", .{self.signal()});
                try self.known(1);
                try w.writeAll(");\n");
                try self.addSignal(first);
                try self.addSignal(second);
            },
            19 => {
                const name = try self.fresh("g");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                try w.print("    component {s} = G({d});\n", .{ name, length });
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}.x[{s}] <== {s} + {s}; }}\n", .{ index, index, length, index, name, index, self.signal(), index });
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.y", .{name}));
            },
            20 => {
                const name = try self.fresh("k");
                try w.print("    signal {s};\n    {s} <== ", .{ name, name });
                try self.known(2);
                try w.writeAll(";\n");
                try self.addSignal(name);
            },
            21 => {
                const name = try self.fresh("pc");
                try w.print("    component {s} = parallel H(", .{name});
                try self.known(1);
                try w.print(");\n    {s}.y <== {s};\n    {s}.x <== {s};\n", .{ name, self.signal(), name, self.signal() });
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.z", .{name}));
            },
            0, 1 => {
                try w.print("    var v{d} = ", .{self.vars});
                try self.known(3);
                try w.writeAll(";\n");
                self.vars += 1;
            },
            2 => if (self.vars > 0) {
                const op = self.pick([]const u8, &compound);
                try w.print("    v{d} {s} ", .{ self.random.uintLessThan(u32, self.vars), op });
                try self.rightOperand(op[0 .. op.len - 1], 2);
                try w.writeAll(";\n");
            } else {
                try w.print("    var v{d};\n    v{d} = n;\n", .{ self.vars, self.vars });
                self.vars += 1;
            },
            3, 4 => {
                const name = try self.fresh("s");
                try w.print("    signal {s};\n    {s} <== ", .{ name, name });
                try self.quadratic();
                try w.writeAll(";\n");
                try self.addSignal(name);
            },
            5 => {
                const name = try self.fresh("w");
                try w.print("    signal {s};\n    {s} <-- ", .{ name, name });
                try self.witness(3);
                try w.writeAll(";\n");
                if (self.chance(50)) {
                    const a = self.signal();
                    const b = self.signal();
                    if (self.satisfiable) {
                        try w.print("    {s} * ({s} - {s} + 1) === {s} - {s} + {s};\n", .{ name, a, a, b, b, name });
                    } else try w.print("    {s} * {s} === {s} + {s};\n", .{ name, a, b, name });
                }
                try self.addSignal(name);
            },
            6 => {
                const name = try self.fresh("c");
                const style = self.random.uintLessThan(u8, 3);
                const a = self.signal();
                const b = self.signal();
                switch (style) {
                    0 => {
                        try w.print("    component {s} = H(", .{name});
                        try self.known(1);
                        try w.print(");\n    {s}.x <== {s};\n    {s}.y <== {s};\n", .{ name, a, name, b });
                        const out = try std.fmt.allocPrint(self.arena, "{s}.z", .{name});
                        try self.addSignal(out);
                    },
                    1 => {
                        const out = try self.fresh("a");
                        try w.print("    signal {s} <== H(", .{out});
                        try self.known(1);
                        try w.print(")({s}, {s});\n", .{ a, b });
                        try self.addSignal(out);
                    },
                    else => {
                        const out = try self.fresh("d");
                        try w.print("    signal {s};\n    {s} + {s} ==> {s};\n", .{ out, a, b, out });
                        try self.addSignal(out);
                    },
                }
            },
            7 => {
                const name = try self.fresh("acc");
                const length = self.random.intRangeAtMost(u8, 1, 4);
                const index = try self.fresh("i");
                try w.print("    signal {s}[{d}];\n    {s}[0] <== {s};\n", .{ name, length + 1, name, self.signal() });
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}[{s} + 1] <== {s}[{s}] * {s} + {s}; }}\n", .{ index, index, length, index, name, index, name, index, self.signal(), index });
                const last = try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, length });
                try self.addSignal(last);
            },
            8 => {
                if (self.vars == 0) return self.statement();
                const index = try self.fresh("j");
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ v{d} += {s} * ", .{ index, index, self.random.intRangeAtMost(u8, 0, 5), index, self.random.uintLessThan(u32, self.vars), index });
                try self.known(1);
                try w.writeAll("; }\n");
            },
            9 => {
                const name = try self.fresh("t");
                try w.print("    signal {s};\n    if (", .{name});
                try self.known(2);
                try w.print(") {{ {s} <== ", .{name});
                try self.quadratic();
                try w.print("; }} else {{ {s} <== ", .{name});
                try self.linear();
                try w.writeAll("; }\n");
                try self.addSignal(name);
            },
            10 => {
                try w.writeAll("    log(\"k\", ");
                try self.known(2);
                try w.print(", {s});\n", .{self.signal()});
            },
            11 => {
                try w.writeAll("    assert(");
                if (self.chance(50)) {
                    try self.known(2);
                    try w.writeAll(" == ");
                    try self.known(0);
                    try w.writeAll(" || 1");
                } else {
                    const s = self.signal();
                    try w.print("{s} != ", .{s});
                    try self.known(1);
                    if (self.satisfiable) try w.print(" || {s} == {s}", .{ s, s });
                }
                try w.writeAll(");\n");
            },
            12 => {
                const name = try self.fresh("q");
                try w.print("    signal {s} <== (", .{name});
                try self.known(1);
                try w.writeAll(") ? ");
                try self.quadratic();
                try w.writeAll(" : ");
                try self.linear();
                try w.writeAll(";\n");
                try self.addSignal(name);
            },
            13 => {
                const name = try self.fresh("u");
                try w.print("    signal {s};\n    {s} <== {s} * ", .{ name, name, self.signal() });
                try self.known(2);
                try w.writeAll(";\n");
                try self.addSignal(name);
            },
            else => {
                const name = try self.fresh("e");
                try w.print("    signal {s};\n    {s} <-- ", .{ name, name });
                const start = w.end;
                try self.linear();
                const hint = try self.arena.dupe(u8, w.buffered()[start..]);
                try w.print(";\n    {s} === ", .{name});
                if (self.satisfiable) {
                    try w.writeAll(hint);
                    // Draws the replaced operand anyway, so the rest of the program stays the plain one's.
                    var discarding: std.Io.Writer.Discarding = .init(&.{});
                    self.out = &discarding.writer;
                    defer self.out = w;
                    try self.linear();
                } else try self.linear();
                try w.writeAll(";\n");
            },
        }
    }

    /// One statement of `Options.feature_percent`, with `feature_random`'s draws.
    fn featureStatement(self: *Generator) !void {
        const saved = self.random;
        self.random = self.feature_random;
        defer self.random = saved;
        const w = self.out;
        const a = self.signal();
        const b = self.signal();
        switch (self.random.uintLessThan(u8, 8)) {
            5 => {
                const name = try self.fresh("fe");
                try w.print("    signal {s};\n    {s} <-- fe({s}, {s});\n", .{ name, name, a, b });
                try self.addSignal(name);
            },
            6 => {
                const name = try self.fresh("fr");
                const row = try self.fresh("vr");
                switch (self.random.uintLessThan(u8, 3)) {
                    0 => {
                        try w.print("    var {s}[2] = fr(", .{row});
                        try self.known(1);
                        try w.print(", {s});\n    signal {s};\n    {s} <-- {s}[0] * {s}[1] + {s};\n", .{ a, name, name, row, row, b });
                        try self.addSignal(name);
                    },
                    1 => {
                        try w.print("    var {s}[2];\n    {s}[1] = 1;\n    {s} = fr(", .{ row, row, row });
                        try self.known(1);
                        try w.print(", {s});\n    signal {s};\n    {s} <-- {s}[1] - {s};\n", .{ a, name, name, row, b });
                        try self.addSignal(name);
                    },
                    else => {
                        try w.print("    signal {s}[2];\n    {s} <-- fr(", .{ name, name });
                        try self.known(1);
                        try w.print(", {s});\n", .{a});
                        try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, self.random.uintLessThan(u8, 2) }));
                    },
                }
            },
            7 => {
                const name = try self.fresh("fm");
                const rows = try self.fresh("vm");
                const first = self.random.uintLessThan(u8, 3);
                try w.print("    var {s}[3][3];\n    {s}[{d}] = fa(", .{ rows, rows, first });
                try self.known(1);
                try w.print(", {s});\n    {s}[{d}] = fa(", .{ a, rows, (first + 1) % 3 });
                try self.known(1);
                try w.print(", {s});\n    signal {s}[2];\n    {s}[0] <-- {s}[{d}][{d}] + {s}[{d}][2];\n", .{ b, name, name, rows, first, self.random.uintLessThan(u8, 3), rows, (first + 1) % 3 });
                try w.print("    {s}[1] <-- {s}[1][0] * {s};\n", .{ name, rows, b });
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, self.random.uintLessThan(u8, 2) }));
            },
            0 => {
                const name = try self.fresh("pw");
                const first = self.random.uintLessThan(u8, 2);
                try w.print("    signal {s}[3];\n    {s}[0] <-- {s} ** {s};\n    {s}[1] <-- {s};\n", .{ name, name, a, b, name, b });
                try w.print("    {s}[2] <-- {s}[{d}] ** {s}[{d}];\n", .{ name, name, first, name, if (self.random.boolean()) first else 1 - first });
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}[2]", .{name}));
            },
            1 => {
                const name = try self.fresh("fw");
                try w.print("    signal {s};\n    {s} <-- fw({s}, {s});\n", .{ name, name, a, b });
                try self.addSignal(name);
            },
            2 => {
                const name = try self.fresh("fa");
                try w.print("    signal {s}[3];\n    {s} <-- fa(", .{ name, name });
                try self.known(1);
                try w.print(", {s});\n", .{a});
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, self.random.uintLessThan(u8, 3) }));
            },
            3 => {
                const name = try self.fresh("ps");
                const array = try self.fresh("va");
                try w.print("    var {s}[2] = [", .{array});
                try self.known(1);
                try w.print(", {d}];\n", .{self.random.uintAtMost(u8, 4)});
                try w.print("    signal {s};\n    {s} <-- {s} ? ({s}[{d}] ** {s}[1]) : {s};\n", .{ name, name, a, array, self.random.uintLessThan(u8, 2), array, b });
                try self.addSignal(name);
            },
            else => if (self.buses and self.points.items.len > 0) {
                const name = try self.fresh("ib");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                try w.print("    Pt() {s}[{d}];\n    {s} {s} [", .{ name, length, name, if (self.chance(70)) "<==" else "<--" });
                for (0..length) |item| {
                    if (item > 0) try w.writeAll(", ");
                    try w.writeAll(self.pick([]const u8, self.points.items));
                }
                try w.writeAll("];\n");
                try self.addPoint(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, self.random.uintLessThan(u8, length) }));
            } else {
                const name = try self.fresh("pq");
                try w.print("    signal {s};\n    {s} <-- ({s} ** {s}) - {s} ** 2;\n", .{ name, name, a, a, b });
                try self.addSignal(name);
            },
        }
    }

    /// One statement of `Options.loop_percent`, with `loop_random`'s draws: a call of `fl` or `fs` on a signal or a
    /// known value, or a chain of branches on unknown conditions that sets a variable or a signal.
    fn loopStatement(self: *Generator) !void {
        const saved = self.random;
        self.random = self.loop_random;
        defer self.random = saved;
        const w = self.out;
        const a = self.signal();
        const b = self.signal();
        const moduli = [_]u8{ 3, 5, 7, 16, 61 };
        switch (self.random.uintLessThan(u8, 6)) {
            0, 1 => {
                const name = try self.fresh("lf");
                try w.print("    signal {s};\n    {s} <-- {s}({s});\n", .{ name, name, if (self.random.boolean()) "fl" else "fs", a });
                try self.addSignal(name);
            },
            2 => {
                const known_name = try self.fresh("lk");
                const name = try self.fresh("lq");
                try w.print("    var {s} = {s}(", .{ known_name, if (self.random.boolean()) "fl" else "fs" });
                try self.known(1);
                try w.print(");\n    signal {s} <== {s} * {s};\n", .{ name, a, known_name });
                try self.addSignal(name);
            },
            3 => {
                // A chain of separate or `else if` branches, each on an unknown condition.
                const variable = try self.fresh("lt");
                const name = try self.fresh("lc");
                try w.print("    var {s} = {d};\n", .{ variable, self.random.uintAtMost(u8, 9) });
                const count = self.random.intRangeAtMost(u8, 4, 40);
                const chained = self.random.boolean();
                for (0..count) |index| {
                    const s = self.signal();
                    const modulus = self.pick(u8, &moduli);
                    const c = self.random.uintLessThan(u8, modulus);
                    if (chained and index > 0) {
                        try w.print(" else if ({s} % {d} == {d}) {{ {s} = {s} * 2 + {d}; }}", .{ s, modulus, c, variable, variable, index });
                    } else {
                        if (index > 0) try w.writeAll("\n");
                        try w.print("    if ({s} % {d} {s} {d}) {{ {s} = {s} + {d}; }} else {{ {s} = {s} * 3 - {d}; }}", .{ s, modulus, self.pick([]const u8, &.{ ">", "==", "<=" }), c, variable, variable, index, variable, variable, index });
                    }
                }
                if (chained) try w.print(" else {{ {s} -= 1; }}", .{variable});
                try w.print("\n    signal {s};\n    {s} <-- {s};\n", .{ name, name, variable });
                try self.addSignal(name);
            },
            4 => {
                // A long known loop of the template body with a branch on an unknown condition in each iteration.
                const variable = try self.fresh("lt");
                const name = try self.fresh("lc");
                const j = try self.fresh("lj");
                const modulus = self.pick(u8, &moduli);
                try w.print("    var {s} = 0;\n    for (var {s} = 0; {s} < {d}; {s}++) {{ if ({s} % {d} == {s} % {d}) {{ {s} += {s}; }} else {{ {s} = {s} * 2; }} }}\n", .{ variable, j, j, self.random.intRangeAtMost(u16, 20, 300), j, a, modulus, j, modulus, variable, j, variable, variable });
                try w.print("    signal {s};\n    {s} <-- {s} + {s};\n", .{ name, name, variable, b });
                try self.addSignal(name);
            },
            else => {
                // A signal assigned in every arm of a branch chain on unknown conditions.
                const name = try self.fresh("lb");
                const modulus = self.pick(u8, &moduli);
                try w.print("    signal {s};\n    if ({s} % {d} == 0) {{ {s} <-- {s}; }}", .{ name, a, modulus, name, b });
                const arms = self.random.intRangeAtMost(u8, 1, 6);
                for (1..arms + 1) |arm| try w.print(" else if ({s} % {d} == {d}) {{ {s} <-- {s} * {d}; }}", .{ a, modulus, arm % modulus, name, b, arm });
                try w.print(" else {{ {s} <-- {s} + 1; }}\n", .{ name, a });
                try self.addSignal(name);
            },
        }
    }

    /// `fl`, a long or endless known loop that returns under an unknown condition, and `fs`, a long known loop that
    /// branches under one, for `Options.loop_percent`.
    fn loopDefinitions(self: *Generator) !void {
        const w = self.out;
        const r = self.loop_random;
        const moduli = [_][]const u8{ "16", "61", "200" };
        const modulus = moduli[r.uintLessThan(usize, moduli.len)];
        const bounds = [_][]const u8{ "1000", "50000", "1000000" };
        try w.writeAll("function fl(x) {\n    var r = 0;\n");
        const loop = r.uintLessThan(u8, 4);
        const bound = bounds[r.uintLessThan(usize, bounds.len)];
        switch (loop) {
            0 => try w.writeAll("    var i = 0;\n    while (1) {\n"),
            1 => try w.print("    var i = 0;\n    while (i < {s}) {{\n", .{bound}),
            2 => try w.print("    for (var i = 0; i < {s}; i++) {{\n", .{bound}),
            else => try w.print("    var i = {s};\n    while (i > 0) {{\n", .{bound}),
        }
        // The condition holds within `modulus` iterations, whatever the argument.
        const index = if (loop == 3) try std.fmt.allocPrint(self.arena, "({s} - i)", .{bound}) else "i";
        switch (r.uintLessThan(u8, 4)) {
            0 => try w.print("        if ({s} > x % {s}) {{ return {s}; }}\n", .{ index, modulus, index }),
            1 => try w.print("        if (x % {s} == {s}) {{ return {s} * 2 + r; }}\n", .{ modulus, index, index }),
            2 => try w.print("        if ({s} * {s} > x % {s}) {{ return r; }} else {{ r = r + {s}; }}\n", .{ index, index, modulus, index }),
            else => try w.print("        if (x % {s} > {s}) {{ r += {s}; }} else {{ if ({s} > 3) {{ return r; }} r -= 1; }}\n", .{ modulus, index, index, index }),
        }
        try w.writeAll(switch (loop) {
            0, 1 => "        i++;\n    }\n",
            2 => "    }\n",
            else => "        i--;\n    }\n",
        });
        switch (r.uintLessThan(u8, 3)) {
            0 => try w.writeAll("    return 0;\n"),
            1 => try w.writeAll("    assert(x == x + 1);\n    return r;\n"),
            else => try w.writeAll("    return r / 0;\n"),
        }
        try w.writeAll("}\n\n");
        // Every iteration runs: a bound of a few thousand keeps the witness fast.
        const steps = r.intRangeAtMost(u16, 100, 3000);
        try w.writeAll("function fs(x) {\n    var s = 0;\n");
        if (r.boolean()) {
            try w.print("    for (var i = 0; i < {d}; i++) {{\n", .{steps});
        } else try w.print("    var i = 0;\n    while (i < {d}) {{\n        i++;\n", .{steps});
        switch (r.uintLessThan(u8, 3)) {
            0 => try w.print("        if (i > x % {s}) {{ s += 1; }}\n", .{modulus}),
            1 => try w.print("        if (x % {s} == i % {s}) {{ s = s * 3; }} else {{ s += i; }}\n", .{ modulus, modulus }),
            else => try w.print("        if (i > x % {s}) {{ s += 1; }}\n        if (x % 3 == i % 3) {{ s -= i; }} else if (i == x % 7) {{ s = s * 2; }}\n", .{modulus}),
        }
        try w.writeAll("    }\n    return s;\n}\n\n");
    }

    fn addPoint(self: *Generator, name: []const u8) !void {
        try self.points.append(self.arena, name);
        try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.x", .{name}));
        try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.y", .{name}));
    }

    /// A tagged `Pt` bus `pv{d}` wired from two signals, for `BH`.
    fn taggedPoint(self: *Generator) ![]const u8 {
        const w = self.out;
        const name = try self.fresh("pv");
        try w.print("    Pt() {{tg}} {s};\n    {s}.tg = ", .{ name, name });
        try self.known(1);
        try w.print(";\n    {s}.x <== {s};\n    {s}.y <== {s};\n", .{ name, self.signal(), name, self.signal() });
        return name;
    }

    /// One statement over buses and tags, with `bus_random`'s draws.
    fn busStatement(self: *Generator) !void {
        const saved = self.random;
        self.random = self.bus_random;
        defer self.random = saved;
        const w = self.out;
        switch (self.random.uintLessThan(u8, 10)) {
            8 => {
                const from = try self.fresh("pi");
                const to = try self.fresh("pa");
                const sum = try self.fresh("ps");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                try w.print("    Pt() {s}[{d}];\n", .{ from, length });
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}[{s}].x <== {s} * {s}; {s}[{s}].y <== {s} + {s}; }}\n", .{ index, index, length, index, from, index, self.signal(), index, from, index, self.signal(), index });
                if (self.chance(50)) {
                    try w.print("    Pt() {s}[{d}];\n    signal {s};\n    ({s}, {s}) <== PA({d})({s});\n", .{ to, length, sum, to, sum, length, from });
                    try self.addPoint(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ to, self.random.uintLessThan(u8, length) }));
                    try self.addSignal(sum);
                } else {
                    try w.print("    component {s} = PA({d});\n    {s}.a <== {s};\n", .{ to, length, to, from });
                    try self.addPoint(try std.fmt.allocPrint(self.arena, "{s}.b[{d}]", .{ to, self.random.uintLessThan(u8, length) }));
                    try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.s", .{to}));
                }
            },
            9 => {
                const name = try self.fresh("bx");
                const component = try self.fresh("bc");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                try w.print("    Box({d}) {{lv}} {s};\n    {s}.lv = ", .{ length, name, name });
                try self.known(1);
                try w.print(";\n    {s}.w.mx = ", .{name});
                try self.known(1);
                try w.print(";\n    {s}.c.tg = ", .{name});
                try self.known(1);
                try w.print(";\n    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}.c[{s}].x <== {s} + {s}; {s}.c[{s}].y <== {s} * {s}; }}\n", .{ index, index, length, index, name, index, self.signal(), index, name, index, self.signal(), index });
                try w.print("    {s}.w <== {s};\n    component {s} = BX({d});\n    {s}.bx <== {s};\n", .{ name, self.signal(), component, length, component, name });
                const out = try self.fresh("bt");
                const chosen = self.random.uintLessThan(u8, length);
                try w.print("    signal {s} <== {s}.by.c[{d}].x * ({s}.by.lv + {s}.by.c.tg + {s}.by.w.mx);\n", .{ out, component, chosen, component, component, component });
                try self.addSignal(out);
                try self.addPoint(try std.fmt.allocPrint(self.arena, "{s}.by.c[{d}]", .{ component, chosen }));
            },
            0 => {
                const point = try self.taggedPoint();
                const name = try self.fresh("bh");
                try w.print("    component {s} = BH();\n    {s}.a <== {s};\n", .{ name, name, point });
                try self.addPoint(try std.fmt.allocPrint(self.arena, "{s}.b", .{name}));
            },
            1 => {
                const point = try self.taggedPoint();
                const name = try self.fresh("pw");
                try w.print("    Pt() {s} <== BH()({s});\n", .{ name, point });
                try self.addPoint(name);
            },
            2 => {
                const name = try self.fresh("sg");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                try w.print("    Seg({d}) {s};\n", .{ length, name });
                if (self.points.items.len > 0 and self.chance(50)) {
                    try w.print("    {s}.p[0] <== {s};\n", .{ name, self.pick([]const u8, self.points.items) });
                    try w.print("    for (var {s} = 1; {s} < {d}; {s}++) {{ {s}.p[{s}].x <== {s} + {s}; {s}.p[{s}].y <== {s} * {s}; }}\n", .{ index, index, length, index, name, index, self.signal(), index, name, index, self.signal(), index });
                } else {
                    try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}.p[{s}].x <== {s} + {s}; {s}.p[{s}].y <== {s} * {s}; }}\n", .{ index, index, length, index, name, index, self.signal(), index, name, index, self.signal(), index });
                }
                try w.print("    {s}.f <== {s};\n", .{ name, self.signal() });
                if (self.chance(50)) {
                    const out = try self.fresh("so");
                    try w.print("    signal {s} <== BS({d})({s});\n", .{ out, length, name });
                    try self.addSignal(out);
                } else {
                    const out = try self.fresh("bs");
                    try w.print("    component {s} = BS({d});\n    {s}.s <== {s};\n", .{ out, length, out, name });
                    try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.o", .{out}));
                }
                try self.addPoint(try std.fmt.allocPrint(self.arena, "{s}.p[{d}]", .{ name, self.random.uintLessThan(u8, length) }));
            },
            3 => {
                const tagged = try self.fresh("tt");
                const name = try self.fresh("tg");
                try w.print("    signal {{mx}} {s};\n    {s}.mx = ", .{ tagged, tagged });
                try self.known(1);
                try w.print(";\n    {s} <== ", .{tagged});
                try self.linear();
                try w.print(";\n    component {s} = TG();\n    {s}.a <== {s};\n", .{ name, name, tagged });
                if (self.chance(50)) {
                    const out = try self.fresh("tu");
                    try w.print("    signal {s} <== {s}.b * {s}.b.mx;\n", .{ out, name, name });
                    try self.addSignal(out);
                } else try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.b", .{name}));
            },
            4 => {
                const name = try self.fresh("ba");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                try w.print("    Pt() {s}[{d}];\n", .{ name, length });
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}[{s}].x <== {s} + {s}; {s}[{s}].y <== {s} * {s}[{s}].x; }}\n", .{ index, index, length, index, name, index, self.signal(), index, name, index, self.signal(), name, index });
                try self.addPoint(try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ name, self.random.uintLessThan(u8, length) }));
            },
            5 => if (self.points.items.len > 0) {
                const name = try self.fresh("cp");
                const from = self.pick([]const u8, self.points.items);
                if (self.chance(50)) {
                    try w.print("    Pt() {s};\n    {s} <== {s};\n", .{ name, name, from });
                } else try w.print("    Pt() {s} <== {s};\n", .{ name, from });
                try self.addPoint(name);
            } else {
                const name = try self.fresh("pt");
                try w.print("    Pt() {s};\n    {s}.x <== ", .{ name, name });
                try self.quadratic();
                try w.print(";\n    {s}.y <== {s};\n", .{ name, self.signal() });
                try self.addPoint(name);
            },
            6 => {
                const name = try self.fresh("ta");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                const component = try self.fresh("tg");
                try w.print("    signal {{mx}} {s}[{d}];\n    {s}.mx = ", .{ name, length, name });
                try self.known(1);
                try w.print(";\n    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}[{s}] <== {s} * {s}; }}\n", .{ index, index, length, index, name, index, self.signal(), index });
                try w.print("    component {s} = TG();\n    {s}.a <== {s}[{d}];\n", .{ component, component, name, self.random.uintLessThan(u8, length) });
                try self.addSignal(try std.fmt.allocPrint(self.arena, "{s}.b", .{component}));
            },
            else => {
                const name = try self.fresh("wd");
                const index = try self.fresh("i");
                const length = self.random.intRangeAtMost(u8, 1, 3);
                const out = try self.fresh("ws");
                try w.print("    Wide({d}) {s};\n", .{ length, name });
                try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ {s}.v[{s}] <== {s} * {s}; }}\n", .{ index, index, length, index, name, index, self.signal(), index });
                try w.print("    signal {s} <== WS({d})({s});\n", .{ out, length, name });
                try self.addSignal(out);
            },
        }
    }

    fn busMutate(self: *Generator) !void {
        if (self.bus_mutation == .none) return;
        const w = self.out;
        const a = self.signal();
        const b = self.signal();
        switch (self.bus_mutation) {
            .none, .main_input_tag => {},
            .tag_after_signal => try w.print("    signal {{mx}} m0;\n    m0 <== {s};\n    m0.mx = 1;\n", .{a}),
            .tag_assigned_twice => try w.print("    signal {{mx}} m0;\n    m0.mx = 1;\n    m0.mx = 2;\n    m0 <== {s};\n", .{a}),
            .missing_input_tag => try w.print("    Pt() m0;\n    m0.x <== {s};\n    m0.y <== {s};\n    component m1 = BH();\n    m1.a <== m0;\n", .{ a, b }),
            .bus_type_mismatch => try w.print("    Wide(2) m0;\n    m0.v[0] <== {s};\n    m0.v[1] <== {s};\n    Pt() m1;\n    m1 <== m0;\n", .{ a, b }),
            .unknown_bus_field => try w.print("    Pt() m0;\n    m0.z <== {s};\n", .{a}),
            .bus_field_assigned_twice => try w.print("    Pt() m0;\n    m0.x <== {s};\n    m0.x <== {s};\n    m0.y <== {s};\n", .{ a, b, a }),
            .input_tag_assigned => try w.print("    component m0 = TG();\n    m0.a.mx = 1;\n    m0.a <== {s};\n", .{a}),
            .bus_arity => try w.print("    Pt(1) m0;\n    m0.x <== {s};\n", .{a}),
            .unknown_tag => try w.print("    signal {{mx}} m0;\n    m0.zz = 1;\n    m0 <== {s};\n", .{a}),
            .unknown_bus_dimension => try w.print("    var m1 = 1;\n    if (in0 == 1) {{ m1 = 2; }}\n    Seg(m1) m0;\n    m0.f <== {s};\n", .{a}),
            .array_element_tag => try w.print("    Pt() {{tg}} m0[2];\n    m0[0].tg = 1;\n    m0[0].x <== {s};\n", .{a}),
            .bus_input_tag_read => try w.print("    Pt() {{tg}} m0;\n    m0.tg = 1;\n    m0.x <== {s};\n    m0.y <== {s};\n    component m1 = BH();\n    var m2 = m1.a.tg;\n    m1.a <== m0;\n", .{ a, b }),
            .bus_and_field_assigned => if (self.points.items.len > 0) {
                try w.print("    Pt() m0;\n    m0 <== {s};\n    m0.x <== {s};\n", .{ self.points.items[0], a });
            } else try w.print("    Pt() m0;\n    m0.x <== {s};\n    m0.y <== {s};\n    Pt() m1;\n    m1 <== m0;\n    m1.y <== {s};\n", .{ a, b, a }),
        }
    }

    fn mutate(self: *Generator) !void {
        const w = self.out;
        const a = self.signal();
        const b = self.signal();
        switch (self.mutation) {
            .none, .missing_semicolon => {},
            .cubic_constraint => try w.print("    signal m0;\n    m0 <== {s} * {s} * {s};\n", .{ a, b, a }),
            .signal_assigned_twice => try w.print("    signal m0;\n    m0 <== {s};\n    m0 <== {s};\n", .{ a, b }),
            .undeclared_symbol => try w.writeAll("    signal m0;\n    m0 <== missing * 2;\n"),
            .input_assigned => try w.writeAll("    in0 <== 1;\n"),
            .signal_var_assignment => try w.print("    signal m0;\n    m0 = {s};\n", .{a}),
            .template_arity => try w.print("    component m0 = H(1, 2);\n    m0.x <== {s};\n    m0.y <== {s};\n", .{ a, b }),
            .unknown_branch_constraint => try w.print("    signal m0;\n    if (in0 == 1) {{ m0 <== {s}; }} else {{ m0 <== {s}; }}\n", .{ a, b }),
            .symbol_declared_twice => try w.writeAll("    var m0 = 1;\n    var m0 = 2;\n"),
            .false_assert => try w.writeAll("    assert(n == n + 1);\n"),
            .unknown_template_parameter => try w.print("    var m1 = 0;\n    if (in0 == 1) {{ m1 = 1; }}\n    component m0 = H(m1);\n    m0.x <== {s};\n    m0.y <== {s};\n", .{ a, b }),
            .output_read_before_inputs => try w.print("    component m0 = H(1);\n    signal m1 <== m0.z;\n    m0.x <== {s};\n    m0.y <== {s};\n", .{ a, b }),
            .many_missing_inputs => {
                const wired = self.random.uintAtMost(u8, 3);
                try w.writeAll("    component m0 = W();\n");
                for (0..wired) |input| try w.print("    m0.w{d} <== {s};\n", .{ input, self.signal() });
                try w.writeAll("    signal m1 <== m0.z;\n");
                for (wired..self.wide) |input| try w.print("    m0.w{d} <== {s};\n", .{ input, self.signal() });
            },
            .partly_wired_components, .many_partly_wired_components => {
                // Two or three components (five to twenty-four for the many) with an unwired input, and sometimes a
                // fully wired one among them.
                const partial = if (self.mutation == .many_partly_wired_components) self.random.intRangeAtMost(u8, 5, 24) else self.random.intRangeAtMost(u8, 2, 3);
                const full_at: ?u8 = if (self.chance(40)) self.random.uintAtMost(u8, partial) else null;
                var k: u8 = 0;
                for (0..partial + 1) |slot| {
                    if (full_at != null and slot == full_at.?) {
                        try w.print("    component m{d} = H({d});\n    m{d}.x <== {s};\n    m{d}.y <== {s};\n", .{ k, self.random.uintAtMost(u8, 9), k, a, k, b });
                        k += 1;
                    }
                    if (slot == partial) break;
                    const p = self.random.uintAtMost(u8, 9);
                    switch (self.random.uintLessThan(u8, 5)) {
                        0 => try w.print("    component m{d} = H({d});\n    m{d}.{s} <== {s};\n", .{ k, p, k, self.pick([]const u8, &.{ "x", "y" }), self.signal() }),
                        1 => try w.print("    component m{d} = H({d});\n", .{ k, p }),
                        2 => {
                            const length = self.random.intRangeAtMost(u8, 2, 3);
                            const index = try self.fresh("i");
                            try w.print("    component m{d} = G({d});\n", .{ k, length });
                            try w.print("    for (var {s} = 0; {s} < {d}; {s}++) {{ m{d}.x[{s}] <== {s} + {s}; }}\n", .{ index, index, self.random.uintLessThan(u8, length), index, k, index, self.signal(), index });
                        },
                        3 => {
                            // circom names the array, with the span of its first partly wired element's assignment.
                            const unwired = self.random.uintLessThan(u8, 2);
                            try w.print("    component m{d}[2];\n", .{k});
                            for (0..2) |item| {
                                try w.print("    m{d}[{d}] = H({d});\n    m{d}[{d}].x <== {s};\n", .{ k, item, p + item, k, item, a });
                                if (item != unwired) try w.print("    m{d}[{d}].y <== {s};\n", .{ k, item, b });
                            }
                        },
                        else => {
                            const index = try self.fresh("i");
                            try w.print("    component m{d}[2];\n", .{k});
                            try w.print("    for (var {s} = 0; {s} < 2; {s}++) {{ m{d}[{s}] = H({s} + {d}); m{d}[{s}].y <== {s}; }}\n", .{ index, index, index, k, index, index, p, k, index, self.signal() });
                        },
                    }
                    k += 1;
                }
            },
        }
    }

    /// The buses `Pt`, `Seg` (nested, a bus array and a tagged field) and `Wide`, and templates taking them and
    /// a tagged signal. Template bodies vary with `bus_random`.
    fn busDeclarations(self: *Generator) !void {
        const w = self.out;
        const r = self.bus_random;
        try w.writeAll("bus Pt() {\n    signal x;\n    signal y;\n}\n\n");
        try w.writeAll("bus Seg(m) {\n    Pt() p[m];\n    signal {binary} f;\n}\n\n");
        try w.writeAll("bus Wide(k) {\n    signal v[k];\n}\n\n");
        try w.writeAll("template BH() {\n    Pt() input {tg} a;\n    Pt() output {tg} b;\n");
        switch (r.uintLessThan(u8, 3)) {
            0 => try w.writeAll("    b.tg = a.tg + 1;\n    b.x <== a.x * a.y;\n    b.y <== a.x + 1;\n"),
            1 => try w.writeAll("    b.tg = a.tg * 2;\n    b.x <== a.y * a.tg;\n    b.y <== a.x * a.x + a.tg;\n"),
            else => try w.writeAll("    b.tg = a.tg;\n    b <== a;\n"),
        }
        try w.writeAll("}\n\n");
        try w.writeAll("template BS(m) {\n    Seg(m) input s;\n    signal output o;\n");
        switch (r.uintLessThan(u8, 2)) {
            0 => try w.writeAll("    o <== s.p[0].x * s.p[m - 1].y + s.f;\n"),
            else => try w.writeAll("    signal t[m + 1];\n    t[0] <== s.f;\n    for (var i = 0; i < m; i++) { t[i + 1] <== t[i] * s.p[i].x + s.p[i].y; }\n    o <== t[m];\n"),
        }
        try w.writeAll("}\n\n");
        try w.writeAll("template WS(k) {\n    Wide(k) input w;\n    signal output o;\n    var acc = 0;\n");
        try w.writeAll("    for (var i = 0; i < k; i++) { acc += w.v[i] * (i + 1); }\n    o <== acc;\n}\n\n");
        try w.writeAll("bus Box(m) {\n    Pt() {tg} c[m];\n    signal {mx} w;\n}\n\n");
        try w.writeAll("template PA(m) {\n    Pt() input a[m];\n    Pt() output b[m];\n    signal output s;\n    var acc = 0;\n");
        try w.writeAll("    for (var i = 0; i < m; i++) { b[i].x <== a[i].y; b[i].y <== a[i].x * a[i].y; acc += a[i].x; }\n    s <== acc;\n}\n\n");
        try w.writeAll("template BX(m) {\n    Box(m) input {lv} bx;\n    Box(m) output {lv} by;\n");
        switch (r.uintLessThan(u8, 2)) {
            0 => try w.writeAll("    by.lv = bx.lv + bx.w.mx;\n    by.w.mx = bx.w.mx;\n    by.c.tg = bx.c.tg * 2;\n    by <== bx;\n"),
            else => try w.writeAll("    by.lv = bx.lv;\n    by.w.mx = 1;\n    by.c.tg = bx.c.tg;\n    by.w <== bx.w * bx.c[0].x;\n    by.c <== bx.c;\n"),
        }
        try w.writeAll("}\n\n");
        try w.writeAll("template TG() {\n    signal input {mx} a;\n    signal output {mx} b;\n");
        switch (r.uintLessThan(u8, 3)) {
            0 => try w.writeAll("    b.mx = a.mx * 2;\n    b <== a * a.mx;\n"),
            1 => try w.writeAll("    b.mx = a.mx;\n    b <== a;\n"),
            else => try w.writeAll("    b.mx = a.mx + 1;\n    signal c <== a * a;\n    b <== c + a.mx;\n"),
        }
        try w.writeAll("}\n\n");
    }

    /// Unused definitions `E{k}`, `e{k}` and `EB{k}`, each with one error of the kind drawn for it.
    fn extraDefinitions(self: *Generator) !void {
        const w = self.out;
        const r = self.extra_random;
        for (0..self.extra_count) |k| {
            const kinds = std.enums.values(ExtraError);
            const kind = kinds[r.uintLessThan(usize, kinds.len)];
            self.extra_errors.insert(kind);
            const c = r.uintAtMost(u8, 9);
            switch (kind) {
                .template_undeclared => try w.print("template E{d}() {{\n    signal input a;\n    signal output b;\n    b <== a * missing{d};\n}}\n\n", .{ k, k }),
                .template_unknown_call => try w.print("template E{d}() {{\n    signal input a;\n    signal output b;\n    b <== nofn{d}(a) + {d};\n}}\n\n", .{ k, k, c }),
                .template_unknown_template => try w.print("template E{d}() {{\n    signal input a;\n    component c = NoT{d}({d});\n    c.x <== a;\n}}\n\n", .{ k, k, c }),
                .template_declared_twice => try w.print("template E{d}() {{\n    signal input a;\n    var a = {d};\n}}\n\n", .{ k, c }),
                .template_return => try w.print("template E{d}(n) {{\n    signal input a;\n    signal output b;\n    b <== a * n;\n    return n + {d};\n}}\n\n", .{ k, c }),
                .function_undeclared => try w.print("function e{d}(x) {{\n    var r = x * {d};\n    return r + missing{d};\n}}\n\n", .{ k, c, k }),
                .function_unknown_call => try w.print("function e{d}(x) {{\n    return nofn{d}(x, {d});\n}}\n\n", .{ k, k, c }),
                .function_declared_twice => try w.print("function e{d}(x) {{\n    var r = x;\n    var r = {d};\n    return r;\n}}\n\n", .{ k, c }),
                .function_no_return => try w.print("function e{d}(x) {{\n    if (x > {d}) {{ return 1; }}\n}}\n\n", .{ k, c }),
                .function_signal => try w.print("function e{d}(x) {{\n    signal s;\n    return x + {d};\n}}\n\n", .{ k, c }),
                .function_template_operator => try w.print("function e{d}(x) {{\n    var r = x;\n    r <== {d};\n    return r;\n}}\n\n", .{ k, c }),
                .bus_unknown_bus => try w.print("bus EB{d}() {{\n    signal x;\n    NoB{d}() y;\n}}\n\n", .{ k, k }),
                .bus_declared_twice => try w.print("bus EB{d}() {{\n    signal x;\n    signal x;\n}}\n\n", .{k}),
                .bus_io_signal => try w.print("bus EB{d}() {{\n    signal input x;\n    signal y;\n}}\n\n", .{k}),
                .bus_undeclared => try w.print("bus EB{d}() {{\n    signal x;\n    var y = missing{d} + {d};\n}}\n\n", .{ k, k, c }),
            }
        }
    }

    fn program(self: *Generator, options: Options) !void {
        const w = self.out;
        if (self.chance(90)) try w.writeAll("pragma circom 2.2.3;\n\n");
        self.has_function = self.chance(40);
        if (self.has_function) {
            try w.writeAll("function f(x) {\n    var r = x;\n");
            switch (self.random.uintLessThan(u8, 3)) {
                0 => try w.print("    for (var i = 0; i < {d}; i++) {{ r = r * 3 + i; }}\n", .{self.random.uintAtMost(u8, 4)}),
                1 => try w.writeAll("    if (x > 5) { r = x \\ 2; } else { r = x ** 2; }\n"),
                else => try w.writeAll("    while (r > 100) { r = r >> 1; }\n"),
            }
            try w.writeAll("    return r;\n}\n\n");
        }
        try w.writeAll("template H(p) {\n    signal input x;\n    signal input y;\n    signal output z;\n    z <== (x + p) * y;\n}\n\n");
        try w.writeAll("template G(m) {\n    signal input x[m];\n    signal output y;\n    signal acc[m + 1];\n    acc[0] <== m;\n");
        try w.writeAll("    for (var i = 0; i < m; i++) { acc[i + 1] <== acc[i] * x[i] + i; }\n    y <== acc[m];\n}\n\n");
        if (self.wide > 0) {
            try w.writeAll("template W() {\n");
            for (0..self.wide) |input| try w.print("    signal input w{d};\n", .{input});
            try w.writeAll("    signal output z;\n    z <== w0 * w1");
            for (2..self.wide) |input| try w.print(" + w{d}", .{input});
            try w.writeAll(";\n}\n\n");
        }
        if (self.buses) try self.busDeclarations();
        if (self.features) {
            try w.writeAll("function fw(a, b) {\n    if (a == 0) { return b ** 2; }\n    var r = a ** b;\n    return r + a;\n}\n\n");
            try w.writeAll("function fa(n, x) {\n    var r[3];\n    if (n > 1) { r[0] = x; r[1] = x * x; return r; }\n    if (x == 0) { return r; }\n    r[2] = x + n;\n    return r;\n}\n\n");
            // Code after a return under an unknown condition runs only for the witness, which no generated input
            // reaches (`a - b` is never the literal), so its failure is never raised.
            const r = self.feature_random;
            try w.writeAll("function fe(a, b) {\n    var r[2] = [a, b];\n");
            switch (r.uintLessThan(u8, 3)) {
                0 => try w.writeAll("    if (a - b != 1234567) { return r[0] * b + r[1]; }\n"),
                1 => try w.writeAll("    if (a - b != 1234567) { if (a == 0) { return b; } return r[1] * a; }\n"),
                else => try w.writeAll("    if (a - b == 1234567) { r[0] = 1; } else { return a ** 2 + r[1]; }\n"),
            }
            switch (r.uintLessThan(u8, 4)) {
                0 => try w.writeAll("    return r[2];\n"),
                1 => try w.writeAll("    assert(a == a + 1);\n    return a;\n"),
                2 => try w.writeAll("    var t[2];\n    t[3] = b;\n    return t[0];\n"),
                else => try w.writeAll("    return 1 / 0;\n"),
            }
            try w.writeAll("}\n\n");
            // Returns of one length, under unknown conditions, into a variable, a row or a signal array.
            try w.writeAll("function fr(n, x) {\n    var r[2];\n");
            switch (r.uintLessThan(u8, 3)) {
                0 => try w.writeAll("    if (x == n) { return [x, n * 2]; }\n    r[0] = x * n;\n    r[1] = x + 1;\n    return r;\n"),
                1 => try w.writeAll("    if (x != 0) { if (x == n) { return [n, x]; } return [x, n]; }\n    return [1, 2];\n"),
                else => try w.writeAll("    if (x == 1) { r[1] = n; } else { if (x == 2) { return [x, 0]; } r[0] = x; }\n    return r;\n"),
            }
            try w.writeAll("}\n\n");
        }
        if (self.loops) try self.loopDefinitions();
        // Many templates whose bodies call a function: per-template elaboration state then grows while a
        // call's frame is live (B50 crashed from the eighth template).
        if (self.family_random.uintLessThan(u8, 100) < 20) self.family = self.family_random.intRangeAtMost(u8, 6, 10);
        if (self.family > 0) {
            try w.print("function kf(x) {{\n    var r = x;\n    for (var i = 0; i < {d}; i++) {{ r = r * 2 + i; }}\n    return r;\n}}\n\n", .{self.family_random.uintAtMost(u8, 3)});
        }
        for (0..self.family) |k| {
            try w.print("template K{d}(p) {{\n    signal input x;\n    signal output y;\n    var c = kf(p + {d});\n    y <== x * c + {d};\n}}\n\n", .{ k, k, k });
        }
        try self.extraDefinitions();
        const inputs = self.random.intRangeAtMost(u8, 1, 3);
        try w.writeAll("template Main(n) {\n");
        for (0..inputs) |index| {
            try w.print("    signal input in{d};\n", .{index});
            try self.addSignal(try std.fmt.allocPrint(self.arena, "in{d}", .{index}));
        }
        if (self.buses and self.bus_random.uintLessThan(u8, 100) < 40) {
            try w.writeAll("    Pt() input bin;\n");
            try self.addPoint("bin");
        }
        const bus_inputs = self.buses and self.bus_random.uintLessThan(u8, 100) < 25;
        if (bus_inputs) {
            try w.writeAll("    Pt() input bins[2];\n");
            try self.addPoint("bins[0]");
            try self.addPoint("bins[1]");
        }
        if (self.bus_mutation == .main_input_tag) try w.writeAll("    signal input {binary} m2;\n");
        try w.writeAll("    signal output out;\n");
        const bus_out = self.buses and self.bus_random.uintLessThan(u8, 100) < 30;
        if (bus_out) try w.writeAll("    Pt() output bout;\n");
        const statements = self.random.intRangeAtMost(u8, 1, @max(1, options.max_statements));
        const mutate_at = self.random.uintLessThan(u8, statements);
        for (0..statements) |index| {
            if (index == mutate_at) {
                try self.mutate();
                try self.busMutate();
            }
            try self.statement();
            if (self.buses and self.bus_random.uintLessThan(u8, 100) < 40) try self.busStatement();
            if (self.features and self.feature_random.uintLessThan(u8, 100) < 40) try self.featureStatement();
            if (self.loops and self.loop_random.uintLessThan(u8, 100) < 40) try self.loopStatement();
        }
        if (bus_out) {
            try w.writeAll("    bout.x <== ");
            try self.quadratic();
            try w.print(";\n    bout.y <== {s};\n", .{self.signal()});
        }
        for (0..self.family) |k| {
            const input = self.signals.items[self.family_random.uintLessThan(usize, self.signals.items.len)];
            try w.print("    component kc{d} = K{d}({d});\n    kc{d}.x <== {s};\n", .{ k, k, self.family_random.uintAtMost(u8, 9), k, input });
        }
        try w.writeAll("    out <== ");
        try self.quadratic();
        try w.writeAll(";\n}\n\n");
        try w.writeAll("component main");
        if (self.chance(40)) {
            try w.writeAll(" {public [");
            var first = true;
            for (0..inputs) |index| {
                if (index > 0 and self.chance(50)) continue;
                try w.print("{s}in{d}", .{ if (first) "" else ", ", index });
                first = false;
            }
            if (bus_inputs and self.bus_random.uintLessThan(u8, 100) < 50) try w.writeAll(", bins");
            try w.writeAll("]}");
        }
        try w.print(" = Main({d});\n", .{self.random.uintAtMost(u8, 12)});
    }
};

/// Generates the program for `seed`. The caller owns `source`.
pub fn generate(allocator: std.mem.Allocator, seed: u64, options: Options) error{OutOfMemory}!Program {
    var prng: std.Random.DefaultPrng = .init(seed);
    var family_prng: std.Random.DefaultPrng = .init(seed ^ 0x9e3779b97f4a7c15);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var bus_prng: std.Random.DefaultPrng = .init(seed ^ 0x3c6ef372fe94f82b);
    var extra_prng: std.Random.DefaultPrng = .init(seed ^ 0xa54ff53a5f1d36f1);
    var satisfiable_prng: std.Random.DefaultPrng = .init(seed ^ 0x510e527fade682d1);
    var feature_prng: std.Random.DefaultPrng = .init(seed ^ 0x9b05688c2b3e6c1f);
    var unwired_prng: std.Random.DefaultPrng = .init(seed ^ 0x1f83d9abfb41bd6b);
    var loop_prng: std.Random.DefaultPrng = .init(seed ^ 0x5be0cd19137e2179);
    var generator: Generator = .{ .random = prng.random(), .family_random = family_prng.random(), .bus_random = bus_prng.random(), .extra_random = extra_prng.random(), .feature_random = feature_prng.random(), .loop_random = loop_prng.random(), .out = &output.writer, .arena = arena_state.allocator() };
    if (generator.chance(options.invalid_percent)) {
        const mutations = std.enums.values(Mutation)[0..@backingInt(Mutation.partly_wired_components)];
        generator.mutation = mutations[1 + generator.random.uintLessThan(usize, mutations.len - 1)];
    }
    const unwired = unwired_prng.random();
    if (unwired.uintLessThan(u8, 100) < options.invalid_percent / 6) {
        // Later draws of the stream, so a seed keeping two or three partly wired components gives the bytes it gave.
        generator.mutation = switch (unwired.uintLessThan(u8, 3)) {
            0 => .partly_wired_components,
            1 => .many_partly_wired_components,
            else => .many_missing_inputs,
        };
        if (generator.mutation == .many_missing_inputs) generator.wide = unwired.intRangeAtMost(u8, 12, 24);
    }
    generator.buses = generator.bus_random.uintLessThan(u8, 100) < options.bus_percent;
    if (generator.buses and generator.mutation == .none and generator.bus_random.uintLessThan(u8, 100) < options.invalid_percent) {
        const mutations = std.enums.values(BusMutation);
        generator.bus_mutation = mutations[1 + generator.bus_random.uintLessThan(usize, mutations.len - 1)];
    }
    if (generator.extra_random.uintLessThan(u8, 100) < options.multi_error_percent) generator.extra_count = generator.extra_random.intRangeAtMost(u8, 2, 4);
    generator.satisfiable = satisfiable_prng.random().uintLessThan(u8, 100) < options.satisfiable_percent;
    generator.features = generator.feature_random.uintLessThan(u8, 100) < options.feature_percent;
    generator.loops = generator.loop_random.uintLessThan(u8, 100) < options.loop_percent;
    generator.program(options) catch |err| return switch (err) {
        error.WriteFailed, error.OutOfMemory => error.OutOfMemory,
    };
    var source = try output.toOwnedSlice();
    if (generator.mutation == .missing_semicolon) {
        // Drops the semicolon ending the main component's output constraint.
        if (std.mem.lastIndexOf(u8, source, ";\n}\n\ncomponent main")) |at| {
            const shorter = try allocator.alloc(u8, source.len - 1);
            @memcpy(shorter[0..at], source[0..at]);
            @memcpy(shorter[at..], source[at + 1 ..]);
            allocator.free(source);
            source = shorter;
        }
    }
    return .{ .source = source, .mutation = generator.mutation, .bus_mutation = generator.bus_mutation, .extra_errors = generator.extra_errors, .extra_count = generator.extra_count, .satisfiable = generator.satisfiable, .features = generator.features, .loops = generator.loops };
}

test "generation is deterministic per seed and varies across seeds" {
    const allocator = std.testing.allocator;
    var distinct: usize = 0;
    var previous: []u8 = &.{};
    defer allocator.free(previous);
    for (0..64) |seed| {
        const first = try generate(allocator, seed, .{});
        defer allocator.free(first.source);
        const second = try generate(allocator, seed, .{});
        defer allocator.free(second.source);
        try std.testing.expectEqualStrings(first.source, second.source);
        try std.testing.expectEqual(first.mutation, second.mutation);
        try std.testing.expect(std.mem.endsWith(u8, first.source, ");\n"));
        if (!std.mem.eql(u8, previous, first.source)) distinct += 1;
        allocator.free(previous);
        previous = try allocator.dupe(u8, first.source);
    }
    try std.testing.expectEqual(@as(usize, 64), distinct);
}

test "some seeds instantiate a family of templates that call a function" {
    const allocator = std.testing.allocator;
    var with: usize = 0;
    for (0..200) |seed| {
        const program = try generate(allocator, seed, .{});
        defer allocator.free(program.source);
        if (std.mem.indexOf(u8, program.source, "template K5(p)") == null) continue;
        with += 1;
        try std.testing.expect(std.mem.indexOf(u8, program.source, "component kc5 = K5(") != null);
    }
    try std.testing.expect(with > 10 and with < 100);
}

/// Runs `check(context, allocator, seed)` for every seed below `count` on `parallel.checkAll`'s threads, each seed
/// on a `parallel.Untraced` allocator of its own.
fn eachSeed(count: usize, context: anytype, comptime check: fn (@TypeOf(context), std.mem.Allocator, usize) anyerror!void) !void {
    const Seeds = struct {
        context: @TypeOf(context),

        fn one(seeds: @This(), seed: usize) anyerror!void {
            var untraced: parallel.Untraced = .init();
            const result = check(seeds.context, untraced.allocator(), seed);
            try untraced.deinit();
            return result;
        }
    };
    try parallel.checkAll(std.testing.allocator, count, Seeds{ .context = context }, Seeds.one);
}

test "every mutation is reachable and none appears with invalid_percent zero" {
    var mutations: [2000]Mutation = undefined;
    try eachSeed(mutations.len, &mutations, struct {
        fn check(seen: *[2000]Mutation, allocator: std.mem.Allocator, seed: usize) anyerror!void {
            const program = try generate(allocator, seed, .{ .invalid_percent = 100 });
            defer allocator.free(program.source);
            seen[seed] = program.mutation;
            const valid = try generate(allocator, seed, .{ .invalid_percent = 0 });
            defer allocator.free(valid.source);
            try std.testing.expectEqual(Mutation.none, valid.mutation);
        }
    }.check);
    var seen: std.EnumSet(Mutation) = .empty;
    for (mutations) |mutation| seen.insert(mutation);
    try std.testing.expect(!seen.contains(.none));
    try std.testing.expectEqual(std.enums.values(Mutation).len - 1, seen.count());
}

test "buses and their mutations only appear with bus_percent, and every bus mutation is reachable" {
    const Seed = struct { bus_mutation: BusMutation, with: bool };
    var seeds: [2000]Seed = undefined;
    try eachSeed(seeds.len, &seeds, struct {
        fn check(all: *[2000]Seed, allocator: std.mem.Allocator, seed: usize) anyerror!void {
            const plain = try generate(allocator, seed, .{});
            defer allocator.free(plain.source);
            try std.testing.expect(std.mem.indexOf(u8, plain.source, "bus Pt()") == null);
            try std.testing.expectEqual(BusMutation.none, plain.bus_mutation);
            const program = try generate(allocator, seed, .{ .bus_percent = 100 });
            defer allocator.free(program.source);
            try std.testing.expect(std.mem.indexOf(u8, program.source, "bus Pt()") != null);
            const again = try generate(allocator, seed, .{ .bus_percent = 100 });
            defer allocator.free(again.source);
            try std.testing.expectEqualStrings(program.source, again.source);
            try std.testing.expectEqual(plain.mutation, program.mutation);
            if (program.bus_mutation != .none) try std.testing.expectEqual(Mutation.none, program.mutation);
            all[seed] = .{
                .bus_mutation = program.bus_mutation,
                .with = std.mem.indexOf(u8, program.source, "Seg(") != null and std.mem.indexOf(u8, program.source, "{mx}") != null,
            };
        }
    }.check);
    var seen: std.EnumSet(BusMutation) = .empty;
    var with: usize = 0;
    for (seeds) |seed| {
        seen.insert(seed.bus_mutation);
        if (seed.with) with += 1;
    }
    try std.testing.expectEqual(std.enums.values(BusMutation).len, seen.count());
    try std.testing.expect(with > 200);
}

test "extra failing definitions only appear with multi_error_percent and leave the rest of the program unchanged" {
    const Seed = struct { extra_errors: std.EnumSet(ExtraError), partial: bool };
    var seeds: [2000]Seed = undefined;
    try eachSeed(seeds.len, &seeds, struct {
        fn check(all: *[2000]Seed, allocator: std.mem.Allocator, seed: usize) anyerror!void {
            const options: Options = .{ .bus_percent = 20 };
            const plain = try generate(allocator, seed, options);
            defer allocator.free(plain.source);
            try std.testing.expectEqual(@as(u8, 0), plain.extra_count);
            var multi_options = options;
            multi_options.multi_error_percent = 100;
            const multi = try generate(allocator, seed, multi_options);
            defer allocator.free(multi.source);
            try std.testing.expect(multi.extra_count >= 2 and multi.extra_count <= 4);
            try std.testing.expectEqual(plain.mutation, multi.mutation);
            try std.testing.expectEqual(plain.bus_mutation, multi.bus_mutation);
            // The extra definitions sit as one block right before the main template.
            const plain_at = std.mem.indexOf(u8, plain.source, "template Main(n) {").?;
            const multi_at = std.mem.indexOf(u8, multi.source, "template Main(n) {").?;
            try std.testing.expectEqualStrings(plain.source[0..plain_at], multi.source[0..plain_at]);
            try std.testing.expectEqualStrings(plain.source[plain_at..], multi.source[multi_at..]);
            var partial_options = options;
            partial_options.multi_error_percent = 10;
            const partial = try generate(allocator, seed, partial_options);
            defer allocator.free(partial.source);
            all[seed] = .{ .extra_errors = multi.extra_errors, .partial = partial.extra_count > 0 };
        }
    }.check);
    var seen: std.EnumSet(ExtraError) = .empty;
    var with: usize = 0;
    for (seeds) |seed| {
        seen.setUnion(seed.extra_errors);
        if (seed.partial) with += 1;
    }
    try std.testing.expectEqual(std.enums.values(ExtraError).len, seen.count());
    try std.testing.expect(with > 100 and with < 300);
}

test "satisfiable checks only appear with satisfiable_percent and keep the program's shape" {
    var repeated: [2000]usize = undefined;
    try eachSeed(repeated.len, &repeated, struct {
        fn check(all: *[2000]usize, allocator: std.mem.Allocator, seed: usize) anyerror!void {
            const plain = try generate(allocator, seed, .{ .bus_percent = 20 });
            defer allocator.free(plain.source);
            try std.testing.expect(!plain.satisfiable);
            const checked = try generate(allocator, seed, .{ .bus_percent = 20, .satisfiable_percent = 100 });
            defer allocator.free(checked.source);
            try std.testing.expect(checked.satisfiable);
            try std.testing.expectEqual(plain.mutation, checked.mutation);
            try std.testing.expectEqual(std.mem.count(u8, plain.source, "\n"), std.mem.count(u8, checked.source, "\n"));
            try std.testing.expectEqual(std.mem.count(u8, plain.source, "==="), std.mem.count(u8, checked.source, "==="));
            // The linear check repeats its hint, and the quadratic one cancels its operands.
            var with: usize = 0;
            var lines = std.mem.splitScalar(u8, checked.source, '\n');
            var hint: ?[]const u8 = null;
            while (lines.next()) |line| {
                if (std.mem.indexOf(u8, line, " <-- ")) |at| {
                    hint = line[at + " <-- ".len .. line.len - 1];
                } else if (std.mem.indexOf(u8, line, " === ")) |at| {
                    const left = std.mem.trim(u8, line[0..at], " ");
                    if (std.mem.indexOf(u8, left, " * (") != null) continue;
                    if (std.mem.indexOfScalar(u8, left, ' ') != null) continue;
                    if (hint) |text| {
                        if (std.mem.eql(u8, line[at + " === ".len .. line.len - 1], text)) with += 1;
                    }
                }
            }
            all[seed] = with;
            const partial = try generate(allocator, seed, .{ .bus_percent = 20, .satisfiable_percent = 50 });
            defer allocator.free(partial.source);
            try std.testing.expect(std.mem.eql(u8, partial.source, if (partial.satisfiable) checked.source else plain.source));
        }
    }.check);
    var with: usize = 0;
    for (repeated) |count| with += count;
    try std.testing.expect(with > 100);
}

test "feature statements only appear with feature_percent and leave the other seeds unchanged" {
    var withs: [1000]bool = undefined;
    try eachSeed(withs.len, &withs, struct {
        fn check(all: *[1000]bool, allocator: std.mem.Allocator, seed: usize) anyerror!void {
            const plain = try generate(allocator, seed, .{ .bus_percent = 20, .satisfiable_percent = 75 });
            defer allocator.free(plain.source);
            try std.testing.expect(!plain.features);
            const featured = try generate(allocator, seed, .{ .bus_percent = 20, .satisfiable_percent = 75, .feature_percent = 100 });
            defer allocator.free(featured.source);
            try std.testing.expect(featured.features);
            try std.testing.expectEqual(plain.mutation, featured.mutation);
            all[seed] = std.mem.indexOf(u8, featured.source, "function fw(") != null;
            try std.testing.expect(std.mem.indexOf(u8, featured.source, "function fe(a, b) {") != null);
            try std.testing.expect(std.mem.indexOf(u8, featured.source, "function fr(n, x) {") != null);
            const partial = try generate(allocator, seed, .{ .bus_percent = 20, .satisfiable_percent = 75, .feature_percent = 40 });
            defer allocator.free(partial.source);
            try std.testing.expect(std.mem.eql(u8, partial.source, if (partial.features) featured.source else plain.source));
        }
    }.check);
    try std.testing.expectEqual(withs.len, std.mem.count(bool, &withs, &.{true}));
}

test "loops and branch chains only appear with loop_percent and leave the other seeds unchanged" {
    const Seed = struct { endless: bool, chain: bool };
    var seeds: [1000]Seed = undefined;
    try eachSeed(seeds.len, &seeds, struct {
        fn check(all: *[1000]Seed, allocator: std.mem.Allocator, seed: usize) anyerror!void {
            const options: Options = .{ .bus_percent = 20, .satisfiable_percent = 75, .feature_percent = 40 };
            const plain = try generate(allocator, seed, options);
            defer allocator.free(plain.source);
            try std.testing.expect(!plain.loops);
            try std.testing.expect(std.mem.indexOf(u8, plain.source, "function fl(x) {") == null);
            var loop_options = options;
            loop_options.loop_percent = 100;
            const looped = try generate(allocator, seed, loop_options);
            defer allocator.free(looped.source);
            try std.testing.expect(looped.loops);
            try std.testing.expectEqual(plain.mutation, looped.mutation);
            try std.testing.expect(std.mem.indexOf(u8, looped.source, "function fl(x) {") != null);
            try std.testing.expect(std.mem.indexOf(u8, looped.source, "function fs(x) {") != null);
            all[seed] = .{
                .endless = std.mem.indexOf(u8, looped.source, "    while (1) {\n") != null,
                .chain = std.mem.indexOf(u8, looped.source, " else if (") != null,
            };
            loop_options.loop_percent = 30;
            const partial = try generate(allocator, seed, loop_options);
            defer allocator.free(partial.source);
            try std.testing.expect(std.mem.eql(u8, partial.source, if (partial.loops) looped.source else plain.source));
        }
    }.check);
    var endless: usize = 0;
    var chain: usize = 0;
    for (seeds) |seed| {
        if (seed.endless) endless += 1;
        if (seed.chain) chain += 1;
    }
    try std.testing.expect(endless > 150 and endless < 400);
    try std.testing.expect(chain > 150);
}

test "the many partly wired shapes write five or more partly wired siblings or a wide component read early" {
    const allocator = std.testing.allocator;
    var seen: std.EnumSet(Mutation) = .empty;
    for (0..600) |seed| {
        const program = try generate(allocator, seed, .{ .invalid_percent = 100 });
        defer allocator.free(program.source);
        seen.insert(program.mutation);
        const wide = std.mem.indexOf(u8, program.source, "template W() {") != null;
        try std.testing.expectEqual(program.mutation == .many_missing_inputs, wide);
        switch (program.mutation) {
            .many_partly_wired_components => {
                var count: usize = 0;
                for (0..25) |k| {
                    var buffer: [32]u8 = undefined;
                    if (std.mem.indexOf(u8, program.source, try std.fmt.bufPrint(&buffer, "component m{d}", .{k})) != null) count += 1;
                }
                try std.testing.expect(count >= 5);
            },
            .many_missing_inputs => {
                try std.testing.expect(std.mem.indexOf(u8, program.source, "    signal input w11;\n") != null);
                const read = std.mem.indexOf(u8, program.source, "    signal m1 <== m0.z;\n").?;
                try std.testing.expect(std.mem.count(u8, program.source[0..read], "    m0.w") <= 3);
            },
            else => {},
        }
    }
    try std.testing.expect(seen.contains(.many_partly_wired_components) and seen.contains(.many_missing_inputs) and seen.contains(.partly_wired_components));
}
