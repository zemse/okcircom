//! B28 benchmark runner (docs/bench-protocol.md). Times the pinned reference Circom and okcircom as cold
//! processes, in pairs whose order and case order are drawn from a recorded seed, validates every run's
//! artifacts against the reference's, and writes raw samples per batch; `summarize` pools batches.
//!
//!   zig build bench -Doptimize=ReleaseFast -- run [--only TEXT,...] [--group G,...] [--mode M,...]
//!       [--reference PATH] [--circomlib PATH] [--node PATH] [--seed N] [--batch-id ID] [--out FILE]
//!       [--work DIR] [--warmups N] [--rounds N] [--timeout-ms N] [--threads N] [--allow-instrumented]
//!   zig build bench -- prepare [selection flags] [--zig PATH] [--cargo PATH]
//!   zig build bench -- summarize [--informational] --json FILE --markdown FILE BATCH.json...
//!   zig build bench -- list [selection flags]
//!
//! The step also installs this runner as `zig-out/bin/okcircom-bench`, which keeps the okcircom path and build
//! mode of the step that built it. `--reference` (or CIRCOM) defaults to `<root>/tools/local/circom-v2.2.3`,
//! `--circomlib` (or CIRCOMLIB) to the build's `-Dcircomlib`. `prepare` builds the generated witness binaries
//! that the `generated_*` modes time, outside any timing.
const std = @import("std");
const bench = @import("bench");
const manifest = @import("manifest");
const reference = @import("reference");
const options = @import("bench_options");

const Io = std.Io;
const Dir = Io.Dir;
const posix = std.posix;

const Config = struct {
    command: []const u8,
    root: []const u8 = options.root,
    okcircom: []const u8 = options.okcircom,
    optimize: []const u8 = options.optimize,
    reference: ?[]const u8 = null,
    circomlib: []const u8 = options.circomlib,
    node: []const u8 = "node",
    zig: []const u8 = options.zig,
    cargo: []const u8 = "cargo",
    corpus: ?[]const u8 = null,
    only: []const u8 = "",
    group: []const u8 = "",
    mode: []const u8 = "",
    seed: ?u64 = null,
    batch_id: ?[]const u8 = null,
    out: ?[]const u8 = null,
    work: ?[]const u8 = null,
    warmups: ?u32 = null,
    rounds: ?u32 = null,
    timeout_ms: ?u64 = null,
    /// okcircom `--threads N`, passed only if its `--help` lists the flag; null runs its default.
    threads: ?u32 = null,
    allow_instrumented: bool = false,
    informational: bool = false,
    json: ?[]const u8 = null,
    markdown: ?[]const u8 = null,
    inputs: []const []const u8 = &.{},
};

fn usage() noreturn {
    std.debug.print(
        \\usage: okcircom-bench run|prepare|list [--only TEXT,...] [--group G,...] [--mode M,...] [flags]
        \\       okcircom-bench summarize [--informational] --json FILE --markdown FILE BATCH.json...
        \\       okcircom-bench digest KIND N
        \\see tools/bench/main.zig and docs/bench-protocol.md
        \\
    , .{});
    std.process.exit(2);
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("okcircom-bench: " ++ format ++ "\n", args);
    std.process.exit(2);
}

fn parse(arena: std.mem.Allocator, args: []const []const u8, environ: *std.process.Environ.Map) !Config {
    if (args.len < 2) usage();
    var config: Config = .{ .command = args[1], .reference = environ.get("CIRCOM") };
    if (environ.get("CIRCOMLIB")) |path| config.circomlib = path;
    var inputs: std.ArrayList([]const u8) = .empty;
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        const flag = args[index];
        if (std.mem.eql(u8, flag, "--allow-instrumented")) {
            config.allow_instrumented = true;
            continue;
        }
        if (std.mem.eql(u8, flag, "--informational")) {
            config.informational = true;
            continue;
        }
        if (!std.mem.startsWith(u8, flag, "--")) {
            try inputs.append(arena, flag);
            continue;
        }
        index += 1;
        if (index >= args.len) usage();
        const value = args[index];
        const eql = std.mem.eql;
        if (eql(u8, flag, "--root")) {
            config.root = value;
        } else if (eql(u8, flag, "--okcircom")) {
            config.okcircom = value;
        } else if (eql(u8, flag, "--optimize")) {
            config.optimize = value;
        } else if (eql(u8, flag, "--reference")) {
            config.reference = value;
        } else if (eql(u8, flag, "--circomlib")) {
            config.circomlib = value;
        } else if (eql(u8, flag, "--node")) {
            config.node = value;
        } else if (eql(u8, flag, "--zig")) {
            config.zig = value;
        } else if (eql(u8, flag, "--cargo")) {
            config.cargo = value;
        } else if (eql(u8, flag, "--corpus")) {
            config.corpus = value;
        } else if (eql(u8, flag, "--only")) {
            config.only = value;
        } else if (eql(u8, flag, "--group")) {
            config.group = value;
        } else if (eql(u8, flag, "--mode")) {
            config.mode = value;
        } else if (eql(u8, flag, "--seed")) {
            config.seed = try std.fmt.parseUnsigned(u64, value, 10);
        } else if (eql(u8, flag, "--batch-id")) {
            config.batch_id = value;
        } else if (eql(u8, flag, "--out")) {
            config.out = value;
        } else if (eql(u8, flag, "--work")) {
            config.work = value;
        } else if (eql(u8, flag, "--warmups")) {
            config.warmups = try std.fmt.parseUnsigned(u32, value, 10);
        } else if (eql(u8, flag, "--rounds")) {
            config.rounds = try std.fmt.parseUnsigned(u32, value, 10);
        } else if (eql(u8, flag, "--threads")) {
            config.threads = try std.fmt.parseUnsigned(u32, value, 10);
        } else if (eql(u8, flag, "--timeout-ms")) {
            config.timeout_ms = try std.fmt.parseUnsigned(u64, value, 10);
        } else if (eql(u8, flag, "--json")) {
            config.json = value;
        } else if (eql(u8, flag, "--markdown")) {
            config.markdown = value;
        } else usage();
    }
    config.inputs = inputs.items;
    return config;
}

