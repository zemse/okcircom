//! B24 circomlib corpus: wrapper mains over the pinned iden3/circomlib (`circomlib.json`), captured from
//! the host oracle at O0 and O1 (`repeatability.json`). No circomlib file is committed: each plan names the
//! included files by digest and the captures record the artifacts by digest. These tests check that the
//! committed records agree; `zig build circomlib` (`gate.zig`) compiles every case against the clone. The
//! cases sit below `circomlib/`, out of the `tests/corpus/*/captures` sweeps, which need committed sources.
//! `circomlib/witness` holds the B26a reference witnesses, which `zig build circomlib-witness` (`witness_gate.zig`)
//! reproduces with okcircom's interpreter.
const std = @import("std");
const api = @import("api");
const manifest = @import("manifest");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

const testing = std.testing;

/// Wrapper names; each has `circomlib/fixtures/NAME_o0` and `circomlib/fixtures/NAME_o1` and their captures.
const names = [_][]const u8{
    "aliascheck",              "babyjub_add",            "babyjub_check",      "babyjub_dbl",            "babyjub_pbk",
    "binsub",                  "binsum",                 "bitify_bits2num",    "bitify_bits2num_strict", "bitify_num2bits",
    "bitify_num2bits_254",     "bitify_num2bits_strict", "bitify_num2bitsneg", "comparators_forceequal", "comparators_greatereqthan",
    "comparators_greaterthan", "comparators_isequal",    "comparators_iszero", "comparators_lesseqthan", "comparators_lessthan",
    "compconstant",            "eddsa",                  "eddsa_256",          "eddsamimc",              "eddsamimcsponge",
    "eddsaposeidon",           "escalarmul_old",         "escalarmulany",      "escalarmulfix",          "escalarmulw4table",
    "gates_all",               "gates_multiand",         "mimc",               "mimc_multi",             "mimcsponge",
    "mimcsponge_feistel",      "montgomery",             "multiplexer",        "multiplexer_decoder",    "mux1",
    "mux1_multi",              "mux2",                   "mux2_multi",         "mux3",                   "mux3_multi",
    "mux4",                    "mux4_multi",             "pedersen",           "pedersen_256",           "pedersen_old",
    "pedersen_old_500",        "pointbits",              "poseidon_1",         "poseidon_16",            "poseidon_2",
    "poseidon_3",              "poseidon_5",             "poseidon_8",         "poseidon_ex",            "poseidon_old_2",
    "poseidon_old_5",          "sha256_2",               "sha256_448",         "sha256_64",              "sha256_compression",
    "sign",                    "smthash_mimc",           "smtprocessor_10",    "smtprocessor_20",        "smtprocessor_4",
    "smtverifier_10",          "smtverifier_4",          "switcher",
};

const Case = struct {
    id: []const u8,
    mode: @FieldType(manifest.Manifest, "mode"),
    plan: []const u8,
    wrapper: []const u8,
    golden: []const u8,
    stdout: []const u8,
    stderr: []const u8,
};

fn embed(comptime name: []const u8, comptime mode: []const u8) Case {
    const id = name ++ "_" ++ mode;
    return .{
        .id = id,
        .mode = if (std.mem.eql(u8, mode, "o0")) .O0 else .O1,
        .plan = @embedFile("circomlib/fixtures/" ++ id ++ "/manifest.json"),
        .wrapper = @embedFile("circomlib/fixtures/" ++ id ++ "/sources/main.circom"),
        .golden = @embedFile("circomlib/captures/" ++ id ++ "/manifest.json"),
        .stdout = @embedFile("circomlib/captures/" ++ id ++ "/capture/stdout"),
        .stderr = @embedFile("circomlib/captures/" ++ id ++ "/capture/stderr"),
    };
}

const cases = cases: {
    @setEvalBranchQuota(100_000);
    var list: [names.len * 2]Case = undefined;
    for (names, 0..) |name, index| {
        list[2 * index] = embed(name, "o0");
        list[2 * index + 1] = embed(name, "o1");
    }
    break :cases list;
};

const Pin = struct {
    record_version: u32,
    library: []const u8,
    url: []const u8,
    tag: []const u8,
    tag_object: []const u8,
    commit: []const u8,
    selected: []const u8,
    license: []const u8,
    license_evidence: []const u8,
    clone: []const u8,
    distribution: []const u8,
    recorded: []const struct { case: []const u8, owner: []const u8, okcircom: []const u8 },
};

