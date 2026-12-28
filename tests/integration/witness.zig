//! B27 (M5): `okcircom --wtns` end to end, and cross-satisfaction. Every B25/B26b witness golden
//! (`tests/witness/io/golden`) and a sample of the B26a circomlib goldens runs through the built executable with
//! `--r1cs --sym --wtns`: the `.wtns` must be the reference's bytes, a rejection or fault must exit non-zero with
//! the reference's error line and publish nothing, `log` output must be the reference's stdout, and `.r1cs` and
//! `.sym` must be the bytes `compileSources` produces without a witness.
//!
//! Cross-satisfaction: okcircom's `.r1cs` must have the reference compiler's digest (captured for the goldens in
//! `witness_reference.json`, taken from the B24 capture manifests for circomlib), so the rows decoded here are both
//! compilers' constraint system; every row must hold over both okcircom's and the reference's decoded witness.
//! Underconstraint: each witness wire that is not a main input is moved by one alone and the rows are checked
//! again. A wire no row notices is free, which `free_wires` records per case with whether a `<--` store sets it,
//! so the gate documents underconstraint rather than hiding it. One-wire tampering is a lower bound: it misses
//! freedom that needs several wires to move together.
const std = @import("std");
const api = @import("api");
const core = @import("circom");
const field = @import("field");
const witness_io = @import("witness_io");
const build_options = @import("build_options");
const parallel = @import("parallel");

const testing = std.testing;
const Io = std.Io;
const Dir = Io.Dir;

const golden_root = "tests/witness/io/golden";
const circomlib_root = "tests/corpus/real/circomlib";
const p: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

/// B24 circomlib wrappers run through the CLI with every committed input set, at O0, O1 and (B38, the
/// `<fixture>_o1.o2-<set>` goldens) O2.
const circomlib_sample = [_][]const u8{
    "aliascheck",
    "babyjub_add",
    "binsum",
    "bitify_num2bits",
    "comparators_iszero",
    "comparators_lessthan",
    "mimc",
    "mux2",
    "poseidon_3",
    "sign",
    "smtverifier_4",
    "switcher",
};

/// Accepted goldens whose okcircom outcome is known to differ (as in tests/witness/io/golden.zig): the
/// reference reads past `x[4]` without a bounds check, okcircom faults. The arrays lane lowers the run-time
/// read to a compare chain whose range check is an `assert`, so the fault is `assert_failed`.
const divergent = [_]struct { name: []const u8, fault: []const u8 }{
    .{ .name = "runtime_unknown_index_range_o1", .fault = "assert_failed" },
};

