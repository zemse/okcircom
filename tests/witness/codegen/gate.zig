//! B33/B34 backend gates: every reference witness golden (`tests/witness/io/golden`, the feature lanes'
//! `tests/features/*/witness` and `tests/features/*/moved`, and `tests/witness/io/no_init`) and every
//! accepted capture (`tests/corpus/*/captures`, `tests/features/*/captures`) is compiled in-process, its
//! Zig or cargo project generated twice (byte-identical), checked against `okcircom --zig`/`--rust` for
//! single-file cases, built (the Rust one also linted with `cargo clippy -- -D warnings`), and run.
//! Every run must match the interpreter (B23 with B25 io) exactly: the same `.wtns` bytes, the same
//! input rejection line, or the same fault, and the same `log` output on stdout. Goldens use their
//! input JSON and must also match the reference witness; captures use the B23 sweep's four input sets.
//! Every input also runs with `--strict` against the interpreter under `strict` (`strict_runs`).
//!
//!   zig build codegen-zig [-- --only TEXT] [--jobs N] [--optimize MODE] [--out DIR] [--shard K/N] [--prime NAME] [--totals DIR]
//!   zig build codegen-rust [-- ...] [--max-source BYTES]
//!   zig build codegen-zig|codegen-rust -- --shard-sum DIR [--prime NAME]
//!
//! B36: `--prime NAME` compiles and generates every case at that prime; goldens then compare with the
//! reference witness digests of `tests/witness/io/primes/NAME.json`; feature goldens, which have no such
//! record, then compare with the interpreter only.
//!
//! O2: every O1 case also runs as `<case>.o2`, compiled under `--O2`, against the interpreter on the same
//! inputs. At BN128 the twin of a golden also matches the reference's `--O2 --wasm` witness, captured in
//! `tests/witness/io/o2/<golden>.o2`, and a golden whose wires differ under `--O2round 1`, `--O2round 2` or the
//! old heuristics has a twin `<case>.o2r1`, `.o2r2` or `.o2old` there too. `--only .o2` selects them.
//!
//! Projects are written to OUT/<case> (default zig-out/codegen-<backend>) and kept only for failing
//! cases. `--shard K/N` runs the cases whose position is K modulo N, to split a run into batches; the O2
//! twins are counted apart from the other cases, so each shard gets a like share of them.
//!
//! The floors (`floorOf`) hold an unsharded unfiltered BN128 run. At another prime no case is counted against a
//! floor, as feature goldens and O2 twins compare with the interpreter only there: such a run or shard sum holds
//! `failures=0` only, and says so. `--totals DIR` also writes a run's totals to
//! `DIR/<backend>-<prime>-<K>-of-<N>.json`, and `--shard-sum DIR [--prime NAME]` runs nothing: it checks that DIR
//! holds every shard of one N of this backend from this okcircom, none failing, and their summed `cases` and
//! `golden_identical` against the floors.
const std = @import("std");
const api = @import("api");
const manifest = @import("manifest");
const harness = @import("harness.zig");

const Io = std.Io;
const Dir = Io.Dir;

const golden_root = "tests/witness/io/golden";
/// The reference's `--O2` outcomes of the goldens, `<golden>.o2`.
const o2_root = "tests/witness/io/o2";
/// The feature lanes' witness goldens live in these directories of each `tests/features/<suite>`.
const feature_dirs = [_][]const u8{ "witness", "moved" };
/// The reference's `--no_init` witnesses, run as feature goldens compiled and generated under `--no_init`: the
/// generated code reads an unset variable as zero, as the reference's fresh frames do.
const no_init_root = "tests/witness/io/no_init";

/// Accepted goldens whose witness differs from the reference's in the interpreter too (see
/// tests/witness/io/golden.zig); the generated binary must reproduce the interpreter.
const recorded = [_][]const u8{};

/// Captures okcircom rejects by design (the B23 sweep's `uncompiled`), by base name.
const uncompiled = [_][]const u8{};

/// Cases whose generated main source exceeds `--max-source` (the Rust gate's default 8 MiB), which are
/// generated and checked for determinism but not built: rustc takes too long on them. B33a's rolled
/// loops keep every gate case far below the limit. A case over the limit must be listed, and a listed
/// case must be over it.
const oversized = [_][]const u8{};

/// Cases whose generated binary is known to differ from the interpreter: each still runs, its first
/// difference is printed and counted as `divergent`, and a listed case that agrees fails the gate.
const divergent = [_][]const u8{};

