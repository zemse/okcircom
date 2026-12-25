//! B16 functions lane: reference fixtures captured from the pinned Circom v2.2.3 host oracle
//! (`repeatability.json`) through the registered pipeline, plus equivalences, witness code and failure
//! bounds. Accepted cases must reproduce the golden `.r1cs` and `.sym` bytes and give a valid witness plan;
//! rejections must fail for the reference's reason.
const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const circom = @import("circom");
const manifest = @import("manifest");
const semantic = @import("semantic");
const elaborate = @import("elaborate");
const witness_plan = @import("witness_plan");

const testing = std.testing;
const ir = api.witness;

const Expect = enum {
    /// Accepted by the reference: byte-identical artifacts.
    exact,
    /// Rejected by the reference: `InvalidSource` with `code`, the reference stderr naming `diagnostic`.
    rejected,
};

/// `alone`: also compiled with this lane's handlers alone; false when the source needs another lane's.
const Base = struct { name: []const u8, expect: Expect, code: []const u8 = "", diagnostic: []const u8 = "", alone: bool = true };

const bases = [_]Base{
    .{ .name = "fn_known", .expect = .exact },
    .{ .name = "fn_signal", .expect = .exact },
    .{ .name = "fn_witness", .expect = .exact },
    .{ .name = "loop_condition_states", .expect = .exact },
    .{ .name = "loop_constraints", .expect = .exact },
    .{ .name = "loop_shadowing", .expect = .exact },
    .{ .name = "loop_unknown", .expect = .exact },
    .{ .name = "reject_function_arguments", .expect = .rejected, .code = "function_wrong_number_of_arguments", .diagnostic = "error[T2012]" },
    .{ .name = "reject_function_missing_return", .expect = .rejected, .code = "function_return_error", .diagnostic = "error[T2015]" },
    .{ .name = "reject_function_nonquadratic", .expect = .rejected, .code = "non_quadratic", .diagnostic = "Non quadratic constraints are not allowed!" },
    .{ .name = "reject_function_return_dimensions", .expect = .rejected, .code = "expected_dim_diff_got_dim", .diagnostic = "error[T2045]" },
    .{ .name = "reject_function_template_element", .expect = .rejected, .code = "undefined_function", .diagnostic = "error[T2001]" },
    .{ .name = "reject_function_unknown_return", .expect = .rejected, .code = "non_quadratic", .diagnostic = "Non quadratic constraints are not allowed!" },
    .{ .name = "reject_loop_condition_state", .expect = .rejected, .code = "signal_assigned_twice", .diagnostic = "Signal has been already assigned" },
    .{ .name = "reject_loop_double_assignment", .expect = .rejected, .code = "signal_assigned_twice", .diagnostic = "Signal has been already assigned" },
    .{ .name = "reject_loop_signal_declaration", .expect = .rejected, .code = "signal_outside_original_scope", .diagnostic = "error[T2011]" },
    .{ .name = "reject_loop_unknown_constraint", .expect = .rejected, .code = "unreachable_constraints", .diagnostic = "error[T2005]" },
    .{ .name = "uneven_returns", .expect = .exact, .alone = false },
};

const Case = struct {
    id: []const u8,
    base: Base,
    optimization: @FieldType(api.CompileOptions, "optimization"),
    plan: []const u8,
    golden: []const u8,
    source: []const u8,
    captured_source: []const u8,
    stdout: []const u8,
    stderr: []const u8,
    r1cs: []const u8 = "",
    sym: []const u8 = "",
};

fn embed(comptime base: Base, comptime mode: []const u8) Case {
    const id = base.name ++ "_" ++ mode;
    const fixture = "fixtures/" ++ id ++ "/";
    const capture = "captures/" ++ id ++ "/";
    var case: Case = .{
        .id = id,
        .base = base,
        .optimization = if (std.mem.eql(u8, mode, "o0")) .O0 else .O1,
        .plan = @embedFile(fixture ++ "manifest.json"),
        .golden = @embedFile(capture ++ "manifest.json"),
        .source = @embedFile(fixture ++ "sources/main.circom"),
        .captured_source = @embedFile(capture ++ "sources/main.circom"),
        .stdout = @embedFile(capture ++ "capture/stdout"),
        .stderr = @embedFile(capture ++ "capture/stderr"),
    };
    if (base.expect == .exact) {
        case.r1cs = @embedFile(capture ++ "out/main.r1cs");
        case.sym = @embedFile(capture ++ "out/main.sym");
    }
    return case;
}

const cases = cases: {
    @setEvalBranchQuota(100_000);
    var list: [bases.len * 2]Case = undefined;
    for (bases, 0..) |base, index| {
        list[2 * index] = embed(base, "o0");
        list[2 * index + 1] = embed(base, "o1");
    }
    break :cases list;
};

const record_json = @embedFile("repeatability.json");

fn digest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

fn expectFile(record: manifest.File, bytes: []const u8) !void {
    try testing.expectEqualStrings(record.sha256, &digest(bytes));
    try testing.expectEqual(record.byte_length, @as(u64, bytes.len));
}

fn source(bytes: []const u8) api.Source {
    return .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = bytes };
}

