//! B40a witness gate, `zig build cpp-witness`: compiles every case of the witness corpora (those of
//! `zig build wasm-witness`) with okcircom `--c --no_asm`, the case's mode and flags, builds `<stem>_cpp/`
//! with its own Makefile and runs the program on the case's input. The `.wtns` must match the digest of the
//! one Circom's wasm witness generator wrote (`outcome.json`); a case the reference rejects must exit
//! non-zero and write no witness (the C++ runtime words its errors differently from node's, so the text is
//! not compared). A case okcircom rejects naming a bucket is a gap and must write no `_cpp` folder; anything
//! else that differs is a failure. At BN128 the cases of `tests/corpus/wasm/improved`, which the reference
//! panics on (COMPATIBILITY.md section 9), have no reference outcome: the program's `.wtns` must equal
//! okcircom's `--wtns` byte for byte, which `zig build wasm-witness` checks against the `.r1cs`. `--prime NAME` runs the cases of `tests/witness/io/golden` at that prime
//! against `tests/witness/io/primes/NAME.json`; `--shard K/N` runs the cases whose position is K modulo N, and
//! several shards and primes may run at once. A missing clone fails the first circomlib case, naming the path.
//!
//! The native build only: `--no_asm`, since `fr.asm` is x86-64 nasm. `PREFIX/include` must hold
//! `nlohmann/json.hpp` and `gmp.h`, `PREFIX/lib` the GMP library; they reach the compiler through `CPATH` and
//! `LIBRARY_PATH`. The Makefile is run as written except that `CC` is `CXX -D_LONG_LONG_LIMB`: the generic
//! `fr.cpp` passes `uint64_t *` where GMP takes `mp_limb_t *`, which is `unsigned long` while macOS's
//! `uint64_t` is `unsigned long long`, so clang rejects it; the macro makes GMP's limb the same 64-bit type.
//! `main.o`, `calcwit.o` and `fr.o` are kept in WORK_DIR/objects by the digest of the compiler and its
//! `--version`, the Makefile, their sources and headers, and `gmp.h` and `nlohmann/json.hpp` under PREFIX,
//! so a case compiles only its own circuit.
//!
//! At every prime the real-world corpora's cases with an input (`tests/corpus/real/projects.json`) run last when
//! the circomlib clone exists, each through its `cpp` run (`projects.zig`): the `--c --no_asm` output by digest, then
//! this build of it and the program, whose exit code and `.wtns` must be those of the pinned circom's own
//! program. Their GPL-3.0 sources come from the clones under REAL_SRC (default `real-src` beside the clone).
//!
//! Both floors hold an unsharded unfiltered run. `--totals DIR` also writes a run's totals to
//! `DIR/<prime>-<K>-of-<N>.json`, and `--shard-sum DIR [--prime NAME]` runs nothing: it checks that DIR holds
//! every shard of one N from this okcircom, none failing, and their summed witness_exact and real corpora
//! exact against the floors.
//!
//! `--quick` runs only `quick_cases` and the real corpora case `quick_real`, at BN128, for routine gating: no floor,
//! but every one of them must run and match.
//!
//!   cpp-witness OKCIRCOM REPO_ROOT CIRCOMLIB MAKE CXX PREFIX WORK_DIR [FILTER] [--prime NAME] [--shard K/N] [--totals DIR]
//!   cpp-witness OKCIRCOM REPO_ROOT CIRCOMLIB MAKE CXX PREFIX WORK_DIR --shard-sum DIR [--prime NAME]
//!   cpp-witness OKCIRCOM REPO_ROOT CIRCOMLIB MAKE CXX PREFIX WORK_DIR --quick
const std = @import("std");
const projects = @import("projects");

const Dir = std.Io.Dir;

const Outcome = struct { case_id: []const u8, mode: []const u8, flags: ?[]const u8 = null, exit_code: u8, @"error": ?[]const u8, wtns_sha256: ?[]const u8 };
const Record = struct { prime: []const u8, cases: []const Outcome };
const Manifest = struct { sources: []const struct { file: struct { path: []const u8 } } };
/// One run's totals as `--totals` writes them; `real` says whether the real-world corpora ran.
const ShardTotals = struct { prime: []const u8, shard: usize, shards: usize, okcircom_sha256: []const u8, witness_exact: u32, failures: u32, real: bool, real_exact: u32, real_failures: u32 };

/// The fewest cases whose witness matches; a change that loses one fails the gate.
const minimum_exact = 930;

/// The fewest cases whose witness matches at each other prime (`--prime`).
const minimum_exact_at = [_]struct { []const u8, u32 }{
    .{ "bls12377", 151 },
    .{ "bls12381", 151 },
    .{ "goldilocks", 151 },
    .{ "grumpkin", 151 },
    .{ "pallas", 151 },
    .{ "secq256r1", 151 },
    .{ "vesta", 151 },
};

/// The cases the reference panics on: `case.json` holds the mode, `input.json` the input.
const improved_corpus = "tests/corpus/wasm/improved";

/// The `improved` cases there; a change that loses one fails the gate.
const minimum_improved = 22;

/// The fewest real-world corpus cases whose program and witness match the reference's, at every prime.
const minimum_real_exact = 31;

