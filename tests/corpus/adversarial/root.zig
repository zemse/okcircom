//! B22 grammar inventory: `inventory.json` maps every ordinary-R1CS construct and diagnostic of pinned
//! Circom v2.2.3 to the reference cases covering it, its owning bucket, or an explicit gap; the cases here
//! fill gaps, captured from the host oracle at O0 and O1 (`repeatability.json`). Exact cases must reproduce
//! the golden `.r1cs` and `.sym` bytes, rejections must fail as the reference does, and recorded defects
//! must still differ from the reference the way the inventory says, so the gate stays green while each
//! defect stays visible. A fixed defect fails here until its inventory entry and expectation are updated.
const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const circom = @import("circom");
const manifest = @import("manifest");

const testing = std.testing;

/// What okcircom currently does with a recorded defect's source.
const Ours = enum { accepted, rejected, unsupported, differs };

const Expect = enum {
    /// Accepted by the reference: byte-identical artifacts.
    exact,
    /// Rejected by the reference: `InvalidSource`, the reference stderr naming `diagnostic`.
    rejected,
    /// A recorded defect or contract deviation: okcircom gives `ours` instead of the reference outcome.
    defect,
};

const Base = struct {
    name: []const u8,
    expect: Expect,
    /// Reference stderr fragment for rejected cases.
    diagnostic: []const u8 = "",
    /// For `defect`: what the reference does, `accepted` or `rejected` with `diagnostic`.
    reference: manifest.Classification = .accepted,
    ours: Ours = .accepted,
    /// One library under `lib/`, passed as `-l lib`.
    lib: ?[]const u8 = null,
};

fn reject(name: []const u8, code: []const u8) Base {
    return .{ .name = name, .expect = .rejected, .diagnostic = code };
}

fn exact(name: []const u8) Base {
    return .{ .name = name, .expect = .exact };
}

const bases = [_]Base{
    exact("assert_known"),
    exact("comments"),
    exact("component_array_partial"),
    exact("component_declaration_forms"),
    exact("component_uninitialized"),
    exact("constant_signals"),
    exact("constraint_false_known"),
    exact("custom_templates"),
    exact("deep_parentheses"),
    exact("empty_template"),
    exact("forward_assignments"),
    .{ .name = "include_twice", .expect = .exact, .lib = "square.circom" },
    exact("int_division_signed"),
    exact("known_switch_on_signals"),
    exact("log_component_signals"),
    exact("log_forms"),
    exact("main_outputs_only"),
    exact("main_public_order"),
    exact("output_unassigned"),
    exact("pragma_missing"),
    exact("pragma_older_version"),
    exact("recursive_function"),
    reject("reject_array_access_scalar", "error[T2032]"),
    reject("reject_array_condition", "error[T2044]"),
    reject("reject_array_size_negative", "The size of the array is expected to be a usize"),
    reject("reject_assert_false", "False assert reached"),
    reject("reject_bad_include", "error[P1009]"),
    reject("reject_component_assigned_expression", "error[T2057]"),
    reject("reject_component_input_missing", "error[T3001]"),
    reject("reject_component_twice", "error[T3001]"),
    reject("reject_custom_without_pragma", "error[CG04]"),
    reject("reject_extern_c", "error[BU01]"),
    reject("reject_function_constraint", "error[T2001]"),
    reject("reject_function_inconsistent_types", "error[T2045]"),
    reject("reject_function_signal", "error[T2001]"),
    reject("reject_function_twice", "error[T2008]"),
    reject("reject_illegal_expression", "error[P1012]"),
    reject("reject_index_unknown_var", "Array dimension with unknown size"),
    reject("reject_input_assigned", "error[T3001]"),
    reject("reject_keyword_identifier", "error[P1012]"),
    reject("reject_main_public_output", "error[T2008]"),
    reject("reject_main_public_unknown", "error[T2008]"),
    reject("reject_main_twice", "error[P1008]"),
    reject("reject_main_with_expression", "error[T2063]"),
    reject("reject_missing_semicolon", "error[P1008]"),
    reject("reject_no_main", "error[P1001]"),
    reject("reject_nonexistent_symbol", "error[T2021]"),
    reject("reject_pragma_bad_version", "error[P1010]"),
    reject("reject_pragma_newer_version", "error[P1003]"),
    reject("reject_pragma_twice", "error[P1013]"),
    reject("reject_pragma_unrecognized", "error[P1011]"),
    reject("reject_prefix_increment", "error[P1012]"),
    reject("reject_prefix_wrong_type", "error[T2027]"),
    reject("reject_signal_assigned_component", "error[T2060]"),
    reject("reject_signal_comparison", "Non quadratic constraints are not allowed!"),
    reject("reject_signal_divisor", "Non quadratic constraints are not allowed!"),
    reject("reject_signal_output_read_before", "error[T3001]"),
    reject("reject_signal_ternary_unknown", "Non quadratic constraints are not allowed!"),
    reject("reject_signal_var_assignment", "error[T2054]"),
    reject("reject_subcomponent_output_assigned", "error[T3001]"),
    reject("reject_symbol_twice", "error[T2008]"),
    reject("reject_template_arguments", "error[T2012]"),
    reject("reject_template_as_argument", "error[T2029]"),
    reject("reject_template_return", "error[T2024]"),
    reject("reject_template_twice", "error[T2008]"),
    reject("reject_unclosed_comment", "error[P1005]"),
    reject("reject_undefined_function", "error[T2021]"),
    reject("reject_undefined_template", "error[T2021]"),
    reject("reject_unknown_array_length", "error[T20460]"),
    reject("reject_unknown_template_parameter", "error[T20461]"),
    reject("reject_var_constraint_assignment", "error[T2055]"),
    exact("scoping_shadowing"),
    exact("signal_array_from_var"),
    exact("signal_division_constant"),
    exact("signal_headers"),
    exact("signal_in_known_branch"),
    exact("signal_pow_square"),
    exact("template_params_expressions"),
    exact("underscore_variable"),
    exact("unused_signals"),
    exact("var_declarations"),
    exact("var_uninitialized_read"),
    exact("variable_holds_signal_expression"),
    exact("witness_operators"),
};