const pin_json = @embedFile("circomlib.json");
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

test "lane is registered as implemented" {
    try testing.expect(!bootstrap_stub);
    try checkSupport();
}

test "the circomlib pin names one release, its license, and only cases that exist" {
    const pin = try std.json.parseFromSlice(Pin, testing.allocator, pin_json, .{});
    defer pin.deinit();
    try testing.expectEqual(@as(u32, 1), pin.value.record_version);
    try testing.expectEqualStrings("v2.0.5", pin.value.tag);
    try testing.expectEqualStrings("cff5ab6288b55ef23602221694a6a38a0239dcc0", pin.value.commit);
    try testing.expectEqualStrings("GPL-3.0", pin.value.license);
    for (pin.value.recorded) |entry| {
        const known = for (cases) |case| {
            if (std.mem.eql(u8, case.id, entry.case)) break true;
        } else false;
        try testing.expect(known and entry.owner.len > 0 and entry.okcircom.len > 0);
    }
}

test "fixtures and goldens match their plans, the pin and the repeatability record" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pin = try std.json.parseFromSliceLeaky(Pin, arena, pin_json, .{});
    const record = try std.json.parseFromSliceLeaky(std.json.Value, arena, record_json, .{});
    const oracle = record.object.get("oracle_binary_sha256").?.string;
    try testing.expect(std.mem.startsWith(u8, oracle, "96b5c221"));
    const summaries = record.object.get("cases").?.array.items;
    try testing.expectEqual(cases.len, summaries.len);

    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {s}\n", .{case.id});
        const plan = (try manifest.parse(arena, case.plan)).value;
        try testing.expectEqualStrings(case.id, plan.case_id);
        try testing.expectEqual(case.mode, plan.mode);
        try testing.expect(plan.capture == null);
        try testing.expectEqual(manifest.Classification.accepted, plan.expected);
        try testing.expectEqualStrings(oracle, plan.oracle.binary_sha256);
        try testing.expectEqual(@as(usize, 1), plan.include_dirs.len);
        try testing.expectEqualStrings("circomlib", plan.include_dirs[0]);
        // The wrapper comes first; every other source is a pinned circomlib file read from the clone.
        try testing.expect(plan.sources.len >= 2);
        try testing.expectEqualStrings("sources/main.circom", plan.sources[0].file.path);
        try expectFile(plan.sources[0].file, case.wrapper);
        for (plan.sources[1..]) |source| {
            try testing.expect(std.mem.startsWith(u8, source.file.path, "circomlib/circuits/"));
            try testing.expectEqualStrings(pin.license, source.license);
            try testing.expect(std.mem.indexOf(u8, source.provenance, pin.commit) != null);
        }
        // Both modes of a wrapper stage the same tree.
        if (index % 2 == 1) {
            const other = (try manifest.parse(arena, cases[index - 1].plan)).value;
            try testing.expectEqualStrings(cases[index - 1].wrapper, case.wrapper);
            try testing.expectEqual(other.sources.len, plan.sources.len);
            for (other.sources, plan.sources) |a, b| try testing.expectEqualStrings(a.file.sha256, b.file.sha256);
        }

        const golden = (try manifest.parse(arena, case.golden)).value;
        const capture = golden.capture.?;
        try testing.expectEqualStrings(case.id, golden.case_id);
        try testing.expectEqual(plan.sources.len, golden.sources.len);
        for (plan.sources, golden.sources) |planned, captured| {
            try testing.expectEqualStrings(planned.file.path, captured.file.path);
            try testing.expectEqualStrings(planned.file.sha256, captured.file.sha256);
        }
        try testing.expectEqual(manifest.Classification.accepted, capture.classification);
        try testing.expectEqual(@as(u32, 0), capture.repetition);
        try expectFile(capture.stdout, case.stdout);
        try expectFile(capture.stderr, case.stderr);
        try testing.expectEqual(@as(usize, 2), capture.artifacts.len);

        const summary = for (summaries) |item| {
            if (std.mem.eql(u8, item.object.get("case_id").?.string, case.id)) break item.object;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings("accepted", summary.get("classification").?.string);
        try testing.expectEqual(@as(i64, 1), summary.get("distinct_outcomes").?.integer);
        try testing.expect(summary.get("runs").?.integer >= 3);
        try testing.expectEqualStrings(capture.stdout.sha256, summary.get("stdout_sha256").?.string);
        try testing.expectEqualStrings(capture.artifacts[0].file.sha256, summary.get("r1cs_sha256").?.string);
        try testing.expectEqualStrings(capture.artifacts[1].file.sha256, summary.get("sym_sha256").?.string);
        // A warning naming the staged absolute path varies per run; nothing else may.
        switch (summary.get("stderr_sha256").?) {
            .string => |sha| {
                try testing.expectEqualStrings(capture.stderr.sha256, sha);
                try testing.expectEqual(@as(i64, 1), summary.get("distinct_stderr").?.integer);
            },
            .null => try testing.expect(std.mem.indexOf(u8, case.stderr, "/staging/") != null),
            else => return error.TestUnexpectedResult,
        }
    }
}