/// `--quick`'s cases: each witness corpus, accepted and rejected inputs, and each kind of `reference_cpp` entry.
const quick_cases = [_][]const u8{
    "aliascheck_o0.p",
    "babyjub_add_o1.o2-b8_g",
    "arith_basic_o0",
    "bus_alias_o1",
    "checks_assert_o1",
    "custom_extern_c_o1",
    "custom_tags_o1",
    "io_bom_o1",
    "io_missing_o1",
    "runtime_recursion_o1",
    "runtime_unknown_index_range_o1",
    "unknown_switch_arrays_o0",
    "arith_basic_o1.o2",
    "inline_main_parallel_o1",
    "shadow_block_o1",
    "unknown_returns_o0",
    "moved_loop_values_o1",
    "no_init_components_o1",
};

comptime {
    for (quick_cases, 0..) |name, index| for (quick_cases[0..index]) |earlier| if (std.mem.eql(u8, name, earlier)) @compileError("--quick case " ++ name ++ " is listed twice");
}

/// `--quick`'s real-world corpora case.
const quick_real = "ml_batchnorm_o2";

/// What Circom's own `--c --no_asm` program did where it parts from its wasm witness generator.
const Differs = union(enum) {
    /// The build fails: the `extern_c` function nobody defines is missing at the link (at goldilocks
    /// the circuit's code already fails to compile, naming a `circuitConstants` the 64-bit files lack), or
    /// a `parallel` main template's code calls the `_create` and `_run` only its `_parallel` forms exist for, or
    /// each read of a whole signal of a mixed component array through an unknown index declares the same
    /// `size_src_store` map again in one scope.
    no_build,
    /// The program aborts (input it rejects, a negative JSON number, a component run before its inputs).
    aborts,
    /// It writes this witness where node rejects the input.
    witness: []const u8,
    /// It writes a witness the gate does not compare: one that varies between runs (a read past an
    /// array), or a `witness` case at a prime other than BN128.
    unstable,
};

/// Cases whose reference C++ program differs from the wasm outcome, found by building the pinned circom's
/// `--c --no_asm` output (identical to okcircom's for each) and running it. The O2 variants
/// `<golden>.<variant>` behave as their golden.
const reference_cpp = [_]Listed{
    .{ "bus_alias_o1", .aborts },
    .{ "custom_extern_c_o1", .no_build },
    .{ "inline_main_parallel_o0", .no_build },
    .{ "inline_main_parallel_o1", .no_build },
    .{ "io_bad_string_o1", .{ .witness = "4074a0d6d5c141d5832d2149ea1193830b42859d8401eb1448d3cb60d971509b" } },
    .{ "io_bom_o1", .{ .witness = "17211e4cf365f6913fd600b8c71045415b49fee44caa43021200f3e930d2e7a9" } },
    .{ "io_fraction_o1", .{ .witness = "f9bd0ba92b9298f68cf44b1675006d8b04c6ad6c69dc54a2a8b64988e982854e" } },
    .{ "io_half_boundary_o1", .aborts },
    .{ "io_half_boundary_above_o1", .aborts },
    .{ "io_mixed_types_o1", .{ .witness = "17211e4cf365f6913fd600b8c71045415b49fee44caa43021200f3e930d2e7a9" } },
    .{ "io_numbers_o1", .aborts },
    .{ "io_values_o1", .aborts },
    .{ "no_inputs_o1", .aborts },
    .{ "runtime_arrays_function_o1", .aborts },
    .{ "runtime_bus_runtime_o0", .aborts },
    .{ "runtime_buses_o1", .aborts },
    .{ "runtime_compound_o0", .aborts },
    .{ "runtime_div_field_zero_o1", .aborts },
    .{ "runtime_log_o1", .aborts },
    .{ "runtime_log_separators_o0", .aborts },
    .{ "runtime_operators_negative_o0", .aborts },
    .{ "runtime_operators_negative_o1", .aborts },
    .{ "runtime_operators_negative_shift_o1", .aborts },
    .{ "runtime_policy_child_never_runs_o0", .aborts },
    .{ "runtime_policy_child_never_runs_o1", .aborts },
    .{ "runtime_unknown_index_range_o1", .unstable },
    .{ "unknown_mixed_index_first_o1", .no_build },
    .{ "unknown_mixed_index_o0", .no_build },
    .{ "unknown_mixed_index_o1", .no_build },
};

const Listed = struct { []const u8, Differs };

/// At goldilocks the 64-bit runtime divides by zero without trapping and gets 0, where wasm traps; these
/// take precedence over `reference_cpp` there.
const goldilocks_cpp = [_]Listed{
    .{ "runtime_int_div_zero_o0", .{ .witness = "738e6f59f180c7ca5e37f09f4f09d2ca7d85659421a928b63ddd211407ffdaeb" } },
    .{ "runtime_int_div_zero_o1", .{ .witness = "be8a926bc3a8056381eb0868182f1f6a9410849ff43ea37c3ca903e94efd3a34" } },
    .{ "runtime_mod_zero_function_o0", .{ .witness = "10f72df05deb452d56d0e166701f61a6469bd0f2c46accddea5eff71f8527cca" } },
    .{ "runtime_mod_zero_function_o1", .{ .witness = "40934258fea94b39cc40d8d125d0aff4afe79ed7fb0eafaf3ea11f40e9d1ad04" } },
};

