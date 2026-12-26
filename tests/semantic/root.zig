const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const lexer = @import("lexer");
const resolve = @import("source").resolve;

// Corpus sources under corpus/ are byte copies of the B04 foundation programs (tests/corpus/foundation/fixtures,
// `*_o1/sources` and `lib`), whose classifications were captured from Circom v2.2.3. Other expectations
// transcribe the pinned type_analysis analyzers and execute.rs and are reading-derived until B22 captures them.

const Outcome = union(enum) {
    accepted,
    rejected: lane.Code,
    unsupported,
};

/// Lexes `sources`, then parses and analyzes them.
fn lexAndCheck(allocator: std.mem.Allocator, sources: []const api.Source, report: *lane.Report) !api.Owned(api.TypedProgram) {
    var lexed: [4]api.Owned([]const api.Token) = undefined;
    var tokens: [4][]const api.Token = undefined;
    var count: usize = 0;
    defer for (lexed[0..count]) |*list| list.deinit();
    for (sources) |src| {
        lexed[count] = try lexer.tokenize(std.testing.allocator, src);
        tokens[count] = lexed[count].value;
        count += 1;
    }
    return lane.check(allocator, sources, tokens[0..count], report);
}

/// Lexes `files` as sources 0.., parses and analyzes them.
fn compile(allocator: std.mem.Allocator, files: []const []const u8, report: *lane.Report) !api.Owned(api.TypedProgram) {
    var sources: [4]api.Source = undefined;
    for (files, 0..) |bytes, index| sources[index] = .{ .id = @fromBackingInt(@intCast(index)), .path = "main.circom", .bytes = bytes };
    return lexAndCheck(allocator, sources[0..files.len], report);
}

/// Writes `files` under their `names` in a temporary directory and resolves `names[0]` with its includes.
fn compileResolved(allocator: std.mem.Allocator, names: []const []const u8, files: []const []const u8, report: *lane.Report) !api.Owned(api.TypedProgram) {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (names, files) |name, bytes| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    var entry_buffer: [128]u8 = undefined;
    const entry = try std.fmt.bufPrint(&entry_buffer, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, names[0] });
    var sources = try resolve(std.testing.allocator, std.testing.io, .{ .entry = entry, .include_dirs = &.{}, .max_bytes = 1 << 20, .max_files = 8 });
    defer sources.deinit();
    return lexAndCheck(allocator, sources.value, report);
}

fn compileCase(allocator: std.mem.Allocator, case: Case, report: *lane.Report) !api.Owned(api.TypedProgram) {
    if (case.names.len == 0) return compile(allocator, case.files, report);
    return compileResolved(allocator, case.names, case.files, report);
}

fn expectOutcome(files: []const []const u8, expected: Outcome) !void {
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    return expectResult(compile(std.testing.allocator, files, &report), &report, expected);
}

fn expectResult(result: anyerror!api.Owned(api.TypedProgram), report: *const lane.Report, expected: Outcome) !void {
    switch (expected) {
        .accepted => {
            var typed = result catch |err| {
                std.debug.print("unexpected {s} {s}: {s}\n", .{ @errorName(err), @tagName(report.code), report.diagnostic.message });
                return err;
            };
            typed.deinit();
        },
        .rejected => |code| {
            if (result) |value| {
                var typed = value;
                typed.deinit();
                return error.TestExpectedError;
            } else |err| {
                if (report.code != code) std.debug.print("expected {s}, got {s}: {s}\n", .{ @tagName(code), @tagName(report.code), report.diagnostic.message });
                try std.testing.expectEqual(error.InvalidSource, err);
                try std.testing.expectEqual(code, report.code);
                try std.testing.expectEqual(.invalid_source, report.diagnostic.kind);
            }
        },
        .unsupported => {
            try std.testing.expectError(error.UnsupportedFeature, result);
            try std.testing.expectEqual(lane.Code.unsupported_feature, report.code);
            try std.testing.expectEqual(.unsupported, report.diagnostic.kind);
        },
    }
}