/// Witness wires no row notices when moved alone, per accepted case and input set: `name<--` when a `<--`
/// store may set the wire's signal, `name<==` otherwise (an output O1 merged with a signal a child sets by
/// `<--`), `x[i..j]` for a run. Cases not listed have none.
const free_wires = [_]struct { case: []const u8, free: []const u8 }{
    // B42 custom templates: no row constrains a custom component's signals against each other, so its inputs
    // (main's input substituted by them under O1) and its outputs no ordinary row reads are free.
    .{ .case = "custom_array_parameters_o1", .free = "main.g1.a<==" },
    .{ .case = "custom_basic_o1", .free = "main.g.a<== main.g.b<== main.h.c<--" },
    .{ .case = "custom_buses_o1", .free = "main.w.p.x<== main.w.p.y<== main.w.s<==" },
    .{ .case = "custom_main_o1", .free = "main.o<--" },
    .{ .case = "custom_nested_o1", .free = "main.first.z.a<==" },
    .{ .case = "custom_parameter_modified_o1", .free = "main.g.a<==" },
    .{ .case = "custom_simplification_o1", .free = "main.g.a<==" },
    .{ .case = "custom_witness_o1", .free = "main.g.in<==" },
    // B19/B26b/B26c/B26e/B26f fixtures that test computed values: outputs set by `<--` with no or partial constraints,
    // underconstrained by construction. `mixed_mux_witness` also has the IsZero hint below.
    // `bus_inline_arrays`: `witness <-- [b, a]` checks one field; `r.y <== w` merges main's input `w` under O1.
    .{ .case = "bus_inline_arrays_o1", .free = "main.r.y<== main.witness[0].q.z[0..1]<-- main.witness[1].x<-- main.witness[1].q.z[0..1]<--" },
    .{ .case = "folded_call_logs_o0", .free = "main.o[0..19]<--" },
    .{ .case = "folded_call_logs_o1", .free = "main.o[0..19]<--" },
    .{ .case = "mixed_array_forms_o1", .free = "main.first[0..1]<-- main.row[0..2]<-- main.rotated[0..2]<-- main.placed[0..2]<--" },
    .{ .case = "mixed_mux_witness_o1", .free = "main.tri<-- main.QuinSelector_86_1814.eqs[2].IsZero_18_449.inv<--" },
    .{ .case = "runtime_arrays_function_o0", .free = "main.s[0..2]<-- main.p[0..2]<-- main.q<--" },
    .{ .case = "runtime_arrays_function_o1", .free = "main.s[0..2]<-- main.p[0..2]<-- main.q<--" },
    .{ .case = "runtime_bus_runtime_o1", .free = "main.res[0].a<== main.res[2].b<==" },
    .{ .case = "runtime_compound_o0", .free = "main.o[0..5]<--" },
    .{ .case = "runtime_compound_o1", .free = "main.o[0..5]<--" },
    .{ .case = "runtime_div_field_nonzero_o1", .free = "main.q[0..4]<--" },
    .{ .case = "runtime_div_field_zero_o0", .free = "main.q[0..4]<--" },
    .{ .case = "runtime_div_field_zero_o1", .free = "main.q[0..4]<--" },
    .{ .case = "runtime_log_edge_o1", .free = "main.r<== main.c<--" },
    .{ .case = "runtime_log_o0", .free = "main.z<--" },
    .{ .case = "runtime_log_o1", .free = "main.z<--" },
    .{ .case = "runtime_loops_empty_o1", .free = "main.a<-- main.b<-- main.c<-- main.d<-- main.e[0..3]<--" },
    .{ .case = "runtime_loops_o0", .free = "main.a<-- main.b<-- main.c<-- main.d<-- main.e[0..3]<--" },
    .{ .case = "runtime_loops_o1", .free = "main.a<-- main.b<-- main.c<-- main.d<-- main.e[0..3]<--" },
    .{ .case = "runtime_mod_function_o1", .free = "main.r<-- main.q<--" },
    .{ .case = "runtime_mutual_recursion_o0", .free = "main.e<-- main.a<-- main.d[0..2]<--" },
    .{ .case = "runtime_mutual_recursion_o1", .free = "main.e<-- main.a<-- main.d[0..2]<--" },
    .{ .case = "runtime_operators_half_o1", .free = "main.o[0..27]<--" },
    .{ .case = "runtime_operators_large_o1", .free = "main.o[0..27]<--" },
    .{ .case = "runtime_operators_negative_o0", .free = "main.o[0..27]<--" },
    .{ .case = "runtime_operators_negative_o1", .free = "main.o[0..27]<--" },
    .{ .case = "runtime_operators_negative_shift_o1", .free = "main.o[0..27]<--" },
    .{ .case = "runtime_operators_small_o1", .free = "main.o[0..27]<--" },
    // B26e signal policy: no rows, only `<--` stores, some never run; `o[0].x` is never stored at all.
    .{ .case = "runtime_policy_bus_loop_reassign_o1", .free = "main.o[0].x<== main.o[0].y[0..1]<-- main.o[1].x<-- main.o[1].y[0..1]<--" },
    .{ .case = "runtime_policy_bus_read_unassigned_o1", .free = "main.o<--" },
    .{ .case = "runtime_policy_bus_reassign_o0", .free = "main.o[0].x<-- main.o[0].y[0..1]<-- main.o[1].x<-- main.o[1].y[0..1]<--" },
    .{ .case = "runtime_policy_bus_reassign_o1", .free = "main.o[0].x<-- main.o[0].y[0..1]<-- main.o[1].x<-- main.o[1].y[0..1]<--" },
    .{ .case = "runtime_policy_child_never_runs_o0", .free = "main.o<-- main.p<-- main.c.o<-- main.c.a<-- main.c.b<-- main.c.d.o<-- main.c.d.a<--" },
    .{ .case = "runtime_policy_child_never_runs_o1", .free = "main.o<-- main.p<--" },
    .{ .case = "runtime_policy_unassigned_branch_o1", .free = "main.o<--" },
    .{ .case = "runtime_policy_unassigned_row_o0", .free = "main.r[0][0..1]<-- main.r[1][0..1]<--" },
    .{ .case = "runtime_policy_unassigned_row_o1", .free = "main.r[0][0..1]<-- main.r[1][0..1]<--" },
    .{ .case = "runtime_recursion_o0", .free = "main.f<-- main.g<-- main.h<--" },
    .{ .case = "runtime_recursion_o1", .free = "main.f<-- main.g<-- main.h<--" },
    .{ .case = "runtime_return_in_loop_o0", .free = "main.a<-- main.b<-- main.c<-- main.d<--" },
    .{ .case = "runtime_return_in_loop_o1", .free = "main.a<-- main.b<-- main.c<-- main.d<--" },
    .{ .case = "runtime_return_in_loop_small_o1", .free = "main.a<-- main.b<-- main.c<-- main.d<--" },
    .{ .case = "runtime_tags_o1", .free = "main.y<==" },
    .{ .case = "runtime_template_if_else_o1", .free = "main.y<-- main.z<-- main.w<--" },
    .{ .case = "runtime_template_if_o0", .free = "main.y<-- main.z<-- main.w<--" },
    .{ .case = "runtime_template_if_o1", .free = "main.y<-- main.z<-- main.w<--" },
    .{ .case = "runtime_unknown_index_o0", .free = "main.a<-- main.b<-- main.c<--" },
    .{ .case = "runtime_unknown_index_o1", .free = "main.a<-- main.b<-- main.c<--" },
    .{ .case = "stale_call_args_o0", .free = "main.a[0..1]<-- main.b[0..1]<-- main.c[0..1]<-- main.d[0..1]<-- main.e[0..1]<-- main.g[0..1]<--" },
    .{ .case = "stale_call_args_o1", .free = "main.a[0..1]<-- main.b[0..1]<-- main.c[0..1]<-- main.d[0..1]<-- main.e[0..1]<-- main.g[0..1]<--" },
    .{ .case = "stale_call_bodies_o0", .free = "main.a<-- main.b<-- main.c<-- main.d[0..1]<-- main.e[0..1]<-- main.f[0..1]<-- main.g[0..1]<--" },
    .{ .case = "stale_call_bodies_o1", .free = "main.a<-- main.b<-- main.c<-- main.d[0..1]<-- main.e[0..1]<-- main.f[0..1]<-- main.g[0..1]<--" },
    .{ .case = "stale_call_branches_o0", .free = "main.a[0..1]<-- main.b<-- main.c[0..1]<-- main.d[0..1]<-- main.e[0..1]<-- main.f[0..1]<-- main.g[0..1]<--" },
    .{ .case = "stale_call_branches_o1", .free = "main.a[0..1]<-- main.b<-- main.c[0..1]<-- main.d[0..1]<-- main.e[0..1]<-- main.f[0..1]<-- main.g[0..1]<--" },
    .{ .case = "stale_call_shapes_o0", .free = "main.a[0..3]<-- main.b[0][0..1]<-- main.b[1][0..1]<-- main.c[0..1]<-- main.d[0..1]<-- main.e[0..1]<-- main.g[0..1]<-- main.h[0..1]<--" },
    .{ .case = "stale_call_shapes_o1", .free = "main.a[0..3]<-- main.b[0][0..1]<-- main.b[1][0..1]<-- main.c[0..1]<-- main.d[0..1]<-- main.e[0..1]<-- main.g[0..1]<-- main.h[0..1]<--" },
    .{ .case = "stale_loop_reads_o0", .free = "main.o[0..3]<--" },
    .{ .case = "stale_loop_reads_o1", .free = "main.o[0..3]<--" },
    .{ .case = "unknown_bus_access_o0", .free = "main.o[0].x<-- main.o[0].y[0..1]<-- main.o[1].x<-- main.o[1].y[0..1]<-- main.w.p[0].x<-- main.w.p[0].y[0..1]<-- main.w.p[1].x<-- main.w.p[1].y[0..1]<-- main.r[0..4]<--" },
    .{ .case = "unknown_bus_access_o1", .free = "main.o[0].x<-- main.o[0].y[0..1]<-- main.o[1].x<-- main.o[1].y[0..1]<-- main.w.p[0].x<-- main.w.p[0].y[0..1]<-- main.w.p[1].x<-- main.w.p[1].y[0..1]<-- main.r[0..4]<--" },
    .{ .case = "unknown_partial_rows_o0", .free = "main.o[0..13]<--" },
    .{ .case = "unknown_partial_rows_o1", .free = "main.o[0..13]<--" },
    .{ .case = "unknown_partial_signals_o0", .free = "main.o[0][0..1]<-- main.o[1][0..1]<-- main.p[0..1]<-- main.q[0..3]<-- main.r[0][0..1]<--" },
    .{ .case = "unknown_partial_signals_o1", .free = "main.o[0][0..1]<-- main.o[1][0..1]<-- main.p[0..1]<-- main.q[0..3]<-- main.r[0][0..1]<--" },
    .{ .case = "unknown_switch_arrays_o0", .free = "main.o[0..1]<-- main.p[0][0..1]<-- main.p[1][0..1]<-- main.q[0..7]<--" },
    .{ .case = "unknown_switch_arrays_o1", .free = "main.o[0..1]<-- main.p[0][0..1]<-- main.p[1][0..1]<-- main.q[0..7]<--" },
    // circomlib IsZero: `inv <-- in != 0 ? 1 / in : 0` is free when `in` is zero (`in * inv` is zero for any
    // `inv`), a hint that cannot change any output; SMTVerifier inherits it through its IsZero levels.
    .{ .case = "comparators_iszero_o0.zero", .free = "main.inv<--" },
    .{ .case = "comparators_iszero_o1.zero", .free = "main.inv<--" },
    .{ .case = "smtverifier_4_o0.disabled", .free = "main.smtLevIns.isZero[0..3].inv<--" },
    .{ .case = "smtverifier_4_o0.exclusion_empty", .free = "main.checkRoot.isz.inv<-- main.smtLevIns.isZero[0..3].inv<--" },
    .{ .case = "smtverifier_4_o0.inclusion", .free = "main.checkRoot.isz.inv<-- main.smtLevIns.isZero[1..3].inv<--" },
    .{ .case = "smtverifier_4_o1.disabled", .free = "main.smtLevIns.isZero[0..3].inv<--" },
    .{ .case = "smtverifier_4_o1.exclusion_empty", .free = "main.checkRoot.isz.inv<-- main.smtLevIns.isZero[0..3].inv<--" },
    .{ .case = "smtverifier_4_o1.inclusion", .free = "main.checkRoot.isz.inv<-- main.smtLevIns.isZero[1..3].inv<--" },
    // B38: the same under `--O2`, plus wires the reference's O2 rows leave free for these inputs (its `.r1cs`,
    // which okcircom reproduces byte for byte, keeps no row that notices them alone).
    .{ .case = "binsum_o1.o2-all_ones", .free = "main.out[1]<-- main.out[8]<--" },
    .{ .case = "binsum_o1.o2-derived", .free = "main.out[0]<-- main.out[2..3]<-- main.out[5..6]<-- main.out[8..9]<--" },
    .{ .case = "switcher_o1.o2-straight", .free = "main.outR<==" },
    .{ .case = "switcher_o1.o2-swapped", .free = "main.outL<==" },
    .{ .case = "comparators_iszero_o1.o2-zero", .free = "main.inv<--" },
    .{ .case = "smtverifier_4_o1.o2-disabled", .free = "main.smtLevIns.isZero[0..3].inv<--" },
    .{ .case = "smtverifier_4_o1.o2-exclusion_empty", .free = "main.checkRoot.isz.inv<-- main.smtLevIns.isZero[0..3].inv<--" },
    .{ .case = "smtverifier_4_o1.o2-inclusion", .free = "main.checkRoot.isz.inv<-- main.smtLevIns.isZero[1..3].inv<--" },
};