/// Comma-separated `list` contains `value` (exactly, or as a substring when `substring`); an empty list matches.
fn listed(list: []const u8, value: []const u8, substring: bool) bool {
    if (list.len == 0) return true;
    var parts = std.mem.splitScalar(u8, list, ',');
    while (parts.next()) |part| {
        if (substring and std.mem.indexOf(u8, value, part) != null) return true;
        if (!substring and std.mem.eql(u8, value, part)) return true;
    }
    return false;
}

const Unit = struct {
    case: bench.CorpusCase,
    mode: bench.Mode,
    /// Per-unit directory under the work root, and the case's own (shared by its modes).
    name: []const u8,
    case_dir: []const u8,
    entry: []const u8,
    stem: []const u8,
    include_dirs: []const []const u8,
    /// Golden artifacts the reference must reproduce (fixture captures, witness outcome), by kind.
    golden: []const bench.Artifact = &.{},
    reasons: std.ArrayList([]const u8) = .empty,
    /// The reference's first run: the oracle for every later run of both tools.
    oracle: ?[]const bench.Artifact = null,
    /// okcircom's artifacts from a run before the reference's first, checked once the oracle exists.
    pending: ?[]const ?bench.Artifact = null,
    samples: std.ArrayList(bench.Sample) = .empty,
};

fn selectUnits(arena: std.mem.Allocator, corpus: bench.Corpus, config: Config) ![]Unit {
    var units: std.ArrayList(Unit) = .empty;
    for (corpus.cases) |case| {
        if (!listed(config.only, case.id, true) or !listed(config.group, case.group, false)) continue;
        for (case.modes) |mode| {
            if (!listed(config.mode, @tagName(mode), false)) continue;
            const case_dir = try arena.dupe(u8, case.id);
            std.mem.replaceScalar(u8, case_dir, '/', '_');
            const name = try std.fmt.allocPrint(arena, "{s}.{t}", .{ case_dir, mode });
            try units.append(arena, .{ .case = case, .mode = mode, .name = name, .case_dir = case_dir, .entry = "", .stem = "", .include_dirs = &.{} });
        }
    }
    return units.items;
}

fn matches(record: manifest.File, bytes: []const u8) bool {
    return bytes.len == record.byte_length and std.mem.eql(u8, &bench.hexDigest(bytes), record.sha256);
}

