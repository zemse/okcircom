//! C1 real-world corpora: circomlib-ml, zk-email-verify and semaphore circuits (`projects.json`, written by
//! `tools/reference/real_corpora.py`), run by the B24 gate after the circomlib wrappers. Each case stages its
//! files as the reference saw them: committed ones from `projects/sources/` (MIT sources and project-original
//! wrappers and inputs), the rest (GPL-3.0) from the shallow clones under REAL_SRC and the circomlib clone, each
//! checked against its digest. okcircom then runs the case's argv (`--r1cs --sym --wasm`, its mode, its -l,
//! `-o out`) and must match the reference's exit code, stdout, stderr (staging root as `{root}`) and `.r1cs`,
//! `.sym` and `.wasm` bytes by digest. A case with an input runs again with `--wtns` into `wout`; its `.wtns`
//! must match the reference's (the pinned circom's wasm under node), or both must reject the input with the
//! same error line (okcircom's first stderr line, node's first `Error` line). Every case
//! then runs its `ceremony` argv (the same plus `--c --simplification_substitution`, the flags of the user's
//! ceremony builds) into a fresh `out`: exit code, stdout, stderr and every file under `out` (`.r1cs`, `.sym`,
//! `<stem>_js/`, `<stem>_cpp/`, `<stem>_substitutions.json`) must match by digest, with no file missing or extra.
//! What the reference's two runs disagreed on (`nondeterministic`) must only exist, except a substitutions log
//! in `logs`, which must hold the same entry lines (`json_log.matchesDigests`). A case whose `recorded` names a
//! problem must still show exactly that problem; one that changes or matches fails until `projects.json` is
//! updated.
//!
//! At another prime (`zig build circomlib -- --prime NAME`) every case runs its argv plus `--prime NAME`, witness
//! included, against `projects-primes/NAME.json` (`real_corpora.py primes`), with no ceremony run. `zig build
//! wasm` runs each case's `wat` (its argv plus `--wat`) as the ceremony runs. `zig build cpp-witness` runs each
//! case with an input through its `cpp` argv (`--c --no_asm`, its mode and -l): exit code, stdout, stderr and
//! every file under `out`, then the gate's build of `<stem>_cpp/` and the program on the input, whose exit code
//! and `.wtns` must be those of the pinned circom's own program (`real_corpora.py cpp`); at another prime (`zig
//! build cpp-witness -- --prime NAME`) its `cpp` argv plus `--prime NAME`, against `projects-primes/NAME-cpp.json`
//! (`real_corpora.py cpp SCRATCH --prime NAME`). A case id given twice in `projects.json` or a prime record fails
//! before any case runs.
const std = @import("std");
const reference = @import("reference");

const Io = std.Io;
const Dir = Io.Dir;

const Digest = struct { sha256: []const u8, byte_length: u64 };
const Witness = struct { exit_code: i32, wtns: ?Digest, @"error": ?[]const u8 };
const Reference = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
    r1cs: ?Digest,
    sym: ?Digest,
    wasm: ?Digest,
    witness: ?Witness = null,
};
const Output = struct { path: []const u8, sha256: []const u8, byte_length: u64 };
const Log = struct { path: []const u8, entries_sha256: []const u8, constants_sha256: ?[]const u8 = null };
const CeremonyReference = struct {
    exit_code: ?i32 = null,
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
    outputs: []const Output,
    nondeterministic: []const []const u8 = &.{},
    logs: []const Log = &.{},
};
const Ceremony = struct { argv: []const []const u8, reference: ?CeremonyReference = null };
const Program = struct { exit_code: i32, wtns: ?Digest };
const CppReference = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
    outputs: []const Output,
    built: ?bool = null,
    run: ?Program = null,
};
const Cpp = struct { argv: []const []const u8, reference: ?CppReference = null };
const Recorded = struct { problem: []const u8, follow_up: []const u8 };
const Case = struct {
    id: []const u8,
    entry: []const u8,
    libs: []const []const u8,
    mode: []const u8,
    files: []const []const u8,
    input: ?[]const u8,
    argv: []const []const u8,
    recorded: ?Recorded,
    reference: ?Reference,
    ceremony: Ceremony,
    wat: Ceremony,
    cpp: ?Cpp = null,
};
const PrimeCase = struct { id: []const u8, argv: []const []const u8, reference: Reference };
const PrimeRecord = struct { record_version: u32, prime: []const u8, oracle_binary_sha256: []const u8, cases: []const PrimeCase };
const PrimeCpp = struct { id: []const u8, argv: []const []const u8, reference: CppReference };
const PrimeCppRecord = struct { record_version: u32, prime: []const u8, oracle_binary_sha256: []const u8, cases: []const PrimeCpp };
const File = struct { path: []const u8, sha256: []const u8, byte_length: u64, committed: bool };
const Mount = struct { prefix: []const u8, repo: ?[]const u8, directory: []const u8 };
const Record = struct {
    record_version: u32,
    oracle_binary_sha256: []const u8,
    mounts: []const Mount,
    files: []const File,
    cases: []const Case,
};

