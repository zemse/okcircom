//! Seeded generator of small Circom programs. The same seed and options always give the same bytes.
//! Programs are valid by construction except for one deliberate mutation in an `invalid_percent` share of
//! seeds, and except where generated compile-time values reach a rejection the reference also reports
//! (a false `assert`, a non-quadratic product of folded signals). One statement per line, so a line-based
//! reducer keeps the syntax intact as long as it removes whole statements.
const std = @import("std");

pub const Options = struct {
    /// Share of seeds, in percent, that carry one deliberate mutation.
    invalid_percent: u8 = 25,
    /// Upper bound on the generated statements of the main template body.
    max_statements: u8 = 14,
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
};

pub const Program = struct {
    source: []u8,
    mutation: Mutation,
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
                    try w.print("    {s} * {s} === {s} + {s};\n", .{ name, self.signal(), self.signal(), name });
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
                    try w.print("{s} != ", .{self.signal()});
                    try self.known(1);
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
                try self.linear();
                try w.print(";\n    {s} === ", .{name});
                try self.linear();
                try w.writeAll(";\n");
            },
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
        // Many templates whose bodies call a function: per-template elaboration state then grows while a
        // call's frame is live (B50 crashed from the eighth template).
        if (self.family_random.uintLessThan(u8, 100) < 20) self.family = self.family_random.intRangeAtMost(u8, 6, 10);
        if (self.family > 0) {
            try w.print("function kf(x) {{\n    var r = x;\n    for (var i = 0; i < {d}; i++) {{ r = r * 2 + i; }}\n    return r;\n}}\n\n", .{self.family_random.uintAtMost(u8, 3)});
        }
        for (0..self.family) |k| {
            try w.print("template K{d}(p) {{\n    signal input x;\n    signal output y;\n    var c = kf(p + {d});\n    y <== x * c + {d};\n}}\n\n", .{ k, k, k });
        }
        const inputs = self.random.intRangeAtMost(u8, 1, 3);
        try w.writeAll("template Main(n) {\n");
        for (0..inputs) |index| {
            try w.print("    signal input in{d};\n", .{index});
            try self.addSignal(try std.fmt.allocPrint(self.arena, "in{d}", .{index}));
        }
        try w.writeAll("    signal output out;\n");
        const statements = self.random.intRangeAtMost(u8, 1, @max(1, options.max_statements));
        const mutate_at = self.random.uintLessThan(u8, statements);
        for (0..statements) |index| {
            if (index == mutate_at) try self.mutate();
            try self.statement();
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
    var generator: Generator = .{ .random = prng.random(), .family_random = family_prng.random(), .out = &output.writer, .arena = arena_state.allocator() };
    if (generator.chance(options.invalid_percent)) {
        const mutations = std.enums.values(Mutation);
        generator.mutation = mutations[1 + generator.random.uintLessThan(usize, mutations.len - 1)];
    }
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
    return .{ .source = source, .mutation = generator.mutation };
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

test "every mutation is reachable and none appears with invalid_percent zero" {
    const allocator = std.testing.allocator;
    var seen: std.EnumSet(Mutation) = .empty;
    for (0..2000) |seed| {
        const program = try generate(allocator, seed, .{ .invalid_percent = 100 });
        defer allocator.free(program.source);
        seen.insert(program.mutation);
        const valid = try generate(allocator, seed, .{ .invalid_percent = 0 });
        defer allocator.free(valid.source);
        try std.testing.expectEqual(Mutation.none, valid.mutation);
    }
    try std.testing.expect(!seen.contains(.none));
    try std.testing.expectEqual(std.enums.values(Mutation).len - 1, seen.count());
}