fn listedDivergent(name: []const u8) bool {
    for (divergent) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

fn listedUncompiled(name: []const u8) bool {
    const file = std.fs.path.basename(name);
    const leaf = file[0 .. std.mem.indexOfScalar(u8, file, '.') orelse file.len];
    const base = if (std.mem.endsWith(u8, leaf, "_o0") or std.mem.endsWith(u8, leaf, "_o1")) leaf[0 .. leaf.len - 3] else leaf;
    for (uncompiled) |entry| if (std.mem.eql(u8, entry, base)) return true;
    return false;
}

/// The fewest cases and golden witnesses identical to the reference's that a BN128 run counts, per backend;
/// a change that loses one fails the gate.
const Floor = struct { cases: usize, golden_identical: usize };

fn floorOf(backend: harness.Backend) Floor {
    return switch (backend) {
        .zig => .{ .cases = 835, .golden_identical = 277 },
        .rust => .{ .cases = 835, .golden_identical = 277 },
    };
}

/// One run's totals as `--totals` writes them.
const ShardTotals = struct { backend: []const u8, prime: []const u8, shard: usize, shards: usize, okcircom_sha256: []const u8, cases: usize, golden_identical: usize, failures: usize };

/// The name suffix of a case's O2 twin.
const o2_suffix = ".o2";

const Config = struct {
    backend: harness.Backend,
    /// The zig executable, or cargo.
    tool: []const u8,
    okcircom: []const u8,
    root: []const u8,
    only: []const u8 = "",
    jobs: usize = 4,
    /// A zig `-Doptimize` mode, or `release` or `debug` for cargo.
    optimize: []const u8,
    out: []const u8,
    shard: usize = 0,
    shards: usize = 1,
    max_source: usize,
    prime: api.Prime = .bn128,
    totals: ?[]const u8 = null,
    shard_sum: ?[]const u8 = null,
};

fn usage() noreturn {
    std.debug.print("usage: codegen-gate zig|rust TOOL OKCIRCOM ROOT [--only TEXT] [--jobs N] [--optimize MODE] [--out DIR] [--shard K/N] [--max-source BYTES] [--prime NAME] [--totals DIR] | --shard-sum DIR [--prime NAME]\n", .{});
    std.process.exit(2);
}

fn parse(args: []const []const u8) !Config {
    if (args.len < 5) usage();
    const backend = std.meta.stringToEnum(harness.Backend, args[1]) orelse usage();
    var config: Config = .{
        .backend = backend,
        .tool = args[2],
        .okcircom = args[3],
        .root = args[4],
        .optimize = switch (backend) {
            .zig => "ReleaseFast",
            .rust => "release",
        },
        .out = switch (backend) {
            .zig => "zig-out/codegen-zig",
            .rust => "zig-out/codegen-rust",
        },
        .max_source = switch (backend) {
            .zig => std.math.maxInt(usize),
            .rust => 8 << 20,
        },
    };
    var index: usize = 5;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (index + 1 >= args.len) usage();
        index += 1;
        const value = args[index];
        if (std.mem.eql(u8, arg, "--only")) {
            config.only = value;
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            config.jobs = @max(1, try std.fmt.parseUnsigned(usize, value, 10));
        } else if (std.mem.eql(u8, arg, "--optimize")) {
            config.optimize = value;
        } else if (std.mem.eql(u8, arg, "--out")) {
            config.out = value;
        } else if (std.mem.eql(u8, arg, "--shard")) {
            const slash = std.mem.indexOfScalar(u8, value, '/') orelse usage();
            config.shard = try std.fmt.parseUnsigned(usize, value[0..slash], 10);
            config.shards = try std.fmt.parseUnsigned(usize, value[slash + 1 ..], 10);
            if (config.shards == 0 or config.shard >= config.shards) usage();
        } else if (std.mem.eql(u8, arg, "--max-source")) {
            config.max_source = try std.fmt.parseUnsigned(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--prime")) {
            config.prime = api.Prime.fromName(value) orelse usage();
        } else if (std.mem.eql(u8, arg, "--totals")) {
            config.totals = value;
        } else if (std.mem.eql(u8, arg, "--shard-sum")) {
            config.shard_sum = value;
        } else usage();
    }
    if (config.totals != null and config.only.len != 0) usage();
    if (config.shard_sum != null and (config.totals != null or config.only.len != 0 or config.shards != 1)) usage();
    return config;
}

const Case = struct {
    name: []const u8,
    /// Directory holding the sources, relative to the root.
    dir: []const u8,
    sources: []const api.Source,
    entry: []const u8,
    mode: harness.Mode,
    /// `--O2round N` and the old heuristics, for an O2 twin.
    rounds: usize = std.math.maxInt(usize),
    old_heuristics: bool = false,
    /// Compiled, elaborated and generated under `--no_init`.
    no_init: bool = false,
    golden: bool,
    /// A feature golden, which has no reference O2 outcome.
    feature: bool = false,
    prepared: harness.Prepared = undefined,
    project: []const u8 = "",
    inputs: []const []const u8 = &.{},
    expected: []const harness.Outcome = &.{},
    /// The interpreter's outcome per input under `strict`.
    strict: []const harness.Outcome = &.{},
    /// The interpreter's `log` output per input, which the binary must print to stdout.
    logs: []const []const u8 = &.{},
    /// The reference witness for a golden that accepts.
    reference: ?[]const u8 = null,
    /// At another prime, the SHA-256 of the reference witness instead.
    reference_sha256: ?[]const u8 = null,
    problem: ?[]const u8 = null,
    /// Rejected by okcircom by design, so nothing is generated.
    skipped: bool = false,
    /// Over the source size limit and listed, so not built.
    oversized: bool = false,
};

fn listedOversized(name: []const u8) bool {
    for (oversized) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

/// The size of the project's generated main source.
fn sourceSize(project: harness.Prepared) usize {
    const last = project.project.files[project.project.files.len - 1];
    return last.bytes.len;
}

fn sortedChildren(io: Io, arena: std.mem.Allocator, dir: Dir, sub_path: []const u8, kind: Io.File.Kind) ![]const []const u8 {
    var opened = dir.openDir(io, sub_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer opened.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = opened.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == kind) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return names.items;
}

fn read(io: Io, arena: std.mem.Allocator, root: Dir, parts: []const []const u8) ![]const u8 {
    return root.readFileAlloc(io, try std.fs.path.join(arena, parts), arena, .limited(1 << 28));
}

/// The sources of a golden directory: `main.circom` first, then the others in name order.
fn goldenSources(io: Io, arena: std.mem.Allocator, root: Dir, dir: []const u8) ![]const api.Source {
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(arena, "main.circom");
    for (try sortedChildren(io, arena, root, try std.fs.path.join(arena, &.{ dir, "sources" }), .file)) |file| {
        if (!std.mem.eql(u8, file, "main.circom")) try files.append(arena, file);
    }
    const sources = try arena.alloc(api.Source, files.items.len);
    for (sources, files.items, 0..) |*source, file, index| source.* = .{
        .id = try api.SourceId.fromIndex(index),
        .path = try std.fs.path.join(arena, &.{ "sources", file }),
        .bytes = try read(io, arena, root, &.{ dir, "sources", file }),
    };
    return sources;
}

/// Golden cases, loaded as `tests/witness/io/golden.zig` loads them; at another prime their reference
/// outcomes come from its record.
fn goldens(io: Io, arena: std.mem.Allocator, root: Dir, prime: api.Prime, cases: *std.ArrayList(Case)) !void {
    const Outcome = struct { @"error": ?[]const u8 };
    const Recorded = struct { case_id: []const u8, @"error": ?[]const u8, wtns_sha256: ?[]const u8 };
    const record: []const Recorded = if (prime == .bn128) &.{} else (try std.json.parseFromSliceLeaky(struct { cases: []const Recorded }, arena, try read(io, arena, root, &.{ "tests/witness/io/primes", try std.fmt.allocPrint(arena, "{t}.json", .{prime}) }), .{ .ignore_unknown_fields = true })).cases;
    for (try sortedChildren(io, arena, root, golden_root, .directory), 0..) |name, position| {
        const dir = try std.fs.path.join(arena, &.{ golden_root, name });
        const recorded_outcome: ?Recorded = if (prime == .bn128) null else record[position];
        if (recorded_outcome) |entry| if (!std.mem.eql(u8, entry.case_id, name)) return error.InvalidManifest;
        const outcome: Outcome = if (recorded_outcome) |entry| .{ .@"error" = entry.@"error" } else try std.json.parseFromSliceLeaky(Outcome, arena, try read(io, arena, root, &.{ dir, "outcome.json" }), .{ .ignore_unknown_fields = true });
        const inputs = try arena.alloc([]const u8, 1);
        inputs[0] = try read(io, arena, root, &.{ dir, "input.json" });
        try cases.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "golden/{s}", .{name}),
            .dir = dir,
            .sources = try goldenSources(io, arena, root, dir),
            .entry = "sources/main.circom",
            .mode = if (std.mem.endsWith(u8, name, "_o0")) .O0 else .O1,
            .golden = true,
            .inputs = inputs,
            .reference = if (outcome.@"error" == null and recorded_outcome == null) try read(io, arena, root, &.{ dir, "witness.wtns" }) else null,
            .reference_sha256 = if (recorded_outcome) |entry| entry.wtns_sha256 else null,
        });
    }
}