/// B26a witness goldens: `circomlib/witness/<fixture>.<set>`, written by `tools/witness_reference/circomlib.py`.
const witness_root = "tests/corpus/real/circomlib/witness";
/// Accepted witnesses above this size are recorded by digest and length only.
const witness_byte_limit = 1 << 16;

fn repositoryRoot(arena: std.mem.Allocator) !std.Io.Dir {
    var path: []const u8 = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    while (true) {
        const probe = try std.fs.path.join(arena, &.{ path, witness_root });
        if (std.Io.Dir.cwd().access(testing.io, probe, .{})) |_| return std.Io.Dir.cwd().openDir(testing.io, path, .{}) else |_| {}
        path = std.fs.path.dirname(path) orelse return error.FileNotFound;
    }
}

test "every circomlib witness golden names a fixture and agrees with its outcome" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var goldens = try root.openDir(testing.io, witness_root, .{ .iterate = true });
    defer goldens.close(testing.io);
    const CaseFile = struct { case_id: []const u8, mode: []const u8, flags: ?[]const u8 = null, provenance: []const u8 };
    const Outcome = struct {
        case_id: []const u8,
        mode: []const u8,
        flags: ?[]const u8 = null,
        repetitions: u32,
        exit_code: u8,
        @"error": ?[]const u8,
        wasm_sha256: []const u8,
        wtns_sha256: ?[]const u8,
        wtns_bytes: u64,
    };
    var totals = struct { cases: u32 = 0, o2: u32 = 0, variants: u32 = 0, accepted: u32 = 0, by_digest: u32 = 0, rejected: u32 = 0 }{};
    var covered: [cases.len]bool = @splat(false);
    var iterator = goldens.iterate();
    while (try iterator.next(testing.io)) |entry| {
        errdefer std.debug.print("witness golden {s}\n", .{entry.name});
        try testing.expectEqual(std.Io.File.Kind.directory, entry.kind);
        var dir = try goldens.openDir(testing.io, entry.name, .{});
        defer dir.close(testing.io);
        const case = try std.json.parseFromSliceLeaky(CaseFile, arena, try dir.readFileAlloc(testing.io, "case.json", arena, .limited(1 << 20)), .{});
        const outcome = try std.json.parseFromSliceLeaky(Outcome, arena, try dir.readFileAlloc(testing.io, "outcome.json", arena, .limited(1 << 20)), .{});
        _ = try dir.readFileAlloc(testing.io, "input.json", arena, .limited(1 << 20));
        try testing.expectEqualStrings(entry.name, case.case_id);
        try testing.expectEqualStrings(entry.name, outcome.case_id);
        try testing.expectEqualStrings(case.mode, outcome.mode);
        try testing.expect(outcome.repetitions >= 3 and case.provenance.len > 0);
        const fixture = entry.name[0 .. std.mem.indexOfScalar(u8, entry.name, '.') orelse return error.TestUnexpectedResult];
        const index = for (cases, 0..) |known, at| {
            if (std.mem.eql(u8, known.id, fixture)) break at;
        } else return error.TestUnexpectedResult;
        // B38: `<fixture>.o2-<set>` runs an O1 fixture's input set under `--O2`, and `.o2r1-`, `.o2r2-` and
        // `.o2old-<set>` under `--O2` with the flags case.json and outcome.json name.
        const variants = [_]struct { []const u8, ?[]const u8 }{ .{ ".o2-", null }, .{ ".o2r1-", "--O2round 1" }, .{ ".o2r2-", "--O2round 2" }, .{ ".o2old-", "--use_old_simplification_heuristics" } };
        const variant = for (variants) |known| {
            if (std.mem.startsWith(u8, entry.name[fixture.len..], known[0])) break known;
        } else null;
        const o2 = variant != null;
        try testing.expectEqualStrings(if (o2) "O2" else if (cases[index].mode == .O0) "O0" else "O1", case.mode);
        if (o2) try testing.expect(cases[index].mode == .O1);
        const flags = if (variant) |known| known[1] else null;
        for ([_]?[]const u8{ case.flags, outcome.flags }) |recorded| {
            try testing.expectEqual(flags == null, recorded == null);
            if (flags) |expected| try testing.expectEqualStrings(expected, recorded.?);
        }
        covered[index] = true;
        totals.cases += 1;
        if (o2) {
            if (flags == null) totals.o2 += 1 else totals.variants += 1;
        }

        const wtns: ?[]const u8 = dir.readFileAlloc(testing.io, "witness.wtns", arena, .limited(witness_byte_limit + 1)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (outcome.@"error") |message| {
            try testing.expect(outcome.exit_code != 0 and message.len > 0 and wtns == null);
            try testing.expect(outcome.wtns_sha256 == null and outcome.wtns_bytes == 0);
            totals.rejected += 1;
            continue;
        }
        try testing.expectEqual(@as(u8, 0), outcome.exit_code);
        if (wtns) |bytes| {
            try testing.expect(bytes.len <= witness_byte_limit);
            try testing.expectEqual(outcome.wtns_bytes, @as(u64, bytes.len));
            try testing.expectEqualStrings(outcome.wtns_sha256.?, &digest(bytes));
            totals.accepted += 1;
        } else {
            // Only witnesses too large to commit are kept by digest.
            try testing.expect(outcome.wtns_bytes > witness_byte_limit and outcome.wtns_sha256.?.len == 64);
            totals.by_digest += 1;
        }
    }
    // Every fixture has at least one input set.
    for (cases, covered) |case, seen| {
        errdefer std.debug.print("no witness golden for {s}\n", .{case.id});
        try testing.expect(seen);
    }
    try testing.expectEqual(@as(u32, 556), totals.cases);
    try testing.expectEqual(@as(u32, 145), totals.o2);
    try testing.expectEqual(@as(u32, 121), totals.variants);
    try testing.expectEqual(@as(u32, 305), totals.accepted);
    try testing.expectEqual(@as(u32, 201), totals.by_digest);
    try testing.expectEqual(@as(u32, 50), totals.rejected);
}