/// The registered handlers of this lane alone, so these tests hold whatever the other lanes do.
fn functionsOnly() circom.Features {
    var features: circom.Features = .{};
    features.lowering.set(.functions, lane.lowering);
    features.semantic.set(.functions, lane.analysis);
    features.elaboration.set(.functions, lane.elaboration);
    return features;
}

test "fixtures and goldens match their plans, committed bytes and the repeatability record" {
    const record = try std.json.parseFromSlice(std.json.Value, testing.allocator, record_json, .{});
    defer record.deinit();
    const oracle = record.value.object.get("oracle_binary_sha256").?.string;
    try testing.expect(std.mem.startsWith(u8, oracle, "96b5c221"));
    const summaries = record.value.object.get("cases").?.array.items;
    try testing.expectEqual(cases.len, summaries.len);
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.id});
        const plan_manifest = try manifest.parse(testing.allocator, case.plan);
        defer plan_manifest.deinit();
        try testing.expectEqualStrings(case.id, plan_manifest.value.case_id);
        try testing.expect(plan_manifest.value.capture == null);
        try testing.expectEqualStrings(oracle, plan_manifest.value.oracle.binary_sha256);
        try testing.expectEqual(@as(manifest.Classification, if (case.base.expect == .rejected) .rejected else .accepted), plan_manifest.value.expected);
        try testing.expectEqual(@as(usize, 1), plan_manifest.value.sources.len);
        try expectFile(plan_manifest.value.sources[0].file, case.source);
        try testing.expectEqualStrings(case.source, case.captured_source);

        const golden = try manifest.parse(testing.allocator, case.golden);
        defer golden.deinit();
        const capture = golden.value.capture.?;
        try testing.expectEqual(plan_manifest.value.expected, capture.classification);
        try testing.expectEqual(@as(u32, 0), capture.repetition);
        try expectFile(capture.stdout, case.stdout);
        try expectFile(capture.stderr, case.stderr);
        if (case.base.expect == .rejected) {
            try testing.expectEqual(@as(?i32, 1), capture.exit_code);
            try testing.expectEqual(@as(usize, 0), capture.artifacts.len);
            try testing.expect(std.mem.indexOf(u8, case.stderr, case.base.diagnostic) != null);
        } else {
            try testing.expectEqual(@as(usize, 0), case.stderr.len);
            try testing.expectEqual(@as(usize, 2), capture.artifacts.len);
            try expectFile(capture.artifacts[0].file, case.r1cs);
            try expectFile(capture.artifacts[1].file, case.sym);
        }

        const summary = for (summaries) |item| {
            if (std.mem.eql(u8, item.object.get("case_id").?.string, case.id)) break item.object;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings(@tagName(capture.classification), summary.get("classification").?.string);
        try testing.expectEqual(@as(i64, 1), summary.get("distinct_outcomes").?.integer);
        try testing.expect(summary.get("runs").?.integer >= 3);
        try testing.expectEqualStrings(capture.stdout.sha256, summary.get("stdout_sha256").?.string);
        try testing.expectEqualStrings(capture.stderr.sha256, summary.get("stderr_sha256").?.string);
        if (case.base.expect == .rejected) {
            try testing.expect(summary.get("r1cs_sha256").? == .null and summary.get("sym_sha256").? == .null);
        } else {
            try testing.expectEqualStrings(capture.artifacts[0].file.sha256, summary.get("r1cs_sha256").?.string);
            try testing.expectEqualStrings(capture.artifacts[1].file.sha256, summary.get("sym_sha256").?.string);
        }
    }
}

fn expectBytes(case: Case, kind: []const u8, expected: []const u8, actual: []const u8) !void {
    if (std.mem.eql(u8, expected, actual)) return;
    std.debug.print("{s}: {s} differs ({d} expected bytes, {d} actual)\n", .{ case.id, kind, expected.len, actual.len });
    return error.TestUnexpectedResult;
}

test "reference fixtures: exact artifacts and the reference's rejections" {
    const registered = circom.registered_features;
    const alone = functionsOnly();
    for (cases) |case| {
        for ([_]*const circom.Features{ &registered, &alone }) |features| {
            if (features == &alone and !case.base.alone) continue;
            var report: circom.Report = .{};
            const result = circom.compileSourcesWith(testing.allocator, &.{.{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source }}, .{ .optimization = case.optimization }, null, &report, features);
            switch (case.base.expect) {
                .exact => {
                    var compiled = result catch |err| {
                        std.debug.print("{s}: {t} at {t}/{s}: {s} {s}\n", .{ case.id, err, report.stage, report.code, report.message, report.location() });
                        return err;
                    };
                    defer compiled.deinit();
                    try expectBytes(case, "r1cs", case.r1cs, compiled.value.r1cs);
                    try expectBytes(case, "sym", case.sym, compiled.value.sym);
                },
                .rejected => {
                    if (result) |compiled| {
                        var owned = compiled;
                        owned.deinit();
                        std.debug.print("{s}: accepted\n", .{case.id});
                        return error.TestUnexpectedResult;
                    } else |err| {
                        errdefer std.debug.print("{s}: {t} at {t}/{s}: {s}\n", .{ case.id, err, report.stage, report.code, report.message });
                        try testing.expectEqual(error.InvalidSource, err);
                        try testing.expectEqualStrings(case.base.code, report.code);
                        try testing.expect(report.message.len > 0 and report.location().len > 0);
                    }
                },
            }
        }
    }
}