const File = struct { path: []const u8, bytes: []const u8 };

const Case = struct {
    id: []const u8,
    base: Base,
    optimization: @FieldType(api.CompileOptions, "optimization"),
    plan: []const u8,
    golden: []const u8,
    /// `sources/main.circom`, then the library if any.
    sources: []const File,
    captured: []const File,
    stdout: []const u8,
    stderr: []const u8,
    r1cs: []const u8 = "",
    sym: []const u8 = "",
};

fn referenceAccepts(base: Base) bool {
    return switch (base.expect) {
        .exact => true,
        .rejected => false,
        .defect => base.reference == .accepted,
    };
}

fn files(comptime root: []const u8, comptime base: Base) []const File {
    const main = File{ .path = "sources/main.circom", .bytes = @embedFile(root ++ "sources/main.circom") };
    if (base.lib) |lib| {
        const path = "lib/" ++ lib;
        return &[_]File{ main, .{ .path = path, .bytes = @embedFile(root ++ path) } };
    }
    return &[_]File{main};
}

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
        .sources = files(fixture, base),
        .captured = files(capture, base),
        .stdout = @embedFile(capture ++ "capture/stdout"),
        .stderr = @embedFile(capture ++ "capture/stderr"),
    };
    if (referenceAccepts(base)) {
        case.r1cs = @embedFile(capture ++ "out/main.r1cs");
        case.sym = @embedFile(capture ++ "out/main.sym");
    }
    return case;
}

const cases = cases: {
    @setEvalBranchQuota(200_000);
    var list: [bases.len * 2]Case = undefined;
    for (bases, 0..) |base, index| {
        list[2 * index] = embed(base, "o0");
        list[2 * index + 1] = embed(base, "o1");
    }
    break :cases list;
};

const record_json = @embedFile("repeatability.json");
const inventory_json = @embedFile("inventory.json");

fn digest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

fn expectFile(record: manifest.File, bytes: []const u8) !void {
    try testing.expectEqualStrings(record.sha256, &digest(bytes));
    try testing.expectEqual(record.byte_length, @as(u64, bytes.len));
}