comptime {
    @setEvalBranchQuota(10_000);
    for ([_]struct { []const u8, []const Listed }{ .{ "reference_cpp", &reference_cpp }, .{ "goldilocks_cpp", &goldilocks_cpp } }) |list| for (list[1], 0..) |entry, index| for (list[1][0..index]) |earlier| {
        if (std.mem.eql(u8, entry[0], earlier[0])) @compileError("duplicate case id " ++ entry[0] ++ " in " ++ list[0]);
    };
}

fn differs(name: []const u8, prime: []const u8) ?Differs {
    const golden = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    if (std.mem.eql(u8, prime, "goldilocks")) for (goldilocks_cpp) |entry| if (std.mem.eql(u8, entry[0], golden)) return entry[1];
    for (reference_cpp) |entry| if (std.mem.eql(u8, entry[0], golden)) {
        // The witness digests are BN128's; at another prime such a case only has to write one.
        if (!std.mem.eql(u8, prime, "bn128") and entry[1] == .witness) return .unstable;
        return entry[1];
    };
    return null;
}

const corpora = [_][]const u8{ "tests/corpus/real/circomlib/witness", "tests/witness/io/golden", o2_corpus, "tests/features/arrays/witness", "tests/features/functions/witness", "tests/features/functions/moved", "tests/features/buses/witness", "tests/witness/io/no_init" };

/// Holds the O2 outcomes of `tests/witness/io/golden` cases: `<golden>.<variant>` takes its sources and input
/// from `tests/witness/io/golden/<golden>`.
const o2_corpus = "tests/witness/io/o2";

/// Circom names the outputs of a `main.circom` `main_c` under `--c`.
const folder = "build/main_c_cpp";
const program = "main_c";

/// The sources every circuit of a prime shares, built once.
const shared = [_][]const u8{ "main", "calcwit", "fr" };
const headers = [_][]const u8{ "circom.hpp", "calcwit.hpp", "fr.hpp" };

/// How long a witness program may run.
const run_seconds = 600;

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// Copies a case's sources into `stage`: its own `sources/`, or for a circomlib case those its fixture's
/// manifest names, the circomlib ones from the clone.
fn stage(arena: std.mem.Allocator, io: std.Io, repo: Dir, library: ?Dir, corpus: []const u8, name: []const u8, dir: Dir) !void {
    const source_dir = if (std.mem.eql(u8, corpus, o2_corpus))
        try std.fs.path.join(arena, &.{ "tests/witness/io/golden", name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse return error.InvalidCase] })
    else
        try std.fs.path.join(arena, &.{ corpus, name });
    var case_dir = try repo.openDir(io, source_dir, .{});
    defer case_dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "input.json", .data = try case_dir.readFileAlloc(io, "input.json", arena, .limited(1 << 26)) });
    try dir.createDirPath(io, "build");
    if (!std.mem.startsWith(u8, corpus, "tests/corpus/real/")) {
        try dir.createDirPath(io, "sources");
        try dir.writeFile(io, .{ .sub_path = "sources/main.circom", .data = try case_dir.readFileAlloc(io, "sources/main.circom", arena, .limited(1 << 24)) });
        return;
    }
    const fixture = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    var source = try repo.openDir(io, try std.fs.path.join(arena, &.{ "tests/corpus/real/circomlib/fixtures", fixture }), .{});
    defer source.close(io);
    const plan = try std.json.parseFromSliceLeaky(Manifest, arena, try source.readFileAlloc(io, "manifest.json", arena, .limited(1 << 22)), .{ .ignore_unknown_fields = true });
    for (plan.sources) |entry| {
        const path = entry.file.path;
        const bytes = if (std.mem.startsWith(u8, path, "circomlib/"))
            try (library orelse return error.CircomlibRequired).readFileAlloc(io, path["circomlib/".len..], arena, .limited(1 << 24))
        else
            try source.readFileAlloc(io, path, arena, .limited(1 << 24));
        if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
    }
}

/// The digest of the compiler's `--version` output, `PREFIX` and the `gmp.h` and `nlohmann/json.hpp` under it,
/// which every object includes.
fn toolchainKey(arena: std.mem.Allocator, io: std.Io, cxx: []const u8, prefix: []const u8) ![64]u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    const version = try std.process.run(arena, io, .{ .argv = &.{ cxx, "--version" }, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) });
    if (!version.term.success()) {
        std.debug.print("cpp-witness: {s} --version failed: {s}\n", .{ cxx, version.stderr });
        std.process.exit(1);
    }
    hash.update(version.stdout);
    hash.update(&.{0});
    hash.update(prefix);
    for ([_][]const u8{ "include/gmp.h", "include/nlohmann/json.hpp" }) |header| {
        hash.update(&.{0});
        hash.update(Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ prefix, header }), arena, .limited(1 << 26)) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        });
    }
    var sum: [32]u8 = undefined;
    hash.final(&sum);
    return std.fmt.bytesToHex(sum, .lower);
}

/// The name a shared object is kept under: the digest of the compiler and its version, the prefix's headers,
/// the Makefile (its flags), its source and every header the Makefile makes it depend on.
fn objectKey(arena: std.mem.Allocator, io: std.Io, cpp: Dir, cc: []const u8, toolchain_key: []const u8, name: []const u8) !?[64]u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    hash.update(cc);
    hash.update(&.{0});
    hash.update(toolchain_key);
    hash.update(&.{0});
    hash.update(cpp.readFileAlloc(io, "Makefile", arena, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    });
    hash.update(&.{0});
    const source = cpp.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.cpp", .{name}), arena, .limited(1 << 26)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    hash.update(source);
    for (headers) |header| {
        hash.update(&.{0});
        hash.update(cpp.readFileAlloc(io, header, arena, .limited(1 << 26)) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        });
    }
    var sum: [32]u8 = undefined;
    hash.final(&sum);
    return std.fmt.bytesToHex(sum, .lower);
}

