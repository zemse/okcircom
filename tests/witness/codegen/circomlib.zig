//! B33a circomlib codegen gate: the B26a circomlib witness goldens (`tests/corpus/real/circomlib/witness`)
//! through the generated Zig and Rust witness generators. Each fixture is staged from the circomlib clone as
//! `zig build circomlib-witness` stages it, its project generated twice (byte-identical), built (the Rust one
//! also linted) and run on every input set of the fixture. Every run must match the interpreter exactly (the
//! same `.wtns` bytes, input rejection line or fault, and `log` output) and the reference capture: the same
//! witness bytes or digest where it accepts, a rejection where it rejects. Every input set also runs with
//! `--strict` against the interpreter under `strict` (`strict_runs`). B38: the `<fixture>.o2-<set>` goldens form
//! a fixture of their own, `<fixture>.o2`, compiled under `--O2`; likewise `.o2r1-`, `.o2r2-` and `.o2old-` sets
//! under `--O2round 1`, `--O2round 2` and the old heuristics. The C1 real-world cases of `projects.json` with an
//! input and a reference witness are fixtures `real/<case id>` (real.zig), compiled under their mode and `-l`
//! paths and checked the same way against the reference's witness digest. `ml_mnist_o2` runs only when `--only`
//! names it exactly, and a case whose reference `.r1cs` is over `--max-r1cs-mib` (default 64) MiB is skipped; both
//! count as `excluded`. `--max-r1cs-mib 300` opts ze_sha and the email verifiers in.
//!
//!   zig build codegen-circomlib [-- --backend zig|rust|both] [--only TEXT] [--jobs N] [--shard K/N]
//!                                  [--circomlib PATH] [--real-src PATH|none] [--max-r1cs-mib N] [--out DIR]
//!
//! Projects are written to OUT/<fixture>-<backend> (default zig-out/codegen-circomlib) and kept only for
//! failing cases. Each case prints its generated main source size and its own build time; `--shard K/N` runs the
//! fixtures whose position is K modulo N, the real cases sorted in with the circomlib fixtures. REAL_SRC
//! defaults to the `real-src` sibling of the circomlib clone; `--real-src none` leaves the real cases out.
const std = @import("std");
const api = @import("api");
const manifest = @import("manifest");
const harness = @import("harness.zig");
const real = @import("real.zig");

const Io = std.Io;
const Dir = Io.Dir;

const Config = struct {
    zig: []const u8,
    cargo: []const u8,
    corpus: []const u8,
    circomlib: []const u8,
    /// Null: REAL_SRC, else the circomlib clone's `real-src` sibling.
    real_src: ?[]const u8 = null,
    backends: []const harness.Backend = &.{ .zig, .rust },
    only: []const u8 = "",
    jobs: usize = 4,
    shard: usize = 0,
    shards: usize = 1,
    /// Real cases whose reference `.r1cs` is larger are excluded.
    max_r1cs_mib: u64 = 64,
    out: []const u8 = "zig-out/codegen-circomlib",
};

fn usage() noreturn {
    std.debug.print("usage: codegen-circomlib ZIG CARGO CORPUS CIRCOMLIB [--backend zig|rust|both] [--only TEXT] [--jobs N] [--shard K/N] [--circomlib PATH] [--real-src PATH|none] [--max-r1cs-mib N] [--out DIR]\n", .{});
    std.process.exit(2);
}