/// The repository root: the nearest ancestor of the working directory holding `build.zig` and the goldens.
fn repositoryRoot(arena: std.mem.Allocator) !Dir {
    var path: []const u8 = try Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    while (true) {
        const probe = try std.fs.path.join(arena, &.{ path, golden_root });
        const build = try std.fs.path.join(arena, &.{ path, "build.zig" });
        if (Dir.cwd().access(testing.io, probe, .{})) |_| {
            if (Dir.cwd().access(testing.io, build, .{})) |_| return Dir.cwd().openDir(testing.io, path, .{}) else |_| {}
        } else |_| {}
        path = std.fs.path.dirname(path) orelse return error.FileNotFound;
    }
}

fn children(arena: std.mem.Allocator, dir: Dir, sub_path: []const u8, kind: Io.File.Kind) ![]const []const u8 {
    var opened = try dir.openDir(testing.io, sub_path, .{ .iterate = true });
    defer opened.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = opened.iterate();
    while (try iterator.next(testing.io)) |entry| {
        if (entry.kind == kind) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return names.items;
}

/// The CLI's stdout after its `template instances` line, which must come first.
fn afterInstances(stdout: []const u8) ![]const u8 {
    try testing.expect(std.mem.startsWith(u8, stdout, "\x1b[32mtemplate instances\x1b[0m: "));
    return stdout[(std.mem.indexOfScalar(u8, stdout, '\n') orelse return error.TestUnexpectedResult) + 1 ..];
}

/// `Written successfully:` lines for `paths`, then `Everything went okay`, as the CLI ends a successful run.
fn writtenLines(arena: std.mem.Allocator, paths: []const []const u8) ![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    for (paths) |path| try core.driver.console.written(&text.writer, path);
    try core.driver.console.okay(&text.writer);
    return text.written();
}

fn read(arena: std.mem.Allocator, dir: Dir, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(testing.io, path, arena, .limited(1 << 28));
}

fn readOptional(arena: std.mem.Allocator, dir: Dir, path: []const u8) !?[]const u8 {
    return dir.readFileAlloc(testing.io, path, arena, .limited(1 << 28)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

const Outcome = struct {
    case_id: []const u8,
    mode: []const u8,
    repetitions: u32,
    exit_code: u8,
    @"error": ?[]const u8,
    wasm_sha256: []const u8,
    wtns_sha256: ?[]const u8,
    wtns_bytes: u64,
};

const ReferenceR1cs = struct { case_id: []const u8, r1cs_sha256: []const u8, r1cs_bytes: u64 };
const References = struct { provenance: []const u8, cases: []const ReferenceR1cs };

/// One CLI witness run: what to stage and what the reference produced.
const Case = struct {
    name: []const u8,
    optimization: @FieldType(api.CompileOptions, "optimization"),
    /// Source files relative to the staged directory, `sources/main.circom` first.
    sources: []const struct { path: []const u8, bytes: []const u8 },
    include: ?[]const u8 = null,
    input: []const u8,
    outcome: Outcome,
    /// The reference `.wtns` when committed; otherwise only `outcome` has its digest.
    wtns: ?[]const u8,
    stdout: []const u8,
    /// The reference compiler's `.r1cs` digest and length.
    r1cs_sha256: ?[]const u8,
    r1cs_bytes: u64 = 0,
};

fn goldenCase(arena: std.mem.Allocator, root: Dir, references: []const ReferenceR1cs, name: []const u8) !Case {
    const dir = try std.fs.path.join(arena, &.{ golden_root, name });
    const outcome = try std.json.parseFromSliceLeaky(Outcome, arena, try read(arena, root, try std.fs.path.join(arena, &.{ dir, "outcome.json" })), .{});
    var sources: std.ArrayList(@typeInfo(@FieldType(Case, "sources")).pointer.child) = .empty;
    const source_dir = try std.fs.path.join(arena, &.{ dir, "sources" });
    try sources.append(arena, .{ .path = "sources/main.circom", .bytes = try read(arena, root, try std.fs.path.join(arena, &.{ source_dir, "main.circom" })) });
    for (try children(arena, root, source_dir, .file)) |file| {
        if (std.mem.eql(u8, file, "main.circom")) continue;
        try sources.append(arena, .{ .path = try std.fs.path.join(arena, &.{ "sources", file }), .bytes = try read(arena, root, try std.fs.path.join(arena, &.{ source_dir, file })) });
    }
    var case: Case = .{
        .name = name,
        .optimization = modeOf(outcome.mode),
        .sources = sources.items,
        .input = try read(arena, root, try std.fs.path.join(arena, &.{ dir, "input.json" })),
        .outcome = outcome,
        .wtns = try readOptional(arena, root, try std.fs.path.join(arena, &.{ dir, "witness.wtns" })),
        .stdout = try readOptional(arena, root, try std.fs.path.join(arena, &.{ dir, "stdout.txt" })) orelse "",
        .r1cs_sha256 = null,
    };
    for (references) |reference| if (std.mem.eql(u8, reference.case_id, name)) {
        case.r1cs_sha256 = reference.r1cs_sha256;
        case.r1cs_bytes = reference.r1cs_bytes;
    };
    return case;
}

fn modeOf(mode: []const u8) @FieldType(api.CompileOptions, "optimization") {
    return if (std.mem.eql(u8, mode, "O0")) .O0 else if (std.mem.eql(u8, mode, "O2")) .O2 else .O1;
}

/// The `.r1cs` digest and length `tests/corpus/real/o2.json` records for `id`.
fn o2R1cs(arena: std.mem.Allocator, root: Dir, id: []const u8) !struct { []const u8, u64 } {
    const Goldens = struct { cases: []const struct { id: []const u8, outputs: []const struct { path: []const u8, sha256: []const u8, byte_length: u64 } } };
    const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, try read(arena, root, "tests/corpus/real/o2.json"), .{ .ignore_unknown_fields = true });
    for (goldens.cases) |case| {
        if (!std.mem.eql(u8, case.id, id)) continue;
        for (case.outputs) |output| if (std.mem.endsWith(u8, output.path, ".r1cs")) return .{ output.sha256, output.byte_length };
    }
    return error.InvalidManifest;
}

/// The committed witness sets of one circomlib fixture, compiled against the clone at `library`; with `o2`, its
/// `.o2-` sets, compiled under `--O2`.
fn circomlibCases(arena: std.mem.Allocator, root: Dir, library: []const u8, fixture: []const u8, o2: bool) ![]const Case {
    const capture = try std.fmt.allocPrint(arena, "{s}/captures/{s}/manifest.json", .{ circomlib_root, fixture });
    const Artifact = struct { kind: []const u8, file: struct { path: []const u8, sha256: []const u8, byte_length: u64 } };
    const Capture = struct { capture: struct { artifacts: []const Artifact } };
    const parsed = try std.json.parseFromSliceLeaky(Capture, arena, try read(arena, root, capture), .{ .ignore_unknown_fields = true });
    var r1cs: ?Artifact = null;
    for (parsed.capture.artifacts) |artifact| {
        if (std.mem.eql(u8, artifact.kind, "r1cs")) r1cs = artifact;
    }
    const wrapper = try read(arena, root, try std.fmt.allocPrint(arena, "{s}/fixtures/{s}/sources/main.circom", .{ circomlib_root, fixture }));
    const sources = try arena.dupe(@typeInfo(@FieldType(Case, "sources")).pointer.child, &.{.{ .path = "sources/main.circom", .bytes = wrapper }});
    var cases: std.ArrayList(Case) = .empty;
    const witness = try std.fmt.allocPrint(arena, "{s}/witness", .{circomlib_root});
    for (try children(arena, root, witness, .directory)) |name| {
        if (!std.mem.startsWith(u8, name, fixture) or name.len <= fixture.len or name[fixture.len] != '.') continue;
        if (std.mem.startsWith(u8, name[fixture.len..], ".o2-") != o2) continue;
        // The `--O2round N` and old heuristics sets (`.o2r1-`, `.o2old-`) run in the circomlib witness gates only.
        if (!o2 and std.mem.startsWith(u8, name[fixture.len..], ".o2")) continue;
        const dir = try std.fs.path.join(arena, &.{ witness, name });
        const outcome = try std.json.parseFromSliceLeaky(Outcome, arena, try read(arena, root, try std.fs.path.join(arena, &.{ dir, "outcome.json" })), .{});
        try cases.append(arena, .{
            .name = name,
            .optimization = modeOf(outcome.mode),
            .sources = sources,
            .include = library,
            .input = try read(arena, root, try std.fs.path.join(arena, &.{ dir, "input.json" })),
            .outcome = outcome,
            .wtns = try readOptional(arena, root, try std.fs.path.join(arena, &.{ dir, "witness.wtns" })),
            .stdout = "",
            .r1cs_sha256 = (r1cs orelse return error.InvalidManifest).file.sha256,
            .r1cs_bytes = r1cs.?.file.byte_length,
        });
        if (o2) {
            const digest, const bytes = try o2R1cs(arena, root, try std.fmt.allocPrint(arena, "circomlib/{s}_o2", .{fixture}));
            cases.items[cases.items.len - 1].r1cs_sha256 = digest;
            cases.items[cases.items.len - 1].r1cs_bytes = bytes;
        }
    }
    if (cases.items.len == 0) return error.FileNotFound;
    return cases.items;
}

fn stage(dir: Dir, case: Case) !void {
    for (case.sources) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try dir.createDirPath(testing.io, parent);
        try dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.bytes });
    }
    try dir.writeFile(testing.io, .{ .sub_path = "input.json", .data = case.input });
    try dir.createDirPath(testing.io, "out");
}