/// Runs a `_cpp` folder's Makefile, with `main.o`, `calcwit.o` and `fr.o` taken from and kept in `objects`.
const Builder = struct {
    objects: Dir,
    make: []const u8,
    cc: []const u8,
    toolchain_key: []const u8,
    environ: *const std.process.Environ.Map,
    stage_name: []const u8,

    fn build(context: *anyopaque, scratch: std.mem.Allocator, io: std.Io, sources: Dir) anyerror!bool {
        const self: *Builder = @ptrCast(@alignCast(context));
        return (try self.run(scratch, io, sources)).term.success();
    }

    fn run(self: *Builder, scratch: std.mem.Allocator, io: std.Io, sources: Dir) !std.process.RunResult {
        var keys: [shared.len]?[64]u8 = undefined;
        var cached: [shared.len]bool = @splat(false);
        for (shared, &keys, &cached) |object, *key, *hit| {
            key.* = try objectKey(scratch, io, sources, self.cc, self.toolchain_key, object);
            const digest = key.* orelse continue;
            const bytes = self.objects.readFileAlloc(io, try std.fmt.allocPrint(scratch, "{s}.o", .{&digest}), scratch, .limited(1 << 28)) catch |e| switch (e) {
                error.FileNotFound => continue,
                else => return e,
            };
            try sources.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(scratch, "{s}.o", .{object}), .data = bytes });
            hit.* = true;
        }
        const built = try std.process.run(scratch, io, .{
            .argv = &.{ self.make, self.cc },
            .cwd = .{ .dir = sources },
            .environ_map = self.environ,
            .stdout_limit = .limited(1 << 26),
            .stderr_limit = .limited(1 << 26),
        });
        if (!built.term.success()) return built;
        for (shared, keys, cached) |object, key, hit| {
            const digest = key orelse continue;
            if (hit) continue;
            const bytes = try sources.readFileAlloc(io, try std.fmt.allocPrint(scratch, "{s}.o", .{object}), scratch, .limited(1 << 28));
            const staged = try std.fmt.allocPrint(scratch, "{s}.o.{s}", .{ &digest, self.stage_name });
            try self.objects.writeFile(io, .{ .sub_path = staged, .data = bytes });
            try self.objects.rename(staged, self.objects, try std.fmt.allocPrint(scratch, "{s}.o", .{&digest}), io);
        }
        return built;
    }
};

/// Runs one case of `improved_corpus`; the reason it fails, or null.
fn improvedCase(arena: std.mem.Allocator, io: std.Io, repo: Dir, dir: Dir, exe: []const u8, builder: *Builder, name: []const u8) !?[]const u8 {
    var case_dir = try repo.openDir(io, try std.fs.path.join(arena, &.{ improved_corpus, name }), .{});
    defer case_dir.close(io);
    const case = try std.json.parseFromSliceLeaky(struct { case_id: []const u8, mode: []const u8 }, arena, try case_dir.readFileAlloc(io, "case.json", arena, .limited(1 << 20)), .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, case.case_id, name)) return try std.fmt.allocPrint(arena, "case_id {s} differs from its directory", .{case.case_id});
    try dir.writeFile(io, .{ .sub_path = "input.json", .data = try case_dir.readFileAlloc(io, "input.json", arena, .limited(1 << 26)) });
    try dir.createDirPath(io, "sources");
    try dir.writeFile(io, .{ .sub_path = "sources/main.circom", .data = try case_dir.readFileAlloc(io, "sources/main.circom", arena, .limited(1 << 24)) });
    try dir.createDirPath(io, "build");
    const compile = try std.process.run(arena, io, .{
        .argv = &.{ exe, "sources/main.circom", "--c", "--no_asm", try std.fmt.allocPrint(arena, "--{s}", .{case.mode}), "--wtns", "input.json", "-o", "build" },
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(1 << 26),
        .stderr_limit = .limited(1 << 26),
    });
    if (!compile.term.success()) return try std.fmt.allocPrint(arena, "compile failed\n{s}", .{compile.stderr});
    var sources = try dir.openDir(io, folder, .{});
    defer sources.close(io);
    const built = try builder.run(arena, io, sources);
    if (!built.term.success()) return try std.fmt.allocPrint(arena, "make failed\n{s}{s}", .{ built.stdout, built.stderr[0..@min(built.stderr.len, 4096)] });
    const run = try std.process.run(arena, io, .{
        .argv = &.{ folder ++ "/" ++ program, "input.json", "witness.wtns" },
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(1 << 26),
        .stderr_limit = .limited(1 << 26),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(run_seconds), .clock = .awake } },
    });
    if (!run.term.success()) return try std.fmt.allocPrint(arena, "{s} failed ({any})\n{s}", .{ program, run.term, run.stderr });
    const wtns = try dir.readFileAlloc(io, "witness.wtns", arena, .limited(1 << 30));
    if (!std.mem.eql(u8, wtns, try dir.readFileAlloc(io, "build/" ++ program ++ ".wtns", arena, .limited(1 << 30)))) return "witness.wtns differs from okcircom's --wtns";
    return null;
}