fn parse(args: []const []const u8, environ: *std.process.Environ.Map) !Config {
    if (args.len < 5) usage();
    var config: Config = .{ .zig = args[1], .cargo = args[2], .corpus = args[3], .circomlib = environ.get("CIRCOMLIB") orelse args[4], .real_src = environ.get("REAL_SRC") };
    var index: usize = 5;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) usage();
        const flag = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--backend")) {
            if (std.mem.eql(u8, value, "both")) {
                config.backends = &.{ .zig, .rust };
            } else if (std.mem.eql(u8, value, "zig")) {
                config.backends = &.{.zig};
            } else if (std.mem.eql(u8, value, "rust")) {
                config.backends = &.{.rust};
            } else usage();
        } else if (std.mem.eql(u8, flag, "--only")) {
            config.only = value;
        } else if (std.mem.eql(u8, flag, "--jobs")) {
            config.jobs = @max(1, try std.fmt.parseUnsigned(usize, value, 10));
        } else if (std.mem.eql(u8, flag, "--shard")) {
            const slash = std.mem.indexOfScalar(u8, value, '/') orelse usage();
            config.shard = try std.fmt.parseUnsigned(usize, value[0..slash], 10);
            config.shards = try std.fmt.parseUnsigned(usize, value[slash + 1 ..], 10);
            if (config.shards == 0 or config.shard >= config.shards) usage();
        } else if (std.mem.eql(u8, flag, "--circomlib")) {
            config.circomlib = value;
        } else if (std.mem.eql(u8, flag, "--real-src")) {
            config.real_src = value;
        } else if (std.mem.eql(u8, flag, "--max-r1cs-mib")) {
            config.max_r1cs_mib = try std.fmt.parseUnsigned(u64, value, 10);
        } else if (std.mem.eql(u8, flag, "--out")) {
            config.out = value;
        } else usage();
    }
    return config;
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

const Outcome = struct {
    @"error": ?[]const u8,
    wtns_sha256: ?[]const u8,
    wtns_bytes: u64,
};

/// One input set of a fixture with the reference's outcome.
const Set = struct {
    name: []const u8,
    json: []const u8,
    outcome: Outcome,
    /// The reference witness when committed; else only its digest is.
    wtns: ?[]const u8,
};

const Fixture = struct {
    name: []const u8,
    sources: []const api.Source,
    options: api.CompileOptions,
    sets: []const Set,
};

const real_prefix = "real/";
/// Real cases left out unless `--only` names them exactly: ml_mnist_o2's `.r1cs` is 490 MB and the reference
/// rejects its input.
const excluded = [_][]const u8{"ml_mnist_o2"};

/// The real case's single input set, named by its id, with the reference's outcome.
fn realSet(arena: std.mem.Allocator, case: real.Case, checked: std.StringHashMapUnmanaged([]const u8)) !Set {
    const witness = real.witness(case).?;
    const outcome: Outcome = if (witness.exit_code != 0)
        .{ .@"error" = witness.@"error" orelse "rejected", .wtns_sha256 = null, .wtns_bytes = 0 }
    else if (witness.wtns) |wtns|
        .{ .@"error" = null, .wtns_sha256 = wtns.sha256, .wtns_bytes = wtns.byte_length }
    else
        return error.InvalidManifest;
    return .{ .name = case.id, .json = try arena.dupe(u8, checked.get(case.input.?) orelse return error.InvalidManifest), .outcome = outcome, .wtns = null };
}

/// The fixture's sources in plan order: the wrapper is main and the circomlib files come from the clone,
/// checked against their digests.
fn stage(io: Io, arena: std.mem.Allocator, corpus: Dir, library: Dir, key: []const u8) !struct { sources: []const api.Source, options: api.CompileOptions } {
    const dot = std.mem.indexOfScalar(u8, key, '.');
    const fixture = key[0 .. dot orelse key.len];
    const variant: ?Variant = if (dot) |at| variantNamed(key[at + 1 ..]) orelse return error.InvalidManifest else null;
    const plan = (try manifest.parse(arena, try corpus.readFileAlloc(io, try std.fmt.allocPrint(arena, "circomlib/fixtures/{s}/manifest.json", .{fixture}), arena, .limited(1 << 22)))).value;
    const sources = try arena.alloc(api.Source, plan.sources.len);
    for (plan.sources, sources, 0..) |planned, *source, index| {
        const bytes = if (index == 0)
            try corpus.readFileAlloc(io, try std.fmt.allocPrint(arena, "circomlib/fixtures/{s}/{s}", .{ fixture, planned.file.path }), arena, .limited(1 << 20))
        else
            try library.readFileAlloc(io, planned.file.path["circomlib/".len..], arena, .limited(1 << 24));
        if (bytes.len != planned.file.byte_length or !std.mem.eql(u8, &hexDigest(bytes), planned.file.sha256)) return error.InvalidManifest;
        source.* = .{ .id = try api.SourceId.fromIndex(index), .path = planned.file.path, .bytes = bytes };
    }
    if (variant) |simplification| return .{ .sources = sources, .options = .{ .optimization = .O2, .rounds = simplification.rounds, .old_heuristics = simplification.old_heuristics } };
    return .{ .sources = sources, .options = .{ .optimization = if (plan.mode == .O0) .O0 else .O1 } };
}