fn executable(arena: std.mem.Allocator) ![]const u8 {
    return Dir.cwd().realPathFileAlloc(testing.io, build_options.okcircom, arena);
}

fn invoke(arena: std.mem.Allocator, exe: []const u8, dir: Dir, case: Case, extra: []const []const u8) !std.process.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ exe, "sources/main.circom", "--wtns", "input.json", @as([]const u8, switch (case.optimization) {
        .O0 => "--O0",
        .O1 => "--O1",
        .O2 => "--O2",
    }), "-o", "out" });
    if (case.include) |include| try argv.appendSlice(arena, &.{ "-l", include });
    try argv.appendSlice(arena, extra);
    return std.process.run(arena, testing.io, .{ .argv = argv.items, .cwd = .{ .dir = dir } });
}

fn listing(arena: std.mem.Allocator, dir: Dir, sub_path: []const u8) ![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    var opened = try dir.openDir(testing.io, sub_path, .{ .iterate = true });
    defer opened.close(testing.io);
    var sorted: std.ArrayList([]const u8) = .empty;
    var iterator = opened.iterate();
    while (try iterator.next(testing.io)) |entry| try sorted.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sortUnstable([]const u8, sorted.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (sorted.items, 0..) |name, index| {
        if (index > 0) try names.append(arena, ' ');
        try names.appendSlice(arena, name);
    }
    return names.items;
}

const R1cs = struct {
    wires: u32,
    rows: []const [3][]const Term,

    const Term = struct { wire: u32, coefficient: api.FieldElement };
};

/// Decodes the header and constraint sections of a BN128 `.r1cs` file, independently of the writer.
fn decodeR1cs(arena: std.mem.Allocator, bytes: []const u8) !R1cs {
    var reader: Io.Reader = .fixed(bytes);
    if (!std.mem.eql(u8, try reader.takeArray(4), "r1cs")) return error.InvalidCircuit;
    if (try reader.takeInt(u32, .little) != 1) return error.InvalidCircuit;
    const sections = try reader.takeInt(u32, .little);
    var header: ?[]const u8 = null;
    var constraints: ?[]const u8 = null;
    for (0..sections) |_| {
        const kind = try reader.takeInt(u32, .little);
        const length = try reader.takeInt(u64, .little);
        const body = try reader.take(@intCast(length));
        switch (kind) {
            1 => header = body,
            2 => constraints = body,
            else => {},
        }
    }
    var head: Io.Reader = .fixed(header orelse return error.InvalidCircuit);
    if (try head.takeInt(u32, .little) != 32) return error.InvalidCircuit;
    if (std.mem.readInt(u256, try head.takeArray(32), .little) != p) return error.InvalidCircuit;
    const wires = try head.takeInt(u32, .little);
    // Output and input counts include signals O1 removed, so they do not locate wires.
    _ = try head.takeArray(12);
    _ = try head.takeInt(u64, .little);
    const count = try head.takeInt(u32, .little);
    var body: Io.Reader = .fixed(constraints orelse return error.InvalidCircuit);
    const rows = try arena.alloc([3][]const R1cs.Term, count);
    for (rows) |*row| {
        for (row) |*combination| {
            const terms = try arena.alloc(R1cs.Term, try body.takeInt(u32, .little));
            for (terms) |*term| {
                term.* = .{ .wire = try body.takeInt(u32, .little), .coefficient = .{ .little_endian = (try body.takeArray(32)).* } };
                if (term.wire >= wires) return error.InvalidCircuit;
            }
            combination.* = terms;
        }
    }
    if (body.bufferedLen() != 0) return error.InvalidCircuit;
    return .{ .wires = wires, .rows = rows };
}

fn combine(terms: []const R1cs.Term, values: []const api.FieldElement) !api.FieldElement {
    var sum: api.FieldElement = .{ .little_endian = @splat(0) };
    for (terms) |term| sum = try field.binary(.add, sum, try field.binary(.mul, term.coefficient, values[term.wire]));
    return sum;
}

fn holds(row: [3][]const R1cs.Term, values: []const api.FieldElement) !bool {
    const product = try field.binary(.mul, try combine(row[0], values), try combine(row[1], values));
    return std.mem.eql(u8, &product.little_endian, &(try combine(row[2], values)).little_endian);
}

/// The first row `values` violates, if any.
fn violated(r1cs: R1cs, values: []const api.FieldElement) !?usize {
    if (values.len != r1cs.wires) return error.InvalidCircuit;
    for (r1cs.rows, 0..) |row, index| {
        if (!try holds(row, values)) return index;
    }
    return null;
}

/// Wires not marked in `inputs` whose value can move by one alone without violating any row, given a satisfying
/// witness.
fn freeWires(arena: std.mem.Allocator, r1cs: R1cs, satisfying: []const api.FieldElement, inputs: []const bool) ![]const u32 {
    const values = try arena.dupe(api.FieldElement, satisfying);
    // Rows by wire, each row once per wire.
    const counts = try arena.alloc(u32, r1cs.wires + 1);
    @memset(counts, 0);
    const seen = try arena.alloc(u32, r1cs.wires);
    @memset(seen, std.math.maxInt(u32));
    for (r1cs.rows, 0..) |row, index| for (row) |terms| for (terms) |term| {
        if (seen[term.wire] == index) continue;
        seen[term.wire] = @intCast(index);
        counts[term.wire + 1] += 1;
    };
    for (1..counts.len) |w| counts[w] += counts[w - 1];
    const rows_of = try arena.alloc(u32, counts[r1cs.wires]);
    const fill = try arena.dupe(u32, counts[0..r1cs.wires]);
    @memset(seen, std.math.maxInt(u32));
    for (r1cs.rows, 0..) |row, index| for (row) |terms| for (terms) |term| {
        if (seen[term.wire] == index) continue;
        seen[term.wire] = @intCast(index);
        rows_of[fill[term.wire]] = @intCast(index);
        fill[term.wire] += 1;
    };
    var one: api.FieldElement = .{ .little_endian = @splat(0) };
    one.little_endian[0] = 1;
    var free: std.ArrayList(u32) = .empty;
    for (1..r1cs.wires) |w| {
        if (inputs[w]) continue;
        const original = values[w];
        values[w] = try field.binary(.add, original, one);
        defer values[w] = original;
        for (rows_of[counts[w]..counts[w + 1]]) |row| {
            if (!try holds(r1cs.rows[row], values)) break;
        } else try free.append(arena, @intCast(w));
    }
    return free.items;
}

/// Signals a `<--` store may set: every target of a witness-origin store, every element for an unknown index.
fn witnessStored(arena: std.mem.Allocator, plan: api.witness.Plan) ![]const bool {
    const stored = try arena.alloc(bool, plan.signal_count);
    @memset(stored, false);
    for (plan.instances) |instance| {
        const body = plan.bodies[instance.body.index()];
        for (body.blocks) |block| for (block) |instruction| switch (instruction) {
            .store_signal => |store| {
                if (store.origin != .witness) continue;
                const target = switch (store.signal.owner) {
                    .self => instance,
                    .component => |slot| plan.instances[instance.components[slot.index()].index()],
                };
                const extent = if (store.signal.index == null) 1 else store.signal.extent;
                for (target.signals[store.signal.offset..][0..extent]) |signal| stored[signal.index()] = true;
            },
            else => {},
        };
    }
    return stored;
}

/// The `.sym` name of each wire (the first symbol on it).
fn wireNames(arena: std.mem.Allocator, sym: []const u8, wires: u32) ![]const []const u8 {
    const names = try arena.alloc([]const u8, wires);
    @memset(names, "");
    var lines = std.mem.tokenizeScalar(u8, sym, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ',');
        _ = fields.next();
        const wire = try std.fmt.parseInt(i64, fields.next() orelse return error.InvalidCircuit, 10);
        _ = fields.next();
        const name = fields.rest();
        if (wire >= 0 and wire < wires and names[@intCast(wire)].len == 0) names[@intCast(wire)] = name;
    }
    return names;
}