fn floorAt(prime: []const u8) u32 {
    if (std.mem.eql(u8, prime, "bn128")) return minimum_exact;
    for (minimum_exact_at) |entry| if (std.mem.eql(u8, entry[0], prime)) return entry[1];
    return 0;
}

/// `--shard-sum`: adds up the totals `--totals` wrote for `prime` and checks them against its floors.
fn shardSum(arena: std.mem.Allocator, io: std.Io, path: []const u8, prime: []const u8, okcircom_sha256: []const u8) !void {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        std.debug.print("cpp-witness: no totals at {s} ({t})\n", .{ path, err });
        std.process.exit(1);
    };
    defer dir.close(io);
    var shards: ?usize = null;
    var seen: std.DynamicBitSetUnmanaged = .{};
    var sum = struct { exact: u32 = 0, failures: u32 = 0, real: usize = 0, real_exact: u32 = 0, real_failures: u32 = 0 }{};
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, prime) or !std.mem.startsWith(u8, entry.name[prime.len..], "-") or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const totals = try std.json.parseFromSliceLeaky(ShardTotals, arena, try dir.readFileAlloc(io, entry.name, arena, .limited(1 << 16)), .{});
        const problem: ?[]const u8 = if (!std.mem.eql(u8, totals.prime, prime))
            "another prime"
        else if (!std.mem.eql(u8, totals.okcircom_sha256, okcircom_sha256))
            "another okcircom build"
        else if (shards != null and shards.? != totals.shards)
            "another shard count"
        else if (totals.shard >= totals.shards or (seen.bit_length != 0 and seen.isSet(totals.shard)))
            "a repeated shard"
        else
            null;
        if (problem) |what| {
            std.debug.print("cpp-witness: {s}/{s} is from {s}; rerun the shards into an empty directory\n", .{ path, entry.name, what });
            std.process.exit(1);
        }
        if (shards == null) {
            shards = totals.shards;
            seen = try .initEmpty(arena, totals.shards);
        }
        seen.set(totals.shard);
        sum.exact += totals.witness_exact;
        sum.failures += totals.failures;
        if (totals.real) sum.real += 1;
        sum.real_exact += totals.real_exact;
        sum.real_failures += totals.real_failures;
    }
    const count = shards orelse 0;
    std.debug.print("cpp-witness {s} shard sum: shards={d}/{d} witness_exact={d} failures={d} real_exact={d} real_failures={d}\n", .{ prime, seen.count(), count, sum.exact, sum.failures, sum.real_exact, sum.real_failures });
    if (count == 0 or seen.count() != count) {
        std.debug.print("cpp-witness: {s} lacks shards of {s}\n", .{ path, prime });
        std.process.exit(1);
    }
    if (sum.failures != 0 or sum.real_failures != 0) std.process.exit(1);
    if (sum.real != count or sum.real_exact < minimum_real_exact) {
        std.debug.print("cpp-witness: real corpora exact={d} over {d} of {d} shards is below the floor {d}\n", .{ sum.real_exact, sum.real, count, minimum_real_exact });
        std.process.exit(1);
    }
    if (sum.exact < floorAt(prime)) {
        std.debug.print("cpp-witness: witness_exact={d} is below the floor {d}\n", .{ sum.exact, floorAt(prime) });
        std.process.exit(1);
    }
}