/// Writes the unit's sources into `dir` and fills its entry, stem, include dirs and goldens.
fn stage(arena: std.mem.Allocator, io: Io, root: Dir, circomlib: ?Dir, unit: *Unit, dir: Dir) !void {
    unit.golden = &.{};
    if (unit.case.generator) |generator| {
        const generated = try bench.generate(arena, generator.kind, generator.n);
        if (!std.mem.eql(u8, &generated.digest(), generator.sha256)) return error.GeneratedDigestChanged;
        for (generated.files) |file| {
            if (std.fs.path.dirname(file.path)) |parent| try dir.createDirPath(io, parent);
            try dir.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
        }
        unit.entry = "main.circom";
        unit.stem = "main";
    } else {
        const fixture = unit.case.fixture.?;
        const plan = (try manifest.parse(arena, try root.readFileAlloc(io, try std.fs.path.join(arena, &.{ fixture, "manifest.json" }), arena, .limited(1 << 22)))).value;
        const invocation = try reference.checkInvocation(plan);
        for (plan.sources, 0..) |source, index| {
            const bytes = if (unit.case.circomlib and index > 0)
                try (circomlib orelse return error.NoCircomlibClone).readFileAlloc(io, source.file.path["circomlib/".len..], arena, .limited(1 << 24))
            else
                try root.readFileAlloc(io, try std.fs.path.join(arena, &.{ fixture, source.file.path }), arena, .limited(1 << 24));
            if (!matches(source.file, bytes)) return error.SourceDigestChanged;
            if (std.fs.path.dirname(source.file.path)) |parent| try dir.createDirPath(io, parent);
            try dir.writeFile(io, .{ .sub_path = source.file.path, .data = bytes });
        }
        unit.entry = plan.entry;
        unit.stem = invocation.stem;
        unit.include_dirs = plan.include_dirs;
        if (unit.case.golden) |golden| if (unit.mode == .both or unit.mode == .witness) {
            const capture = (try manifest.parse(arena, try root.readFileAlloc(io, try std.fs.path.join(arena, &.{ golden, "manifest.json" }), arena, .limited(1 << 22)))).value;
            var artifacts: std.ArrayList(bench.Artifact) = .empty;
            for (capture.capture.?.artifacts) |artifact| try artifacts.append(arena, .{ .kind = @tagName(artifact.kind), .sha256 = artifact.file.sha256, .bytes = artifact.file.byte_length });
            unit.golden = artifacts.items;
        };
    }
    if (unit.case.witness) |witness| switch (unit.mode) {
        .witness, .generated_zig, .generated_rust => {
            try dir.writeFile(io, .{ .sub_path = "input.json", .data = try root.readFileAlloc(io, try std.fs.path.join(arena, &.{ witness, "input.json" }), arena, .limited(1 << 24)) });
            const Outcome = struct { exit_code: u8, wtns_sha256: ?[]const u8, wtns_bytes: u64 };
            const outcome = try std.json.parseFromSliceLeaky(Outcome, arena, try root.readFileAlloc(io, try std.fs.path.join(arena, &.{ witness, "outcome.json" }), arena, .limited(1 << 20)), .{ .ignore_unknown_fields = true });
            if (outcome.exit_code != 0) return error.WitnessInputRejected;
            unit.golden = try std.mem.concat(arena, bench.Artifact, &.{ unit.golden, &.{.{ .kind = "wtns", .sha256 = outcome.wtns_sha256.?, .bytes = outcome.wtns_bytes }} });
        },
        else => {},
    };
}

/// Artifact kinds each mode validates, in order, and where each tool writes them.
fn artifactKinds(mode: bench.Mode) []const []const u8 {
    return switch (mode) {
        .both => &.{ "r1cs", "sym" },
        .r1cs => &.{"r1cs"},
        .sym => &.{"sym"},
        .witness => &.{ "r1cs", "sym", "wtns" },
        .generated_zig, .generated_rust => &.{"wtns"},
        .startup => &.{},
        .json => &.{"json"},
    };
}

fn artifactPath(arena: std.mem.Allocator, unit: *const Unit, tool: bench.Tool, kind: []const u8) ![]const u8 {
    // node writes the reference witness under a fixed name; okcircom and the generated binaries use the stem.
    if (std.mem.eql(u8, kind, "wtns") and tool == .reference) return "out/witness.wtns";
    if (std.mem.eql(u8, kind, "json")) return std.fmt.allocPrint(arena, "out/{s}_constraints.json", .{unit.stem});
    return std.fmt.allocPrint(arena, "out/{s}.{s}", .{ unit.stem, kind });
}

const Paths = struct {
    reference: []const u8,
    okcircom: []const u8,
    node: []const u8,
    prepared: []const u8,
    /// `--threads` value for okcircom compiles, when the batch requests one and okcircom supports it.
    threads: ?[]const u8 = null,
    effective_threads: u32 = 1,
};

/// The processes of one sample, in order.
fn commands(arena: std.mem.Allocator, unit: *const Unit, tool: bench.Tool, paths: Paths) ![]const []const []const u8 {
    const optimization: []const u8 = switch (unit.case.optimization) {
        .O0 => "--O0",
        .O1 => "--O1",
        .O2 => "--O2",
    };
    var argv: std.ArrayList([]const u8) = .empty;
    const bin = if (tool == .reference) paths.reference else paths.okcircom;
    switch (unit.mode) {
        .startup => return try arena.dupe([]const []const u8, &.{try arena.dupe([]const u8, &.{ bin, if (tool == .reference) "--version" else "--help" })}),
        .generated_zig, .generated_rust => {
            const one: []const []const u8 = if (tool == .reference) try arena.dupe([]const u8, &.{
                paths.node,
                try std.fmt.allocPrint(arena, "{s}/{s}_js/generate_witness.js", .{ paths.prepared, unit.stem }),
                try std.fmt.allocPrint(arena, "{s}/{s}_js/{s}.wasm", .{ paths.prepared, unit.stem, unit.stem }),
                "input.json",
                "out/witness.wtns",
            }) else try arena.dupe([]const u8, &.{
                if (unit.mode == .generated_zig)
                    try std.fmt.allocPrint(arena, "{s}/{s}_zig/zig-out/bin/{s}", .{ paths.prepared, unit.stem, unit.stem })
                else
                    try std.fmt.allocPrint(arena, "{s}/{s}_rust/target/release/{s}", .{ paths.prepared, unit.stem, unit.stem }),
                "input.json",
                try std.fmt.allocPrint(arena, "out/{s}.wtns", .{unit.stem}),
            });
            return try arena.dupe([]const []const u8, &.{one});
        },
        else => {},
    }
    try argv.appendSlice(arena, &.{ bin, unit.entry });
    switch (unit.mode) {
        .both => try argv.appendSlice(arena, &.{ "--r1cs", "--sym" }),
        .r1cs => try argv.append(arena, "--r1cs"),
        .sym => try argv.append(arena, "--sym"),
        .json => try argv.append(arena, "--json"),
        .witness => if (tool == .reference)
            try argv.appendSlice(arena, &.{ "--wasm", "--r1cs", "--sym" })
        else
            try argv.appendSlice(arena, &.{ "--r1cs", "--sym", "--wtns", "input.json" }),
        else => unreachable,
    }
    try argv.appendSlice(arena, &.{ optimization, "--prime", "bn128" });
    for (unit.include_dirs) |dir| try argv.appendSlice(arena, &.{ "-l", dir });
    try argv.appendSlice(arena, &.{ "-o", "out" });
    if (tool == .okcircom) if (paths.threads) |threads| try argv.appendSlice(arena, &.{ "--threads", threads });
    if (unit.mode == .witness and tool == .reference) {
        const node: []const []const u8 = try arena.dupe([]const u8, &.{
            paths.node,
            try std.fmt.allocPrint(arena, "out/{s}_js/generate_witness.js", .{unit.stem}),
            try std.fmt.allocPrint(arena, "out/{s}_js/{s}.wasm", .{ unit.stem, unit.stem }),
            "input.json",
            "out/witness.wtns",
        });
        return try arena.dupe([]const []const u8, &.{ argv.items, node });
    }
    return try arena.dupe([]const []const u8, &.{argv.items});
}