/// Which run of each case: its argv (with the ceremony at BN128), its `wat` or its `cpp`.
pub const Pass = enum { run, wat, cpp };

/// Builds a `<stem>_cpp/` folder okcircom wrote; true when its Makefile succeeds.
pub const Build = struct {
    context: *anyopaque,
    build: *const fn (context: *anyopaque, scratch: std.mem.Allocator, io: Io, sources: Dir) anyerror!bool,
};

pub const Config = struct {
    okcircom: []const u8,
    circomlib: []const u8,
    real_src: []const u8,
    only: []const u8,
    timeout_ms: u64,
    prime: []const u8 = "bn128",
    pass: Pass = .run,
    /// Required by `.cpp`.
    build: ?Build = null,
    /// Runs the selected cases whose position is `shard` modulo `shards`.
    shard: usize = 0,
    shards: usize = 1,
};

pub const Totals = struct { cases: u32 = 0, exact: u32 = 0, recorded: u32 = 0, failures: u32 = 0, witnesses: u32 = 0, ceremony: u32 = 0, built: u32 = 0, okcircom_ms: i64 = 0, ceremony_ms: i64 = 0 };

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

fn same(expected: ?Digest, bytes: ?[]const u8) bool {
    const record = expected orelse return bytes == null;
    const actual = bytes orelse return false;
    return actual.len == record.byte_length and std.mem.eql(u8, &hexDigest(actual), record.sha256);
}

/// The bytes of staged `path`: committed under `projects/sources/`, else read through its mount.
fn readStaged(arena: std.mem.Allocator, io: Io, corpus: Dir, config: Config, mounts: []const Mount, file: File) ![]const u8 {
    if (file.committed) return corpus.readFileAlloc(io, try std.fmt.allocPrint(arena, "projects/sources/{s}", .{file.path}), arena, .limited(1 << 24));
    const mount = for (mounts) |mount| {
        if (std.mem.startsWith(u8, file.path, mount.prefix)) break mount;
    } else return error.InvalidManifest;
    const repo = mount.repo orelse return error.InvalidManifest;
    const root = if (std.mem.eql(u8, repo, "circomlib")) config.circomlib else try std.fs.path.join(arena, &.{ config.real_src, repo });
    const path = try std.fs.path.join(arena, &.{ root, mount.directory, file.path[mount.prefix.len..] });
    return Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 24)) catch |err| {
        std.debug.print(
            \\real corpora: {s}: {t}; clone {s} into {s} as projects.json's `repos` names it
            \\  (`git -c core.hooksPath=/dev/null clone --depth 1 ...`), or pass --real-src PATH (or REAL_SRC).
            \\
        , .{ path, err, repo, root });
        std.process.exit(2);
    };
}