fn expectSingle(source: []const u8, expected: Outcome) !void {
    return expectOutcome(&.{source}, expected);
}

test "lane registration accepts the core subset" {
    try lane.checkSupport();
    try std.testing.expect(!lane.bootstrap_stub);
}

/// A `names` list resolves `files` from a temporary directory through `resolve`.
const Case = struct { name: []const u8, files: []const []const u8, outcome: Outcome, names: []const []const u8 = &.{} };

fn single(comptime name: []const u8, outcome: Outcome) Case {
    return .{ .name = name, .files = &.{@embedFile("corpus/" ++ name ++ ".circom")}, .outcome = outcome };
}

/// B10 classification of every B04 foundation program. Reference rejections that B10 accepts happen in
/// constraint generation (B13) or include resolution (B05); loop programs stop at semantic analysis.
const corpus = [_]Case{
    single("alias_graph", .accepted),
    single("arith_basic", .unsupported),
    single("arith_bitwise_shift", .unsupported),
    single("arith_compare", .unsupported),
    single("arith_compound", .accepted),
    single("cancellation_zero", .accepted),
    .{ .name = "components_nested", .files = &.{
        @embedFile("corpus/components_nested/main.circom"),
        @embedFile("corpus/components_nested/inner.circom"),
        @embedFile("corpus/components_nested/outer.circom"),
    }, .names = &.{ "main.circom", "inner.circom", "outer.circom" }, .outcome = .unsupported },
    single("components_simple", .accepted),
    single("constants_folding", .accepted),
    single("io_private_only", .accepted),
    single("io_public_outputs_only", .accepted),
    single("linear_quadratic", .accepted),
    single("numbering_256", .unsupported),
    single("numbering_65536", .accepted),
    single("probe_conflicting_constants", .accepted),
    single("probe_mod_zero", .unsupported),
    single("probe_shift_left_2pow64", .unsupported),
    single("probe_shift_moderate", .unsupported),
    single("probe_shift_right_2pow64", .unsupported),
    single("public_private_io", .accepted),
    // B13: array lengths differ only at execution ("mismatched dimensions", T3001).
    single("reject_dimension_mismatch", .accepted),
    // B13: both assignments execute in main, T3001 "Signal has been already assigned" at constraint generation.
    single("reject_duplicate_assignment", .accepted),
    single("reject_field_div_zero", .unsupported),
    // B13: index 2 of a length-2 array fails only at execution ("Out of bounds exception").
    single("reject_index_out_of_bounds", .accepted),
    single("reject_int_div_zero", .unsupported),
    // B05: include resolution reports P1014; the main file alone is a valid core program.
    single("reject_missing_include", .accepted),
    // B13: `a * b * c` is non-quadratic only once constraint generation multiplies it out.
    single("reject_nonquadratic", .accepted),
    single("reject_unknown_branch", .{ .rejected = .unreachable_constraints }),
    // B13: integer division of signals is rejected while generating constraints.
    single("reject_unknown_division", .accepted),
    single("row_grouping", .unsupported),
};

test "foundation corpus classification" {
    for (corpus) |case| {
        errdefer std.debug.print("corpus case {s}\n", .{case.name});
        var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
        try expectResult(compileCase(std.testing.allocator, case, &report), &report, case.outcome);
    }
}

test "foundation corpus diagnostics are deterministic" {
    for (corpus) |case| {
        var first: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
        var second: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
        var a = compileCase(std.testing.allocator, case, &first);
        const b = compileCase(std.testing.allocator, case, &second);
        if (a) |*typed| {
            defer typed.deinit();
            var other = try b;
            defer other.deinit();
            try std.testing.expectEqual(typed.value.bindings.len, other.value.bindings.len);
            for (typed.value.bindings, other.value.bindings) |x, y| try std.testing.expectEqual(x, y);
        } else |err| {
            try std.testing.expectError(err, b);
            try std.testing.expectEqual(first.code, second.code);
            try std.testing.expectEqual(first.diagnostic.span, second.diagnostic.span);
        }
    }
}