/// Kills the process group of the running child once its deadline passes.
const Watchdog = struct {
    pid: std.atomic.Value(i32) = .init(0),
    deadline_ns: std.atomic.Value(i64) = .init(0),
    fired: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),

    fn loop(watchdog: *Watchdog, io: Io) void {
        while (!watchdog.stop.load(.acquire)) {
            io.sleep(.fromMilliseconds(10), .awake) catch return;
            const pid = watchdog.pid.load(.acquire);
            if (pid == 0) continue;
            if (nowNs(io) < watchdog.deadline_ns.load(.acquire)) continue;
            watchdog.fired.store(true, .release);
            posix.kill(-pid, .KILL) catch {};
        }
    }
};

fn nowNs(io: Io) i64 {
    return @intCast(Io.Timestamp.now(io, .awake).toNanoseconds());
}

const Measured = struct { wall_ns: u64, user_ns: u64, sys_ns: u64, maxrss: u64, status: bench.Status, exit_code: ?i32 };

fn timevalNs(tv: std.c.timeval) u64 {
    return @as(u64, @intCast(tv.sec)) * std.time.ns_per_s + @as(u64, @intCast(tv.usec)) * std.time.ns_per_us;
}

/// One cold process: spawn, blocking `wait4` for its rusage, wall time from before spawn to after reap.
fn measure(io: Io, watchdog: *Watchdog, dir: Dir, argv: []const []const u8, timeout_ms: u64) !Measured {
    const stdout = try dir.createFile(io, "stdout", .{});
    defer stdout.close(io);
    const stderr = try dir.createFile(io, "stderr", .{});
    defer stderr.close(io);
    const start = nowNs(io);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdin = .ignore,
        .stdout = .{ .file = stdout },
        .stderr = .{ .file = stderr },
        .pgid = 0,
    }) catch return .{ .wall_ns = 0, .user_ns = 0, .sys_ns = 0, .maxrss = 0, .status = .spawn_failed, .exit_code = null };
    const pid = child.id.?;
    watchdog.fired.store(false, .release);
    watchdog.deadline_ns.store(start + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms, .release);
    watchdog.pid.store(pid, .release);
    var status: c_int = undefined;
    var resources: std.c.rusage = undefined;
    while (true) {
        const result = std.c.wait4(pid, &status, 0, &resources);
        switch (posix.errno(result)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const end = nowNs(io);
    watchdog.pid.store(0, .release);
    child.id = null;
    const term = Io.Threaded.statusToTerm(@bitCast(status));
    var measured: Measured = .{
        .wall_ns = @intCast(end - start),
        .user_ns = timevalNs(resources.utime),
        .sys_ns = timevalNs(resources.stime),
        .maxrss = @intCast(resources.maxrss),
        .status = .ok,
        .exit_code = null,
    };
    if (watchdog.fired.load(.acquire)) {
        measured.status = .timeout;
    } else switch (term) {
        .exited => |code| {
            measured.exit_code = code;
            if (code != 0) measured.status = .exit_failure;
        },
        else => measured.status = .signaled,
    }
    return measured;
}

/// Digests every artifact the mode expects; `scratch` holds the file bytes, `arena` the result.
fn readArtifacts(arena: std.mem.Allocator, scratch: std.mem.Allocator, io: Io, dir: Dir, unit: *const Unit, tool: bench.Tool) ![]const ?bench.Artifact {
    const kinds = artifactKinds(unit.mode);
    const found = try arena.alloc(?bench.Artifact, kinds.len);
    for (kinds, found) |kind, *slot| {
        const bytes = dir.readFileAlloc(io, try artifactPath(scratch, unit, tool, kind), scratch, .limited(1 << 31)) catch {
            slot.* = null;
            continue;
        };
        defer scratch.free(bytes);
        slot.* = .{ .kind = kind, .sha256 = try arena.dupe(u8, &bench.hexDigest(bytes)), .bytes = bytes.len };
    }
    return found;
}

/// Runs one sample of `tool` for `unit` and validates it against the unit's oracle.
fn sample(arena: std.mem.Allocator, scratch: std.mem.Allocator, io: Io, watchdog: *Watchdog, unit: *Unit, dir: Dir, tool: bench.Tool, round: i32, first: bool, paths: Paths, timeout_ms: u64) !void {
    dir.deleteTree(io, "out") catch {};
    try dir.createDirPath(io, "out");
    const argvs = try commands(scratch, unit, tool, paths);
    var result: bench.Sample = .{ .tool = tool, .round = round, .first = first, .wall_ns = 0, .user_ns = 0, .sys_ns = 0, .maxrss = 0, .status = .ok, .threads = if (tool == .okcircom) paths.effective_threads else null };
    var parts: std.ArrayList(u64) = .empty;
    for (argvs) |argv| {
        const measured = try measure(io, watchdog, dir, argv, timeout_ms);
        result.wall_ns += measured.wall_ns;
        result.user_ns += measured.user_ns;
        result.sys_ns += measured.sys_ns;
        result.maxrss = @max(result.maxrss, measured.maxrss);
        result.exit_code = measured.exit_code;
        result.status = measured.status;
        try parts.append(arena, measured.wall_ns);
        if (measured.status != .ok) break;
    }
    if (argvs.len > 1) result.parts_ns = parts.items;
    if (result.status == .ok) {
        const found = try readArtifacts(arena, scratch, io, dir, unit, tool);
        if (unit.oracle) |oracle| {
            result.status = bench.compareArtifacts(oracle, found);
        } else if (tool == .reference) {
            // The reference's first run is the oracle; it must write every artifact and match the goldens.
            var artifacts = try arena.alloc(bench.Artifact, found.len);
            for (found, 0..) |artifact, index| {
                artifacts[index] = artifact orelse {
                    result.status = .missing_artifact;
                    break;
                };
            }
            if (result.status == .ok) {
                unit.oracle = artifacts;
                for (unit.golden) |golden| for (artifacts) |artifact| {
                    if (!std.mem.eql(u8, golden.kind, artifact.kind)) continue;
                    if (!std.mem.eql(u8, golden.sha256, artifact.sha256) or golden.bytes != artifact.bytes)
                        try unit.reasons.append(arena, try std.fmt.allocPrint(arena, "reference {s} differs from the golden", .{artifact.kind}));
                };
            }
        } else {
            // okcircom ran first in the very first pair; it is checked once the reference has run.
            unit.pending = found;
        }
    }
    if (tool == .reference and unit.oracle != null) if (unit.pending) |pending| {
        const status = bench.compareArtifacts(unit.oracle.?, pending);
        if (status != .ok) {
            for (unit.samples.items) |*earlier| if (earlier.tool == .okcircom and earlier.status == .ok) {
                earlier.status = status;
                break;
            };
        }
        unit.pending = null;
    };
    try unit.samples.append(arena, result);
}

fn captureOutput(arena: std.mem.Allocator, io: Io, argv: []const []const u8) []const u8 {
    const result = std.process.run(arena, io, .{ .argv = argv }) catch return "unknown";
    if (result.term != .exited or result.term.exited != 0) return "unknown";
    return std.mem.trim(u8, result.stdout, " \n");
}

fn sha256File(arena: std.mem.Allocator, io: Io, path: []const u8) ?[64]u8 {
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 30)) catch return null;
    defer arena.free(bytes);
    return bench.hexDigest(bytes);
}