/// The feature lanes' witness goldens (`tests/features/<suite>/witness/<case>`, laid out as the goldens
/// are), named `<suite>/<dir>/<case>`, then those of `tests/witness/io/no_init`, named `no_init/<case>`.
/// Only BN128 has a reference witness.
fn featureGoldens(io: Io, arena: std.mem.Allocator, root: Dir, prime: api.Prime, cases: *std.ArrayList(Case)) !void {
    for (try sortedChildren(io, arena, root, "tests/features", .directory)) |suite| {
        for (feature_dirs) |sub| {
            const parent = try std.fs.path.join(arena, &.{ "tests/features", suite, sub });
            for (try sortedChildren(io, arena, root, parent, .directory)) |name| try featureGolden(io, arena, root, prime, parent, try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ suite, sub, name }), name, cases);
        }
    }
    for (try sortedChildren(io, arena, root, no_init_root, .directory)) |name| {
        try featureGolden(io, arena, root, prime, no_init_root, try std.fmt.allocPrint(arena, "no_init/{s}", .{name}), name, cases);
        cases.items[cases.items.len - 1].no_init = true;
    }
}

fn featureGolden(io: Io, arena: std.mem.Allocator, root: Dir, prime: api.Prime, parent: []const u8, case_name: []const u8, name: []const u8, cases: *std.ArrayList(Case)) !void {
    const Outcome = struct { mode: []const u8, @"error": ?[]const u8 };
    const dir = try std.fs.path.join(arena, &.{ parent, name });
    const outcome = try std.json.parseFromSliceLeaky(Outcome, arena, try read(io, arena, root, &.{ dir, "outcome.json" }), .{ .ignore_unknown_fields = true });
    const mode: harness.Mode = if (std.mem.eql(u8, outcome.mode, "O0")) .O0 else if (std.mem.eql(u8, outcome.mode, "O1")) .O1 else return error.InvalidManifest;
    const inputs = try arena.alloc([]const u8, 1);
    inputs[0] = try read(io, arena, root, &.{ dir, "input.json" });
    try cases.append(arena, .{
        .name = case_name,
        .dir = dir,
        .sources = try goldenSources(io, arena, root, dir),
        .entry = "sources/main.circom",
        .mode = mode,
        .golden = true,
        .feature = true,
        .inputs = inputs,
        .reference = if (outcome.@"error" == null and prime == .bn128) try read(io, arena, root, &.{ dir, "witness.wtns" }) else null,
    });
}