test "the unknown-branch rejection points at the condition" {
    const source = @embedFile("corpus/reject_unknown_branch.circom");
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    try std.testing.expectError(error.InvalidSource, compile(std.testing.allocator, &.{source}, &report));
    try std.testing.expectEqualStrings("T2005", report.code.reference());
    const span = report.diagnostic.span.?;
    try std.testing.expectEqualStrings("a == 0", source[span.start..span.end]);
}

test "names, declarations and main" {
    const cases = [_]struct { []const u8, Outcome }{
        .{ "template T() { signal output o; o <== y; } component main = T();", .{ .rejected = .non_existent_symbol } },
        .{ "template T() { signal output o; o <== 1; } template U() { o <== 1; } component main = T();", .{ .rejected = .non_existent_symbol } },
        .{ "template T() { signal output o; o <== 1; } component main = U();", .{ .rejected = .non_existent_symbol } },
        .{ "template T() { signal output o; o <== 1; } component main = T(1);", .{ .rejected = .function_wrong_number_of_arguments } },
        .{ "template T() { signal output o; o <== 1; } component main = 5;", .{ .rejected = .illegal_main_expression } },
        .{ "template T() { signal input a; signal output o; o <== a; } component main {public [o]} = T();", .{ .rejected = .same_symbol_declared_twice } },
        .{ "template T() { signal input a; signal output o; o <== a; } component main {public [b]} = T();", .{ .rejected = .same_symbol_declared_twice } },
        .{ "template T() { signal input a; signal output o; o <== a; } component main {public [a]} = T();", .accepted },
        .{ "template T() { signal input a; signal a; } component main = T();", .{ .rejected = .same_symbol_declared_twice } },
        .{ "template T(a) { signal input a; } component main = T(1);", .{ .rejected = .same_symbol_declared_twice } },
        .{ "template T(a, a) { } component main = T(1, 2);", .{ .rejected = .same_symbol_declared_twice } },
        .{ "template T() { } template T() { } component main = T();", .{ .rejected = .same_symbol_declared_twice } },
        .{ "template T() { signal input a; { signal b; b <== a; } }  component main = T();", .accepted },
        .{ "template T() { signal input a; { signal b; } b <== a; }  component main = T();", .{ .rejected = .non_existent_symbol } },
        .{ "template T() { var v = 1; { var v = 2; } } component main = T();", .accepted },
        .{ "template T() { signal output o; o <== 1; }", .{ .rejected = .no_main } },
        .{ "template T() { signal output o; o <== 1; return 1; } component main = T();", .{ .rejected = .template_with_return_statement } },
        .{ "template T() { signal output o; if (1) { return 1; } } component main = T();", .{ .rejected = .template_with_return_statement } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        try expectSingle(case[0], case[1]);
    }
}

test "multiple main components across sources" {
    try expectOutcome(&.{
        "template T() { signal output o; o <== 1; } component main = T();",
        "template U() { signal output o; o <== 1; } component main = U();",
    }, .{ .rejected = .multiple_main });
    try expectOutcome(&.{
        "include \"lib.circom\"; template T() { component u = U(); signal output o; o <== u.o; } component main = T();",
        "template U() { signal output o; o <== 1; }",
    }, .accepted);
}

test "assignment operators and targets" {
    const cases = [_]struct { []const u8, Outcome }{
        .{ "template T() { signal output o; o = 1; } component main = T();", .{ .rejected = .assign_signal_with_variable_operator } },
        .{ "template T() { var v; v <== 1; } component main = T();", .{ .rejected = .assign_non_signal_with_signal_operator } },
        .{ "template T() { var v; v <-- 1; } component main = T();", .{ .rejected = .assign_non_signal_with_signal_operator } },
        .{ "template T() { var v; 1 ==> v; } component main = T();", .{ .rejected = .assign_non_signal_with_signal_operator } },
        .{ "template P() { signal input i; } template T() { component c = P(); c <== 1; } component main = T();", .{ .rejected = .assign_non_signal_with_signal_operator } },
        // Assignment errors are constraint generation's: elaboration reports them in execution order.
        .{ "template T() { signal input a; a <== 1; } component main = T();", .accepted },
        .{ "template T() { signal input a; a <-- 1; } component main = T();", .accepted },
        .{ "template P() { signal input i; signal output o; o <== i; } template T() { signal input x; component c = P(); c.i <== x; c.o <== x; } component main = T();", .accepted },
        .{ "template P() { signal input i; signal output o; o <== i; } template T() { signal input x; component c = P(); c.i <== x; c.i <== x; } component main = T();", .accepted },
        .{ "template T() { signal input a; signal output o[2]; o[0] <== a; o[0x0] <-- a; } component main = T();", .accepted },
        .{ "template T() { signal input a; signal output o[2]; o[0] <== a; o[1] <== a; } component main = T();", .accepted },
        .{ "template T() { signal input a; signal output o; o <-- a; o === a; } component main = T();", .accepted },
        // Not executed: the reference only reports assignment errors it reaches.
        .{ "template T() { signal input a; signal output o; o <== a; if (1 == 0) { o <== a; } } component main = T();", .accepted },
        .{ "template T() { signal input a; signal output o; o <== a; } template U() { signal input a; a <== 1; } component main = T();", .accepted },
        .{
            \\template Bad() { signal input i; signal output o; o <== i; o <== i; }
            \\template Top(n) { signal input x; signal output y; component c;
            \\  if (n == 0) { c = Bad(); c.i <== x; y <== c.o; } else { y <== x; } }
            \\component main = Top(1);
            ,
            .accepted,
        },
        .{
            \\template Bad() { signal input i; signal output o; o <== i; o <== i; }
            \\template Top() { signal input x; signal output y; component c = Bad(); c.i <== x; y <== c.o; }
            \\component main = Top();
            ,
            .accepted,
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        try expectSingle(case[0], case[1]);
    }
}

test "types follow type_check from main" {
    const cases = [_]struct { []const u8, Outcome }{
        .{ "template P() { signal input i; signal output o; o <== i; } template T() { signal output o; component c = P(); o <== c + 1; } component main = T();", .{ .rejected = .infix_operator_with_wrong_types } },
        .{ "template P() { signal input i; signal output o; o <== i; } template T() { signal output o; component c = P(); o <== c; } component main = T();", .{ .rejected = .assign_component_to_expression } },
        .{ "template P() { signal input i; } template T() { component c = P(); c = 5; } component main = T();", .{ .rejected = .assign_expression_to_component } },
        .{ "template P() { signal input i; } template Q() { signal input i; } template T() { component c[2]; c[0] = P(); c[1] = Q(); } component main = T();", .{ .rejected = .assign_different_templates } },
        .{ "template T() { signal input a[2]; signal output o; o <== a; } component main = T();", .{ .rejected = .assign_different_dimensions } },
        .{ "template T() { signal input a[2]; signal output o[2]; o <== a; } component main = T();", .accepted },
        .{ "template T() { signal output o; o[0] <== 1; } component main = T();", .{ .rejected = .invalid_array_access } },
        .{ "template P() { signal input i; } template T() { component c[2]; c[0] = P(); c[1] = P(); c.i <== 1; } component main = T();", .{ .rejected = .invalid_partial_array } },
        .{ "template P() { signal output o; o <== 1; } template T() { signal output o[2]; component c[2]; c[0] = P(); c[1] = P(); o <== c; } component main = T();", .{ .rejected = .invalid_partial_array } },
        .{ "template P() { signal input i; } template T() { component c; c.i <== 1; } component main = T();", .{ .rejected = .uninitialized_component } },
        .{ "template P() { signal input i; } template T() { component c = P(); c.x <== 1; } component main = T();", .{ .rejected = .invalid_signal_access } },
        .{ "template T() { signal input a; signal input b[2]; signal output o; o <== 1 ? b : a; } component main = T();", .{ .rejected = .non_compatible_branch_types } },
        .{ "template T() { signal input b[2]; assert(b); } component main = T();", .{ .rejected = .must_be_single_arithmetic } },
        .{ "template T() { signal input b[2]; if (b) { } } component main = T();", .{ .rejected = .must_be_single_arithmetic } },
        .{ "template T() { signal input a; signal input b[2]; b === a; } component main = T();", .{ .rejected = .must_be_same_dimension } },
        .{ "template P() { signal input i; } template T() { signal input a; component c = P(); c === a; } component main = T();", .{ .rejected = .must_be_arithmetic } },
        .{ "template T() { signal input b[2]; signal output o; o <== -b; } component main = T();", .{ .rejected = .prefix_operator_with_wrong_types } },
        .{ "template T() { signal input b[2]; signal output o[2]; o[b] <== 1; } component main = T();", .{ .rejected = .invalid_array_size } },
        .{ "template P(x) { signal input i; } template T() { component d = P(1); component c = P(d); } component main = T();", .{ .rejected = .invalid_argument_in_call } },
        // Templates main never reaches are not type checked.
        .{ "template T() { signal output o; o <== 1; } template U() { signal output o; o = 1; } component main = T();", .accepted },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        try expectSingle(case[0], case[1]);
    }
}

test "unknownness follows unknown_known_analysis" {
    const cases = [_]struct { []const u8, Outcome }{
        .{ "template T() { signal input a; signal output o; if (a == 0) { o === 1; } } component main = T();", .{ .rejected = .unreachable_constraints } },
        .{ "template T() { signal input a; signal output o; if (a == 0) { o <-- 1; } else { o <-- 2; } o * (o - 1) === 0; } component main = T();", .accepted },
        .{ "template T() { signal input a; if (a == 0) { signal t; } } component main = T();", .{ .rejected = .unreachable_signals } },
        .{ "template P() { signal input i; } template T() { signal input a; component c; if (a == 0) { c = P(); } } component main = T();", .{ .rejected = .unreachable_constraints } },
        .{ "template T(n) { signal input a; signal output o; if (n == 1) { o <== a; } else { o <== a * a; } } component main = T(1);", .accepted },
        // A signal assigned a constant is still unknown.
        .{ "template T() { signal k; signal output o; k <== 5; if (k == 5) { o <== 1; } } component main = T();", .{ .rejected = .unreachable_constraints } },
        .{ "template T() { signal input a; signal output o; var v = a; if (v == 0) { o <== 1; } } component main = T();", .{ .rejected = .unreachable_constraints } },
        .{ "template T() { signal input a; signal output o; var v = 0; if (a == 0) { v = 1; } if (v == 1) { o <== 1; } } component main = T();", .{ .rejected = .unreachable_constraints } },
        .{ "template T() { signal input a; signal output o; var v = a; v = 3; if (v == 3) { o <== 1; } } component main = T();", .accepted },
        // Variable arrays stay known to the checks whatever their elements hold.
        .{ "template T() { signal input a; signal output o; var v[2]; v[0] = a; if (v[0] == 0) { o <== 1; } } component main = T();", .accepted },
        .{ "template T() { signal input a; signal t[a]; } component main = T();", .{ .rejected = .unknown_dimension } },
        .{ "template P(n) { signal input i; } template T() { signal input a; component c = P(a); } component main = T();", .{ .rejected = .unknown_template } },
        .{ "template T() { signal input a; signal input x[2]; signal output o; o <== x[a]; } component main = T();", .{ .rejected = .non_quadratic } },
        .{ "template T() { signal input a; signal input x[2]; signal output o[2]; o[a] <== x[0]; } component main = T();", .{ .rejected = .non_quadratic } },
        .{ "template T() { signal input a; signal input x[2]; x[a] === a; } component main = T();", .{ .rejected = .non_quadratic } },
        .{ "template T() { signal input a; signal input x[2]; signal output o; o <-- x[a]; } component main = T();", .accepted },
        .{ "template P() { signal input i; } template T() { signal input a; component c[2]; c[0] = P(); c[1] = P(); c[a].i <-- 1; } component main = T();", .{ .rejected = .unknown_template_assignment } },
        .{ "template P() { signal input i; } template T() { signal input a; component c[2]; c[a] = P(); } component main = T();", .{ .rejected = .unknown_template } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        try expectSingle(case[0], case[1]);
    }
}

test "features outside the core subset fail closed" {
    const cases = [_][]const u8{
        "function f(x) { return x; } template T() { signal output o; o <== f(1); } component main = T();",
        "template T() { var i = 0; while (i < 2) { i = i + 1; } } component main = T();",
        "template T() { signal output o[2]; for (var i = 0; i < 2; i = i + 1) { o[i] <== i; } } component main = T();",
        "template P(v) { signal input i; } template T() { var v[2]; component c = P(v); } component main = T();",
        "template T() { signal input a; signal output o; o <== a.t; } component main = T();",
        "template T() { var a[2] = [1, 2]; } component main = T();",
        "template T() { var a; var b; (a, b) = (1, 2); } component main = T();",
        "template T() { var (a, b) = (1, 2); } component main = T();",
        "template A() { signal input i; signal output o; o <== i; } template T() { signal input x; signal output y; y <== A()(x); } component main = T();",
        "template A() { signal input i; } template T() { signal input x; A()(x); } component main = T();",
        "template A() { signal input i; signal output o; o <== i; } template T() { signal input x; signal output y; y <== parallel A()(x); } component main = T();",
        "template parallel T() { signal output o; o <== 1; } component main = T();",
        "template T() { signal input {binary} a; } component main = T();",
        "template T() { signal output o; _ <== 1; o <== 1; } component main = T();",
        "template T() { signal output o; o <== 1; } component main = T(); ",
    };
    for (cases[0 .. cases.len - 1]) |source| {
        errdefer std.debug.print("case {s}\n", .{source});
        try expectSingle(source, .unsupported);
    }
    try expectSingle(cases[cases.len - 1], .accepted);
    // `x++`, log strings and grouped declarations are core.
    try expectSingle("template T() { signal input a; var i = 0; i++; i--; log(\"i\", i, a); var x, y = 2; } component main = T();", .accepted);
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    try std.testing.expectError(error.InvalidSource, compile(std.testing.allocator, &.{"template T( { }"}, &report));
    try std.testing.expectEqual(lane.Code.syntax, report.code);
}

/// The declaration binding of `spelling`, or the binding of its last use in node order.
fn bindingOf(typed: api.TypedProgram, spelling: []const u8, declaration: bool) !api.Binding {
    var found: ?api.Binding = null;
    for (typed.bindings) |binding| {
        if (!std.mem.eql(u8, typed.program.names[binding.name.index()], spelling)) continue;
        const is_declaration = typed.program.nodes[binding.node.index()].data == .declaration;
        if (is_declaration == declaration) found = binding;
    }
    return found orelse error.TestUnexpectedResult;
}

test "bindings record types and knownness" {
    const source =
        \\template T(n) {
        \\    signal input a;
        \\    signal output o[2];
        \\    var k = 3;
        \\    signal s;
        \\    s <== 5;
        \\    var u = a;
        \\    var w = 0;
        \\    if (a == 0) { w = 1; }
        \\    o[0] <== k * a + n;
        \\    o[1] <-- u + w + s;
        \\}
        \\component main = T(2);
    ;
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var typed = try compile(std.testing.allocator, &.{source}, &report);
    defer typed.deinit();
    const value = typed.value;
    try std.testing.expectEqual(api.Knownness.known, (try bindingOf(value, "k", true)).knownness);
    try std.testing.expectEqual(api.Knownness.known, (try bindingOf(value, "k", false)).knownness);
    try std.testing.expectEqual(api.Knownness.unknown, (try bindingOf(value, "s", true)).knownness);
    try std.testing.expectEqual(api.Knownness.unknown, (try bindingOf(value, "s", false)).knownness);
    try std.testing.expectEqual(api.Knownness.unknown, (try bindingOf(value, "u", true)).knownness);
    try std.testing.expectEqual(api.Knownness.unknown, (try bindingOf(value, "u", false)).knownness);
    try std.testing.expectEqual(api.Knownness.unknown, (try bindingOf(value, "w", false)).knownness);
    try std.testing.expectEqual(api.Knownness.known, (try bindingOf(value, "n", false)).knownness);
    try std.testing.expectEqual(api.Type.field, value.types[(try bindingOf(value, "k", true)).value_type.index()]);
    try std.testing.expectEqual(api.Type.signal, value.types[(try bindingOf(value, "s", true)).value_type.index()]);
    const array = value.types[(try bindingOf(value, "o", true)).value_type.index()].array;
    try std.testing.expectEqual(api.Type.signal, value.types[array.element.index()]);
    try std.testing.expectEqualSlices(?u32, &.{2}, array.dimensions);
    for (value.bindings[1..], value.bindings[0 .. value.bindings.len - 1]) |later, earlier|
        try std.testing.expect(earlier.node.index() <= later.node.index());
    // The parameter binding sits on the template node.
    var parameter = false;
    for (value.bindings) |binding| parameter = parameter or value.program.nodes[binding.node.index()].data == .template;
    try std.testing.expect(parameter);
}

test "component types name their template and parameter-sized arrays stay unresolved" {
    const source =
        \\template P(n) { signal input i[n]; signal output o; o <== i[0]; }
        \\template T() { signal input x; signal output y; component c = P(2); c.i[0] <== x; c.i[1] <== x; y <== c.o; }
        \\component main = T();
    ;
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var typed = try compile(std.testing.allocator, &.{source}, &report);
    defer typed.deinit();
    const component = typed.value.types[(try bindingOf(typed.value, "c", true)).value_type.index()];
    try std.testing.expectEqual(@as(usize, 0), component.component.index());
    const array = typed.value.types[(try bindingOf(typed.value, "i", true)).value_type.index()].array;
    try std.testing.expectEqualSlices(?u32, &.{null}, array.dimensions);
}

test "parsing composes the B07 expression parser" {
    const source: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = "template T() { signal input a; signal output o; o <== a + a * 2; } component main = T();" };
    var tokens = try lexer.tokenize(std.testing.allocator, source);
    defer tokens.deinit();
    var parsed = try lane.parse(std.testing.allocator, &.{source}, &.{tokens.value});
    defer parsed.deinit();
    var sum: usize = 0;
    for (parsed.value.nodes) |node| if (node.data == .binary and node.data.binary.op == .add) {
        sum += 1;
        try std.testing.expectEqual(api.Operator.mul, parsed.value.nodes[node.data.binary.right.index()].data.binary.op);
    };
    try std.testing.expectEqual(@as(usize, 1), sum);
    try std.testing.expectError(error.InvalidSource, lane.parse(std.testing.allocator, &.{source}, &.{}));
}

fn checkWithFailures(allocator: std.mem.Allocator, sources: []const api.Source, tokens: []const []const api.Token) !void {
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var typed = lane.check(allocator, sources, tokens, &report) catch |err| switch (err) {
        error.InvalidSource => return,
        else => return err,
    };
    typed.deinit();
}

test "allocation failures propagate without leaks" {
    for ([_][]const u8{ @embedFile("corpus/components_simple.circom"), @embedFile("corpus/reject_unknown_branch.circom") }) |bytes| {
        const source: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
        var tokens = try lexer.tokenize(std.testing.allocator, source);
        defer tokens.deinit();
        try std.testing.checkAllAllocationFailures(std.testing.allocator, checkWithFailures, .{ &[_]api.Source{source}, &[_][]const api.Token{tokens.value} });
    }
}