fn pinnedReference(arena: std.mem.Allocator) ![]const u8 {
    const Oracle = struct { binary_sha256: []const u8 };
    const oracle = try std.json.parseFromSliceLeaky(Oracle, arena, reference.oracle_json, .{ .ignore_unknown_fields = true });
    return oracle.binary_sha256;
}

fn writeJson(arena: std.mem.Allocator, io: Io, path: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_1 });
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var config = try parse(arena, args, init.environ_map);
    const eql = std.mem.eql;
    if (eql(u8, config.command, "summarize")) return summarizeCommand(arena, io, config);
    if (eql(u8, config.command, "digest")) {
        // `digest KIND N`: the digest a corpus entry freezes for a generated workload.
        if (config.inputs.len != 2) usage();
        const kind = std.meta.stringToEnum(bench.GeneratorKind, config.inputs[0]) orelse usage();
        const generated = try bench.generate(arena, kind, try std.fmt.parseUnsigned(u32, config.inputs[1], 10));
        var total: usize = 0;
        for (generated.files) |file| total += file.bytes.len;
        std.debug.print("{s} {d} files {d} bytes\n", .{ generated.digest(), generated.files.len, total });
        return;
    }
    if (!eql(u8, config.command, "run") and !eql(u8, config.command, "prepare") and !eql(u8, config.command, "list")) usage();

    const cwd = Dir.cwd();
    var root = try cwd.openDir(io, config.root, .{});
    defer root.close(io);
    const corpus_bytes = if (config.corpus) |path| try cwd.readFileAlloc(io, path, arena, .limited(1 << 24)) else bench.corpus_json;
    const corpus = try bench.parseCorpus(arena, corpus_bytes);
    const units = try selectUnits(arena, corpus, config);
    if (units.len == 0) fatal("no case matches the selection", .{});
    if (eql(u8, config.command, "list")) {
        for (units) |unit| std.debug.print("{s} {t} {s}\n", .{ unit.case.id, unit.mode, unit.case.group });
        return;
    }

    const reference_path = config.reference orelse try std.fs.path.join(arena, &.{ config.root, "tools/local/circom-v2.2.3/target/release/circom" });
    const pinned = try pinnedReference(arena);
    const found = sha256File(arena, io, reference_path);
    bench.checkPin(pinned, if (found) |*digest| digest else null) catch |err| switch (err) {
        error.MissingPin => fatal("missing pin: no reference binary at {s} (or no pinned digest); pass --reference or CIRCOM", .{reference_path}),
        error.PinMismatch => fatal("{s} is not the pinned reference {s}", .{ reference_path, pinned }),
    };
    const reference_digest = try arena.dupe(u8, &found.?);
    config.okcircom = try cwd.realPathFileAlloc(io, config.okcircom, arena);
    const okcircom_digest = try arena.dupe(u8, &(sha256File(arena, io, config.okcircom) orelse fatal("no okcircom at {s}", .{config.okcircom})));
    const instrumented = bench.instrumented(config.optimize);
    if (instrumented and !config.allow_instrumented)
        fatal("okcircom was built `{s}`; benchmarks need -Doptimize=ReleaseFast (or --allow-instrumented for an informational batch)", .{config.optimize});
    const logical_cpus = std.fmt.parseUnsigned(u32, captureOutput(arena, io, &.{ "sysctl", "-n", "hw.ncpu" }), 10) catch 0;
    const threads = bench.threadSetting(captureOutput(arena, io, &.{ config.okcircom, "--help" }), config.threads, logical_cpus);
    if (config.threads != null and !threads.flag_supported)
        std.debug.print("okcircom-bench: this okcircom has no --threads; it runs single-threaded and the batch records --threads {d} with 1 effective\n", .{config.threads.?});
    const threads_arg: ?[]const u8 = if (threads.flag_supported) if (config.threads) |n| try std.fmt.allocPrint(arena, "{d}", .{n}) else null else null;

    var needs_circomlib = false;
    for (units) |unit| needs_circomlib = needs_circomlib or unit.case.circomlib;
    var circomlib: ?Dir = null;
    if (needs_circomlib) circomlib = cwd.openDir(io, config.circomlib, .{}) catch fatal("no circomlib clone at {s}; pass --circomlib or CIRCOMLIB", .{config.circomlib});
    defer if (circomlib) |*dir| dir.close(io);

    const work_path = config.work orelse try std.fs.path.join(arena, &.{ config.root, "zig-out/bench/work" });
    try cwd.createDirPath(io, work_path);
    var work = try cwd.openDir(io, work_path, .{});
    defer work.close(io);
    const work_real = try work.realPathFileAlloc(io, ".", arena);

    if (eql(u8, config.command, "prepare")) return prepareCommand(arena, io, config, root, circomlib, work, units, reference_path);

    const started = Io.Timestamp.now(io, .real).toSeconds();
    const seed = config.seed orelse @as(u64, @truncate(@as(u96, @bitCast(Io.Timestamp.now(io, .real).toNanoseconds()))));
    const batch_id = config.batch_id orelse try std.fmt.allocPrint(arena, "b{d}", .{started});
    const warmups = config.warmups orelse corpus.warmups;
    const rounds = config.rounds orelse corpus.rounds;
    const timeout_ms = config.timeout_ms orelse corpus.timeout_ms;
    const protocol = root.readFileAlloc(io, "docs/bench-protocol.md", arena, .limited(1 << 20)) catch fatal("no docs/bench-protocol.md under {s}", .{config.root});

    // Stages every unit twice, one directory per tool, before anything is timed.
    var dirs = try arena.alloc([2]Dir, units.len);
    var prepared = try arena.alloc([]const u8, units.len);
    for (units, 0..) |*unit, index| {
        work.deleteTree(io, unit.name) catch {};
        try work.createDirPath(io, unit.name);
        prepared[index] = try std.fs.path.join(arena, &.{ work_real, "prepared", unit.case_dir });
        for (&dirs[index], [_][]const u8{ "reference", "okcircom" }) |*dir, tool| {
            const path = try std.fs.path.join(arena, &.{ unit.name, tool });
            try work.createDirPath(io, path);
            dir.* = try work.openDir(io, path, .{});
            stage(arena, io, root, circomlib, unit, dir.*) catch |err| {
                try unit.reasons.append(arena, try std.fmt.allocPrint(arena, "staging: {t}", .{err}));
                break;
            };
        }
        if (unit.mode == .generated_zig or unit.mode == .generated_rust) {
            var dir = work.openDir(io, try std.fs.path.join(arena, &.{ "prepared", unit.case_dir }), .{}) catch {
                try unit.reasons.append(arena, "generated binaries not prepared (run prepare first)");
                continue;
            };
            dir.close(io);
        }
    }

    const uptime_before = captureOutput(arena, io, &.{"/usr/bin/uptime"});
    var watchdog: Watchdog = .{};
    const thread = try std.Thread.spawn(.{}, Watchdog.loop, .{ &watchdog, io });
    var prng: std.Random.DefaultPrng = .init(seed);
    const order = try arena.alloc(usize, units.len);
    const first = try arena.alloc(bench.Tool, units.len);
    var round: i32 = -@as(i32, @intCast(warmups));
    while (round < @as(i32, @intCast(rounds))) : (round += 1) {
        bench.roundOrder(prng.random(), order, first);
        var failures: u32 = 0;
        for (order, first) |index, tool| {
            const unit = &units[index];
            if (unit.reasons.items.len > 0) continue;
            const second: bench.Tool = if (tool == .reference) .okcircom else .reference;
            for ([_]bench.Tool{ tool, second }) |current| {
                var scratch: std.heap.ArenaAllocator = .init(init.gpa);
                defer scratch.deinit();
                const paths: Paths = .{ .reference = reference_path, .okcircom = config.okcircom, .node = config.node, .prepared = prepared[index], .threads = threads_arg, .effective_threads = threads.effective };
                try sample(arena, scratch.allocator(), io, &watchdog, unit, dirs[index][@backingInt(current)], current, round, current == tool, paths, timeout_ms);
                if (unit.samples.items[unit.samples.items.len - 1].status != .ok) failures += 1;
            }
        }
        std.debug.print("round {d}: {d} units, {d} failed runs\n", .{ round, units.len, failures });
    }
    watchdog.stop.store(true, .release);
    thread.join();
    const uptime_after = captureOutput(arena, io, &.{"/usr/bin/uptime"});

    const records = try arena.alloc(bench.CaseRecord, units.len);
    for (units, records) |*unit, *record| {
        if (unit.pending != null) try unit.reasons.append(arena, "okcircom artifacts never checked: the reference wrote no oracle");
        record.* = .{ .id = unit.case.id, .group = unit.case.group, .mode = unit.mode, .headline = unit.case.headline and unit.mode == .both, .reasons = unit.reasons.items, .samples = unit.samples.items };
    }
    const git_head = captureOutput(arena, io, &.{ "git", "-C", config.root, "rev-parse", "HEAD" });
    const git_status = captureOutput(arena, io, &.{ "git", "-C", config.root, "status", "--porcelain", "--untracked-files=no" });
    const batch: bench.Batch = .{
        .batch_id = batch_id,
        .seed = seed,
        .started_unix = started,
        .finished_unix = Io.Timestamp.now(io, .real).toSeconds(),
        .uptime_before = uptime_before,
        .uptime_after = uptime_after,
        .conforming = warmups == corpus.warmups and rounds == corpus.rounds and config.corpus == null and timeout_ms == corpus.timeout_ms,
        .warmups = warmups,
        .rounds = rounds,
        .host = .{
            .cpu = captureOutput(arena, io, &.{ "sysctl", "-n", "machdep.cpu.brand_string" }),
            .logical_cpus = logical_cpus,
            .okcircom_threads = threads.effective,
            .memory_bytes = std.fmt.parseUnsigned(u64, captureOutput(arena, io, &.{ "sysctl", "-n", "hw.memsize" }), 10) catch 0,
            .os = try std.fmt.allocPrint(arena, "macOS {s} ({s}), Darwin {s}", .{ captureOutput(arena, io, &.{ "sw_vers", "-productVersion" }), captureOutput(arena, io, &.{ "sw_vers", "-buildVersion" }), captureOutput(arena, io, &.{ "uname", "-r" }) }),
            .work_dir = work_real,
            .zig = @import("builtin").zig_version_string,
            .node = captureOutput(arena, io, &.{ config.node, "--version" }),
        },
        .reference = .{ .path = reference_path, .sha256 = reference_digest, .pinned_sha256 = pinned },
        .okcircom = .{ .path = config.okcircom, .sha256 = okcircom_digest, .optimize = config.optimize, .git_head = git_head, .git_dirty = git_status.len > 0 and !eql(u8, git_status, "unknown"), .instrumented = instrumented },
        .threads = threads,
        .corpus_sha256 = try arena.dupe(u8, &bench.hexDigest(corpus_bytes)),
        .protocol_sha256 = try arena.dupe(u8, &bench.hexDigest(protocol)),
        .cases = records,
    };
    const out = config.out orelse try std.fmt.allocPrint(arena, "{s}/zig-out/bench/{s}.json", .{ config.root, batch_id });
    try writeJson(arena, io, out, batch);

    var failed: u32 = 0;
    for (records) |record| {
        const summary = try bench.summarizeCase(arena, record, .{});
        var buffer: [32]u8 = undefined;
        const ratio = if (summary.ratio) |r| std.fmt.bufPrint(&buffer, "{d:.2}", .{r}) catch "?" else "n/a";
        if (!summary.ok) failed += 1;
        std.debug.print("{s} {t}: ratio {s} ref {d:.2} ms ok {d:.2} ms{s}", .{
            record.id,                                          record.mode,                                       ratio,
            if (summary.reference) |r| r.wall_ms.median else 0, if (summary.okcircom) |o| o.wall_ms.median else 0, if (summary.ok) "" else " FAILED:",
        });
        for (summary.reasons[0..@min(3, summary.reasons.len)]) |reason| std.debug.print(" {s};", .{reason});
        std.debug.print("\n", .{});
    }
    var series: [64]u8 = undefined;
    std.debug.print("batch {s}: seed {d}, okcircom {s}, {d} units, {d} failed, {s}\n  before: {s}\n  after:  {s}\n", .{ batch_id, seed, bench.seriesLabel(&series, threads), units.len, failed, out, uptime_before, uptime_after });
}