/// Accepted captures, loaded as the B23 sweep loads them.
fn captures(io: Io, arena: std.mem.Allocator, root: Dir, cases: *std.ArrayList(Case)) !void {
    for ([_][]const u8{ "tests/corpus", "tests/features" }) |group| {
        for (try sortedChildren(io, arena, root, group, .directory)) |suite| {
            const parent = try std.fs.path.join(arena, &.{ group, suite, "captures" });
            for (try sortedChildren(io, arena, root, parent, .directory)) |name| {
                const dir = try std.fs.path.join(arena, &.{ parent, name });
                const bytes = read(io, arena, root, &.{ dir, "manifest.json" }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                const record = (try manifest.parse(arena, bytes)).value;
                const capture = record.capture orelse continue;
                if (capture.classification != .accepted) continue;
                const sources = try arena.alloc(api.Source, record.sources.len);
                var next: usize = 1;
                for (record.sources) |entry| {
                    const position = if (std.mem.eql(u8, entry.file.path, record.entry)) 0 else blk: {
                        next += 1;
                        break :blk next - 1;
                    };
                    sources[position] = .{ .id = try api.SourceId.fromIndex(position), .path = entry.file.path, .bytes = try read(io, arena, root, &.{ dir, entry.file.path }) };
                }
                try cases.append(arena, .{
                    .name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ suite, name }),
                    .dir = dir,
                    .sources = sources,
                    .entry = record.entry,
                    .mode = switch (record.mode) {
                        .O0 => .O0,
                        .O1 => .O1,
                    },
                    .golden = false,
                });
            }
        }
    }
}