/// Runs `argv` in `stage` with stdout and stderr into `prefix`-stdout and `prefix`-stderr.
fn spawn(io: Io, stage: Dir, argv: []const []const u8, prefix: []const u8, timeout_ms: u64, scratch: std.mem.Allocator) !reference.Waited {
    const stdout = try stage.createFile(io, try std.fmt.allocPrint(scratch, "{s}-stdout", .{prefix}), .{});
    defer stdout.close(io);
    const stderr = try stage.createFile(io, try std.fmt.allocPrint(scratch, "{s}-stderr", .{prefix}), .{});
    defer stderr.close(io);
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .dir = stage }, .stdin = .ignore, .stdout = .{ .file = stdout }, .stderr = .{ .file = stderr }, .pgid = 0 });
    return reference.waitBounded(io, &child, .{ .timeout_ms = timeout_ms });
}

fn readOptional(io: Io, stage: Dir, path: []const u8, scratch: std.mem.Allocator) !?[]const u8 {
    return stage.readFileAlloc(io, path, scratch, .limited(1 << 31)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// The case's argv and reference at another prime, from its record.
const Primed = union(enum) { run: PrimeCase, cpp: PrimeCpp };

/// What differs from the reference first, or null.
fn compare(gpa: std.mem.Allocator, io: Io, stage: Dir, config: Config, case: Case, prime: ?Primed, scratch: std.mem.Allocator, totals: *Totals) !?[]const u8 {
    switch (config.pass) {
        .run => {
            if (prime) |primed| return compareRun(io, stage, config, case, primed.run.argv, primed.run.reference, scratch, totals);
            const expected = case.reference orelse return error.InvalidManifest;
            if (try compareRun(io, stage, config, case, case.argv, expected, scratch, totals)) |problem| return problem;
            const ceremony = case.ceremony.reference orelse return error.InvalidManifest;
            if (try compareOutputs(gpa, io, stage, config, "ceremony", case.ceremony.argv, ceremony, scratch, totals)) |problem| return problem;
            totals.ceremony += 1;
            return null;
        },
        .wat => return compareOutputs(gpa, io, stage, config, "wat", case.wat.argv, case.wat.reference orelse return error.InvalidManifest, scratch, totals),
        .cpp => {
            if (prime) |primed| return compareCpp(gpa, io, stage, config, case, primed.cpp.argv, primed.cpp.reference, scratch, totals);
            const cpp = case.cpp orelse return error.InvalidManifest;
            return compareCpp(gpa, io, stage, config, case, cpp.argv, cpp.reference orelse return error.InvalidManifest, scratch, totals);
        },
    }
}

/// The `cpp` argv, then (when the reference built its program) the gate's build of `<stem>_cpp/` and the
/// program on the case's input; what differs from the pinned circom's program first, or null.
fn compareCpp(gpa: std.mem.Allocator, io: Io, stage: Dir, config: Config, case: Case, argv: []const []const u8, expected: CppReference, scratch: std.mem.Allocator, totals: *Totals) !?[]const u8 {
    const generated: CeremonyReference = .{ .exit_code = expected.exit_code, .stdout = expected.stdout, .stderr = expected.stderr, .outputs = expected.outputs };
    if (try compareOutputs(gpa, io, stage, config, "cpp", argv, generated, scratch, totals)) |problem| return problem;
    const reference_built = expected.built orelse return null;
    const stem = std.fs.path.stem(case.entry);
    var sources = try stage.openDir(io, try std.fmt.allocPrint(scratch, "out/{s}_cpp", .{stem}), .{});
    defer sources.close(io);
    const build = config.build orelse return error.InvalidManifest;
    const built = try build.build(build.context, scratch, io, sources);
    if (built != reference_built) return if (built) "cpp built, the reference's program does not" else "cpp make failed";
    if (!built) return null;
    totals.built += 1;
    const program = expected.run orelse return error.InvalidManifest;
    const input = case.input orelse return error.InvalidManifest;
    const waited = try spawn(io, stage, &.{ try std.fmt.allocPrint(scratch, "out/{s}_cpp/{s}", .{ stem, stem }), input, "witness.wtns" }, "program", config.timeout_ms, scratch);
    if (waited.timed_out) return "cpp program timeout";
    const code: i32 = switch (waited.term) {
        .exited => |exited| exited,
        .signal => |signal| -@as(i32, @intCast(@backingInt(signal))),
        else => return "cpp program stopped",
    };
    if (code != program.exit_code) return try std.fmt.allocPrint(scratch, "cpp program exit code {d}, reference {d}", .{ code, program.exit_code });
    if (!same(program.wtns, try readOptional(io, stage, "witness.wtns", scratch))) return "cpp wtns";
    totals.witnesses += 1;
    return null;
}

fn listed(paths: []const []const u8, path: []const u8) bool {
    for (paths) |entry| {
        if (std.mem.eql(u8, entry, path)) return true;
    }
    return false;
}

/// `case_argv` (the ceremony's, `wat`'s or `cpp`'s) into a fresh `out`; what differs from the reference's run
/// first, or null.
fn compareOutputs(gpa: std.mem.Allocator, io: Io, stage: Dir, config: Config, label: []const u8, case_argv: []const []const u8, expected: CeremonyReference, scratch: std.mem.Allocator, totals: *Totals) !?[]const u8 {
    try stage.deleteTree(io, "out");
    try stage.createDirPath(io, "out");
    const argv = try std.mem.concat(scratch, []const u8, &.{ &.{config.okcircom}, case_argv });
    const start = Io.Timestamp.now(io, .awake);
    const waited = try spawn(io, stage, argv, label, config.timeout_ms, scratch);
    totals.ceremony_ms += start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    if (waited.timed_out) return try std.fmt.allocPrint(scratch, "{s} timeout", .{label});
    switch (waited.term) {
        .exited => |code| if (expected.exit_code) |exit_code| if (code != exit_code) return try std.fmt.allocPrint(scratch, "{s} exit code {d}, reference {d}", .{ label, code, exit_code }),
        else => return try std.fmt.allocPrint(scratch, "{s} crashed", .{label}),
    }
    const root = try stage.realPathFileAlloc(io, ".", scratch);
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "stdout", expected.stdout }, .{ "stderr", expected.stderr } }) |stream| {
        const want = stream[1] orelse continue;
        const bytes = try stage.readFileAlloc(io, try std.fmt.allocPrint(scratch, "{s}-{s}", .{ label, stream[0] }), scratch, .limited(1 << 24));
        if (!std.mem.eql(u8, try std.mem.replaceOwned(u8, scratch, bytes, root, "{root}"), want)) return try std.fmt.allocPrint(scratch, "{s} {s}", .{ label, stream[0] });
    }
    // Every file okcircom wrote under `out` against the reference's.
    var written: std.ArrayList([]const u8) = .empty;
    var out = try stage.openDir(io, "out", .{ .iterate = true });
    defer out.close(io);
    var walker = try out.walk(scratch);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .directory) try written.append(scratch, try std.fmt.allocPrint(scratch, "out/{s}", .{entry.path}));
    }
    for (written.items) |path| {
        const known = for (expected.outputs) |output| {
            if (std.mem.eql(u8, output.path, path)) break true;
        } else listed(expected.nondeterministic, path);
        if (!known) return try std.fmt.allocPrint(scratch, "{s} {s} written, the reference wrote none", .{ label, path });
    }
    for (expected.outputs) |output| {
        if (!listed(written.items, output.path)) return try std.fmt.allocPrint(scratch, "{s} {s} missing", .{ label, output.path });
        const bytes = try stage.readFileAlloc(io, output.path, gpa, .limited(1 << 32));
        defer gpa.free(bytes);
        if (bytes.len != output.byte_length or !std.mem.eql(u8, &hexDigest(bytes), output.sha256)) return try std.fmt.allocPrint(scratch, "{s} {s}", .{ label, output.path });
    }
    for (expected.nondeterministic) |path| {
        if (!std.mem.startsWith(u8, path, "out/")) continue;
        if (!listed(written.items, path)) return try std.fmt.allocPrint(scratch, "{s} {s} missing", .{ label, path });
    }
    for (expected.logs) |log| {
        const bytes = try stage.readFileAlloc(io, log.path, gpa, .limited(1 << 32));
        defer gpa.free(bytes);
        if (!try reference.json_log.matchesDigests(gpa, bytes, log.entries_sha256, log.constants_sha256)) return try std.fmt.allocPrint(scratch, "{s} {s} entries", .{ label, log.path });
    }
    return null;
}