/// The O2 input sets `<fixture>.<variant>-<set>` and how each simplifies.
const Variant = struct { name: []const u8, rounds: usize = std.math.maxInt(usize), old_heuristics: bool = false };
const variants = [_]Variant{ .{ .name = "o2" }, .{ .name = "o2old", .old_heuristics = true }, .{ .name = "o2r1", .rounds = 1 }, .{ .name = "o2r2", .rounds = 2 } };

fn variantNamed(name: []const u8) ?Variant {
    for (variants) |variant| if (std.mem.eql(u8, variant.name, name)) return variant;
    return null;
}

/// The fixture key of golden directory `name`: its fixture, plus `.<variant>` for an O2 set.
fn fixtureKey(name: []const u8) []const u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return name;
    for (variants) |variant| {
        const rest = name[dot + 1 ..];
        if (rest.len > variant.name.len and std.mem.startsWith(u8, rest, variant.name) and rest[variant.name.len] == '-') return name[0 .. dot + 1 + variant.name.len];
    }
    return name[0..dot];
}

fn loadSet(io: Io, arena: std.mem.Allocator, cases: Dir, name: []const u8) !Set {
    var dir = try cases.openDir(io, name, .{});
    defer dir.close(io);
    const outcome = try std.json.parseFromSliceLeaky(Outcome, arena, try dir.readFileAlloc(io, "outcome.json", arena, .limited(1 << 16)), .{ .ignore_unknown_fields = true });
    const wtns: ?[]const u8 = dir.readFileAlloc(io, "witness.wtns", arena, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    return .{ .name = name, .json = try dir.readFileAlloc(io, "input.json", arena, .limited(1 << 24)), .outcome = outcome, .wtns = wtns };
}

/// Why the generated binary's outcome disagrees with the reference's, if it does.
fn againstReference(set: Set, got: harness.Outcome) ?[]const u8 {
    if (set.outcome.@"error" != null) return if (got == .failed) null else "the reference rejects; the generated binary accepts";
    const bytes = switch (got) {
        .wtns => |bytes| bytes,
        .failed => return "the reference accepts; the generated binary fails",
    };
    if (set.wtns) |reference| return if (std.mem.eql(u8, reference, bytes)) null else "differs from the reference witness";
    if (bytes.len != set.outcome.wtns_bytes or !std.mem.eql(u8, &hexDigest(bytes), set.outcome.wtns_sha256 orelse "")) return "differs from the reference witness digest";
    return null;
}

const Job = struct {
    fixture: *const Fixture,
    backend: harness.Backend,
    work: []const u8 = "",
    project: []const u8 = "",
    /// Bytes of the generated main source.
    source: usize = 0,
    prepared: harness.Prepared = undefined,
    expected: []const harness.Outcome = &.{},
    /// The interpreter's outcome per input set under `strict`.
    strict: []const harness.Outcome = &.{},
    logs: []const []const u8 = &.{},
    child: ?std.process.Child = null,
    started: Io.Timestamp = undefined,
    built: anyerror!bool = false,
    build_ms: i64 = 0,
    problem: ?[]const u8 = null,
};

fn awaitBuild(io: Io, job: *Job) void {
    job.built = harness.finishBuild(io, &job.child.?);
    job.build_ms = job.started.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
}

fn tool(config: Config, backend: harness.Backend) []const u8 {
    return switch (backend) {
        .zig => config.zig,
        .rust => config.cargo,
    };
}

fn optimize(backend: harness.Backend) []const u8 {
    return switch (backend) {
        .zig => "ReleaseFast",
        .rust => "release",
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const config = try parse(try init.minimal.args.toSlice(arena), init.environ_map);
    const cwd = Dir.cwd();
    var library = cwd.openDir(io, config.circomlib, .{}) catch |err| {
        std.debug.print("codegen-circomlib: no clone at {s} ({t}); pass --circomlib PATH (or CIRCOMLIB)\n", .{ config.circomlib, err });
        std.process.exit(2);
    };
    defer library.close(io);
    var corpus = try cwd.openDir(io, config.corpus, .{});
    defer corpus.close(io);
    var cases = try corpus.openDir(io, "circomlib/witness", .{ .iterate = true });
    defer cases.close(io);

    // Fixtures in name order with their sets; directories are `<fixture>.<set>`.
    var names: std.ArrayList([]const u8) = .empty;
    {
        var entries = cases.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var fixtures: std.ArrayList([]const u8) = .empty;
    for (names.items) |name| {
        const fixture = fixtureKey(name);
        if (fixtures.items.len == 0 or !std.mem.eql(u8, fixtures.items[fixtures.items.len - 1], fixture)) try fixtures.append(arena, fixture);
    }
    // The real cases with a witness to check, as fixtures `real/<id>`.
    const use_real = if (config.real_src) |path| !std.mem.eql(u8, path, "none") else true;
    const record: ?real.Record = if (use_real) try real.load(io, arena, corpus) else null;
    var real_cases: std.StringHashMapUnmanaged(real.Case) = .empty;
    if (record) |manifest_record| for (manifest_record.cases) |case| {
        if (real.witness(case) == null) continue;
        const name = try std.fmt.allocPrint(arena, real_prefix ++ "{s}", .{case.id});
        try real_cases.put(arena, name, case);
        try fixtures.append(arena, name);
    };
    var selected: std.ArrayList([]const u8) = .empty;
    std.mem.sortUnstable([]const u8, fixtures.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var unique: usize = 0;
    for (fixtures.items) |fixture| {
        if (unique > 0 and std.mem.eql(u8, fixtures.items[unique - 1], fixture)) continue;
        fixtures.items[unique] = fixture;
        unique += 1;
    }
    fixtures.shrinkRetainingCapacity(unique);
    var selected_real: std.ArrayList(real.Case) = .empty;
    var skipped: usize = 0;
    for (fixtures.items, 0..) |fixture, position| {
        if (position % config.shards != config.shard or std.mem.indexOf(u8, fixture, config.only) == null) continue;
        if (real_cases.get(fixture)) |case| {
            const named = std.mem.eql(u8, config.only, fixture) or std.mem.eql(u8, config.only, case.id);
            const r1cs = if (case.reference.?.r1cs) |digest| digest.byte_length else 0;
            const why: ?[]const u8 = for (excluded) |id| {
                if (std.mem.eql(u8, id, case.id)) break "left out by default, run it with --only " ++ real_prefix ++ "<id>";
            } else if (r1cs > config.max_r1cs_mib <<| 20) try std.fmt.allocPrint(arena, "the reference .r1cs is over {d} MiB, raise --max-r1cs-mib to run it", .{config.max_r1cs_mib}) else null;
            if (why != null and !named) {
                skipped += 1;
                std.debug.print("{s} excluded: {s} ({d} r1cs bytes)\n", .{ fixture, why.?, r1cs });
                continue;
            }
            try selected_real.append(arena, case);
        }
        try selected.append(arena, fixture);
    }

    try cwd.createDirPath(io, config.out);
    const work_root = try cwd.realPathFileAlloc(io, config.out, arena);
    // Every file the selected real cases stage is checked before anything runs.
    var checked: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (selected_real.items.len > 0) {
        const clone = try cwd.realPathFileAlloc(io, config.circomlib, arena);
        const real_config: real.Config = .{ .circomlib = clone, .real_src = config.real_src orelse try std.fs.path.join(arena, &.{ std.fs.path.dirname(clone) orelse ".", "real-src" }) };
        var mounts = cwd.openDir(io, real_config.real_src, .{}) catch |err| {
            std.debug.print(
                \\codegen-circomlib: no real-src at {s} ({t}); clone the repositories projects.json's `repos` names into it
                \\  (`git -c core.hooksPath=/dev/null clone --depth 1 ...`), or pass --real-src PATH (or REAL_SRC), or --real-src none.
                \\
            , .{ real_config.real_src, err });
            std.process.exit(2);
        };
        mounts.close(io);
        checked = try real.check(io, arena, corpus, real_config, record.?, selected_real.items);
    }
    var totals: struct { cases: usize = 0, real: usize = 0, excluded: usize = 0, built: usize = 0, runs: usize = 0, strict_runs: usize = 0, identical: usize = 0, rejected: usize = 0, failures: usize = 0 } = .{ .real = selected_real.items.len, .excluded = skipped };

    // Up to `jobs` fixture and backend pairs at a time, each batch in its own arena.
    var pending: std.ArrayList(Job) = .empty;
    var fixture_list: std.ArrayList(Fixture) = .empty;
    for (selected.items) |fixture| {
        if (real_cases.get(fixture)) |case| {
            const stage_path = try std.fmt.allocPrint(arena, "{s}/{s}.stage", .{ work_root, fixture });
            const sets = try arena.alloc(Set, 1);
            sets[0] = try realSet(arena, case, checked);
            try fixture_list.append(arena, .{ .name = fixture, .sources = try real.sources(io, gpa, arena, checked, case, stage_path), .options = try real.options(case), .sets = sets });
            continue;
        }
        var sets: std.ArrayList(Set) = .empty;
        for (names.items) |name| {
            if (std.mem.eql(u8, fixtureKey(name), fixture)) try sets.append(arena, try loadSet(io, arena, cases, name));
        }
        const staged = try stage(io, arena, corpus, library, fixture);
        try fixture_list.append(arena, .{ .name = fixture, .sources = staged.sources, .options = staged.options, .sets = sets.items });
    }
    for (fixture_list.items) |*fixture| {
        for (config.backends) |backend| try pending.append(arena, .{ .fixture = fixture, .backend = backend });
    }

    var start: usize = 0;
    while (start < pending.items.len) : (start += config.jobs) {
        var batch_state: std.heap.ArenaAllocator = .init(gpa);
        defer batch_state.deinit();
        const batch_arena = batch_state.allocator();
        const batch = pending.items[start..@min(start + config.jobs, pending.items.len)];
        for (batch) |*job| {
            totals.cases += 1;
            const work = try std.fmt.allocPrint(arena, "{s}/{s}-{t}", .{ work_root, job.fixture.name, job.backend });
            job.work = work;
            cwd.deleteTree(io, work) catch {};
            try cwd.createDirPath(io, work);
            job.prepared = harness.prepareWith(batch_arena, job.fixture.sources, job.fixture.options, "main", job.backend) catch |err| {
                job.problem = try std.fmt.allocPrint(arena, "generation failed: {t}", .{err});
                continue;
            };
            const files = job.prepared.project.files;
            job.source = files[files.len - 1].bytes.len;
            if (job.prepared.nondeterministic) {
                job.problem = "two generations differ";
                continue;
            }
            const outcomes = try batch_arena.alloc(harness.Outcome, job.fixture.sets.len);
            const logs = try batch_arena.alloc([]const u8, job.fixture.sets.len);
            const strict = try batch_arena.alloc(harness.Outcome, job.fixture.sets.len);
            for (outcomes, strict, logs, job.fixture.sets) |*outcome, *strict_outcome, *log, set| {
                outcome.* = try harness.expected(batch_arena, job.prepared, set.json, false, log);
                strict_outcome.* = try harness.expected(batch_arena, job.prepared, set.json, true, null);
            }
            job.expected = outcomes;
            job.strict = strict;
            job.logs = logs;
            job.project = try harness.write(io, batch_arena, work, job.prepared.project);
            job.started = Io.Timestamp.now(io, .awake);
            job.child = try harness.startBuild(io, batch_arena, job.backend, tool(config, job.backend), job.project, optimize(job.backend));
        }
        // Each build is awaited on its own, so its build_ms ends when it does.
        var builds: Io.Group = .init;
        for (batch) |*job| {
            if (job.child != null) builds.async(io, awaitBuild, .{ io, job });
        }
        try builds.await(io);
        for (batch) |*job| {
            if (job.child != null) {
                if (try job.built) totals.built += 1 else job.problem = try std.fmt.allocPrint(arena, "build failed, see {s}/build.log", .{job.project});
            }
        }
        // Run serially and compare.
        for (batch) |*job| {
            if (job.problem == null) {
                const binary = try harness.binary(batch_arena, job.backend, optimize(job.backend), "main");
                for (job.fixture.sets, job.expected, job.strict, job.logs) |set, want, want_strict, want_log| {
                    const strict = try harness.run(io, batch_arena, job.project, binary, set.json, true, null);
                    totals.strict_runs += 1;
                    if (!want_strict.eql(strict)) {
                        job.problem = try std.fmt.allocPrint(arena, "{s} --strict: interpreter {s}, generated {s}", .{ set.name, try want_strict.describe(batch_arena), try strict.describe(batch_arena) });
                        break;
                    }
                    var log: []const u8 = undefined;
                    const got = try harness.run(io, batch_arena, job.project, binary, set.json, false, &log);
                    totals.runs += 1;
                    if (!want.eql(got)) {
                        job.problem = try std.fmt.allocPrint(arena, "{s}: interpreter {s}, generated {s}", .{ set.name, try want.describe(batch_arena), try got.describe(batch_arena) });
                        break;
                    }
                    if (!std.mem.eql(u8, want_log, log)) {
                        job.problem = try std.fmt.allocPrint(arena, "{s}: interpreter logs differ from the generated binary's", .{set.name});
                        break;
                    }
                    if (againstReference(set, got)) |problem| {
                        job.problem = try std.fmt.allocPrint(arena, "{s}: {s}", .{ set.name, problem });
                        break;
                    }
                    if (got == .wtns) totals.identical += 1 else totals.rejected += 1;
                }
            }
            if (job.problem) |problem| {
                totals.failures += 1;
                std.debug.print("{s} {t} FAIL {s}\n", .{ job.fixture.name, job.backend, problem });
            } else {
                std.debug.print("{s} {t} ok: source={d} build_ms={d} sets={d}\n", .{ job.fixture.name, job.backend, job.source, job.build_ms, job.fixture.sets.len });
                cwd.deleteTree(io, job.work) catch {};
            }
        }
    }
    std.debug.print("codegen-circomlib (shard {d}/{d}): cases={d} real={d} excluded={d} built={d} runs={d} strict_runs={d} identical={d} rejected={d} failures={d}\n", .{
        config.shard, config.shards, totals.cases, totals.real, totals.excluded, totals.built, totals.runs, totals.strict_runs, totals.identical, totals.rejected, totals.failures,
    });
    if (totals.failures > 0 or totals.cases == 0) std.process.exit(1);
}