/// The other O2 simplifications a golden's twins run under, by name suffix.
const o2_variants = [_]struct { suffix: []const u8, rounds: usize = std.math.maxInt(usize), old_heuristics: bool = false }{
    .{ .suffix = ".o2r1", .rounds = 1 },
    .{ .suffix = ".o2r2", .rounds = 2 },
    .{ .suffix = ".o2old", .old_heuristics = true },
};

/// The reference's O2 witness of `tests/witness/io/o2/<name>`, null when it rejects.
fn o2Reference(io: Io, arena: std.mem.Allocator, root: Dir, name: []const u8) !?[]const u8 {
    const dir = try std.fs.path.join(arena, &.{ o2_root, name });
    const Outcome = struct { mode: []const u8, @"error": ?[]const u8 };
    const outcome = try std.json.parseFromSliceLeaky(Outcome, arena, try read(io, arena, root, &.{ dir, "outcome.json" }), .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, outcome.mode, "O2")) return error.InvalidManifest;
    return if (outcome.@"error" == null) try read(io, arena, root, &.{ dir, "witness.wtns" }) else null;
}

/// Follows every O1 case with its O2 twin; a golden's twin at BN128 takes the reference's O2 witness and is
/// followed by its captured variants.
fn withO2(io: Io, arena: std.mem.Allocator, root: Dir, prime: api.Prime, cases: *std.ArrayList(Case)) !void {
    var all: std.ArrayList(Case) = .empty;
    for (cases.items) |case| {
        try all.append(arena, case);
        if (case.mode != .O1) continue;
        var twin = case;
        twin.name = try std.fmt.allocPrint(arena, "{s}{s}", .{ case.name, o2_suffix });
        twin.mode = .O2;
        twin.reference = null;
        twin.reference_sha256 = null;
        if (!case.golden or case.feature or prime != .bn128) {
            try all.append(arena, twin);
            continue;
        }
        const leaf = std.fs.path.basename(case.dir);
        twin.reference = try o2Reference(io, arena, root, try std.fmt.allocPrint(arena, "{s}{s}", .{ leaf, o2_suffix }));
        try all.append(arena, twin);
        for (o2_variants) |variant| {
            const name = try std.fmt.allocPrint(arena, "{s}{s}", .{ leaf, variant.suffix });
            root.access(io, try std.fs.path.join(arena, &.{ o2_root, name }), .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            var other = twin;
            other.name = try std.fmt.allocPrint(arena, "{s}{s}", .{ case.name, variant.suffix });
            other.rounds = variant.rounds;
            other.old_heuristics = variant.old_heuristics;
            other.reference = try o2Reference(io, arena, root, name);
            try all.append(arena, other);
        }
    }
    cases.* = all;
}

/// The B23 sweep's default input sets.
fn inputValue(set: usize, position: usize) u256 {
    return switch (set) {
        0 => position + 1,
        1 => 0,
        2 => 1,
        else => 2 * position + 3,
    };
}

/// `okcircom <entry> --zig` (or `--rust`) must write the in-process project byte for byte.
fn checkCli(io: Io, arena: std.mem.Allocator, config: Config, case: *Case, work: []const u8) !?[]const u8 {
    const out = try std.fs.path.join(arena, &.{ work, "cli" });
    try Dir.cwd().createDirPath(io, out);
    const entry = try std.fs.path.join(arena, &.{ config.root, case.dir, case.entry });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ config.okcircom, entry, switch (config.backend) {
        .zig => "--zig",
        .rust => "--rust",
    }, switch (case.mode) {
        .O0 => "--O0",
        .O1 => "--O1",
        .O2 => "--O2",
    } });
    if (case.rounds != std.math.maxInt(usize)) try argv.appendSlice(arena, &.{ "--O2round", try std.fmt.allocPrint(arena, "{d}", .{case.rounds}) });
    if (case.old_heuristics) try argv.append(arena, "--use_old_simplification_heuristics");
    if (case.no_init) try argv.append(arena, "--no_init");
    try argv.appendSlice(arena, &.{ "--prime", @tagName(config.prime), "-o", out });
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return "okcircom failed to write the project";
    const project = case.prepared.project;
    for (project.files) |file| {
        const bytes = Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ out, project.directory, file.path }), arena, .limited(1 << 30)) catch return "okcircom misses a file";
        if (!std.mem.eql(u8, bytes, file.bytes)) return try std.fmt.allocPrint(arena, "okcircom writes a different {s}", .{file.path});
    }
    return null;
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// `--shard-sum`: adds up the totals `--totals` wrote for the backend at the prime and checks them against the
/// floors.
fn shardSum(io: Io, arena: std.mem.Allocator, config: Config, path: []const u8, okcircom_sha256: []const u8) !void {
    const backend = @tagName(config.backend);
    const prime = @tagName(config.prime);
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        std.debug.print("codegen-{s}: no totals at {s} ({t})\n", .{ backend, path, err });
        std.process.exit(1);
    };
    defer dir.close(io);
    const prefix = try std.fmt.allocPrint(arena, "{s}-{s}-", .{ backend, prime });
    var shards: ?usize = null;
    var seen: std.DynamicBitSetUnmanaged = .{};
    var sum = struct { cases: usize = 0, golden: usize = 0, failures: usize = 0 }{};
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, prefix) or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const totals = try std.json.parseFromSliceLeaky(ShardTotals, arena, try dir.readFileAlloc(io, entry.name, arena, .limited(1 << 16)), .{});
        const problem: ?[]const u8 = if (!std.mem.eql(u8, totals.backend, backend) or !std.mem.eql(u8, totals.prime, prime))
            "another backend or prime"
        else if (!std.mem.eql(u8, totals.okcircom_sha256, okcircom_sha256))
            "another okcircom build"
        else if (shards != null and shards.? != totals.shards)
            "another shard count"
        else if (totals.shard >= totals.shards or (seen.bit_length != 0 and seen.isSet(totals.shard)))
            "a repeated shard"
        else
            null;
        if (problem) |what| {
            std.debug.print("codegen-{s}: {s}/{s} is from {s}; rerun the shards into an empty directory\n", .{ backend, path, entry.name, what });
            std.process.exit(1);
        }
        if (shards == null) {
            shards = totals.shards;
            seen = try .initEmpty(arena, totals.shards);
        }
        seen.set(totals.shard);
        sum.cases += totals.cases;
        sum.golden += totals.golden_identical;
        sum.failures += totals.failures;
    }
    const count = shards orelse 0;
    std.debug.print("codegen-{s} {s} shard sum: shards={d}/{d} cases={d} golden_identical={d} failures={d}\n", .{ backend, prime, seen.count(), count, sum.cases, sum.golden, sum.failures });
    if (count == 0 or seen.count() != count) {
        std.debug.print("codegen-{s}: {s} lacks shards of {s}\n", .{ backend, path, prime });
        std.process.exit(1);
    }
    if (sum.failures != 0) std.process.exit(1);
    try checkFloor(config, sum.cases, sum.golden);
}