/// C1 real-world corpora (`projects.json`, `tools/reference/real_corpora.py`), run by `zig build circomlib`.
const projects_json = @embedFile("projects.json");

/// `argv` with `extra` inserted before its first `at`, or after it when `after` is set.
fn spliced(arena: std.mem.Allocator, argv: []const []const u8, at: []const u8, after: bool, extra: []const []const u8) ![]const []const u8 {
    const index = for (argv, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, at)) break index + @intFromBool(after);
    } else return error.TestUnexpectedResult;
    return std.mem.concat(arena, []const u8, &.{ argv[0..index], extra, argv[index..] });
}

fn expectArgv(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

/// The other primes `real_corpora.py primes` records the real-world corpora at.
const real_primes = [_][]const u8{ "bls12377", "bls12381", "goldilocks", "grumpkin", "pallas", "secq256r1", "vesta" };

/// Checks a `projects-primes/NAME-cpp.json` record against `cases` (the `projects.json` cases): every case with a
/// C++ program, in order, with its `cpp` argv and `--prime NAME` and a capture, and nothing else. Prints nothing,
/// so a test can feed it a bad record; `why` names the first problem.
fn checkCppRecord(arena: std.mem.Allocator, projects: anytype, oracle_binary_sha256: []const u8, prime: []const u8, bytes: []const u8, why: *[]const u8) !void {
    const Digest = struct { sha256: []const u8, byte_length: u64 };
    const CppRecord = struct { record_version: u32, prime: []const u8, oracle_binary_sha256: []const u8, cases: []const struct { id: []const u8, argv: []const []const u8, reference: struct { exit_code: i32, outputs: []const struct { path: []const u8 }, built: ?bool = null, run: ?struct { exit_code: i32, wtns: ?Digest } = null } } };
    why.* = "not a C++ record";
    const cpp_record = try std.json.parseFromSliceLeaky(CppRecord, arena, bytes, .{ .ignore_unknown_fields = true });
    why.* = "another prime";
    if (!std.mem.eql(u8, prime, cpp_record.prime)) return error.TestUnexpectedResult;
    why.* = "another oracle binary";
    if (!std.mem.eql(u8, oracle_binary_sha256, cpp_record.oracle_binary_sha256)) return error.TestUnexpectedResult;
    var next: usize = 0;
    for (projects) |case| {
        const cpp = case.cpp orelse continue;
        why.* = try std.fmt.allocPrint(arena, "case {s} missing", .{case.id});
        if (next == cpp_record.cases.len) return error.TestUnexpectedResult;
        const entry = cpp_record.cases[next];
        next += 1;
        why.* = try std.fmt.allocPrint(arena, "case {s} where {s} belongs", .{ entry.id, case.id });
        if (!std.mem.eql(u8, case.id, entry.id)) return error.TestUnexpectedResult;
        why.* = try std.fmt.allocPrint(arena, "case {s}: argv is not the C++ argv with --prime {s}", .{ case.id, prime });
        const argv = try spliced(arena, cpp.argv, "-o", false, &.{ "--prime", prime });
        if (argv.len != entry.argv.len) return error.TestUnexpectedResult;
        for (argv, entry.argv) |want, got| if (!std.mem.eql(u8, want, got)) return error.TestUnexpectedResult;
        why.* = try std.fmt.allocPrint(arena, "case {s}: accepted without a build or outputs", .{case.id});
        if (entry.reference.exit_code == 0 and (entry.reference.built == null or entry.reference.outputs.len == 0)) return error.TestUnexpectedResult;
        why.* = try std.fmt.allocPrint(arena, "case {s}: built without a run", .{case.id});
        if ((entry.reference.built orelse false) and entry.reference.run == null) return error.TestUnexpectedResult;
    }
    why.* = try std.fmt.allocPrint(arena, "{d} cases beyond projects.json's", .{cpp_record.cases.len - next});
    if (next != cpp_record.cases.len) return error.TestUnexpectedResult;
}

test "a projects-primes C++ record out of step with projects.json fails the check" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Project = struct { id: []const u8, cpp: ?struct { argv: []const []const u8 } };
    const projects = [_]Project{
        .{ .id = "a", .cpp = .{ .argv = &.{ "a.circom", "--c", "--no_asm", "--O1", "-o", "out" } } },
        .{ .id = "b", .cpp = null },
        .{ .id = "c", .cpp = .{ .argv = &.{ "c.circom", "--c", "--no_asm", "--O2", "-o", "out" } } },
    };
    const entry_a = "{\"id\":\"a\",\"argv\":[\"a.circom\",\"--c\",\"--no_asm\",\"--O1\",\"--prime\",\"vesta\",\"-o\",\"out\"],\"reference\":{\"exit_code\":0,\"outputs\":[{\"path\":\"x\"}],\"built\":true,\"run\":{\"exit_code\":0,\"wtns\":null}}}";
    const entry_c = "{\"id\":\"c\",\"argv\":[\"c.circom\",\"--c\",\"--no_asm\",\"--O2\",\"--prime\",\"vesta\",\"-o\",\"out\"],\"reference\":{\"exit_code\":1,\"outputs\":[]}}";
    const record = struct {
        fn of(gpa: std.mem.Allocator, prime: []const u8, entries: []const []const u8) ![]const u8 {
            return std.fmt.allocPrint(gpa, "{{\"record_version\":1,\"prime\":\"{s}\",\"oracle_binary_sha256\":\"ab\",\"cases\":[{s}]}}", .{ prime, try std.mem.join(gpa, ",", entries) });
        }
    }.of;
    var why: []const u8 = "";
    try checkCppRecord(arena, &projects, "ab", "vesta", try record(arena, "vesta", &.{ entry_a, entry_c }), &why);
    const bad = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "another prime", "vesta", try record(arena, "pallas", &.{ entry_a, entry_c }) },
        .{ "another oracle binary", "vesta", try std.mem.replaceOwned(u8, arena, try record(arena, "vesta", &.{ entry_a, entry_c }), "\"ab\"", "\"cd\"") },
        .{ "case c missing", "vesta", try record(arena, "vesta", &.{entry_a}) },
        .{ "case c where a belongs", "vesta", try record(arena, "vesta", &.{ entry_c, entry_a }) },
        .{ "1 cases beyond projects.json's", "vesta", try record(arena, "vesta", &.{ entry_a, entry_c, entry_c }) },
        .{ "case a: argv is not the C++ argv with --prime vesta", "vesta", try record(arena, "vesta", &.{ try std.mem.replaceOwned(u8, arena, entry_a, "\"--prime\",\"vesta\",", ""), entry_c }) },
        .{ "case a: built without a run", "vesta", try record(arena, "vesta", &.{ try std.mem.replaceOwned(u8, arena, entry_a, ",\"run\":{\"exit_code\":0,\"wtns\":null}", ""), entry_c }) },
        .{ "case a: accepted without a build or outputs", "vesta", try record(arena, "vesta", &.{ try std.mem.replaceOwned(u8, arena, entry_a, "[{\"path\":\"x\"}]", "[]"), entry_c }) },
        .{ "not a C++ record", "vesta", "{\"cases\":[]}" },
    };
    for (bad) |case| {
        const want, const prime, const bytes = case;
        if (checkCppRecord(arena, &projects, "ab", prime, bytes, &why)) |_| return error.TestUnexpectedResult else |_| {}
        try testing.expectEqualStrings(want, why);
    }
}