test "accepted fixtures give valid witness plans" {
    for (cases) |case| {
        if (case.base.expect != .exact or case.optimization != .O0) continue;
        errdefer std.debug.print("case {s}\n", .{case.id});
        var elaborated = try plan(case.source);
        elaborated.deinit();
    }
}

/// A pass-through lowering that keeps a copy of the parsed program, so a test can run the semantic and
/// elaboration stages itself and inspect the witness plan.
const Capture = struct {
    arena: std.heap.ArenaAllocator,
    program: ?api.Program = null,

    fn lower(context: ?*anyopaque, _: std.mem.Allocator, program: api.Program, _: *api.Diagnostic) api.Failure!?api.Owned(api.Program) {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        self.program = try semantic.copyProgram(self.arena.allocator(), program);
        return null;
    }
};

/// Elaborates `bytes` with the registered handlers and validates its witness plan.
fn plan(bytes: []const u8) !api.Owned(api.Elaborated) {
    var capture: Capture = .{ .arena = .init(testing.allocator) };
    defer capture.arena.deinit();
    var features = circom.registered_features;
    features.lowering.set(.buses, .{ .context = &capture, .lowerFn = Capture.lower });
    var compiled = try circom.compileSourcesWith(testing.allocator, &.{source(bytes)}, .{}, null, null, &features);
    compiled.deinit();
    var typed = try semantic.analyzeWith(testing.allocator, capture.program.?, null, &features.semantic);
    defer typed.deinit();
    var elaborated = try elaborate.elaborateWith(testing.allocator, typed.value, null, &features.elaboration);
    errdefer elaborated.deinit();
    var rejection: ir.Rejection = undefined;
    witness_plan.validate(testing.allocator, elaborated.value.witness, &rejection) catch |err| {
        std.debug.print("plan rejected: {any}\n", .{rejection});
        return err;
    };
    return elaborated;
}

fn count(blocks: []const []const ir.Instruction, tag: std.meta.Tag(ir.Instruction)) usize {
    var total: usize = 0;
    for (blocks) |block| for (block) |instruction| {
        total += @intFromBool(instruction == tag);
    };
    return total;
}

fn expectSame(with_lane: []const u8, without: []const u8) !void {
    var expected = try circom.compileSources(testing.allocator, &.{source(without)}, .{}, null, null);
    defer expected.deinit();
    var actual = try circom.compileSources(testing.allocator, &.{source(with_lane)}, .{}, null, null);
    defer actual.deinit();
    try testing.expectEqualSlices(u8, expected.value.r1cs, actual.value.r1cs);
    try testing.expectEqualSlices(u8, expected.value.sym, actual.value.sym);
}

test "lane is registered as implemented" {
    try lane.checkSupport();
    try testing.expect(!lane.bootstrap_stub);
    try testing.expect(lane.analysis.definition != null and lane.analysis.node != null);
    try testing.expect(lane.elaboration.definition != null and lane.elaboration.statement != null and lane.elaboration.expression != null);
    try testing.expect(lane.lowering.lowerFn == null);
}

test "loops and known calls produce the unrolled core circuit" {
    try expectSame(
        "function f(x) { return x * 2; } template T() { signal input a; signal output o[3]; for (var i = 0; i < 3; i++) { o[i] <== a * f(i); } } component main = T();",
        "template T() { signal input a; signal output o[3]; o[0] <== a * 0; o[1] <== a * 2; o[2] <== a * 4; } component main = T();",
    );
    try expectSame(
        "template T() { signal input a; signal output o; var i = 3; var s = 0; while (i > 0) { s += i; i--; } o <== a * s; } component main = T();",
        "template T() { signal input a; signal output o; o <== a * 6; } component main = T();",
    );
    try expectSame(
        "function sq(x) { return x * x; } template T() { signal input a; signal output o; o <== sq(a + 1); } component main = T();",
        "template T() { signal input a; signal output o; o <== (a + 1) * (a + 1); } component main = T();",
    );
}

test "a known call folds to constants and needs no witness function" {
    var elaborated = try plan("function f(n) { var r = 1; for (var i = 0; i < n; i++) r *= 2; return r; } template T() { signal input a; signal output o; o <== a * f(5); } component main = T();");
    defer elaborated.deinit();
    try testing.expectEqual(@as(usize, 0), elaborated.value.witness.functions.len);
    for (elaborated.value.witness.bodies) |body| try testing.expectEqual(@as(usize, 0), count(body.blocks, .call));
}