/// `label` split around its last `[n]`, or null without one.
fn indexed(label: []const u8) ?struct { head: []const u8, index: u64, tail: []const u8 } {
    const close = std.mem.lastIndexOfScalar(u8, label, ']') orelse return null;
    const open = std.mem.lastIndexOfScalar(u8, label[0..close], '[') orelse return null;
    const index = std.fmt.parseInt(u64, label[open + 1 .. close], 10) catch return null;
    return .{ .head = label[0..open], .index = index, .tail = label[close + 1 ..] };
}

/// Space-separated labels with runs `x[i]`, `x[i+1]`, ... written `x[i..j]`.
fn compress(arena: std.mem.Allocator, labels: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < labels.len) {
        if (index > 0) try out.append(arena, ' ');
        const first = indexed(labels[index]) orelse {
            try out.appendSlice(arena, labels[index]);
            index += 1;
            continue;
        };
        var last = index;
        while (last + 1 < labels.len) : (last += 1) {
            const next = indexed(labels[last + 1]) orelse break;
            if (!std.mem.eql(u8, next.head, first.head) or !std.mem.eql(u8, next.tail, first.tail) or next.index != first.index + (last + 1 - index)) break;
        }
        if (last == index) {
            try out.appendSlice(arena, labels[index]);
        } else {
            try out.print(arena, "{s}[{d}..{d}]{s}", .{ first.head, first.index, first.index + (last - index), first.tail });
        }
        index = last + 1;
    }
    return out.items;
}

const Kind = enum { identical, input_rejection, runtime_rejection, divergent };

const Tally = struct {
    kinds: std.EnumArray(Kind, usize) = .initFill(0),
    /// Accepted cases checked against both constraint systems, with the reference witness decoded.
    cross: usize = 0,
    rows: usize = 0,
    tampered: usize = 0,
    free: usize = 0,
    free_witness: usize = 0,
};

