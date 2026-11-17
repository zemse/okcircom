//! B42 custom templates corpus: `pragma custom_templates` and `template custom` (parameters, arrays, buses, tags,
//! anonymous and nested custom components, `extern_c`, `parallel`) and every rejection the pinned reference
//! raises for them in one file. Fixtures and goldens under `tests/corpus/custom` were captured from the pinned
//! host oracle (`repeatability.json`). Accepted cases must reproduce the `.r1cs` bytes, custom gates sections
//! included, and the `.sym` bytes, and elaborate to a valid witness plan; rejections must fail at the
//! reference's stage for its reason. Include chains, `--inspect` and hash-ordered reports are in
//! `tests/corpus/diagnostics`.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const manifest = @import("manifest");
const witness_plan = @import("witness_plan");

const testing = std.testing;

const Expect = enum { exact, rejected };

const Base = struct { name: []const u8, expect: Expect, stage: api.Stage = .semantic, code: []const u8 = "", diagnostic: []const u8 = "" };

const bases = [_]Base{
    .{ .name = "custom_anonymous", .expect = .exact },
    .{ .name = "custom_array_parameters", .expect = .exact },
    .{ .name = "custom_basic", .expect = .exact },
    .{ .name = "custom_buses", .expect = .exact },
    .{ .name = "custom_component_array", .expect = .exact },
    .{ .name = "custom_constant_inputs", .expect = .exact },
    .{ .name = "custom_extern_c", .expect = .exact },
    .{ .name = "custom_intermediates", .expect = .exact },
    .{ .name = "custom_main", .expect = .exact },
    .{ .name = "custom_main_inline_array", .expect = .exact },
    .{ .name = "custom_nested", .expect = .exact },
    .{ .name = "custom_parallel", .expect = .exact },
    .{ .name = "custom_parameter_modified", .expect = .exact },
    .{ .name = "custom_pragma_only", .expect = .exact },
    .{ .name = "custom_reuse", .expect = .exact },
    .{ .name = "custom_simplification", .expect = .exact },
    .{ .name = "custom_tags", .expect = .exact },
    .{ .name = "custom_unconstrained_outputs", .expect = .exact },
    .{ .name = "custom_unused", .expect = .exact },
    .{ .name = "custom_witness", .expect = .exact },
    .{ .name = "custom_zero_signals", .expect = .exact },
    .{ .name = "reject_custom_component", .expect = .rejected, .code = "custom_gate_subcomponent", .diagnostic = "error[CG03]" },
    .{ .name = "reject_custom_constraint", .expect = .rejected, .code = "custom_gate_constraint", .diagnostic = "error[CG02]" },
    .{ .name = "reject_custom_knownness_first", .expect = .rejected, .code = "unknown_dimension", .diagnostic = "error[T20460]" },
    .{ .name = "reject_custom_nested_branches", .expect = .rejected, .code = "custom_gate_constraint", .diagnostic = "error[CG03]" },
    .{ .name = "reject_custom_no_pragma", .expect = .rejected, .code = "custom_gates_pragma", .diagnostic = "error[CG04]" },
    .{ .name = "reject_custom_non_quadratic_outside", .expect = .rejected, .stage = .elaborate, .code = "non_quadratic", .diagnostic = "Non quadratic constraints are not allowed!" },
    .{ .name = "reject_custom_pragma_twice", .expect = .rejected, .stage = .parse, .code = "syntax", .diagnostic = "error[P1013]" },
    .{ .name = "reject_custom_underscore", .expect = .rejected, .code = "custom_gate_constraint", .diagnostic = "error[CG02]" },
    .{ .name = "reject_custom_version", .expect = .rejected, .stage = .parse, .code = "syntax", .diagnostic = "error[CG05]" },
    .{ .name = "reject_custom_warnings_then_error", .expect = .rejected, .stage = .elaborate, .code = "missing_inputs", .diagnostic = "warning[CG01]" },
    .{ .name = "reject_extern_c_outside_custom", .expect = .rejected, .code = "extern_c_outside_custom", .diagnostic = "error[BU01]" },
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
    const fixture = "../corpus/custom/fixtures/" ++ id ++ "/";
    const capture = "../corpus/custom/captures/" ++ id ++ "/";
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

const record_json = @embedFile("../corpus/custom/repeatability.json");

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
    return .{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = bytes };
}