fn usage() noreturn {
    std.log.err("usage: cpp-witness OKCIRCOM REPO_ROOT CIRCOMLIB MAKE CXX PREFIX WORK_DIR [FILTER] [--prime NAME] [--shard K/N] [--totals DIR] | --shard-sum DIR [--prime NAME] | --quick", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 8) usage();
    const cwd = Dir.cwd();
    const exe = try cwd.realPathFileAlloc(io, args[1], arena);
    var repo = try cwd.openDir(io, args[2], .{});
    defer repo.close(io);
    var library: ?Dir = cwd.openDir(io, args[3], .{}) catch null;
    defer if (library) |*l| l.close(io);
    const make = args[4];
    const cc = try std.fmt.allocPrint(arena, "CC={s} -D_LONG_LONG_LIMB", .{args[5]});
    const prefix = args[6];
    try cwd.createDirPath(io, args[7]);
    var work = try cwd.openDir(io, args[7], .{});
    defer work.close(io);
    try work.createDirPath(io, "objects");
    var objects = try work.openDir(io, "objects", .{});
    defer objects.close(io);
    var filter: ?[]const u8 = null;
    var prime: []const u8 = "bn128";
    var shard: usize = 0;
    var shards: usize = 1;
    var totals_dir: ?[]const u8 = null;
    var sum_dir: ?[]const u8 = null;
    var quick = false;
    var rest: usize = 8;
    while (rest < args.len) : (rest += 1) {
        if (std.mem.eql(u8, args[rest], "--quick")) {
            quick = true;
        } else if (std.mem.eql(u8, args[rest], "--prime") and rest + 1 < args.len) {
            rest += 1;
            prime = args[rest];
        } else if (std.mem.eql(u8, args[rest], "--totals") and rest + 1 < args.len) {
            rest += 1;
            totals_dir = args[rest];
        } else if (std.mem.eql(u8, args[rest], "--shard-sum") and rest + 1 < args.len) {
            rest += 1;
            sum_dir = args[rest];
        } else if (std.mem.eql(u8, args[rest], "--shard") and rest + 1 < args.len) {
            rest += 1;
            const slash = std.mem.indexOfScalar(u8, args[rest], '/') orelse usage();
            shard = std.fmt.parseUnsigned(usize, args[rest][0..slash], 10) catch usage();
            shards = std.fmt.parseUnsigned(usize, args[rest][slash + 1 ..], 10) catch usage();
            if (shards == 0 or shard >= shards) usage();
        } else if (filter == null) filter = args[rest] else usage();
    }
    // Totals of a filtered run cannot count toward the floors.
    if (totals_dir != null and filter != null) usage();
    if (quick and (filter != null or totals_dir != null or sum_dir != null or shards != 1 or !std.mem.eql(u8, prime, "bn128"))) usage();
    const okcircom_sha256 = hexDigest(try cwd.readFileAlloc(io, exe, arena, .limited(1 << 31)));
    if (sum_dir) |path| {
        if (filter != null or totals_dir != null or shards != 1) usage();
        return shardSum(arena, io, path, prime, &okcircom_sha256);
    }
    // Shards and primes may run side by side: each stages in its own directory and renames an object into place.
    const stage_name = try std.fmt.allocPrint(arena, "stage-{s}-{d}", .{ prime, shard });
    var environ = try init.environ_map.clone(arena);
    try environ.put("CPATH", try std.fs.path.join(arena, &.{ prefix, "include" }));
    try environ.put("LIBRARY_PATH", try std.fs.path.join(arena, &.{ prefix, "lib" }));
    const toolchain_key = try toolchainKey(arena, io, args[5], prefix);
    var builder: Builder = .{ .objects = objects, .make = make, .cc = cc, .toolchain_key = &toolchain_key, .environ = &environ, .stage_name = stage_name };
    const bn128 = std.mem.eql(u8, prime, "bn128");
    var record: ?Record = null;
    if (!bn128) {
        const path = try std.fmt.allocPrint(arena, "tests/witness/io/primes/{s}.json", .{prime});
        record = try std.json.parseFromSliceLeaky(Record, arena, try repo.readFileAlloc(io, path, arena, .limited(1 << 26)), .{ .ignore_unknown_fields = true });
        var seen_entries: std.StringHashMapUnmanaged(void) = .empty;
        for (record.?.cases) |entry| if (try seen_entries.fetchPut(arena, entry.case_id, {}) != null) {
            std.debug.print("FAIL duplicate case id {s} in {s}\n", .{ entry.case_id, path });
            std.process.exit(1);
        };
    }
    var position: usize = 0;

    var totals = struct { cases: u32 = 0, built: u32 = 0, exact: u32 = 0, rejected: u32 = 0, listed: u32 = 0, gaps: u32 = 0, improved: u32 = 0, failures: u32 = 0 }{};
    // Only `tests/witness/io/golden` has records at the other primes.
    const listed: []const []const u8 = if (bn128) &corpora else corpora[1..2];
    // Every corpus is listed before any case runs, so a case directory in two corpora fails up front.
    const listings = try arena.alloc(std.ArrayList([]const u8), listed.len);
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (listed, listings) |corpus, *names| {
        names.* = .empty;
        var listing = try repo.openDir(io, corpus, .{ .iterate = true });
        defer listing.close(io);
        var it = listing.iterate();
        while (try it.next(io)) |entry| if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, l: []const u8, r: []const u8) bool {
                return std.mem.lessThan(u8, l, r);
            }
        }.less);
        for (names.items) |name| if (try seen.fetchPut(arena, name, corpus)) |first| {
            std.debug.print("FAIL duplicate case id {s} (in {s} and {s})\n", .{ name, first.value, corpus });
            std.process.exit(1);
        };
        // At BN128 each case's `outcome.json` must name its own directory, as circomlib-witness checks.
        if (bn128) for (names.items) |name| {
            const path = try std.fs.path.join(arena, &.{ corpus, name, "outcome.json" });
            const recorded = try std.json.parseFromSliceLeaky(struct { case_id: []const u8 }, arena, try repo.readFileAlloc(io, path, arena, .limited(1 << 20)), .{ .ignore_unknown_fields = true });
            if (!std.mem.eql(u8, recorded.case_id, name)) {
                std.debug.print("FAIL {s}: case_id {s} differs from its directory\n", .{ path, recorded.case_id });
                std.process.exit(1);
            }
        };
    }
    if (quick) for (quick_cases) |name| if (!seen.contains(name)) {
        std.debug.print("cpp-witness: --quick case {s} is in no witness corpus\n", .{name});
        std.process.exit(1);
    };
    for (listed, listings) |corpus, names| {
        for (names.items) |name| {
            if (filter) |f| if (std.mem.indexOf(u8, name, f) == null) continue;
            if (quick and for (quick_cases) |q| {
                if (std.mem.eql(u8, q, name)) break false;
            } else true) continue;
            if (std.mem.startsWith(u8, corpus, "tests/corpus/real/") and library == null) {
                std.debug.print("cpp-witness: no circomlib clone at {s} for {s}; pass -Dcircomlib=PATH\n", .{ args[3], name });
                std.process.exit(1);
            }
            position += 1;
            if ((position - 1) % shards != shard) continue;
            totals.cases += 1;
            var case_arena: std.heap.ArenaAllocator = .init(gpa);
            defer case_arena.deinit();
            const scratch = case_arena.allocator();
            const outcome = if (record) |r| for (r.cases) |entry| {
                if (std.mem.eql(u8, entry.case_id, name)) break entry;
            } else {
                totals.failures += 1;
                std.debug.print("FAIL {s}: not in the {s} record\n", .{ name, prime });
                continue;
            } else try std.json.parseFromSliceLeaky(Outcome, scratch, try repo.readFileAlloc(io, try std.fs.path.join(scratch, &.{ corpus, name, "outcome.json" }), scratch, .limited(1 << 20)), .{ .ignore_unknown_fields = true });
            work.deleteTree(io, stage_name) catch {};
            try work.createDirPath(io, stage_name);
            var dir = try work.openDir(io, stage_name, .{});
            defer dir.close(io);
            try stage(scratch, io, repo, library, corpus, name, dir);
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(scratch, &.{ exe, "sources/main.circom", "--c", "--no_asm", try std.fmt.allocPrint(scratch, "--{s}", .{outcome.mode}) });
            if (outcome.flags) |flags| {
                var words = std.mem.tokenizeScalar(u8, flags, ' ');
                while (words.next()) |word| try argv.append(scratch, word);
            }
            try argv.appendSlice(scratch, &.{ "--prime", prime, "-l", args[3], "-o", "build" });
            const compile = try std.process.run(scratch, io, .{
                .argv = argv.items,
                .cwd = .{ .dir = dir },
                .stdout_limit = .limited(1 << 26),
                .stderr_limit = .limited(1 << 26),
            });
            const compiled = switch (compile.term) {
                .exited => |code| code == 0,
                else => false,
            };
            var cpp = dir.openDir(io, folder, .{}) catch null;
            defer if (cpp) |*d| d.close(io);
            if (!compiled) {
                if (std.mem.indexOf(u8, compile.stderr, "not implemented yet (owner B") != null and cpp == null) {
                    totals.gaps += 1;
                    continue;
                }
                totals.failures += 1;
                // The reference compiled every recorded case, so a refusal saying it panics is wrong.
                if (std.mem.indexOf(u8, compile.stderr, "error[UnsupportedFeature]: the reference panics on") != null) {
                    std.debug.print("FAIL {s}: refused as a reference panic, but the reference compiled it\n{s}\n", .{ name, compile.stderr });
                    continue;
                }
                std.debug.print("FAIL {s}: compile failed\n{s}\n", .{ name, compile.stderr });
                continue;
            }
            const sources = cpp orelse {
                totals.failures += 1;
                std.debug.print("FAIL {s}: no {s}\n", .{ name, folder });
                continue;
            };
            const built = try builder.run(scratch, io, sources);
            const reference = differs(name, prime);
            if (reference) |d| if (d == .no_build) {
                if (!built.term.success()) {
                    totals.listed += 1;
                    totals.exact += 1;
                } else {
                    totals.failures += 1;
                    std.debug.print("FAIL {s}: built, the reference's program does not\n", .{name});
                }
                continue;
            };
            if (!built.term.success()) {
                totals.failures += 1;
                std.debug.print("FAIL {s}: make failed\n{s}{s}\n", .{ name, built.stdout, built.stderr[0..@min(built.stderr.len, 4096)] });
                continue;
            }
            totals.built += 1;
            const run = std.process.run(scratch, io, .{
                .argv = &.{ folder ++ "/" ++ program, "input.json", "witness.wtns" },
                .cwd = .{ .dir = dir },
                .stdout_limit = .limited(1 << 26),
                .stderr_limit = .limited(1 << 26),
                .timeout = .{ .duration = .{ .raw = .fromSeconds(run_seconds), .clock = .awake } },
            }) catch |e| switch (e) {
                error.Timeout => {
                    totals.failures += 1;
                    std.debug.print("FAIL {s}: {s} ran over {d} s\n", .{ name, program, run_seconds });
                    continue;
                },
                else => return e,
            };
            const wtns = dir.readFileAlloc(io, "witness.wtns", scratch, .limited(1 << 30)) catch null;
            const why: ?[]const u8 = blk: {
                if (reference) |d| {
                    totals.listed += 1;
                    switch (d) {
                        .no_build => unreachable,
                        .aborts => if (run.term.success() or wtns != null) break :blk try std.fmt.allocPrint(scratch, "{s} did not abort as the reference's does", .{program}),
                        .witness => |expected| {
                            if (!run.term.success()) break :blk try std.fmt.allocPrint(scratch, "{s} failed ({any}), the reference's wrote a witness\n{s}", .{ program, run.term, run.stderr });
                            const got = wtns orelse break :blk "no witness.wtns";
                            if (!std.mem.eql(u8, &hexDigest(got), expected)) break :blk "witness.wtns differs from the reference program's";
                        },
                        .unstable => if (!run.term.success() or wtns == null) break :blk try std.fmt.allocPrint(scratch, "{s} wrote no witness, the reference's does", .{program}),
                    }
                    break :blk null;
                }
                if (outcome.wtns_sha256) |expected| {
                    if (!run.term.success()) break :blk try std.fmt.allocPrint(scratch, "{s} failed ({any}), the reference wrote a witness\n{s}", .{ program, run.term, run.stderr });
                    const got = wtns orelse break :blk "no witness.wtns";
                    if (!std.mem.eql(u8, &hexDigest(got), expected)) break :blk "witness.wtns differs";
                } else {
                    if (run.term.success()) break :blk try std.fmt.allocPrint(scratch, "{s} succeeded, the reference failed: {s}", .{ program, outcome.@"error" orelse "" });
                    if (wtns != null) break :blk "a rejected run wrote witness.wtns";
                    totals.rejected += 1;
                }
                break :blk null;
            };
            if (why) |reason| {
                totals.failures += 1;
                std.debug.print("FAIL {s}: {s}\n", .{ name, reason });
                continue;
            }
            totals.exact += 1;
        }
    }
    if (bn128 and !quick) {
        var names: std.ArrayList([]const u8) = .empty;
        var listing = try repo.openDir(io, improved_corpus, .{ .iterate = true });
        defer listing.close(io);
        var it = listing.iterate();
        while (try it.next(io)) |entry| if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, l: []const u8, r: []const u8) bool {
                return std.mem.lessThan(u8, l, r);
            }
        }.less);
        for (names.items) |name| {
            if (filter) |f| if (std.mem.indexOf(u8, name, f) == null) continue;
            position += 1;
            if ((position - 1) % shards != shard) continue;
            totals.cases += 1;
            var case_arena: std.heap.ArenaAllocator = .init(gpa);
            defer case_arena.deinit();
            work.deleteTree(io, stage_name) catch {};
            try work.createDirPath(io, stage_name);
            var dir = try work.openDir(io, stage_name, .{});
            defer dir.close(io);
            if (try improvedCase(case_arena.allocator(), io, repo, dir, exe, &builder, name)) |why| {
                totals.failures += 1;
                std.debug.print("FAIL {s}/{s}: {s}\n", .{ improved_corpus, name, why });
                continue;
            }
            totals.improved += 1;
        }
    }
    work.deleteTree(io, stage_name) catch {};
    const real_ran = library != null;
    const real: projects.Totals = if (!real_ran) .{} else real: {
        var corpus = try repo.openDir(io, "tests/corpus/real", .{});
        defer corpus.close(io);
        const real_name = try std.fmt.allocPrint(arena, "real-{d}", .{shard});
        try work.createDirPath(io, try std.fs.path.join(arena, &.{ real_name, "work" }));
        var real_work = try work.openDir(io, try std.fs.path.join(arena, &.{ real_name, "work" }), .{});
        defer real_work.close(io);
        break :real try projects.run(gpa, io, corpus, real_work, try std.fs.path.join(arena, &.{ args[7], real_name }), .{
            .okcircom = exe,
            .circomlib = args[3],
            .real_src = init.environ_map.get("REAL_SRC") orelse try std.fs.path.join(arena, &.{ std.fs.path.dirname(args[3]) orelse ".", "real-src" }),
            .only = if (quick) quick_real else filter orelse "",
            .timeout_ms = run_seconds * 1000,
            .prime = prime,
            .pass = .cpp,
            .build = .{ .context = &builder, .build = Builder.build },
            .shard = shard,
            .shards = shards,
        });
    };
    std.debug.print("cpp-witness {s}: cases={d} built={d} witness_exact={d} rejected={d} listed={d} gaps={d} improved={d} failures={d}\n", .{ prime, totals.cases, totals.built, totals.exact, totals.rejected, totals.listed, totals.gaps, totals.improved, totals.failures });
    if (totals_dir) |path| {
        try cwd.createDirPath(io, path);
        try cwd.writeFile(io, .{
            .sub_path = try std.fmt.allocPrint(arena, "{s}/{s}-{d}-of-{d}.json", .{ path, prime, shard, shards }),
            .data = try std.fmt.allocPrint(arena, "{{\"prime\":\"{s}\",\"shard\":{d},\"shards\":{d},\"okcircom_sha256\":\"{s}\",\"witness_exact\":{d},\"failures\":{d},\"real\":{},\"real_exact\":{d},\"real_failures\":{d}}}\n", .{ prime, shard, shards, &okcircom_sha256, totals.exact, totals.failures, real_ran, real.exact, real.failures }),
        });
    }
    if (totals.failures != 0 or real.failures != 0) std.process.exit(1);
    if (quick) {
        if (totals.cases != quick_cases.len or totals.exact != quick_cases.len or real.cases != 1 or real.exact != 1) {
            std.debug.print("cpp-witness: --quick matched {d} of {d} cases and {d} of 1 real corpora case\n", .{ totals.exact, quick_cases.len, real.exact });
            std.process.exit(1);
        }
        return;
    }
    if (filter == null and shards == 1 and real_ran and real.exact < minimum_real_exact) {
        std.debug.print("cpp-witness: real corpora exact={d} is below the floor {d}\n", .{ real.exact, minimum_real_exact });
        std.process.exit(1);
    }
    const floor = floorAt(prime);
    if (filter == null and shards == 1 and totals.exact < floor) {
        std.debug.print("cpp-witness: witness_exact={d} is below the floor {d}\n", .{ totals.exact, floor });
        std.process.exit(1);
    }
    if (filter == null and shards == 1 and bn128 and totals.improved < minimum_improved) {
        std.debug.print("cpp-witness: improved={d} is below the floor {d}\n", .{ totals.improved, minimum_improved });
        std.process.exit(1);
    }
}