/// Runs `case` through the executable and checks the CLI contract, then cross-satisfaction and tampering
/// for accepted cases.
fn check(gpa: std.mem.Allocator, arena: std.mem.Allocator, exe: []const u8, case: Case, tally: *Tally) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try stage(tmp.dir, case);
    const result = try invoke(arena, exe, tmp.dir, case, &.{ "--r1cs", "--sym" });
    const expected_error = case.outcome.@"error";
    for (divergent) |known| if (std.mem.eql(u8, known.name, case.name)) {
        try testing.expectEqual(std.process.Child.Term{ .exited = core.exit_failure }, result.term);
        try testing.expect(std.mem.indexOf(u8, result.stderr, try std.fmt.allocPrint(arena, "error[witness/{s}]", .{known.fault})) != null);
        try testing.expectEqualStrings("", try listing(arena, tmp.dir, "out"));
        tally.kinds.getPtr(.divergent).* += 1;
        return;
    };
    if (expected_error) |expected| {
        if (!std.meta.eql(result.term, std.process.Child.Term{ .exited = core.exit_failure })) {
            std.debug.print("{s}: {any}, the reference fails with '{s}'\n{s}", .{ case.name, result.term, expected, result.stderr });
            return error.TestUnexpectedResult;
        }
        const line = result.stderr[0 .. std.mem.indexOfScalar(u8, result.stderr, '\n') orelse result.stderr.len];
        const rest = result.stderr[@min(line.len + 1, result.stderr.len)..];
        // A JSON.parse message can span lines; okcircom's own line follows it.
        if (std.mem.indexOf(u8, result.stderr, "\nokcircom: error[input/") != null) {
            if (!std.mem.eql(u8, line, expected)) {
                std.debug.print("{s}: rejects with '{s}', the reference with '{s}'\n", .{ case.name, line, expected });
                return error.TestUnexpectedResult;
            }
            tally.kinds.getPtr(.input_rejection).* += 1;
        } else {
            try testing.expectEqualStrings(expected, line);
            try testing.expect(std.mem.startsWith(u8, rest, "okcircom: error[witness/"));
            tally.kinds.getPtr(.runtime_rejection).* += 1;
        }
        // `log` output before the failure is still printed, as the reference prints it.
        try testing.expectEqualStrings(case.stdout, try afterInstances(result.stdout));
        try testing.expectEqualStrings("", try listing(arena, tmp.dir, "out"));
        return;
    }
    if (!std.meta.eql(result.term, std.process.Child.Term{ .exited = 0 })) {
        std.debug.print("{s}: {any}, the reference accepts\n{s}", .{ case.name, result.term, result.stderr });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings("", result.stderr);
    const after = try afterInstances(result.stdout);
    try testing.expect(std.mem.startsWith(u8, after, case.stdout));
    try testing.expect(std.mem.endsWith(u8, after, try writtenLines(arena, &.{ "out/main.r1cs", "out/main.sym", "out/main.wtns" })));
    try testing.expectEqualStrings("main.r1cs main.sym main.wtns", try listing(arena, tmp.dir, "out"));
    const r1cs_bytes = try read(arena, tmp.dir, "out/main.r1cs");
    const sym = try read(arena, tmp.dir, "out/main.sym");
    const wtns = try read(arena, tmp.dir, "out/main.wtns");
    if (case.wtns) |reference| {
        if (!std.mem.eql(u8, reference, wtns)) {
            std.debug.print("{s}: the .wtns differs from the reference's\n", .{case.name});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(case.outcome.wtns_bytes, wtns.len);
    try testing.expectEqualStrings(case.outcome.wtns_sha256.?, &hexDigest(wtns));

    // The same compilation through `compileWitnessFiles`, in process: artifacts identical to the CLI's (and so
    // to a compilation without `--wtns`), and the plan for the `<--` classification.
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
    const include_dirs: []const []const u8 = if (case.include) |include| &.{include} else &.{};
    var built = try core.compileWitnessFiles(gpa, testing.io, .{ .entry = try std.mem.concat(arena, u8, &.{ root, "sources/main.circom" }), .include_dirs = include_dirs, .options = .{ .optimization = case.optimization } }, null);
    defer built.deinit();
    try testing.expectEqualSlices(u8, built.compiled.value.r1cs, r1cs_bytes);
    try testing.expectEqualSlices(u8, built.compiled.value.sym, sym);
    var plain = try core.compileFiles(gpa, testing.io, .{ .entry = try std.mem.concat(arena, u8, &.{ root, "sources/main.circom" }), .include_dirs = include_dirs, .options = .{ .optimization = case.optimization } }, null);
    defer plain.deinit();
    try testing.expectEqualSlices(u8, plain.value.r1cs, r1cs_bytes);
    try testing.expectEqualSlices(u8, plain.value.sym, sym);
    tally.kinds.getPtr(.identical).* += 1;

    // Cross-satisfaction: okcircom's rows are the reference compiler's (same digest), and both witnesses hold.
    const reference_digest = case.r1cs_sha256 orelse return;
    try testing.expectEqualStrings(reference_digest, &hexDigest(r1cs_bytes));
    try testing.expectEqual(case.r1cs_bytes, r1cs_bytes.len);
    const r1cs = try decodeR1cs(arena, r1cs_bytes);
    var ours = try witness_io.decodeWtns(gpa, wtns);
    defer ours.deinit();
    if (try violated(r1cs, ours.value)) |row| {
        std.debug.print("{s}: okcircom's witness violates row {d}\n", .{ case.name, row });
        return error.TestUnexpectedResult;
    }
    if (case.wtns) |reference| {
        var theirs = try witness_io.decodeWtns(gpa, reference);
        defer theirs.deinit();
        if (try violated(r1cs, theirs.value)) |row| {
            std.debug.print("{s}: the reference witness violates row {d}\n", .{ case.name, row });
            return error.TestUnexpectedResult;
        }
        tally.cross += 1;
    }
    tally.rows += r1cs.rows.len;

    // Underconstraint: one-wire tampering against the rows.
    const plan = built.elaborated.value.witness;
    const wire_signals = built.compiled.value.wire_signals;
    const inputs = try arena.alloc(bool, r1cs.wires);
    for (inputs, wire_signals) |*input, signal| input.* = std.mem.indexOfScalar(api.SignalId, plan.input_signals, signal) != null;
    const free = try freeWires(arena, r1cs, ours.value, inputs);
    tally.tampered += r1cs.wires - 1 - std.mem.count(bool, inputs, &.{true});
    tally.free += free.len;
    const stored = try witnessStored(arena, plan);
    const names = try wireNames(arena, sym, r1cs.wires);
    const labels = try arena.alloc([]const u8, free.len);
    for (free, labels) |wire, *label| {
        const by_witness = stored[wire_signals[wire].index()];
        tally.free_witness += @intFromBool(by_witness);
        label.* = try std.mem.concat(arena, u8, &.{ names[wire], if (by_witness) "<--" else "<==" });
    }
    const described = try compress(arena, labels);
    const pinned = for (free_wires) |entry| {
        if (std.mem.eql(u8, entry.case, case.name)) break entry.free;
    } else "";
    if (!std.mem.eql(u8, pinned, described)) {
        std.debug.print("{s}: free wires '{s}', recorded '{s}'\n", .{ case.name, described, pinned });
        return error.TestUnexpectedResult;
    }
}

/// Checks `cases` on `parallel.forEach`'s threads, each with its own tally, then adds the tallies into
/// `tally` and names each failed case in order. Returns the number of failed cases.
fn checkAll(arena: std.mem.Allocator, exe: []const u8, label: []const u8, cases: []const Case, tally: *Tally) !usize {
    const Run = struct {
        arena: std.mem.Allocator,
        exe: []const u8,
        cases: []const Case,
        tallies: []Tally,
        results: []anyerror!void,

        fn one(run: *const @This(), index: usize) void {
            run.results[index] = check(testing.allocator, run.arena, run.exe, run.cases[index], &run.tallies[index]);
        }
    };
    const tallies = try arena.alloc(Tally, cases.len);
    @memset(tallies, .{});
    const run: Run = .{ .arena = arena, .exe = exe, .cases = cases, .tallies = tallies, .results = try arena.alloc(anyerror!void, cases.len) };
    parallel.forEach(cases.len, &run, Run.one);
    var problems: usize = 0;
    for (cases, tallies, run.results) |case, one, result| {
        result catch |err| {
            std.debug.print("{s} {s}: {t}\n", .{ label, case.name, err });
            problems += 1;
        };
        for (std.enums.values(Kind)) |kind| tally.kinds.getPtr(kind).* += one.kinds.get(kind);
        tally.cross += one.cross;
        tally.rows += one.rows;
        tally.tampered += one.tampered;
        tally.free += one.free;
        tally.free_witness += one.free_witness;
    }
    return problems;
}

test "okcircom --wtns reproduces every reference witness golden and both witnesses satisfy both systems" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    const exe = try executable(arena);
    const references = try std.json.parseFromSliceLeaky(References, arena, @embedFile("witness_reference.json"), .{});
    var cases: std.ArrayList(Case) = .empty;
    for (try children(arena, root, golden_root, .directory)) |name| try cases.append(arena, try goldenCase(arena, root, references.cases, name));
    var tally: Tally = .{};
    const problems = try checkAll(arena, exe, "witness golden", cases.items, &tally);
    errdefer std.debug.print("witness goldens: cross-satisfied {d} ({d} rows), tampered wires {d}, free {d} ({d} set by <--)\n", .{ tally.cross, tally.rows, tally.tampered, tally.free, tally.free_witness });
    try testing.expectEqual(0, problems);
    // As tests/witness/io/golden.zig: 112 identical, 28 input rejections, 10 run-time failures, 1 divergence.
    try testing.expectEqual(112, tally.kinds.get(.identical));
    try testing.expectEqual(28, tally.kinds.get(.input_rejection));
    try testing.expectEqual(10, tally.kinds.get(.runtime_rejection));
    try testing.expectEqual(divergent.len, tally.kinds.get(.divergent));
    // Every accepted golden has a captured reference digest, so all 112 are cross-checked.
    try testing.expectEqual(112, tally.cross);
}

test "okcircom --wtns reproduces sampled circomlib witness goldens and both witnesses satisfy both systems" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    const library = Dir.cwd().realPathFileAlloc(testing.io, build_options.circomlib, arena) catch {
        std.debug.print("circomlib witness sample skipped: no clone at {s} (pass -Dcircomlib=PATH)\n", .{build_options.circomlib});
        return error.SkipZigTest;
    };
    const exe = try executable(arena);
    var cases: std.ArrayList(Case) = .empty;
    for (circomlib_sample) |base| for ([_]struct { []const u8, bool }{ .{ "_o0", false }, .{ "_o1", false }, .{ "_o1", true } }) |mode| {
        const fixture = try std.mem.concat(arena, u8, &.{ base, mode[0] });
        try cases.appendSlice(arena, try circomlibCases(arena, root, library, fixture, mode[1]));
    };
    const total = cases.items.len;
    var tally: Tally = .{};
    const problems = try checkAll(arena, exe, "circomlib witness", cases.items, &tally);
    errdefer std.debug.print("circomlib sample: cases {d}, accepted {d}, rejected {d}, cross-satisfied {d} ({d} rows), tampered wires {d}, free {d} ({d} set by <--)\n", .{ total, tally.kinds.get(.identical), tally.kinds.get(.input_rejection) + tally.kinds.get(.runtime_rejection), tally.cross, tally.rows, tally.tampered, tally.free, tally.free_witness });
    try testing.expectEqual(0, problems);
    try testing.expectEqual(total, tally.kinds.get(.identical) + tally.kinds.get(.input_rejection) + tally.kinds.get(.runtime_rejection));
    try testing.expect(tally.cross > 0);
}