/// Builds the generated witness binaries and the reference wasm for the selected `generated_*` units: sources,
/// generated projects and wasm once per case, then only the selected backend, so each backend build can run in a
/// hold of its own.
fn prepareCommand(arena: std.mem.Allocator, io: Io, config: Config, root: Dir, circomlib: ?Dir, work: Dir, units: []Unit, reference_path: []const u8) !void {
    for (units) |*unit| {
        if (unit.mode != .generated_zig and unit.mode != .generated_rust) continue;
        const path = try std.fs.path.join(arena, &.{ "prepared", unit.case_dir });
        try work.createDirPath(io, path);
        var dir = try work.openDir(io, path, .{});
        defer dir.close(io);
        try stage(arena, io, root, circomlib, unit, dir);
        const js = try std.fmt.allocPrint(arena, "{s}_js", .{unit.stem});
        if (dir.access(io, js, .{})) |_| {} else |_| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(arena, &.{ config.okcircom, unit.entry, "--zig", "--rust", "--O1", "--prime", "bn128" });
            for (unit.include_dirs) |include| try argv.appendSlice(arena, &.{ "-l", include });
            try argv.appendSlice(arena, &.{ "-o", "." });
            try step(arena, io, dir, argv.items);
            var reference_argv: std.ArrayList([]const u8) = .empty;
            try reference_argv.appendSlice(arena, &.{ reference_path, unit.entry, "--wasm", "--O1", "--prime", "bn128" });
            for (unit.include_dirs) |include| try reference_argv.appendSlice(arena, &.{ "-l", include });
            try reference_argv.appendSlice(arena, &.{ "-o", "." });
            try step(arena, io, dir, reference_argv.items);
        }
        if (unit.mode == .generated_zig) {
            var zig_dir = try dir.openDir(io, try std.fmt.allocPrint(arena, "{s}_zig", .{unit.stem}), .{});
            defer zig_dir.close(io);
            try step(arena, io, zig_dir, &.{ config.zig, "build", "-Doptimize=ReleaseFast" });
        } else {
            var rust_dir = try dir.openDir(io, try std.fmt.allocPrint(arena, "{s}_rust", .{unit.stem}), .{});
            defer rust_dir.close(io);
            try step(arena, io, rust_dir, &.{ config.cargo, "build", "--release", "--quiet" });
        }
        std.debug.print("prepared {s} {t}\n", .{ unit.case.id, unit.mode });
    }
}