test "custom template fixtures and goldens match their plans, committed bytes and the repeatability record" {
    const record = try std.json.parseFromSlice(std.json.Value, testing.allocator, record_json, .{});
    defer record.deinit();
    const oracle = record.value.object.get("oracle_binary_sha256").?.string;
    try testing.expect(std.mem.startsWith(u8, oracle, "96b5c221"));
    const summaries = record.value.object.get("cases").?.array.items;
    try testing.expectEqual(cases.len, summaries.len);
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.id});
        const plan = try manifest.parse(testing.allocator, case.plan);
        defer plan.deinit();
        try testing.expectEqualStrings(case.id, plan.value.case_id);
        try testing.expect(plan.value.capture == null);
        try testing.expectEqualStrings(oracle, plan.value.oracle.binary_sha256);
        try testing.expectEqual(@as(manifest.Classification, if (case.base.expect == .exact) .accepted else .rejected), plan.value.expected);
        try expectFile(plan.value.sources[0].file, case.source);
        try testing.expectEqualStrings(case.source, case.captured_source);

        const golden = try manifest.parse(testing.allocator, case.golden);
        defer golden.deinit();
        const capture = golden.value.capture.?;
        try testing.expectEqual(plan.value.expected, capture.classification);
        try testing.expectEqual(@as(u32, 0), capture.repetition);
        try expectFile(capture.stdout, case.stdout);
        try expectFile(capture.stderr, case.stderr);
        switch (case.base.expect) {
            .exact => {
                try testing.expectEqual(@as(usize, 2), capture.artifacts.len);
                try expectFile(capture.artifacts[0].file, case.r1cs);
                try expectFile(capture.artifacts[1].file, case.sym);
            },
            .rejected => {
                try testing.expectEqual(@as(?i32, 1), capture.exit_code);
                try testing.expectEqual(@as(usize, 0), capture.artifacts.len);
                try testing.expect(std.mem.indexOf(u8, case.stderr, case.base.diagnostic) != null);
            },
        }

        const summary = for (summaries) |item| {
            if (std.mem.eql(u8, item.object.get("case_id").?.string, case.id)) break item.object;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings(@tagName(capture.classification), summary.get("classification").?.string);
        try testing.expectEqual(@as(i64, 1), summary.get("distinct_outcomes").?.integer);
        try testing.expect(summary.get("runs").?.integer >= 3);
        try testing.expectEqualStrings(capture.stdout.sha256, summary.get("stdout_sha256").?.string);
        try testing.expectEqualStrings(capture.stderr.sha256, summary.get("stderr_sha256").?.string);
        if (case.base.expect == .exact) {
            try testing.expectEqualStrings(capture.artifacts[0].file.sha256, summary.get("r1cs_sha256").?.string);
            try testing.expectEqualStrings(capture.artifacts[1].file.sha256, summary.get("sym_sha256").?.string);
        } else {
            try testing.expect(summary.get("r1cs_sha256").? == .null and summary.get("sym_sha256").? == .null);
        }
    }
}

fn expectBytes(case: Case, kind: []const u8, expected: []const u8, actual: []const u8) !void {
    if (std.mem.eql(u8, expected, actual)) return;
    std.debug.print("{s}: {s} differs ({d} expected bytes, {d} actual)\n", .{ case.id, kind, expected.len, actual.len });
    return error.TestUnexpectedResult;
}

test "custom template cases: exact artifacts, valid witness plans and the reference's rejections" {
    for (cases) |case| {
        var report: circom.Report = .{};
        const result = circom.compileSources(testing.allocator, &.{source(case.source)}, .{ .optimization = case.optimization }, null, &report);
        switch (case.base.expect) {
            .exact => {
                var compiled = result catch |err| {
                    std.debug.print("{s}: {t} at {t}/{s}: {s} {s}\n", .{ case.id, err, report.stage, report.code, report.message, report.location() });
                    return err;
                };
                defer compiled.deinit();
                try expectBytes(case, "r1cs", case.r1cs, compiled.value.r1cs);
                try expectBytes(case, "sym", case.sym, compiled.value.sym);
                if (case.optimization == .O1) continue;
                var elaborated = try circom.elaborateSourcesWith(testing.allocator, &.{source(case.source)}, null, &circom.registered_features);
                defer elaborated.deinit();
                var rejection: api.witness.Rejection = undefined;
                witness_plan.validate(testing.allocator, elaborated.value.witness, &rejection) catch |err| {
                    std.debug.print("{s}: witness plan rejected: {any}\n", .{ case.id, rejection });
                    return err;
                };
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
                    try testing.expectEqual(case.base.stage, report.stage);
                    try testing.expectEqualStrings(case.base.code, report.code);
                }
            },
        }
    }
}

test "a library caller without resolved includes still names the file without the pragma" {
    // `includes` is null: the include is matched by its path relative to the includer.
    const sources = [_]api.Source{
        .{ .id = @fromBackingInt(0), .path = "dir/main.circom", .bytes = "pragma circom 2.2.3;\ninclude \"lib.circom\";\ncomponent main = G();\n" },
        .{ .id = @fromBackingInt(1), .path = "dir/lib.circom", .bytes = "pragma circom 2.2.3;\npragma custom_templates;\ntemplate custom G() { signal input a; }\n" },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var report: circom.Report = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.InvalidSource, circom.compileSources(testing.allocator, &sources, .{}, null, &report));
    try testing.expectEqualStrings("custom_gates_pragma", report.code);
    try testing.expect(std.mem.indexOf(u8, report.console, "Missing custom templates pragma in file dir/main.circom because of the following chain of includes lib.circom -> main.circom") != null);
}