/// What differs from the reference's `--r1cs --sym --wasm` run (and witness) first, or null.
fn compareRun(io: Io, stage: Dir, config: Config, case: Case, case_argv: []const []const u8, expected: Reference, scratch: std.mem.Allocator, totals: *Totals) !?[]const u8 {
    const argv = try std.mem.concat(scratch, []const u8, &.{ &.{config.okcircom}, case_argv });
    const start = Io.Timestamp.now(io, .awake);
    const waited = try spawn(io, stage, argv, "run", config.timeout_ms, scratch);
    totals.okcircom_ms += start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    if (waited.timed_out) return "timeout";
    switch (waited.term) {
        .exited => |code| if (code != expected.exit_code) return try std.fmt.allocPrint(scratch, "exit code {d}, reference {d}", .{ code, expected.exit_code }),
        else => return "crashed",
    }
    const root = try stage.realPathFileAlloc(io, ".", scratch);
    for ([_]struct { []const u8, []const u8 }{ .{ "run-stdout", expected.stdout }, .{ "run-stderr", expected.stderr } }) |stream| {
        const bytes = try stage.readFileAlloc(io, stream[0], scratch, .limited(1 << 24));
        if (!std.mem.eql(u8, try std.mem.replaceOwned(u8, scratch, bytes, root, "{root}"), stream[1])) return stream[0]["run-".len..];
    }
    const stem = std.fs.path.stem(case.entry);
    const outputs = [_]struct { []const u8, []const u8, ?Digest }{
        .{ "r1cs", try std.fmt.allocPrint(scratch, "out/{s}.r1cs", .{stem}), expected.r1cs },
        .{ "sym", try std.fmt.allocPrint(scratch, "out/{s}.sym", .{stem}), expected.sym },
        .{ "wasm", try std.fmt.allocPrint(scratch, "out/{s}_js/{s}.wasm", .{ stem, stem }), expected.wasm },
    };
    for (outputs) |output| {
        if (!same(output[2], try readOptional(io, stage, output[1], scratch))) return output[0];
    }
    const input = case.input orelse return null;
    const witness = expected.witness orelse return null;
    totals.witnesses += 1;
    // The same argv into `wout`, with the witness.
    const witness_argv = try std.mem.concat(scratch, []const u8, &.{ argv, &.{ "--wtns", input } });
    for (witness_argv[1 .. witness_argv.len - 1], 1..) |arg, index| {
        if (std.mem.eql(u8, arg, "-o")) witness_argv[index + 1] = "wout";
    }
    try stage.createDirPath(io, "wout");
    const witnessed = try spawn(io, stage, witness_argv, "wtns", config.timeout_ms, scratch);
    if (witnessed.timed_out) return "witness timeout";
    const wtns = try readOptional(io, stage, try std.fmt.allocPrint(scratch, "wout/{s}.wtns", .{stem}), scratch);
    switch (witnessed.term) {
        .exited => |code| if ((code == 0) != (witness.exit_code == 0)) return try std.fmt.allocPrint(scratch, "witness exit code {d}, reference {d}", .{ code, witness.exit_code }),
        else => return "witness crashed",
    }
    if (!same(witness.wtns, wtns)) return "wtns";
    // A rejection's first stderr line is the reference's error line.
    if (witness.@"error") |line| {
        const bytes = try stage.readFileAlloc(io, "wtns-stderr", scratch, .limited(1 << 24));
        if (!std.mem.eql(u8, bytes[0 .. std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len], line)) return "witness error";
    }
    return null;
}