test "lane is registered as implemented" {
    try testing.expect(!lane.bootstrap_stub);
    try lane.checkSupport();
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
        const plan = try manifest.parse(testing.allocator, case.plan);
        defer plan.deinit();
        try testing.expectEqualStrings(case.id, plan.value.case_id);
        try testing.expect(plan.value.capture == null);
        try testing.expectEqualStrings(oracle, plan.value.oracle.binary_sha256);
        const classification: manifest.Classification = if (referenceAccepts(case.base)) .accepted else .rejected;
        try testing.expectEqual(classification, plan.value.expected);
        try testing.expectEqual(case.sources.len, plan.value.sources.len);
        for (plan.value.sources, case.sources, case.captured) |planned, file, captured| {
            try testing.expectEqualStrings(planned.file.path, file.path);
            try expectFile(planned.file, file.bytes);
            try testing.expectEqualStrings(file.bytes, captured.bytes);
        }

        const golden = try manifest.parse(testing.allocator, case.golden);
        defer golden.deinit();
        const capture = golden.value.capture.?;
        try testing.expectEqual(plan.value.expected, capture.classification);
        try testing.expectEqual(@as(u32, 0), capture.repetition);
        try expectFile(capture.stdout, case.stdout);
        try expectFile(capture.stderr, case.stderr);
        if (classification == .rejected) {
            try testing.expectEqual(@as(?i32, 1), capture.exit_code);
            try testing.expectEqual(@as(usize, 0), capture.artifacts.len);
            try testing.expect(std.mem.indexOf(u8, case.stderr, case.base.diagnostic) != null);
        } else {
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
        if (classification == .rejected) {
            try testing.expect(summary.get("r1cs_sha256").? == .null and summary.get("sym_sha256").? == .null);
        } else {
            try testing.expectEqualStrings(capture.artifacts[0].file.sha256, summary.get("r1cs_sha256").?.string);
            try testing.expectEqualStrings(capture.artifacts[1].file.sha256, summary.get("sym_sha256").?.string);
        }
    }
}

const Outcome = union(enum) {
    accepted: api.Owned(circom.Compiled),
    rejected,
    unsupported,
};

/// Compiles the case from a scratch copy of its fixture tree, so includes resolve as the reference saw them.
fn compile(arena: std.mem.Allocator, case: Case, report: *circom.Report) !Outcome {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (case.sources) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try tmp.dir.createDirPath(testing.io, parent);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
    }
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
    const lib = try std.mem.concat(arena, u8, &.{ root, "lib" });
    const result = circom.compileFiles(testing.allocator, testing.io, .{
        .entry = try std.mem.concat(arena, u8, &.{ root, "sources/main.circom" }),
        .include_dirs = if (case.base.lib != null) &.{lib} else &.{},
        .options = .{ .optimization = case.optimization },
    }, report);
    if (result) |compiled| return .{ .accepted = compiled } else |err| switch (err) {
        error.InvalidSource => return .rejected,
        error.UnsupportedFeature => return .unsupported,
        else => {
            std.debug.print("{s}: {t} at {t}/{s}: {s}\n", .{ case.id, err, report.stage, report.code, report.message });
            return err;
        },
    }
}

fn same(case: Case, compiled: circom.Compiled) bool {
    return std.mem.eql(u8, case.r1cs, compiled.r1cs) and std.mem.eql(u8, case.sym, compiled.sym);
}

test "gap cases: exact artifacts, the reference's rejections and every recorded defect still differing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        var report: circom.Report = .{};
        var outcome = try compile(arena, case, &report);
        defer if (outcome == .accepted) outcome.accepted.deinit();
        const actual: Ours = switch (outcome) {
            .accepted => |compiled| if (referenceAccepts(case.base) and !same(case, compiled.value)) .differs else .accepted,
            .rejected => .rejected,
            .unsupported => .unsupported,
        };
        const expected: Ours = switch (case.base.expect) {
            .exact => .accepted,
            // Custom and extern_c templates are parser rejections reported as unsupported (features-v1).
            .rejected => if (actual == .unsupported) .unsupported else .rejected,
            .defect => case.base.ours,
        };
        if (actual != expected) {
            const hint = if (case.base.expect == .defect) "; a recorded defect changed, update inventory.json" else "";
            std.debug.print("{s}: okcircom gave {t}, expected {t}{s} ({t}/{s}: {s})\n", .{ case.id, actual, expected, hint, report.stage, report.code, report.message });
            return error.TestUnexpectedResult;
        }
        if (outcome == .rejected) try testing.expect(report.message.len > 0);
    }
}