fn step(arena: std.mem.Allocator, io: Io, dir: Dir, argv: []const []const u8) !void {
    const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    if (result.term != .exited or result.term.exited != 0) fatal("{s} failed: {s}", .{ argv[0], result.stderr });
}

fn summarizeCommand(arena: std.mem.Allocator, io: Io, config: Config) !void {
    const json_path = config.json orelse usage();
    const markdown_path = config.markdown orelse usage();
    if (config.inputs.len == 0) usage();
    const cwd = Dir.cwd();
    var batches: std.ArrayList(bench.Batch) = .empty;
    for (config.inputs) |path| {
        const bytes = try cwd.readFileAlloc(io, path, arena, .limited(1 << 30));
        try batches.append(arena, try std.json.parseFromSliceLeaky(bench.Batch, arena, bytes, .{}));
    }
    const corpus = try bench.parseCorpus(arena, if (config.corpus) |path| try cwd.readFileAlloc(io, path, arena, .limited(1 << 24)) else bench.corpus_json);
    const summary = bench.summarize(arena, batches.items, corpus, .{ .informational = config.informational }, .{}) catch |err|
        fatal("cannot pool these batches: {t}", .{err});
    try writeJson(arena, io, json_path, summary);
    var markdown: Io.Writer.Allocating = .init(arena);
    try bench.renderMarkdown(&markdown.writer, summary);
    try cwd.writeFile(io, .{ .sub_path = markdown_path, .data = markdown.written() });
    for (summary.aggregates) |agg| {
        std.debug.print("{s}: {d}/{d} successful, geomean {d:.3}\n", .{ agg.label, agg.successful, agg.cases, agg.geomean orelse 0 });
    }
}