/// Stages golden `name` with a stale `out/main.wtns` and a prior `out/main.r1cs`.
fn stageStale(arena: std.mem.Allocator, root: Dir, dir: Dir, name: []const u8) !Case {
    const case = try goldenCase(arena, root, &.{}, name);
    try stage(dir, case);
    try dir.writeFile(testing.io, .{ .sub_path = "out/main.wtns", .data = "stale witness" });
    try dir.writeFile(testing.io, .{ .sub_path = "out/main.r1cs", .data = "prior r1cs" });
    return case;
}

test "a failed --wtns run leaves no witness and the prior artifacts as they were" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    const exe = try executable(arena);
    // An input rejection, an assert failure, a `\` by zero, a missing input file, a compile error, and
    // under `--strict-witness` a signal never assigned and a read before any store, which the reference
    // and the default run leave zero.
    const failures = [_]struct { name: []const u8, input: []const u8 = "input.json", source: ?[]const u8 = null, strict: bool = false, stderr: []const u8 }{
        .{ .name = "io_too_many_o1", .stderr = "okcircom: error[input/too_many_values]: the input JSON is rejected\n  --> input.json\n" },
        .{ .name = "checks_assert_o1", .stderr = "okcircom: error[witness/assert_failed]: assert failed at sources/main.circom:" },
        .{ .name = "runtime_int_div_zero_o1", .stderr = "Error: RuntimeError: divide by zero\nokcircom: error[witness/division_by_zero]:" },
        .{ .name = "arith_basic_o1", .input = "missing.json", .stderr = "okcircom: error[FileNotFound]: cannot read the witness input missing.json: no such file or folder\n" },
        .{ .name = "arith_basic_o1", .source = "template T() { signal input a; a === ; } component main = T();", .stderr = "error[P1012]\x1b[0m\x1b[1m: illegal expression" },
        .{ .name = "runtime_policy_unassigned_row_o1", .strict = true, .stderr = "okcircom: error[witness/signal_unassigned]: a signal is never assigned\n  --> sources/main.circom\n" },
        .{ .name = "runtime_policy_child_never_runs_o1", .strict = true, .stderr = "okcircom: error[witness/uninitialized_signal]: a signal is read before it is assigned at sources/main.circom:" },
    };
    for (failures) |failure| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const case = try stageStale(arena, root, tmp.dir, failure.name);
        if (failure.source) |bytes| try tmp.dir.writeFile(testing.io, .{ .sub_path = "sources/main.circom", .data = bytes });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ exe, "sources/main.circom", "--r1cs", "--sym", "--wtns", failure.input, @as([]const u8, switch (case.optimization) {
            .O0 => "--O0",
            .O1 => "--O1",
            .O2 => "--O2",
        }), "-o", "out" });
        if (failure.strict) try argv.append(arena, "--strict-witness");
        const result = try std.process.run(arena, testing.io, .{ .argv = argv.items, .cwd = .{ .dir = tmp.dir } });
        try testing.expectEqual(std.process.Child.Term{ .exited = core.exit_failure }, result.term);
        if (std.mem.indexOf(u8, result.stderr, failure.stderr) == null) {
            std.debug.print("{s}: stderr '{s}' lacks '{s}'\n", .{ failure.name, result.stderr, failure.stderr });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqualStrings("main.r1cs", try listing(arena, tmp.dir, "out"));
        try testing.expectEqualStrings("prior r1cs", try read(arena, tmp.dir, "out/main.r1cs"));
    }
}

test "a successful --wtns run replaces a stale witness and publishes only what was asked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    const exe = try executable(arena);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const case = try stageStale(arena, root, tmp.dir, "arith_basic_o1");
    const result = try invoke(arena, exe, tmp.dir, case, &.{});
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try testing.expectEqualStrings(try writtenLines(arena, &.{"out/main.wtns"}), try afterInstances(result.stdout));
    try testing.expectEqualStrings("main.r1cs main.wtns", try listing(arena, tmp.dir, "out"));
    try testing.expectEqualStrings("prior r1cs", try read(arena, tmp.dir, "out/main.r1cs"));
    try testing.expectEqualSlices(u8, case.wtns.?, try read(arena, tmp.dir, "out/main.wtns"));

    // A directory where the witness belongs: `.r1cs`, published before it, replaces the prior one and keeps its lines.
    try tmp.dir.deleteFile(testing.io, "out/main.wtns");
    try tmp.dir.createDirPath(testing.io, "out/main.wtns");
    const refused = try invoke(arena, exe, tmp.dir, case, &.{"--r1cs"});
    try testing.expectEqual(std.process.Child.Term{ .exited = core.exit_failure }, refused.term);
    var line: Io.Writer.Allocating = .init(arena);
    try core.driver.console.written(&line.writer, "out/main.r1cs");
    try testing.expect(std.mem.endsWith(u8, refused.stdout, line.written()));
    try testing.expectEqualStrings("main.r1cs main.wtns", try listing(arena, tmp.dir, "out"));
    try testing.expect(std.mem.startsWith(u8, try read(arena, tmp.dir, "out/main.r1cs"), "r1cs"));
    try testing.expectEqualStrings("", try listing(arena, tmp.dir, "out/main.wtns"));
}