/// Fails a BN128 run below the floors; at another prime only says that none applies.
fn checkFloor(config: Config, cases: usize, golden: usize) !void {
    if (config.prime != .bn128) {
        std.debug.print("codegen-{t}: no case floor at {t}, which holds failures=0 only\n", .{ config.backend, config.prime });
        return;
    }
    const floor = floorOf(config.backend);
    if (cases < floor.cases or golden < floor.golden_identical) {
        std.debug.print("codegen-{t}: cases={d} golden_identical={d} is below the floor cases={d} golden_identical={d}\n", .{ config.backend, cases, golden, floor.cases, floor.golden_identical });
        std.process.exit(1);
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const config = try parse(try init.minimal.args.toSlice(arena));
    const okcircom_sha256 = hexDigest(try Dir.cwd().readFileAlloc(io, config.okcircom, arena, .limited(1 << 31)));
    if (config.shard_sum) |path| return shardSum(io, arena, config, path, &okcircom_sha256);
    var root = try Dir.cwd().openDir(io, config.root, .{});
    defer root.close(io);
    var all: std.ArrayList(Case) = .empty;
    try goldens(io, arena, root, config.prime, &all);
    try featureGoldens(io, arena, root, config.prime, &all);
    try captures(io, arena, root, &all);
    try withO2(io, arena, root, config.prime, &all);
    var cases: std.ArrayList(*Case) = .empty;
    // O2 twins take positions of their own, so each shard gets a like share of them.
    var positions: [2]usize = .{ 0, 0 };
    for (all.items) |*case| {
        const position = &positions[@intFromBool(case.mode == .O2)];
        defer position.* += 1;
        if (position.* % config.shards != config.shard) continue;
        if (std.mem.indexOf(u8, case.name, config.only) != null) try cases.append(arena, case);
    }
    try Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ config.out, "work" }));
    // Absolute, since builds and runs change their working directory.
    const work_root = try Dir.cwd().realPathFileAlloc(io, try std.fs.path.join(arena, &.{ config.out, "work" }), arena);
    var totals: struct { cases: usize = 0, o2: usize = 0, cli: usize = 0, built: usize = 0, runs: usize = 0, strict_runs: usize = 0, identical: usize = 0, input: usize = 0, fault: usize = 0, golden: usize = 0, recorded: usize = 0, divergent: usize = 0, uncompiled: usize = 0, oversized: usize = 0, failures: usize = 0 } = .{};

    // Generate, check determinism and the CLI, and compute the interpreter's outcomes.
    for (cases.items) |case| {
        totals.cases += 1;
        if (case.mode == .O2) totals.o2 += 1;
        const work = try std.fs.path.join(arena, &.{ work_root, case.name });
        Dir.cwd().deleteTree(io, work) catch {};
        try Dir.cwd().createDirPath(io, work);
        case.prepared = harness.prepareWith(arena, case.sources, .{ .optimization = case.mode, .field = config.prime, .rounds = case.rounds, .old_heuristics = case.old_heuristics, .no_init = case.no_init }, "main", config.backend) catch |err| {
            if (listedUncompiled(case.name)) {
                case.skipped = true;
                totals.uncompiled += 1;
            } else case.problem = try std.fmt.allocPrint(arena, "generation failed: {t}", .{err});
            continue;
        };
        if (listedUncompiled(case.name)) {
            case.problem = "compiles but is listed as uncompiled";
            continue;
        }
        if (case.prepared.nondeterministic) {
            case.problem = "two generations differ";
            continue;
        }
        const size = sourceSize(case.prepared);
        if (size > config.max_source) {
            if (listedOversized(case.name)) {
                case.oversized = true;
                totals.oversized += 1;
                std.debug.print("{s} oversized: {d} source bytes, not built\n", .{ case.name, size });
            } else case.problem = try std.fmt.allocPrint(arena, "{d} source bytes exceed --max-source and the case is not listed as oversized", .{size});
            continue;
        }
        if (listedOversized(case.name) and config.max_source != std.math.maxInt(usize)) {
            case.problem = "listed as oversized but within --max-source";
            continue;
        }
        if (case.sources.len == 1) {
            if (try checkCli(io, arena, config, case, work)) |problem| {
                case.problem = problem;
                continue;
            }
            totals.cli += 1;
        }
        if (!case.golden) {
            const inputs = try arena.alloc([]const u8, 4);
            const values = try arena.alloc(u256, case.prepared.plan.input_signals.len);
            for (inputs, 0..) |*json, set| {
                for (values, 0..) |*value, position| value.* = inputValue(set, position);
                json.* = try harness.inputJson(arena, case.prepared, values);
            }
            case.inputs = inputs;
        }
        const outcomes = try arena.alloc(harness.Outcome, case.inputs.len);
        const logs = try arena.alloc([]const u8, case.inputs.len);
        const strict = try arena.alloc(harness.Outcome, case.inputs.len);
        for (outcomes, strict, logs, case.inputs) |*outcome, *strict_outcome, *log, json| {
            outcome.* = try harness.expected(arena, case.prepared, json, false, log);
            strict_outcome.* = try harness.expected(arena, case.prepared, json, true, null);
        }
        case.expected = outcomes;
        case.strict = strict;
        case.logs = logs;
        case.project = try harness.write(io, arena, work, case.prepared.project);
    }

    // Build up to `jobs` projects at once.
    var running: std.ArrayList(struct { case: *Case, child: std.process.Child }) = .empty;
    var next: usize = 0;
    while (next < cases.items.len or running.items.len > 0) {
        if (next < cases.items.len and running.items.len < config.jobs) {
            const case = cases.items[next];
            next += 1;
            if (case.problem != null or case.skipped or case.oversized) continue;
            try running.append(arena, .{ .case = case, .child = try harness.startBuild(io, arena, config.backend, config.tool, case.project, config.optimize) });
            continue;
        }
        var job = running.orderedRemove(0);
        if (!try harness.finishBuild(io, &job.child)) job.case.problem = try std.fmt.allocPrint(arena, "build failed, see {s}/build.log", .{job.case.project}) else totals.built += 1;
    }

    // Run serially and compare.
    const binary = try harness.binary(arena, config.backend, config.optimize, "main");
    for (cases.items) |case| {
        if (case.problem == null and !case.skipped and !case.oversized) for (case.inputs, case.expected, case.strict, case.logs, 0..) |json, want, want_strict, want_log, set| {
            var log: []const u8 = undefined;
            const got = try harness.run(io, arena, case.project, binary, json, false, &log);
            totals.runs += 1;
            if (!want.eql(got)) {
                case.problem = try std.fmt.allocPrint(arena, "input {d}: interpreter {s}, generated {s}", .{ set, try want.describe(arena), try got.describe(arena) });
                break;
            }
            if (!std.mem.eql(u8, want_log, log)) {
                case.problem = try std.fmt.allocPrint(arena, "input {d}: interpreter logs '{s}', generated '{s}'", .{ set, want_log, log });
                break;
            }
            const strict = try harness.run(io, arena, case.project, binary, json, true, null);
            totals.strict_runs += 1;
            if (!want_strict.eql(strict)) {
                case.problem = try std.fmt.allocPrint(arena, "input {d} --strict: interpreter {s}, generated {s}", .{ set, try want_strict.describe(arena), try strict.describe(arena) });
                break;
            }
            switch (got) {
                .wtns => |bytes| {
                    totals.identical += 1;
                    if (case.reference_sha256) |digest| {
                        var sum: [32]u8 = undefined;
                        std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
                        if (std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), digest)) totals.golden += 1 else case.problem = "differs from the reference witness digest";
                    }
                    if (case.reference) |reference| {
                        const known = for (recorded) |name| {
                            if (std.mem.eql(u8, name, case.name)) break true;
                        } else false;
                        if (std.mem.eql(u8, reference, bytes)) {
                            if (known) case.problem = "recorded divergence now matches the reference; update the gate" else totals.golden += 1;
                        } else if (known) {
                            totals.recorded += 1;
                        } else case.problem = "differs from the reference witness";
                    }
                },
                .failed => |failed| if (failed.status == 1) {
                    totals.input += 1;
                } else {
                    totals.fault += 1;
                },
            }
        };
        if (listedDivergent(case.name)) {
            if (case.problem) |problem| {
                totals.divergent += 1;
                std.debug.print("{s} DIVERGENT {s}\n", .{ case.name, problem });
                case.problem = null;
            } else case.problem = "listed as divergent but matches the interpreter; update the gate";
        }
        if (case.problem) |problem| {
            totals.failures += 1;
            std.debug.print("{s} FAIL {s}\n", .{ case.name, problem });
        } else {
            Dir.cwd().deleteTree(io, try std.fs.path.join(arena, &.{ work_root, case.name })) catch {};
        }
    }
    std.debug.print("codegen-{t} ({s}, {t}, shard {d}/{d}): cases={d} o2_cases={d} cli_checked={d} built={d} runs={d} strict_runs={d} identical={d} input_rejections={d} faults={d} golden_identical={d} golden_recorded={d} divergent={d} uncompiled={d} oversized={d} failures={d}\n", .{
        config.backend, config.optimize, config.prime, config.shard, config.shards, totals.cases, totals.o2, totals.cli, totals.built, totals.runs, totals.strict_runs, totals.identical, totals.input, totals.fault, totals.golden, totals.recorded, totals.divergent, totals.uncompiled, totals.oversized, totals.failures,
    });
    if (config.totals) |path| {
        try Dir.cwd().createDirPath(io, path);
        try Dir.cwd().writeFile(io, .{
            .sub_path = try std.fmt.allocPrint(arena, "{s}/{t}-{t}-{d}-of-{d}.json", .{ path, config.backend, config.prime, config.shard, config.shards }),
            .data = try std.fmt.allocPrint(arena, "{{\"backend\":\"{t}\",\"prime\":\"{t}\",\"shard\":{d},\"shards\":{d},\"okcircom_sha256\":\"{s}\",\"cases\":{d},\"golden_identical\":{d},\"failures\":{d}}}\n", .{ config.backend, config.prime, config.shard, config.shards, &okcircom_sha256, totals.cases, totals.golden, totals.failures }),
        });
    }
    if (totals.failures > 0 or totals.cases == 0) std.process.exit(1);
    if (config.only.len == 0 and config.shards == 1) try checkFloor(config, totals.cases, totals.golden);
}