// Inventory schema (`inventory.json`, version 1):
//   owners: bucket -> description; statuses: status -> meaning.
//   features[]: id (unique), area, construct, source (where the reference defines it), owner (an owners key),
//     status (covered | gap | defect | out_of_scope | unreachable), cases (fixture paths without the `_o0`/`_o1`
//     suffix, or `tests/corpus/diagnostics/cases/<name>` read through that corpus's goldens),
//     codes (reference diagnostics some listed case's captured stderr must contain), note.
//   defects[]: id, case (fixture path without suffix), features, reference, okcircom, owner, kind
//     (defect | contract), found_by.
const Feature = struct {
    id: []const u8,
    area: []const u8,
    construct: []const u8,
    source: []const u8,
    owner: []const u8,
    status: []const u8,
    cases: []const []const u8 = &.{},
    codes: []const []const u8 = &.{},
    note: []const u8 = "",
};

const Defect = struct {
    id: []const u8,
    case: []const u8,
    features: []const []const u8,
    reference: []const u8,
    okcircom: []const u8,
    owner: []const u8,
    kind: []const u8,
    found_by: []const u8,
};

const Inventory = struct {
    schema_version: u32,
    reference: std.json.Value,
    owners: std.json.ArrayHashMap([]const u8),
    statuses: std.json.ArrayHashMap([]const u8),
    features: []const Feature,
    defects: []const Defect,
};

/// Test runs inherit the `zig build` working directory, which may be below the build root.
fn readRepo(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    for ([_][]const u8{ "", "../", "../../", "../../../" }) |prefix| {
        const full = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, path });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, full, arena, .limited(1 << 22)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return error.FileNotFound;
}

const diagnostics_cases = "tests/corpus/diagnostics/cases/";

/// A `tests/corpus/diagnostics` case's golden stderr and every variant of it, concatenated (B41c).
fn diagnosticsStderr(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const Captured = struct { name: []const u8, stderr: []const u8, variants: []const []const u8 = &.{} };
    const goldens = try std.json.parseFromSliceLeaky(struct { cases: []const Captured }, arena, try readRepo(arena, "tests/corpus/diagnostics/goldens.json"), .{ .ignore_unknown_fields = true });
    for (goldens.cases) |case| if (std.mem.eql(u8, case.name, name)) {
        return std.mem.concat(arena, u8, &.{ case.stderr, try std.mem.concat(arena, u8, case.variants) });
    };
    std.debug.print("inventory: missing diagnostics case {s}\n", .{name});
    return error.TestUnexpectedResult;
}

/// The captured stderr of a fixture path's O0 and O1 cases, concatenated; fails if either case is missing.
/// A `tests/corpus/diagnostics/cases/<name>` path gives that case's golden stderr.
fn caseStderr(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, path, diagnostics_cases)) return diagnosticsStderr(arena, path[diagnostics_cases.len..]);
    const at = std.mem.indexOf(u8, path, "/fixtures/") orelse return error.TestUnexpectedResult;
    var streams: [2][]const u8 = undefined;
    for ([_][]const u8{ "_o0", "_o1" }, &streams) |mode, *stream| {
        _ = readRepo(arena, try std.fmt.allocPrint(arena, "{s}{s}/manifest.json", .{ path, mode })) catch |err| {
            std.debug.print("inventory: missing fixture {s}{s}\n", .{ path, mode });
            return err;
        };
        stream.* = readRepo(arena, try std.fmt.allocPrint(arena, "{s}/captures/{s}{s}/capture/stderr", .{ path[0..at], path[at + "/fixtures/".len ..], mode })) catch |err| {
            std.debug.print("inventory: missing capture for {s}{s}\n", .{ path, mode });
            return err;
        };
    }
    return std.mem.concat(arena, u8, &streams);
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