test "an unknown call reaches a witness function and an unknown loop becomes a witness loop" {
    var elaborated = try plan(
        \\function root(n) { if (n == 0) return 0; var r = 0; while (r * r < n) { r++; } return r; }
        \\template T() { signal input a; signal output o; var i = 0; var s = 1; while (i < a) { s *= 3; i++; } o <-- root(a) + s; o * o === a; }
        \\component main = T();
    );
    defer elaborated.deinit();
    const witness = elaborated.value.witness;
    try testing.expectEqual(@as(usize, 1), witness.functions.len);
    const function = witness.functions[0];
    try testing.expectEqualStrings("root", function.name);
    try testing.expectEqual(@as(u32, 1), function.parameters);
    try testing.expectEqual(@as(u32, 1), function.results);
    try testing.expectEqual(@as(usize, 1), count(function.blocks, .loop));
    try testing.expectEqual(@as(usize, 2), count(function.blocks, .@"return"));
    const main = witness.bodies[witness.instances[witness.main.index()].body.index()];
    try testing.expectEqual(@as(usize, 1), count(main.blocks, .call));
    try testing.expectEqual(@as(usize, 1), count(main.blocks, .loop));
}

test "witness-only recursion reaches one generalized function" {
    var elaborated = try plan(
        \\function steps(x, n) { if (x == 0) return n; return steps(x - 1, n + 1); }
        \\template T() { signal input a; signal output o; o <-- steps(a, 0); o * a === a; }
        \\component main = T();
    );
    defer elaborated.deinit();
    const functions = elaborated.value.witness.functions;
    try testing.expectEqual(@as(usize, 2), functions.len);
    // The generalized specialization calls itself.
    var recursive = false;
    for (functions, 0..) |function, index| for (function.blocks) |block| for (block) |instruction| {
        if (instruction == .call and instruction.call.function.index() == index) recursive = true;
    };
    try testing.expect(recursive);
}

test "witness-only recursion of a function whose returns differ in length passes the destination's cells" {
    // `f` returns two or three values: the generalized specialization takes three parameters after its
    // own two, which its shorter `return` ends with, and its recursive call passes them too. In the second
    // source the recursive call comes before the longer `return`, so the body runs again with that shape.
    const sources = [_][]const u8{
        \\function f(x, n) { if (x == 0) { return [3, 4]; } if (n == 0) { return [1, 2, 5]; } return f(x, n - 1); }
        \\template T() { signal input a; signal output o; var v[3] = f(a, 2); o <-- v[0] + v[a]; }
        \\component main = T();
        ,
        \\function f(x, n) { if (x == 0) { return [3, 4]; } var t[3] = f(x - 1, n); if (n == 0) { return [1, 2, 5]; } return t; }
        \\template T() { signal input a; signal output o; var v[3] = f(a, 1); o <-- v[0] + v[1]; }
        \\component main = T();
    };
    for (sources) |bytes| {
        errdefer std.debug.print("case {s}\n", .{bytes});
        var elaborated = try plan(bytes);
        defer elaborated.deinit();
        var recursive = false;
        for (elaborated.value.witness.functions, 0..) |function, index| for (function.blocks) |block| for (block) |instruction| {
            if (instruction != .call or instruction.call.function.index() != index) continue;
            recursive = true;
            try testing.expectEqual(@as(u32, 5), function.parameters);
            try testing.expectEqual(@as(u32, 3), function.results);
            try testing.expectEqual(@as(usize, 5), instruction.call.arguments.len);
            try testing.expectEqual(@as(usize, 3), instruction.call.results.len);
        };
        try testing.expect(recursive);
    }
}

test "a call of a function whose returns differ in length stores into a row chosen at run time" {
    // The row's cells before the call go to the witness function, and every value it returns is stored
    // into the row its run-time index selects, under one branch per row.
    var elaborated = try plan(
        \\function f(x) { if (x == 0) { return [3, 4]; } return [1, 2, 5]; }
        \\template T() { signal input a; signal output o; var v[2][3]; v[a] = f(a); o <-- v[1][0]; }
        \\component main = T();
    );
    defer elaborated.deinit();
    const functions = elaborated.value.witness.functions;
    try testing.expectEqual(@as(usize, 1), functions.len);
    try testing.expectEqual(@as(u32, 4), functions[0].parameters);
    try testing.expectEqual(@as(u32, 3), functions[0].results);
    try testing.expectEqual(@as(usize, 1), mainCalls(elaborated.value));
}

/// The `call` instructions of the main template's body.
fn mainCalls(elaborated: api.Elaborated) usize {
    const witness = elaborated.witness;
    return count(witness.bodies[witness.instances[witness.main.index()].body.index()].blocks, .call);
}

test "a call reading stale cells runs at run time unless every execution computed one value" {
    // `r = m[i]` leaves `r[1]` stale: known as 6 while the witness holds `m[i][1]`.
    var varying = try plan(
        \\function double(x) { return x * 2; }
        \\template T() { signal input i; signal output o[2]; var m[2][2] = [[1, 2], [3, 4]]; var r[2] = [5, 6];
        \\    for (var k = 0; k < 2; k++) { r = m[i]; o[k] <-- double(r[1]); r[1] = k; } }
        \\component main = T();
    );
    defer varying.deinit();
    try testing.expectEqual(@as(usize, 2), mainCalls(varying.value));
    var same = try plan(
        \\function double(x) { return x * 2; }
        \\template T() { signal input i; signal output o[2]; var m[2][2] = [[1, 2], [3, 4]]; var r[2] = [5, 6];
        \\    for (var k = 0; k < 2; k++) { r = m[i]; o[k] <-- double(r[1]); } }
        \\component main = T();
    );
    defer same.deinit();
    try testing.expectEqual(@as(usize, 0), mainCalls(same.value));
    // Known arguments call nothing at run time.
    var known = try plan(
        \\function double(x) { return x * 2; }
        \\template T() { signal input i; signal output o[2]; for (var k = 0; k < 2; k++) { o[k] <-- double(k + 3); } }
        \\component main = T();
    );
    defer known.deinit();
    try testing.expectEqual(@as(usize, 0), mainCalls(known.value));
}