/// A case id given twice: fails loudly before any case runs.
fn duplicate(id: []const u8, path: []const u8) noreturn {
    std.debug.print("FAIL duplicate case id {s} in {s}\n", .{ id, path });
    std.process.exit(1);
}

/// A prime record's case that `projects.json` lacks: fails loudly before any case runs.
fn unknown(id: []const u8, path: []const u8) noreturn {
    std.debug.print("FAIL case id {s} in {s} is not in projects.json\n", .{ id, path });
    std.process.exit(1);
}

pub fn run(gpa: std.mem.Allocator, io: Io, corpus: Dir, work: Dir, out_path: []const u8, config: Config) !Totals {
    var record_arena: std.heap.ArenaAllocator = .init(gpa);
    defer record_arena.deinit();
    const arena = record_arena.allocator();
    const record = try std.json.parseFromSliceLeaky(Record, arena, try corpus.readFileAlloc(io, "projects.json", arena, .limited(1 << 26)), .{ .ignore_unknown_fields = true });
    if (record.record_version != 2) return error.InvalidManifest;
    const bn128 = std.mem.eql(u8, config.prime, "bn128");
    if (!bn128 and config.pass == .wat) return error.InvalidManifest;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    for (record.cases) |case| if (try ids.fetchPut(arena, case.id, {})) |_| duplicate(case.id, "projects.json");
    // At another prime each case's argv and reference come from its record.
    var primes: std.StringHashMapUnmanaged(Primed) = .empty;
    if (!bn128) {
        const cpp = config.pass == .cpp;
        const path = try std.fmt.allocPrint(arena, "projects-primes/{s}{s}.json", .{ config.prime, if (cpp) "-cpp" else "" });
        const bytes = corpus.readFileAlloc(io, path, arena, .limited(1 << 26)) catch |err| {
            std.debug.print("real corpora: no {s} ({t}); capture it with tools/reference/real_corpora.py {s}\n", .{ path, err, if (cpp) try std.fmt.allocPrint(arena, "cpp SCRATCH --prime {s}", .{config.prime}) else try std.fmt.allocPrint(arena, "primes SCRATCH {s}", .{config.prime}) });
            std.process.exit(2);
        };
        if (cpp) {
            const prime_record = try std.json.parseFromSliceLeaky(PrimeCppRecord, arena, bytes, .{ .ignore_unknown_fields = true });
            if (!std.mem.eql(u8, prime_record.prime, config.prime) or !std.mem.eql(u8, prime_record.oracle_binary_sha256, record.oracle_binary_sha256)) return error.InvalidManifest;
            for (prime_record.cases) |entry| if (try primes.fetchPut(arena, entry.id, .{ .cpp = entry })) |_| duplicate(entry.id, path);
            for (prime_record.cases) |entry| if (!ids.contains(entry.id)) unknown(entry.id, path);
        } else {
            const prime_record = try std.json.parseFromSliceLeaky(PrimeRecord, arena, bytes, .{ .ignore_unknown_fields = true });
            if (!std.mem.eql(u8, prime_record.prime, config.prime) or !std.mem.eql(u8, prime_record.oracle_binary_sha256, record.oracle_binary_sha256)) return error.InvalidManifest;
            for (prime_record.cases) |entry| if (try primes.fetchPut(arena, entry.id, .{ .run = entry })) |_| duplicate(entry.id, path);
            for (prime_record.cases) |entry| if (!ids.contains(entry.id)) unknown(entry.id, path);
        }
    }

    var files: std.StringHashMapUnmanaged(File) = .empty;
    for (record.files) |file| try files.put(arena, file.path, file);
    // Checks every file the selected cases stage before running anything.
    var checked: std.StringHashMapUnmanaged([]const u8) = .empty;
    var selected: std.ArrayList(Case) = .empty;
    for (record.cases) |case| {
        if (std.mem.indexOf(u8, case.id, config.only) == null) continue;
        if (config.pass == .cpp and case.cpp == null) continue;
        try selected.append(arena, case);
    }
    for (selected.items, 0..) |case, position| {
        if (position % config.shards != config.shard) continue;
        for (case.files) |path| {
            if (checked.contains(path)) continue;
            const file = files.get(path) orelse return error.InvalidManifest;
            const bytes = try readStaged(arena, io, corpus, config, record.mounts, file);
            if (bytes.len != file.byte_length or !std.mem.eql(u8, &hexDigest(bytes), file.sha256)) {
                std.debug.print("real corpora: {s} differs from the pinned bytes; the clone is not at projects.json's commit\n", .{path});
                std.process.exit(2);
            }
            try checked.put(arena, path, bytes);
        }
    }

    try work.createDirPath(io, "real");
    var real = try work.openDir(io, "real", .{});
    defer real.close(io);
    var totals: Totals = .{};
    for (selected.items, 0..) |case, position| {
        if (position % config.shards != config.shard) continue;
        var case_arena: std.heap.ArenaAllocator = .init(gpa);
        defer case_arena.deinit();
        const scratch = case_arena.allocator();
        const prime: ?Primed = if (bn128) null else primes.get(case.id) orelse {
            std.debug.print("real corpora: {s} is not in projects-primes/{s}{s}.json\n", .{ case.id, config.prime, if (config.pass == .cpp) "-cpp" else "" });
            return error.InvalidManifest;
        };

        real.deleteTree(io, case.id) catch {};
        try real.createDirPath(io, case.id);
        var stage = try real.openDir(io, case.id, .{});
        defer stage.close(io);
        for (case.files) |path| {
            if (std.fs.path.dirname(path)) |parent| try stage.createDirPath(io, parent);
            try stage.writeFile(io, .{ .sub_path = path, .data = checked.get(path).? });
        }
        try stage.createDirPath(io, "out");

        const problem = try compare(gpa, io, stage, config, case, prime, scratch, &totals);
        totals.cases += 1;
        // `recorded` names a problem of the BN128 run.
        const recorded = if (bn128 and config.pass == .run) case.recorded else null;
        const failed = if (recorded) |entry| problem == null or !std.mem.eql(u8, problem.?, entry.problem) else problem != null;
        if (failed) {
            totals.failures += 1;
        } else if (recorded != null) {
            totals.recorded += 1;
        } else totals.exact += 1;
        const note = if (recorded) |entry| (if (problem == null) "; recorded problem now matches, update projects.json" else entry.follow_up) else "";
        std.debug.print("real/{s}{s}{s}{s}{s} {s}{s}{s}{s}\n", .{ case.id, if (config.pass == .run) "" else " ", if (config.pass == .run) "" else @tagName(config.pass), if (bn128) "" else " ", if (bn128) "" else config.prime, if (problem) |what| what else "exact", if (failed) " FAIL" else "", if (note.len > 0) "; " else "", note });
        if (failed) {
            std.debug.print("  {s}/work/real/{s}\n", .{ out_path, case.id });
        } else real.deleteTree(io, case.id) catch {};
    }
    switch (config.pass) {
        .run => if (bn128)
            std.debug.print("real corpora: cases={d} exact={d} recorded={d} failures={d} witnesses={d} ceremony={d} okcircom_ms={d} ceremony_ms={d}\n", .{ totals.cases, totals.exact, totals.recorded, totals.failures, totals.witnesses, totals.ceremony, totals.okcircom_ms, totals.ceremony_ms })
        else
            std.debug.print("real corpora {s}: cases={d} exact={d} failures={d} witnesses={d} okcircom_ms={d}\n", .{ config.prime, totals.cases, totals.exact, totals.failures, totals.witnesses, totals.okcircom_ms }),
        .wat => std.debug.print("real corpora wat: cases={d} exact={d} failures={d} okcircom_ms={d}\n", .{ totals.cases, totals.exact, totals.failures, totals.ceremony_ms }),
        .cpp => std.debug.print("real corpora cpp{s}{s}: cases={d} exact={d} failures={d} built={d} witness_exact={d} okcircom_ms={d}\n", .{ if (bn128) "" else " ", if (bn128) "" else config.prime, totals.cases, totals.exact, totals.failures, totals.built, totals.witnesses, totals.ceremony_ms }),
    }
    return totals;
}