test "a tag read constraint generation does not evaluate gives the instance's tag value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    // The reference panics on each after `template instances` (CLI goldens ua15, ua16, tb05): an own signal's
    // tag, valued before or after the read, a component's waiting for its inputs, and one created later, read
    // in an arm of an inline switch with an unknown condition. Output `o` is wire 1.
    const S = "template S(){ signal input i; signal output {max} q; q.max = 5; q <== i * i; }\n";
    const B = "bus B(){ signal {maxbit} x; }\ntemplate S(){ signal input i; output B q; q.x.maxbit = 2; q.x <== i; }\n";
    const cases = [_]struct { source: []const u8, a: u8, o: u8 }{
        .{ .source = "template M(){ signal input a; signal {max} x; x.max = 7; x <== a; signal output o; o <-- a > 1 ? x.max : 0; }\n", .a = 3, .o = 7 },
        .{ .source = "template M(){ signal input a; signal output o; signal {max} x; o <-- a > 1 ? x.max : 0; x.max = 7; x <== a; }\n", .a = 3, .o = 7 },
        .{ .source = S ++ "template M(){ signal input a; signal output o; component c = S(); o <-- a > 1 ? c.q.max : 0; c.i <== a; }\n", .a = 3, .o = 5 },
        .{ .source = S ++ "template M(){ signal input a; signal output o; component c = S(); o <-- a > 1 ? c.q.max : 0; c.i <== a; }\n", .a = 1, .o = 0 },
        .{ .source = B ++ "template M(){ signal input a; signal output o; component c; o <-- a > 1 ? c.q.x.maxbit : 5; c = S(); c.i <== a; }\n", .a = 3, .o = 2 },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.circom", .data = try std.mem.concat(arena, u8, &.{ "pragma circom 2.1.0;\n", case.source, "component main = M();\n" }) });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "input.json", .data = try std.fmt.allocPrint(arena, "{{\"a\": \"{d}\"}}", .{case.a}) });
        try tmp.dir.createDirPath(testing.io, "out");
        const result = try std.process.run(arena, testing.io, .{ .argv = &.{ exe, "main.circom", "--r1cs", "--sym", "--wtns", "input.json", "-o", "out" }, .cwd = .{ .dir = tmp.dir } });
        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("{s}\n{s}\n", .{ case.source, result.stderr });
            return error.TestUnexpectedResult;
        }
        var wtns = try witness_io.decodeWtns(testing.allocator, try read(arena, tmp.dir, "out/main.wtns"));
        defer wtns.deinit();
        try testing.expectEqual(@as(?usize, null), try violated(try decodeR1cs(arena, try read(arena, tmp.dir, "out/main.r1cs")), wtns.value));
        try testing.expectEqual(@as(u256, case.o), std.mem.readInt(u256, &wtns.value[1].little_endian, .little));
    }
}

test "the in-process run writes log output to its stdout writer before the written lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const case = try goldenCase(arena, root, &.{}, "runtime_log_o1");
    try testing.expect(case.stdout.len > 0);
    try stage(tmp.dir, case);
    const prefix = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
    const args: []const []const u8 = &.{ try std.mem.concat(arena, u8, &.{ prefix, "sources/main.circom" }), "--wtns", try std.mem.concat(arena, u8, &.{ prefix, "input.json" }), "-o", try std.mem.concat(arena, u8, &.{ prefix, "out" }) };
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    try testing.expectEqual(@as(u8, 0), core.run(testing.allocator, testing.io, args, &out.writer, &err.writer));
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ case.stdout, try writtenLines(arena, &.{try std.mem.concat(arena, u8, &.{ prefix, "out/main.wtns" })}) }), try afterInstances(out.written()));
    try testing.expectEqualSlices(u8, case.wtns.?, try read(arena, tmp.dir, "out/main.wtns"));
}

test "the witness and both generator projects come from one compilation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const case = try goldenCase(arena, root, &.{}, "runtime_log_o1");
    try stage(tmp.dir, case);
    const prefix = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
    const args: []const []const u8 = &.{ try std.mem.concat(arena, u8, &.{ prefix, "sources/main.circom" }), "--O1", "--r1cs", "--sym", "--zig", "--rust", "--wtns", try std.mem.concat(arena, u8, &.{ prefix, "input.json" }), "-o", try std.mem.concat(arena, u8, &.{ prefix, "out" }) };
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    // The phase spans count the stages run.
    api.phases.start(testing.io, try std.mem.concat(arena, u8, &.{ prefix, "phases.jsonl" }));
    defer api.phases.enabled = false;
    const from = api.phases.mark();
    try testing.expectEqual(@as(u8, 0), core.run(testing.allocator, testing.io, args, &out.writer, &err.writer));
    api.phases.enabled = false;
    try testing.expectEqualStrings("", err.written());
    for ([_][]const u8{ "source", "parse", "semantic", "elaborate", "o1", "numbering" }) |name| {
        testing.expectEqual(@as(usize, 1), api.phases.spans(name, from)) catch |e| {
            std.debug.print("stage {s} ran {d} times\n", .{ name, api.phases.spans(name, from) });
            return e;
        };
    }
    try testing.expectEqualSlices(u8, case.wtns.?, try read(arena, tmp.dir, "out/main.wtns"));
    for ([_][]const u8{ "out/main_zig", "out/main_rust" }) |project| {
        var dir = try tmp.dir.openDir(testing.io, project, .{});
        dir.close(testing.io);
    }
}

test "a kept O1 or O2 elaboration's signal table is the full table's main inputs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "pragma circom 2.0.0;\ntemplate C() { signal input x; signal output y; y <== x * x; }\n" ++
        "template T() { signal input p; signal output o; signal input q[2]; signal input r; signal output s; signal m; component c = C(); c.x <== q[0]; m <== p * c.y; o <== m * r; s <== q[1] * r; }\n" ++
        "component main {public [r, p]} = T();\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.circom", .data = source });
    const entry = try tmp.dir.realPathFileAlloc(testing.io, "main.circom", arena);
    var full = try core.elaborateSourcesWith(testing.allocator, &.{.{ .id = @fromBackingInt(0), .path = entry, .bytes = source }}, null, &core.registered_features);
    defer full.deinit();
    var inputs: std.ArrayList(api.Signal) = .empty;
    for (full.value.circuit.signals) |signal| switch (signal.kind) {
        .public_input, .private_input => try inputs.append(arena, signal),
        else => {},
    };
    try testing.expectEqual(@as(usize, 4), inputs.items.len);
    for ([_]@FieldType(api.CompileOptions, "optimization"){ .O1, .O2 }) |optimization| {
        var built = try core.compileWitnessFiles(testing.allocator, testing.io, .{ .entry = entry, .options = .{ .optimization = optimization } }, null);
        defer built.deinit();
        const table = built.elaborated.value.circuit.signals;
        try testing.expectEqual(inputs.items.len, table.len);
        for (inputs.items, table) |expected, found| {
            try testing.expectEqual(expected.id, found.id);
            try testing.expectEqual(expected.label, found.label);
            try testing.expectEqual(expected.instance, found.instance);
            try testing.expectEqual(expected.kind, found.kind);
            try testing.expectEqualStrings(expected.name, found.name);
        }
    }
}

test "appended stdout and stderr keep their earlier content" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try executable(arena);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log.txt", .data = "earlier\n" });
    const script = "\"$0\" --help >> log.txt && ! \"$0\" missing.circom --r1cs 2>> log.txt";
    const result = try std.process.run(arena, testing.io, .{ .argv = &.{ "/bin/sh", "-c", script, exe }, .cwd = .{ .dir = tmp.dir } });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    const log = try read(arena, tmp.dir, "log.txt");
    try testing.expect(std.mem.startsWith(u8, log, "earlier\ncircom compiler 2.2.3\nIDEN3\n"));
    try testing.expect(std.mem.endsWith(u8, log, "\x1b[31mInput file does not exist: missing.circom\x1b[0m\n\x1b[31mprevious errors were found\x1b[0m\n"));
}