test "a call whose known value comes from stale cells of its body runs at run time" {
    // One execution computing 6 keeps that constant; an array-valued call always runs.
    var scalar = try plan(
        \\function f(m, i) { var r[2] = [5, 6]; r = m[i]; return r[1]; }
        \\template T() { signal input i; signal output o; var m[2][2] = [[1, 2], [3, 4]]; o <-- f(m, i); }
        \\component main = T();
    );
    defer scalar.deinit();
    try testing.expectEqual(@as(usize, 0), mainCalls(scalar.value));
    var array = try plan(
        \\function f(m, i) { var r[2] = [5, 6]; r = m[i]; var p[2]; p[0] = r[1]; p[1] = r[1] * 2; return p; }
        \\template T() { signal input i; signal output o[2]; var m[2][2] = [[1, 2], [3, 4]]; o <-- f(m, i); }
        \\component main = T();
    );
    defer array.deinit();
    try testing.expectEqual(@as(usize, 1), mainCalls(array.value));
    // Inside a function body every call over stale cells runs.
    var body = try plan(
        \\function double(x) { return x * 2; }
        \\function f(m, i) { var r[2] = [5, 6]; var acc = 0;
        \\    for (var k = 0; k < 2; k++) { r = m[i]; acc = acc * 100 + double(r[1]); } return acc + i; }
        \\template T() { signal input i; signal output o; var m[2][2] = [[1, 2], [3, 4]]; o <-- f(m, i); }
        \\component main = T();
    );
    defer body.deinit();
    try testing.expectEqual(@as(usize, 1), mainCalls(body.value));
    var inner: usize = 0;
    for (body.value.witness.functions) |function| {
        if (std.mem.eql(u8, function.name, "f")) inner += count(function.blocks, .call);
    }
    try testing.expectEqual(@as(usize, 2), inner);
}

/// The `branch` instructions of the witness functions named `name`.
fn functionBranches(elaborated: api.Elaborated, name: []const u8) usize {
    var total: usize = 0;
    for (elaborated.witness.functions) |function| {
        if (std.mem.eql(u8, function.name, name)) total += count(function.blocks, .branch);
    }
    return total;
}

test "a function branching on its own stale cells branches at run time" {
    // `r[1]` is known as 6 at constraint generation; the witness function branches on `m[i][1]`.
    var varying = try plan(
        \\function g(m, i, k) { var r[2] = [5, 6]; r = m[i]; if (r[1] == 6) { return 10 + k; } else { return 20 + k; } }
        \\template T() { signal input i; signal output o[2]; var m[2][2] = [[1, 2], [3, 4]];
        \\    for (var k = 0; k < 2; k++) { o[k] <-- g(m, i, k); } }
        \\component main = T();
    );
    defer varying.deinit();
    try testing.expectEqual(@as(usize, 2), mainCalls(varying.value));
    try testing.expect(functionBranches(varying.value, "g") > 0);
    // One execution computing 10 keeps that constant, as the reference does.
    var once = try plan(
        \\function g(m, i, k) { var r[2] = [5, 6]; r = m[i]; if (r[1] == 6) { return 10 + k; } else { return 20 + k; } }
        \\template T() { signal input i; signal output o; var m[2][2] = [[1, 2], [3, 4]]; o <-- g(m, i, 0); }
        \\component main = T();
    );
    defer once.deinit();
    try testing.expectEqual(@as(usize, 0), mainCalls(once.value));
}

test "a call whose body logs stays in the witness unless an enclosing expression folds" {
    var kept = try plan(
        \\function d(x) { log(x); return x; }
        \\template T() { signal input i; signal output o[2]; o[0] <-- d(3) + i; o[1] <-- d(4); }
        \\component main = T();
    );
    defer kept.deinit();
    try testing.expectEqual(@as(usize, 2), mainCalls(kept.value));
    // `d(5) * 2` is replaced by 10; a call that folds drops the logs of the calls it makes.
    var folded = try plan(
        \\function d(x) { log(x); return x; }
        \\function q(x) { return d(x) + 1; }
        \\template T() { signal input i; signal output o[2]; o[0] <-- d(5) * 2; o[1] <-- q(6) + i; }
        \\component main = T();
    );
    defer folded.deinit();
    try testing.expectEqual(@as(usize, 0), mainCalls(folded.value));
    // In a function run at run time every logging call runs.
    var runtime = try plan(
        \\function d(x) { log(x); return x; }
        \\function r(x) { return x + d(12); }
        \\template T() { signal input i; signal output o; o <-- r(i); }
        \\component main = T();
    );
    defer runtime.deinit();
    try testing.expectEqual(@as(usize, 1), mainCalls(runtime.value));
    var nested: usize = 0;
    for (runtime.value.witness.functions) |function| {
        if (std.mem.eql(u8, function.name, "r")) nested += count(function.blocks, .call);
    }
    try testing.expectEqual(@as(usize, 1), nested);
}