test "inventory: schema, owners, every referenced case exists and every claimed code is captured" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(Inventory, arena, inventory_json, .{});
    try testing.expectEqual(@as(u32, 1), parsed.schema_version);
    for ([_][]const u8{ "covered", "gap", "defect", "out_of_scope", "unreachable" }) |status| try testing.expect(parsed.statuses.map.contains(status));

    var ids: std.StringHashMapUnmanaged(void) = .empty;
    for (parsed.features) |feature| {
        errdefer std.debug.print("feature {s}\n", .{feature.id});
        try testing.expect(!(try ids.fetchPut(arena, feature.id, {}) != null));
        try testing.expect(parsed.owners.map.contains(feature.owner));
        try testing.expect(parsed.statuses.map.contains(feature.status));
        try testing.expect(feature.construct.len > 0 and feature.source.len > 0 and feature.area.len > 0);
        const status = feature.status;
        if (std.mem.eql(u8, status, "covered") or std.mem.eql(u8, status, "defect")) try testing.expect(feature.cases.len > 0);
        if (std.mem.eql(u8, status, "gap") or std.mem.eql(u8, status, "out_of_scope") or std.mem.eql(u8, status, "unreachable")) try testing.expect(feature.note.len > 0);
        if (std.mem.eql(u8, status, "gap") or std.mem.eql(u8, status, "unreachable")) try testing.expectEqual(@as(usize, 0), feature.cases.len);
        if (std.mem.eql(u8, status, "defect")) {
            const listed = for (parsed.defects) |defect| {
                if (contains(defect.features, feature.id)) break true;
            } else false;
            try testing.expect(listed);
        }
        var stderr: std.ArrayList(u8) = .empty;
        for (feature.cases) |path| try stderr.appendSlice(arena, try caseStderr(arena, path));
        for (feature.codes) |code| {
            const as_error = try std.fmt.allocPrint(arena, "error[{s}]", .{code});
            const as_warning = try std.fmt.allocPrint(arena, "warning[{s}]", .{code});
            if (std.mem.indexOf(u8, stderr.items, as_error) == null and std.mem.indexOf(u8, stderr.items, as_warning) == null) {
                std.debug.print("inventory: no case of {s} reports {s}\n", .{ feature.id, code });
                return error.TestUnexpectedResult;
            }
        }
    }

    var defect_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (parsed.defects) |defect| {
        errdefer std.debug.print("defect {s}\n", .{defect.id});
        try testing.expect(!(try defect_ids.fetchPut(arena, defect.id, {}) != null));
        try testing.expect(parsed.owners.map.contains(defect.owner));
        try testing.expect(std.mem.eql(u8, defect.kind, "defect") or std.mem.eql(u8, defect.kind, "contract"));
        try testing.expect(defect.reference.len > 0 and defect.okcircom.len > 0 and defect.found_by.len > 0);
        _ = try caseStderr(arena, defect.case);
        for (defect.features) |id| try testing.expect(ids.contains(id));
        const prefix = "tests/corpus/adversarial/fixtures/";
        if (std.mem.startsWith(u8, defect.case, prefix)) {
            const name = defect.case[prefix.len..];
            const base = for (bases) |base| {
                if (std.mem.eql(u8, base.name, name)) break base;
            } else return error.TestUnexpectedResult;
            try testing.expectEqual(Expect.defect, base.expect);
        }
    }

    // Every gap case fills some inventory entry, and every case marked as a defect is recorded as one.
    for (bases) |base| {
        errdefer std.debug.print("case {s}\n", .{base.name});
        const path = try std.fmt.allocPrint(arena, "tests/corpus/adversarial/fixtures/{s}", .{base.name});
        const referenced = for (parsed.features) |feature| {
            if (contains(feature.cases, path)) break true;
        } else false;
        try testing.expect(referenced);
        if (base.expect == .defect) {
            const recorded = for (parsed.defects) |defect| {
                if (std.mem.eql(u8, defect.case, path)) break true;
            } else false;
            try testing.expect(recorded);
        }
    }
}

test "generated programs compile or fail cleanly with every lane at O0 and O1" {
    for (0..48) |seed| {
        const program = try lane.generate.generate(testing.allocator, seed, .{});
        defer testing.allocator.free(program.source);
        for ([_]@FieldType(api.CompileOptions, "optimization"){ .O0, .O1 }) |optimization| {
            var report: circom.Report = .{};
            const source: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = program.source };
            if (circom.compileSources(testing.allocator, &.{source}, .{ .optimization = optimization }, null, &report)) |compiled| {
                var owned = compiled;
                owned.deinit();
            } else |err| switch (err) {
                error.InvalidSource, error.UnsupportedFeature => {},
                else => {
                    std.debug.print("seed {d}: {t} at {t}/{s}: {s}\n{s}", .{ seed, err, report.stage, report.code, report.message, program.source });
                    return err;
                },
            }
        }
    }
}