test "every real-world corpus case names recorded files, a reference capture and an argv for its entry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Digest = struct { sha256: []const u8, byte_length: u64 };
    const Outputs = struct { exit_code: ?i32 = null, outputs: []const struct { path: []const u8, sha256: []const u8, byte_length: u64 } };
    const Run = struct { argv: []const []const u8, reference: ?Outputs = null };
    const Reference = struct { exit_code: i32, r1cs: ?Digest, sym: ?Digest, wasm: ?Digest, witness: ?struct { exit_code: i32, wtns: ?Digest } = null };
    const Record = struct {
        record_version: u32,
        oracle_binary_sha256: []const u8,
        repos: std.json.ArrayHashMap(struct { url: []const u8, commit: []const u8, license: []const u8, committed: bool }),
        files: []const struct { path: []const u8, sha256: []const u8, byte_length: u64, committed: bool },
        cases: []const struct {
            id: []const u8,
            entry: []const u8,
            mode: []const u8,
            files: []const []const u8,
            input: ?[]const u8,
            argv: []const []const u8,
            libs: []const []const u8,
            recorded: ?struct { problem: []const u8, follow_up: []const u8 },
            reference: ?Reference,
            ceremony: Run,
            wat: Run,
            cpp: ?struct { argv: []const []const u8, reference: ?struct { exit_code: i32, outputs: []const struct { path: []const u8 }, built: ?bool = null, run: ?struct { exit_code: i32, wtns: ?Digest } = null } = null } = null,
        },
    };
    const record = try std.json.parseFromSliceLeaky(Record, arena, projects_json, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(u32, 2), record.record_version);
    try testing.expect(std.mem.startsWith(u8, record.oracle_binary_sha256, "96b5c221"));
    // Only MIT sources are committed; GPL-3.0 ones are read from the clones by digest.
    for (record.repos.map.values()) |repo| try testing.expectEqual(std.mem.eql(u8, repo.license, "MIT"), repo.committed);

    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var known: std.StringHashMapUnmanaged(void) = .empty;
    for (record.files) |file| {
        errdefer std.debug.print("real corpus file {s}\n", .{file.path});
        try known.put(arena, file.path, {});
        if (!file.committed) continue;
        const bytes = try root.readFileAlloc(testing.io, try std.fmt.allocPrint(arena, "tests/corpus/real/projects/sources/{s}", .{file.path}), arena, .limited(1 << 24));
        try testing.expectEqualStrings(file.sha256, &digest(bytes));
        try testing.expectEqual(file.byte_length, @as(u64, bytes.len));
    }
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var witnesses: u32 = 0;
    for (record.cases) |case| {
        errdefer std.debug.print("real corpus case {s}\n", .{case.id});
        try testing.expect((try ids.fetchPut(arena, case.id, {})) == null);
        for (case.files) |path| try testing.expect(known.contains(path));
        try testing.expectEqualStrings(case.entry, case.argv[0]);
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "--{s}", .{case.mode}), case.argv[4]);
        const reference = case.reference orelse return error.TestUnexpectedResult;
        if (reference.exit_code == 0) try testing.expect(reference.r1cs != null and reference.sym != null and reference.wasm != null);
        if (case.input) |input| {
            try testing.expect(known.contains(input));
            if (reference.exit_code == 0) witnesses += @intFromBool(reference.witness != null);
        }
        if (case.recorded) |entry| try testing.expect(entry.problem.len > 0 and entry.follow_up.len > 0);
        // The ceremony runs the argv with the user's ceremony flags, `wat` with `--wat`, both captured.
        try expectArgv(try spliced(arena, case.argv, "--wasm", true, &.{ "--c", "--simplification_substitution" }), case.ceremony.argv);
        try testing.expect(case.ceremony.reference != null);
        try expectArgv(try spliced(arena, case.argv, "--wasm", true, &.{"--wat"}), case.wat.argv);
        try testing.expect(case.wat.reference != null);
        // A case with an input runs its C++ program: `--c --no_asm`, its mode and -l.
        try testing.expectEqual(case.input != null, case.cpp != null);
        if (case.cpp) |cpp| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(arena, &.{ case.entry, "--c", "--no_asm", try std.fmt.allocPrint(arena, "--{s}", .{case.mode}) });
            for (case.libs) |lib| try argv.appendSlice(arena, &.{ "-l", lib });
            try argv.appendSlice(arena, &.{ "-o", "out" });
            try expectArgv(argv.items, cpp.argv);
            const captured = cpp.reference orelse return error.TestUnexpectedResult;
            if (captured.exit_code == 0) try testing.expect(captured.built != null and captured.outputs.len > 0);
            if (captured.built orelse false) try testing.expect(captured.run != null);
        }
    }
    try testing.expect(witnesses > 0);

    // Every case at every other prime: the argv with `--prime NAME`, captured.
    for (real_primes) |prime| {
        errdefer std.debug.print("real corpus prime {s}\n", .{prime});
        const PrimeRecord = struct { record_version: u32, prime: []const u8, oracle_binary_sha256: []const u8, cases: []const struct { id: []const u8, argv: []const []const u8, reference: Reference } };
        const bytes = try root.readFileAlloc(testing.io, try std.fmt.allocPrint(arena, "tests/corpus/real/projects-primes/{s}.json", .{prime}), arena, .limited(1 << 26));
        const primed = try std.json.parseFromSliceLeaky(PrimeRecord, arena, bytes, .{ .ignore_unknown_fields = true });
        try testing.expectEqualStrings(prime, primed.prime);
        try testing.expectEqualStrings(record.oracle_binary_sha256, primed.oracle_binary_sha256);
        try testing.expectEqual(record.cases.len, primed.cases.len);
        for (record.cases, primed.cases) |case, entry| {
            try testing.expectEqualStrings(case.id, entry.id);
            try expectArgv(try spliced(arena, case.argv, "-o", false, &.{ "--prime", prime }), entry.argv);
            if (entry.reference.exit_code == 0) try testing.expect(entry.reference.r1cs != null and entry.reference.sym != null and entry.reference.wasm != null);
        }

        const cpp_path = try std.fmt.allocPrint(arena, "tests/corpus/real/projects-primes/{s}-cpp.json", .{prime});
        const cpp_bytes = try root.readFileAlloc(testing.io, cpp_path, arena, .limited(1 << 26));
        var why: []const u8 = "";
        checkCppRecord(arena, record.cases, record.oracle_binary_sha256, prime, cpp_bytes, &why) catch |err| {
            std.debug.print("real corpus C++ record {s}: {s}\n", .{ cpp_path, why });
            return err;
        };
    }
}