test "nonterminating loops and recursion fail on their bounds" {
    var report: circom.Report = .{};
    const previous = lane.setIterationLimit(1000);
    defer _ = lane.setIterationLimit(previous);
    try testing.expectEqual(lane.max_iterations, previous);
    try testing.expectError(error.CapacityExceeded, circom.compileSources(testing.allocator, &.{source(
        "template T() { signal input a; signal output o; var i = 0; while (1) { i++; } o <== a; } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqual(api.Stage.elaborate, report.stage);
    try testing.expectEqualStrings("capacity", report.code);
    try testing.expectError(error.CapacityExceeded, circom.compileSources(testing.allocator, &.{source(
        "function f(x) { if (x == 0) return 0; return f(x + 1); } template T() { signal input a; signal output o; o <== a * f(1); } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqualStrings("capacity", report.code);
    // Without a base case the reference cannot type the function at all (T2004).
    try testing.expectError(error.InvalidSource, circom.compileSources(testing.allocator, &.{source(
        "function f(x) { return f(x + 1); } template T() { signal input a; signal output o; o <== a * f(1); } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqualStrings("unable_to_type_function", report.code);
}

test "a known loop of unreached code past the iteration bound runs at run time" {
    const previous = lane.setIterationLimit(1000);
    defer _ = lane.setIterationLimit(previous);
    const sources = [_][]const u8{
        \\function f(x) { if (x > 1) { return 1; } var s = 0; for (var i = 0; i < 5000; i++) { s += i; } return s + x; }
        \\template T() { signal input a; signal output o; o <-- f(a); o * a === a; }
        \\component main = T();
        ,
        \\function f(x) { if (x > 1) { return 1; } while (1 == 1) { x = x + 1; } return x; }
        \\template T() { signal input a; signal output o; o <-- f(a); o * a === a; }
        \\component main = T();
        ,
        \\function g(y) { var s = 0; while (s < 5000) { s += y; } return s; }
        \\template T() { signal input a; signal output o; o <-- a > 1 ? g(3) : 2; o * a === a; }
        \\component main = T();
        ,
    };
    for (sources) |bytes| {
        errdefer std.debug.print("case {s}\n", .{bytes});
        var elaborated = try plan(bytes);
        defer elaborated.deinit();
        const functions = elaborated.value.witness.functions;
        try testing.expectEqual(@as(usize, 1), functions.len);
        try testing.expectEqual(@as(usize, 1), count(functions[0].blocks, .loop));
    }
}

test "known loops of unreached code after a run-time loop run at run time too" {
    const previous = lane.setIterationLimit(1000);
    defer _ = lane.setIterationLimit(previous);
    const sources = [_][]const u8{
        \\function f(x) { if (x > 1) { return 1; } var s = 0; for (var i = 0; i < 5000; i++) { s = s + i * x; } for (var i = 0; i < 5000; i++) { s = s + i; } return s; }
        \\template T() { signal input a; signal output o; o <-- f(a); o * a === a; }
        \\component main = T();
        ,
        \\function f(x) { if (x > 1) { return 1; } var s = 0; for (var j = 0; j < 2; j++) { for (var i = 0; i < 5000; i++) { s = s + i * x + j; } } return s; }
        \\template T() { signal input a; signal output o; o <-- f(a); o * a === a; }
        \\component main = T();
        ,
    };
    for (sources) |bytes| {
        errdefer std.debug.print("case {s}\n", .{bytes});
        var elaborated = try plan(bytes);
        defer elaborated.deinit();
        const functions = elaborated.value.witness.functions;
        try testing.expectEqual(@as(usize, 1), functions.len);
        try testing.expectEqual(@as(usize, 2), count(functions[0].blocks, .loop));
    }
}

test "a known loop a return under an unknown condition settles runs its later iterations at run time" {
    // FZ1 and FZ3: the reference stops at the return, the witness runs the loop until its input meets it.
    const previous = lane.setIterationLimit(1000);
    defer _ = lane.setIterationLimit(previous);
    const sources = [_][]const u8{
        \\function h(x) { var i = 0; while (1) { if (i > x) { return i; } i++; } return 0; }
        \\template T() { signal input a; signal output o; o <-- h(a); }
        \\component main = T();
        ,
        \\function h(x) { var i = 0; while (i < 1000000) { if (i > x) { return i; } i++; } return 0; }
        \\template T() { signal input a; signal output o; o <-- h(a); }
        \\component main = T();
        ,
        \\function h(x) { var s = 0; for (var i = 0; i < 1000000; i += 1) { if (i > x) { return s + i; } s += i * 2; } return 0; }
        \\template T() { signal input a; signal output o; o <-- h(a); }
        \\component main = T();
        ,
    };
    for (sources) |bytes| {
        errdefer std.debug.print("case {s}\n", .{bytes});
        var elaborated = try plan(bytes);
        defer elaborated.deinit();
        const functions = elaborated.value.witness.functions;
        try testing.expectEqual(@as(usize, 1), functions.len);
        try testing.expectEqual(@as(usize, 1), count(functions[0].blocks, .loop));
    }
}

test "a known loop of unreached code storing a call whose returns differ in length into rows runs at run time" {
    // 16 iterations unrolled in unreached code; the loop of 20 runs at run time, each row chosen by its
    // run-time index.
    const previous = lane.setIterationLimit(4096);
    defer _ = lane.setIterationLimit(previous);
    var elaborated = try plan(
        \\function h(x) { if (x == 0) { return [3, 4]; } return [1, 2, 5]; }
        \\function f(x) { if (x > 1) { return 1; } var v[20][3]; for (var i = 0; i < 20; i++) { v[i] = h(x + i); } return v[19][0] + x; }
        \\template T() { signal input a; signal output o; o <-- f(a); o * a === a; }
        \\component main = T();
    );
    defer elaborated.deinit();
    var loops: usize = 0;
    for (elaborated.value.witness.functions) |function| loops += count(function.blocks, .loop);
    try testing.expectEqual(@as(usize, 1), loops);
}

test "static rejections report the reference stage" {
    const rejections = [_]struct { []const u8, []const u8 }{
        .{ "function f(x) { signal s; return x; } template T() { signal input a; signal output o; o <== f(a); } component main = T();", "undefined_function" },
        .{ "function f(x) { if (x > 0) { return 1; } } template T() { signal output o; o <== f(1); } component main = T();", "function_return_error" },
        .{ "function f(x) { return x; } function f(y) { return y; } template T() { signal output o; o <== f(1); } component main = T();", "same_symbol_declared_twice" },
        .{ "function T(x) { return x; } template T() { signal output o; o <== 1; } component main = T();", "same_symbol_declared_twice" },
        .{ "template T() { signal input a; signal output o; for (var i = 0; i < a; i++) { o <== a; } } component main = T();", "unreachable_constraints" },
        .{ "template T() { signal input a; signal output o; var i = 0; while (i < 2) { component c; i++; } o <== a; } component main = T();", "signal_outside_original_scope" },
        .{ "template T() { signal input a; signal output o; var v[2]; while (v) { } o <== a; } component main = T();", "must_be_single_arithmetic" },
        .{ "function f(x) { return x; } template T() { signal output o; o <== f(1, 2); } component main = T();", "function_wrong_number_of_arguments" },
        .{ "function f(x) { return x + g(x); } template T() { signal output o; o <== f(1); } component main = T();", "non_existent_symbol" },
    };
    for (rejections) |rejection| {
        const bytes, const code = rejection;
        errdefer std.debug.print("case {s}\n", .{bytes});
        var report: circom.Report = .{};
        const result = circom.compileSources(testing.allocator, &.{source(bytes)}, .{}, null, &report);
        try testing.expectError(error.InvalidSource, result);
        try testing.expectEqualStrings(code, report.code);
    }
}

test "a return in a template is rejected before typing" {
    var report: circom.Report = .{};
    try testing.expectError(error.InvalidSource, circom.compileSources(testing.allocator, &.{source(
        "template T() { signal output o; var i = 0; while (i < 1) { return 1; } o <== 1; } component main = T();",
    )}, .{}, null, &report));
    try testing.expectEqualStrings("template_with_return_statement", report.code);
}

/// Live and peak bytes of `child`, to bound the memory elaboration keeps.
const Peak = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Peak) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *Peak, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(0, len);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Peak = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grow(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grow(memory.len, new_len);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Peak = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
    }
};

fn elaborationPeak(bytes: []const u8) !usize {
    var peak: Peak = .{ .child = testing.allocator };
    var elaborated = try circom.elaborateSourcesWith(peak.allocator(), &.{source(bytes)}, null, &circom.registered_features);
    elaborated.deinit();
    return peak.peak;
}

test "known loops and calls keep no memory per iteration" {
    // The P01 reproducer with `n` inner iterations, which kept about 5 KB each.
    const loop = "var acc = 0; for (var j = 0; j < 2; j++) { var a = j + 5; for (var i = 0; i < n; i++) { a = (a * a + 1) / (a + 3); } acc += a; }";
    const in_template = "template T(n) { signal input in; signal output out; " ++ loop ++ " out <== in * acc; } component main = T(";
    const in_function = "function f(n) { " ++ loop ++ " return acc; } template T(n) { signal input in; signal output out; out <== in * f(n); } component main = T(";
    inline for (.{ in_template, in_function }) |shape| {
        const few = try elaborationPeak(shape ++ "10);");
        const many = try elaborationPeak(shape ++ "1010);");
        errdefer std.debug.print("{s}: {d} bytes at 10, {d} at 1010\n", .{ shape, few, many });
        try testing.expect(many < few + 16 * 1024);
    }
}

fn compilationPeak(bytes: []const u8) !usize {
    var peak: Peak = .{ .child = testing.allocator };
    var compiled = try circom.compileSources(peak.allocator(), &.{source(bytes)}, .{}, null, null);
    compiled.deinit();
    return peak.peak;
}

test "calls with unknown arguments keep no memory per call without the witness plan" {
    // Each kept its frame for a witness function nothing reads: 8 GB for one `mod_inv` of a P-256 signature.
    const shape = "function g(x, k) { var y[8]; for (var i = 0; i < 8; i++) { y[i] = x * i + y[(i + 7) % 8] + k; } return y; } template T(n) { signal input a; signal output o; var s[8]; var t = 0; for (var i = 0; i < n; i++) { s = g(a * a * a, i); t += s[3]; } o <-- t; } component main = T(";
    const few = try compilationPeak(shape ++ "10);");
    const many = try compilationPeak(shape ++ "1010);");
    errdefer std.debug.print("{d} bytes at 10, {d} at 1010\n", .{ few, many });
    try testing.expect(many < few + 64 * 1024);
}

test "a call like an earlier one still runs a body that logs" {
    var report: circom.Report = .{ .verbose = true };
    var compiled = try circom.compileSources(testing.allocator, &.{source(
        \\function f(x) { log(x); return x * x; }
        \\function g(x) { var y = x; for (var i = 0; i < 4; i++) { y = y * x + i; } return y; }
        \\template T() { signal input a; signal output o[3]; signal output p[3]; for (var i = 0; i < 3; i++) { o[i] <-- f(a); p[i] <-- g(a); } }
        \\component main = T();
    )}, .{}, null, &report);
    defer compiled.deinit();
    try testing.expectEqualStrings("Unknown\nUnknown\nUnknown\n", compiled.value.stdout);
}

test "known loops of unreached code declaring arrays keep no memory per earlier iteration" {
    // Each iteration leaves stores to its fresh locals pending; a statement's mark copied all of them, so
    // 1000 iterations took 1 GB.
    const head = "function f(x) { if (x == 0) { return 1; } var s = 0; for (var i = 0; i < ";
    const tail = "; i++) { var t[3]; t = h(i); s += t[2]; } return s; } template M() { signal input a; signal output b; b <-- f(a); } component main = M();";
    const uneven = "function h(x) { if (x % 2 == 0) { return [1, 2]; } return [3, 4, 5]; } " ++ head;
    const plain = "function h(x) { if (x % 2 == 0) { return [1, 2, 6]; } return [3, 4, 5]; } " ++ head;
    inline for (.{ uneven, plain }) |shape| {
        const few = try elaborationPeak(shape ++ "100" ++ tail);
        const many = try elaborationPeak(shape ++ "900" ++ tail);
        errdefer std.debug.print("{s}: {d} bytes at 100, {d} at 900\n", .{ shape, few, many });
        try testing.expect(many < few + 800 * 8 * 1024);
    }
}

test "the emitter puts back the stores of a mark however they changed since" {
    const Map = @FieldType(elaborate.execute.Emitter, "stores");
    const Held = struct { at: usize, stores: Map, blocks: usize, current: usize, last: usize };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var restored: usize = 0;
    for (0..300) |_| {
        var emitter: elaborate.execute.Emitter = .{ .deferring = true };
        _ = try emitter.block(gpa);
        var held: std.ArrayList(Held) = .empty;
        for (0..80) |_| switch (random.uintLessThan(u8, 12)) {
            0...3 => try emitter.emit(gpa, .{ .store_local = .{ .local = @fromBackingInt(random.uintLessThan(u32, 16)), .value = try emitter.register() } }),
            4...5 => try emitter.emit(gpa, .{ .load_local = .{ .result = try emitter.register(), .local = @fromBackingInt(random.uintLessThan(u32, 16)) } }),
            // Emission moving to another block places every pending store.
            6 => emitter.current = (try emitter.block(gpa)).index(),
            7 => emitter.current = random.uintLessThan(usize, emitter.blocks.items.len),
            8...9 => try held.append(gpa, .{
                .at = emitter.markStores(gpa),
                .stores = try emitter.stores.clone(gpa),
                .blocks = emitter.blocks.items.len,
                .current = emitter.current,
                .last = emitter.last,
            }),
            10 => if (held.items.len != 0) {
                // Marks taken after it end first.
                const kept = random.uintLessThan(usize, held.items.len) + 1;
                while (held.items.len > kept) : (_ = held.pop()) emitter.releaseStores();
                const mark = held.items[kept - 1];
                emitter.blocks.shrinkRetainingCapacity(mark.blocks);
                try emitter.discard(mark.blocks);
                emitter.current = mark.current;
                emitter.last = mark.last;
                try emitter.restoreStores(mark.at);
                try testing.expectEqualSlices(ir.Local, mark.stores.keys(), emitter.stores.keys());
                try testing.expectEqualDeep(mark.stores.values(), emitter.stores.values());
                for (emitter.stores.keys(), 0..) |key, index| try testing.expectEqual(index, emitter.stores.getIndex(key).?);
                restored += 1;
            },
            else => if (held.pop()) |_| emitter.releaseStores(),
        };
        while (held.pop()) |_| emitter.releaseStores();
        try testing.expectEqual(@as(usize, 0), emitter.journal.undo.items.len);
    }
    try testing.expect(restored > 100);
}
