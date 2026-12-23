//! `--codegen yes` mode of the differential runner (parity-dyn2): compiles every generated program with okcircom
//! and the pinned reference under each of `variants` (with `--r1cs --sym` and `--prime`), and requires the same
//! classification, stdout (the stage's canonical path written `{root}`), the same reports on stderr in any order, and
//! every file each run created (`_js`, `.wat`, `_cpp`, `.r1cs`, `.sym`) byte for byte. An accepted O2 variant whose
//! outputs differ is checked against up to `--stderr-runs` reference runs, as circom's O2 row order varies by run
//! (COMPATIBILITY.md section 9, a bls12381 program in parity-dyn2); when none matches, the same `.r1cs` rows in
//! another order with every other byte equal pass, counted in `o2_row_order` as in the plain mode. Where the reference
//! panics (exit 101), okcircom either compiles (the gates' `improved` class: its stdout and stderr start with what the
//! reference printed first and it writes every file the reference created, byte for byte, among its own) or writes the
//! same stdout and files and refuses with `error[UnsupportedFeature]` (`panicDiffers`, counted in `reference_panics`, a
//! line each naming the panic's source location and what okcircom did); other reference crashes and timeouts go
//! uncompared into `reference_failures`. For the variants okcircom's `--wtns` covers (O0 and O1 at bn128), each
//! `InputKind` also runs circom's `generate_witness.js` under node and okcircom `--wtns`: both
//! `.wtns` byte for byte, or both failing at the same source line, and node's log lines inside okcircom's stdout
//! (which also holds its compile lines). Programs run on `--jobs` threads; a mismatch is delta-reduced afterwards, up
//! to `--reduce-per-signature` seeds per signature. The generator's `satisfiable_percent` (here
//! `--satisfiable-percent`, default 75) keeps most witness runs on values, and its `feature_percent` (here
//! `--feature-percent`, default 40) adds `**` over signal accesses, function calls on signals and inline bus arrays.
const std = @import("std");
const audit = @import("language_audit");
const reference = @import("reference");
const differential = @import("main.zig");

const Io = std.Io;
const Dir = Io.Dir;
const Class = differential.Class;

pub const Variant = struct {
    name: []const u8,
    flags: []const []const u8,
    /// The level okcircom's `--wtns` runs at, for a variant whose witness is checked.
    witness: ?[]const u8 = null,
    /// Whether circom simplifies at O2 (its default), whose row order varies by run.
    o2: bool = true,
};

pub const variants = [_]Variant{
    .{ .name = "all-O0", .flags = &.{ "--O0", "--wasm", "--wat", "--c" }, .witness = "--O0", .o2 = false },
    .{ .name = "all-O1", .flags = &.{ "--O1", "--wasm", "--wat", "--c" }, .witness = "--O1", .o2 = false },
    .{ .name = "all-O2", .flags = &.{ "--O2", "--wasm", "--wat", "--c" } },
    .{ .name = "c-noasm-s0", .flags = &.{ "--c", "--no_asm", "--sanity_check", "0" } },
    .{ .name = "noinit", .flags = &.{ "--wasm", "--c", "--no_init" } },
};

/// Every input zero, every input 0 or 1, and mixed values: small, negative, just under the BN128 prime, and 256-bit
/// values circom reduces.
pub const InputKind = enum { zero, binary, mixed };

pub const Kind = enum { okcircom_crash, okcircom_timeout, outcome, stdout, stderr, file_set, file_bytes, witness_status, witness_values, witness_log, witness_line };

const bn128 = "21888242871839275222246405745257275088548364400416034343698204186575808495617";

pub const Counts = struct {
    variant_runs: u64 = 0,
    agree_accepted: u64 = 0,
    agree_rejected: u64 = 0,
    /// Reference timeouts and crashes other than a panic, and witness runs node did not finish: not compared.
    reference_failures: u64 = 0,
    /// Variants the reference panicked on (exit 101), where okcircom compiled or wrote what it wrote and refused
    /// (`panicDiffers`).
    reference_panics: u64 = 0,
    mismatches: u64 = 0,
    /// Accepted O2 variants whose outputs matched a later reference run, not the first.
    o2_reruns: u64 = 0,
    /// Accepted O2 variants that matched no run but differ from the first in `.r1cs` row order alone (`sameRows`).
    o2_row_order: u64 = 0,
    witness_runs: u64 = 0,
    /// Both `.wtns` identical.
    witness_values: u64 = 0,
    /// Both failed at the same line.
    witness_rejected: u64 = 0,
    witness_mismatches: u64 = 0,
    /// `witness_values` by input kind.
    values_zero: u64 = 0,
    values_binary: u64 = 0,
    values_mixed: u64 = 0,

    fn add(self: *Counts, other: Counts) void {
        inline for (@typeInfo(Counts).@"struct".field_names) |name| @field(self, name) += @field(other, name);
    }
};

pub const Finding = struct {
    variant: u8,
    kind: Kind,
    input: ?InputKind = null,
    /// Variant, kind and what differs (a path, the classes); what a reduction keeps equal.
    signature: []const u8,
    detail: []const u8,
};

const Job = struct { seed: u64, program: audit.generate.Program };

const Result = struct { counts: Counts = .{}, findings: []const Finding = &.{}, failure: ?[]const u8 = null };

const Shared = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: differential.Config,
    node: []const u8,
    work: Dir,
    jobs: []const Job,
    results: []Result,
    next: std.atomic.Value(usize) = .init(0),
    runs: std.atomic.Value(u64) = .init(0),
};

pub const File = struct { path: []const u8, bytes: []const u8 };

pub const Ran = struct {
    class: Class,
    exit_code: ?i32 = null,
    stdout: []const u8,
    stderr: []const u8,
    /// Files and (with a trailing `/`) directories the run created, sorted.
    files: []const File = &.{},
};

/// Runs `argv` in `stage`, with its streams in the job directory, and reads back what it created besides `keep`.
fn spawn(shared: *Shared, arena: std.mem.Allocator, job: Dir, stage: []const u8, argv: []const []const u8, keep: []const []const u8) !Ran {
    _ = shared.runs.fetchAdd(1, .monotonic);
    const io = shared.io;
    var dir = try job.openDir(io, stage, .{ .iterate = true });
    defer dir.close(io);
    const waited = waited: {
        const stdout = try job.createFile(io, "stdout", .{});
        defer stdout.close(io);
        const stderr = try job.createFile(io, "stderr", .{});
        defer stderr.close(io);
        var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .dir = dir }, .stdin = .ignore, .stdout = .{ .file = stdout }, .stderr = .{ .file = stderr }, .pgid = 0 });
        break :waited try reference.waitBounded(io, &child, .{ .timeout_ms = shared.config.timeout_ms });
    };
    const root = try dir.realPathFileAlloc(io, ".", arena);
    var ran: Ran = .{
        .class = .crash,
        .stdout = try std.mem.replaceOwned(u8, arena, try job.readFileAlloc(io, "stdout", arena, .limited(1 << 24)), root, "{root}"),
        .stderr = try std.mem.replaceOwned(u8, arena, try job.readFileAlloc(io, "stderr", arena, .limited(1 << 24)), root, "{root}"),
    };
    if (waited.timed_out) {
        ran.class = .timeout;
        return ran;
    }
    switch (waited.term) {
        .exited => |code| {
            ran.exit_code = code;
            ran.class = switch (code) {
                0 => .accepted,
                1 => .rejected,
                else => .crash,
            };
        },
        else => {},
    }
    var files: std.ArrayList(File) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const kept = for (keep) |name| {
            if (std.mem.eql(u8, name, entry.path)) break true;
        } else false;
        if (kept) continue;
        if (entry.kind == .directory) {
            try files.append(arena, .{ .path = try std.mem.concat(arena, u8, &.{ entry.path, "/" }), .bytes = "" });
        } else try files.append(arena, .{ .path = try arena.dupe(u8, entry.path), .bytes = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(1 << 30)) });
    }
    std.mem.sort(File, files.items, {}, struct {
        fn less(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    ran.files = files.items;
    return ran;
}

/// A fresh `stage` in the job directory holding `source` as main.circom.
fn stageSource(io: Io, job: Dir, stage: []const u8, source: []const u8) !void {
    job.deleteTree(io, stage) catch {};
    try job.createDirPath(io, stage);
    var dir = try job.openDir(io, stage, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "main.circom", .data = source });
}

fn compile(shared: *Shared, arena: std.mem.Allocator, job: Dir, stage: []const u8, tool: []const u8, source: []const u8, variant: Variant) !Ran {
    try stageSource(shared.io, job, stage, source);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ tool, "main.circom", "--r1cs", "--sym" });
    try argv.appendSlice(arena, variant.flags);
    try argv.appendSlice(arena, &.{ "--prime", shared.config.prime });
    return spawn(shared, arena, job, stage, argv.items, &.{"main.circom"});
}

pub const Difference = struct { kind: Kind, what: []const u8 };

/// Null when okcircom's run agrees with the reference's, stderr compared by its reports in any order (the plain
/// differential compares it exactly, with reruns).
fn differs(arena: std.mem.Allocator, ours: Ran, theirs: Ran) !?Difference {
    if (ours.class == .crash) return .{ .kind = .okcircom_crash, .what = "" };
    if (ours.class == .timeout) return .{ .kind = .okcircom_timeout, .what = "" };
    if (ours.class != theirs.class) return .{ .kind = .outcome, .what = try std.fmt.allocPrint(arena, "reference={t}[{s}] okcircom={t}", .{ theirs.class, differential.errorTag(theirs.stderr), ours.class }) };
    if (!std.mem.eql(u8, ours.stdout, theirs.stdout)) return .{ .kind = .stdout, .what = "" };
    if (!std.mem.eql(u8, ours.stderr, theirs.stderr) and !audit.reruns.sameBesidesMissing(ours.stderr, theirs.stderr) and
        !audit.reruns.sameBesidesUnassigned(ours.stderr, theirs.stderr) and !try differential.sameReports(arena, ours.stderr, theirs.stderr))
        return .{ .kind = .stderr, .what = try std.fmt.allocPrint(arena, "reference[{s}]", .{differential.errorTag(theirs.stderr)}) };
    var index: usize = 0;
    while (index < @max(ours.files.len, theirs.files.len)) : (index += 1) {
        if (index >= ours.files.len) return .{ .kind = .file_set, .what = try std.fmt.allocPrint(arena, "reference-only {s}", .{theirs.files[index].path}) };
        if (index >= theirs.files.len) return .{ .kind = .file_set, .what = try std.fmt.allocPrint(arena, "okcircom-only {s}", .{ours.files[index].path}) };
        const a = ours.files[index];
        const b = theirs.files[index];
        if (!std.mem.eql(u8, a.path, b.path)) {
            const only = if (std.mem.lessThan(u8, a.path, b.path)) a.path else b.path;
            return .{ .kind = .file_set, .what = try std.fmt.allocPrint(arena, "{s} {s}", .{ if (only.ptr == a.path.ptr) "okcircom-only" else "reference-only", only }) };
        }
        if (!std.mem.eql(u8, a.bytes, b.bytes)) return .{ .kind = .file_bytes, .what = a.path };
    }
    return null;
}

/// The refusal okcircom's code generators print where the reference panics on a construct.
pub const refusal = "okcircom: error[UnsupportedFeature]: the reference panics on ";

/// Where a Rust panic message in `stderr` says the reference panicked (`compiler/src/...rs:824:9`), if it holds one.
pub fn panicLocation(stderr: []const u8) ?[]const u8 {
    const marker = " panicked at ";
    const thread = std.mem.indexOf(u8, stderr, "thread '") orelse return null;
    const line_end = std.mem.indexOfScalarPos(u8, stderr, thread, '\n') orelse stderr.len;
    const at = (std.mem.indexOf(u8, stderr[thread..line_end], marker) orelse return null) + thread + marker.len;
    const end = line_end;
    const location = std.mem.trimEnd(u8, stderr[at..end], ":");
    return if (location.len > 0) location else null;
}

/// Null when okcircom keeps COMPATIBILITY.md section 9's contract where the reference (`theirs`) panicked. Where
/// okcircom compiles (exit 0, the gates' `improved` class), its stdout and stderr start with what the reference printed
/// before panicking, its stderr reports no error, and every file the reference created is among its own, byte for byte.
/// Where it refuses, the reference's stdout and the files it created before panicking, then a refusal holding one of
/// `refusals` (here `refusal`, `error[UnsupportedFeature]: the reference panics on ...`) and exit 1.
pub fn panicDiffers(arena: std.mem.Allocator, ours: Ran, theirs: Ran, refusals: []const []const u8) !?Difference {
    if (ours.class == .crash or ours.class == .timeout) return differs(arena, ours, theirs);
    if (ours.class == .accepted) return improvedDiffers(arena, ours, theirs);
    for (refusals) |text| {
        if (std.mem.indexOf(u8, ours.stderr, text) != null) break;
    } else return .{ .kind = .stderr, .what = "reference=panic" };
    var refused = theirs;
    refused.class = .rejected;
    refused.stderr = ours.stderr;
    return differs(arena, ours, refused);
}

/// Null when okcircom, compiling where the reference panicked, printed the reference's stdout and its stderr up to the
/// panic message first, reported no error and wrote every file the reference created, byte for byte.
fn improvedDiffers(arena: std.mem.Allocator, ours: Ran, theirs: Ran) !?Difference {
    if (!std.mem.startsWith(u8, ours.stdout, theirs.stdout)) return .{ .kind = .stdout, .what = "reference=panic" };
    const before = theirs.stderr[0 .. std.mem.indexOf(u8, theirs.stderr, "\nthread '") orelse theirs.stderr.len];
    if (!std.mem.startsWith(u8, ours.stderr, before) or std.mem.indexOf(u8, ours.stderr, "error[") != null)
        return .{ .kind = .stderr, .what = "reference=panic" };
    for (theirs.files) |file| {
        const mine = for (ours.files) |candidate| {
            if (std.mem.eql(u8, candidate.path, file.path)) break candidate;
        } else return .{ .kind = .file_set, .what = try std.fmt.allocPrint(arena, "reference-only {s}", .{file.path}) };
        if (!std.mem.eql(u8, mine.bytes, file.bytes)) return .{ .kind = .file_bytes, .what = file.path };
    }
    return null;
}

/// Whether the runs differ only in the order of `.r1cs` rows (`json_log.rowsDigest`), which circom's O2 takes from
/// the order its clusters finish on its thread pool (COMPATIBILITY.md section 9, `o2_row_order` of the plain mode).
fn sameRows(arena: std.mem.Allocator, ours: Ran, theirs: Ran) !bool {
    if (ours.files.len != theirs.files.len) return false;
    for (ours.files, theirs.files) |a, b| {
        if (!std.mem.eql(u8, a.path, b.path)) return false;
        if (std.mem.eql(u8, a.bytes, b.bytes)) continue;
        const left = try reference.json_log.rowsDigest(arena, a.path, a.bytes) orelse return false;
        const right = try reference.json_log.rowsDigest(arena, b.path, b.bytes) orelse return false;
        if (!std.mem.eql(u8, &left, &right)) return false;
    }
    return true;
}

/// The inputs of main as `name size` pairs, from the reference's `--inputs` log.
fn inputSizes(shared: *Shared, arena: std.mem.Allocator, job: Dir, source: []const u8) !?[]const struct { []const u8, usize } {
    const io = shared.io;
    try stageSource(io, job, "inputs", source);
    const ran = try spawn(shared, arena, job, "inputs", &.{ shared.config.reference, "main.circom", "--wasm", "--inputs", "--O0", "--prime", shared.config.prime }, &.{});
    defer job.deleteTree(io, "inputs") catch {};
    if (ran.class != .accepted) return null;
    const log = for (ran.files) |file| {
        if (std.mem.eql(u8, file.path, "log_input_signals.txt")) break file.bytes;
    } else return null;
    var sizes: std.ArrayList(struct { []const u8, usize }) = .empty;
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        const name = parts.next() orelse return null;
        const size = std.fmt.parseUnsigned(usize, parts.next() orelse return null, 10) catch return null;
        if (!std.mem.startsWith(u8, name, "main.")) return null;
        try sizes.append(arena, .{ name["main.".len..], size });
    }
    return sizes.items;
}

/// The input JSON of `kind` for `seed`: a string per value, an array of them for a size above one.
pub fn inputJson(arena: std.mem.Allocator, sizes: []const struct { []const u8, usize }, seed: u64, kind: InputKind) ![]const u8 {
    var prng: std.Random.DefaultPrng = .init(seed ^ (@as(u64, @backingInt(kind)) +% 1) *% 0x9b05688c2b3e6c1f);
    const random = prng.random();
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{");
    for (sizes, 0..) |entry, position| {
        if (position > 0) try w.writeAll(", ");
        try w.print("\"{s}\": ", .{entry[0]});
        if (entry[1] != 1) try w.writeAll("[");
        for (0..entry[1]) |item| {
            if (item > 0) try w.writeAll(", ");
            try w.writeAll("\"");
            switch (kind) {
                .zero => try w.writeAll("0"),
                .binary => try w.print("{d}", .{random.uintAtMost(u8, 1)}),
                .mixed => switch (random.uintLessThan(u8, 20)) {
                    0...7 => try w.print("{d}", .{random.uintAtMost(u8, 20)}),
                    8...10 => try w.print("-{d}", .{random.intRangeAtMost(u8, 1, 5)}),
                    11...13 => try w.print("{d}", .{try std.fmt.parseUnsigned(u256, bn128, 10) - random.intRangeAtMost(u8, 1, 5)}),
                    else => try w.print("{d}", .{random.int(u256)}),
                },
            }
            try w.writeAll("\"");
        }
        if (entry[1] != 1) try w.writeAll("]");
    }
    try w.writeAll("}");
    return out.written();
}

/// The source line of the reference's `Error in template X line: N`, or of okcircom's `main.circom:N:`.
fn failedLine(text: []const u8, ours: bool) ?[]const u8 {
    const marker = if (ours) "main.circom:" else " line: ";
    const at = (std.mem.indexOf(u8, text, marker) orelse return null) + marker.len;
    var end = at;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return if (end > at) text[at..end] else null;
}

/// Checks the witness of each input kind (or `only`) with the `_js` folder `compiled` holds, still in the `ref` stage.
/// Circom names its outputs `main_c` when `--c` is given, so the folder is looked up.
fn witness(shared: *Shared, arena: std.mem.Allocator, job: Dir, source: []const u8, seed: u64, variant_index: u8, compiled: []const File, sizes: []const struct { []const u8, usize }, only: ?InputKind, counts: *Counts, findings: *std.ArrayList(Finding)) !void {
    const io = shared.io;
    const variant = variants[variant_index];
    const script = for (compiled) |file| {
        if (std.mem.endsWith(u8, file.path, "_js/generate_witness.js")) break file.path;
    } else return;
    const folder = script[0 .. script.len - "/generate_witness.js".len];
    const wasm = try std.fmt.allocPrint(arena, "{s}/{s}.wasm", .{ folder, folder[0 .. folder.len - "_js".len] });
    var ref = try job.openDir(io, "ref", .{});
    defer ref.close(io);
    for (std.enums.values(InputKind)) |kind| {
        if (only != null and only.? != kind) continue;
        const input = try inputJson(arena, sizes, seed, kind);
        try ref.writeFile(io, .{ .sub_path = "input.json", .data = input });
        ref.deleteFile(io, "ref.wtns") catch {};
        try stageSource(io, job, "wit", source);
        try job.writeFile(io, .{ .sub_path = "wit/input.json", .data = input });
        const theirs = try spawn(shared, arena, job, "ref", &.{ shared.node, script, wasm, "input.json", "ref.wtns" }, &.{});
        const ours = try spawn(shared, arena, job, "wit", &.{ shared.config.okcircom, "main.circom", variant.witness.?, "--wtns", "input.json" }, &.{});
        counts.witness_runs += 1;
        const their_wtns: ?[]const u8 = for (theirs.files) |file| {
            if (std.mem.eql(u8, file.path, "ref.wtns")) break file.bytes;
        } else null;
        const our_wtns: ?[]const u8 = for (ours.files) |file| {
            if (std.mem.endsWith(u8, file.path, ".wtns")) break file.bytes;
        } else null;
        const their_ok = theirs.class == .accepted and their_wtns != null;
        const our_ok = ours.class == .accepted and our_wtns != null;
        var found: ?Difference = null;
        if (theirs.class == .timeout or (theirs.class == .crash and theirs.exit_code == null)) {
            counts.reference_failures += 1;
            continue;
        } else if (ours.class == .crash or ours.class == .timeout) {
            found = .{ .kind = if (ours.class == .crash) .okcircom_crash else .okcircom_timeout, .what = "" };
        } else if (our_ok != their_ok) {
            found = .{ .kind = .witness_status, .what = try std.fmt.allocPrint(arena, "reference={s} okcircom={s}", .{ if (their_ok) "ok" else "fails", if (our_ok) "ok" else "fails" }) };
        } else if (our_ok and !std.mem.eql(u8, our_wtns.?, their_wtns.?)) {
            found = .{ .kind = .witness_values, .what = "" };
        } else if (std.mem.indexOf(u8, ours.stdout, theirs.stdout) == null) {
            found = .{ .kind = .witness_log, .what = "" };
        } else if (!our_ok) {
            const their_line = failedLine(theirs.stderr, false);
            const our_line = failedLine(ours.stderr, true);
            if (their_line == null or our_line == null or !std.mem.eql(u8, their_line.?, our_line.?))
                found = .{ .kind = .witness_line, .what = "" };
        }
        if (found) |difference| {
            counts.witness_mismatches += 1;
            const head = struct {
                fn of(text: []const u8) []const u8 {
                    return text[0..@min(text.len, 600)];
                }
            }.of;
            try findings.append(arena, .{
                .variant = variant_index,
                .kind = difference.kind,
                .input = kind,
                .signature = try std.fmt.allocPrint(arena, "{s} {t} {s}", .{ variant.name, difference.kind, difference.what }),
                .detail = try std.fmt.allocPrint(arena, "input={s}\nreference exit={?d} stdout={s}\nstderr={s}\nokcircom exit={?d} stdout={s}\nstderr={s}", .{ input[0..@min(input.len, 400)], theirs.exit_code, head(theirs.stdout), head(theirs.stderr), ours.exit_code, head(ours.stdout), head(ours.stderr) }),
            });
        } else if (our_ok) {
            counts.witness_values += 1;
            switch (kind) {
                .zero => counts.values_zero += 1,
                .binary => counts.values_binary += 1,
                .mixed => counts.values_mixed += 1,
            }
        } else counts.witness_rejected += 1;
    }
}

/// Compares one program under `only_variant` (or every variant), `only_input` limiting the witness kinds.
fn checkProgram(shared: *Shared, arena: std.mem.Allocator, job: Dir, source: []const u8, seed: u64, only_variant: ?u8, only_input: ?InputKind, counts: *Counts, findings: *std.ArrayList(Finding)) !void {
    const config = shared.config;
    var sizes: ?[]const struct { []const u8, usize } = null;
    var sized = false;
    for (variants, 0..) |variant, position| {
        const index: u8 = @intCast(position);
        if (only_variant != null and only_variant.? != index) continue;
        counts.variant_runs += 1;
        const first = try compile(shared, arena, job, "ref", config.reference, source, variant);
        const ours = try compile(shared, arena, job, "ok", config.okcircom, source, variant);
        const panicked = if (first.class == .crash) panicLocation(first.stderr) else null;
        if (first.class == .timeout or (first.class == .crash and panicked == null)) {
            counts.reference_failures += 1;
            std.debug.print("seed {d} {s}: reference {t} (exit {?d})\n", .{ seed, variant.name, first.class, first.exit_code });
            continue;
        }
        var found = if (panicked != null) try panicDiffers(arena, ours, first, &.{refusal}) else try differs(arena, ours, first);
        if (panicked) |location| {
            if (found != null and variant.o2 and found.?.kind == .file_bytes and try sameRows(arena, ours, first)) {
                found = null;
                counts.o2_row_order += 1;
            }
            if (found == null) {
                counts.reference_panics += 1;
                std.debug.print("seed {d} {s}: reference panicked at {s}, okcircom {s}\n", .{ seed, variant.name, location, if (ours.class == .accepted) "compiled" else "refused" });
                continue;
            }
        }
        if (found != null and variant.o2 and ours.class == .accepted and first.class == .accepted) {
            const rows = found.?.kind == .file_bytes and try sameRows(arena, ours, first);
            var run: usize = 1;
            while (audit.reruns.more(run, config.stderr_runs, rows, false)) : (run += 1) {
                const again = try compile(shared, arena, job, "ref", config.reference, source, variant);
                if (again.class != .accepted) continue;
                if (try differs(arena, ours, again) == null) {
                    found = null;
                    counts.o2_reruns += 1;
                    break;
                }
            }
            if (found != null and rows) {
                found = null;
                counts.o2_row_order += 1;
            }
        }
        if (found) |difference| {
            counts.mismatches += 1;
            try findings.append(arena, .{
                .variant = index,
                .kind = difference.kind,
                .signature = try std.fmt.allocPrint(arena, "{s} {t} {s}", .{ variant.name, difference.kind, difference.what }),
                .detail = try std.fmt.allocPrint(arena, "reference exit={?d} stderr={s}\nokcircom exit={?d} stderr={s}", .{ first.exit_code, first.stderr[0..@min(first.stderr.len, 600)], ours.exit_code, ours.stderr[0..@min(ours.stderr.len, 600)] }),
            });
            continue;
        }
        if (ours.class == .accepted) counts.agree_accepted += 1 else counts.agree_rejected += 1;
        if (ours.class != .accepted or variant.witness == null or !std.mem.eql(u8, config.prime, "bn128")) continue;
        if (!sized) {
            sizes = try inputSizes(shared, arena, job, source);
            sized = true;
        }
        if (sizes) |list| try witness(shared, arena, job, source, seed, index, first.files, list, only_input, counts, findings);
    }
}

fn worker(shared: *Shared) void {
    while (true) {
        const index = shared.next.fetchAdd(1, .monotonic);
        if (index >= shared.jobs.len) return;
        shared.results[index] = runJob(shared, index) catch |err| .{ .failure = @errorName(err) };
    }
}

fn runJob(shared: *Shared, index: usize) !Result {
    const io = shared.io;
    var arena_state: std.heap.ArenaAllocator = .init(shared.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = try std.fmt.allocPrint(arena, "{d}", .{index});
    shared.work.deleteTree(io, name) catch {};
    try shared.work.createDirPath(io, name);
    var job = try shared.work.openDir(io, name, .{});
    var counts: Counts = .{};
    var findings: std.ArrayList(Finding) = .empty;
    {
        defer job.close(io);
        const entry = shared.jobs[index];
        try checkProgram(shared, arena, job, entry.program.source, entry.seed, null, null, &counts, &findings);
    }
    shared.work.deleteTree(io, name) catch {};
    // Findings outlive the job arena.
    const kept = try shared.gpa.alloc(Finding, findings.items.len);
    for (findings.items, kept) |finding, *copy| {
        copy.* = finding;
        copy.signature = try shared.gpa.dupe(u8, finding.signature);
        copy.detail = try shared.gpa.dupe(u8, finding.detail);
    }
    return .{ .counts = counts, .findings = kept };
}

const Reduction = struct {
    shared: *Shared,
    job: Dir,
    seed: u64,
    finding: Finding,

    fn still(self: *const Reduction, source: []const u8) anyerror!bool {
        var arena_state: std.heap.ArenaAllocator = .init(self.shared.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var counts: Counts = .{};
        var findings: std.ArrayList(Finding) = .empty;
        try checkProgram(self.shared, arena, self.job, source, self.seed, self.finding.variant, self.finding.input, &counts, &findings);
        for (findings.items) |found| if (std.mem.eql(u8, found.signature, self.finding.signature)) return true;
        return false;
    }
};

const Reproducer = struct {
    seed: u64,
    variant: []const u8,
    args: []const []const u8,
    kind: Kind,
    input_kind: ?InputKind,
    /// The input JSON a witness finding was seen with, for the reduced source.
    input: ?[]const u8,
    signature: []const u8,
    satisfiable: bool,
    detail: []const u8,
    reduction: struct { tests: u32, lines_before: usize, lines_after: usize },
    source: []const u8,
    original_source: []const u8,
};

pub fn main(gpa: std.mem.Allocator, io: Io, arena: std.mem.Allocator, config: differential.Config, node: []const u8, out: Dir, prefix: []const u8, fixed: ?[]const u8) !void {
    try out.createDirPath(io, "work");
    try out.createDirPath(io, "reproducers");
    var work = try out.openDir(io, "work", .{});
    defer work.close(io);

    var jobs: std.ArrayList(Job) = .empty;
    for (0..config.cases) |offset| {
        const seed = config.seed + offset;
        var program = try audit.generate.generate(arena, seed, .{ .invalid_percent = config.invalid_percent, .max_statements = config.max_statements, .bus_percent = config.bus_percent, .multi_error_percent = config.multi_error_percent, .satisfiable_percent = config.satisfiable_percent orelse 75, .feature_percent = config.feature_percent orelse 40, .loop_percent = config.loop_percent });
        if (fixed) |source| program.source = try arena.dupe(u8, source);
        if (prefix.len > 0) program.source = try std.mem.concat(arena, u8, &.{ prefix, program.source });
        if (config.dump) {
            try out.createDirPath(io, "programs");
            try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "programs/{d}.circom", .{seed}), .data = program.source });
        }
        try jobs.append(arena, .{ .seed = seed, .program = program });
    }

    const results = try arena.alloc(Result, jobs.items.len);
    @memset(results, .{});
    defer for (results) |result| {
        for (result.findings) |finding| {
            gpa.free(finding.signature);
            gpa.free(finding.detail);
        }
        gpa.free(result.findings);
    };
    var shared: Shared = .{ .gpa = gpa, .io = io, .config = config, .node = node, .work = work, .jobs = jobs.items, .results = results };
    const start = Io.Timestamp.now(io, .awake);
    const count = if (config.jobs > 0) config.jobs else @min(8, @max(1, (std.Thread.getCpuCount() catch 2) - 1));
    const threads = try arena.alloc(std.Thread, count);
    for (threads) |*thread| thread.* = try std.Thread.spawn(.{}, worker, .{&shared});
    for (threads) |thread| thread.join();

    var totals: Counts = .{};
    var failures: u32 = 0;
    const Group = struct { signature: []const u8, seeds: std.ArrayList(u64) = .empty, reduced: u32 = 0 };
    var groups: std.ArrayList(Group) = .empty;
    for (jobs.items, results) |entry, result| {
        totals.add(result.counts);
        if (result.failure) |name| {
            failures += 1;
            std.debug.print("seed {d}: runner error {s}\n", .{ entry.seed, name });
        }
        for (result.findings) |finding| {
            std.debug.print("seed {d}: {s}\n", .{ entry.seed, finding.signature });
            const group = for (groups.items) |*group| {
                if (std.mem.eql(u8, group.signature, finding.signature)) break group;
            } else blk: {
                try groups.append(arena, .{ .signature = finding.signature });
                std.debug.print("  {s}\n", .{finding.detail});
                break :blk &groups.items[groups.items.len - 1];
            };
            try group.seeds.append(arena, entry.seed);
            if (group.reduced >= config.reduce_per_signature) continue;
            group.reduced += 1;
            try reproduce(&shared, arena, out, entry, finding);
        }
    }
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();

    const Signature = struct { signature: []const u8, seeds: []const u64 };
    const signatures = try arena.alloc(Signature, groups.items.len);
    for (groups.items, signatures) |group, *entry| entry.* = .{ .signature = group.signature, .seeds = group.seeds.items };
    const summary = .{
        .mode = "codegen",
        .first_seed = config.seed,
        .cases = config.cases,
        .prime = config.prime,
        .invalid_percent = config.invalid_percent,
        .bus_percent = config.bus_percent,
        .multi_error_percent = config.multi_error_percent,
        .satisfiable_percent = config.satisfiable_percent orelse 75,
        .feature_percent = config.feature_percent orelse 40,
        .loop_percent = config.loop_percent,
        .max_statements = config.max_statements,
        .reference = config.reference,
        .node = node,
        .runs = shared.runs.load(.monotonic),
        .wall_ms = elapsed,
        .runner_errors = failures,
        .counts = totals,
        .signatures = signatures,
    };
    try out.writeFile(io, .{ .sub_path = "summary.json", .data = try std.json.Stringify.valueAlloc(arena, summary, .{ .whitespace = .indent_2 }) });
    std.debug.print("codegen programs={d} variant_runs={d} agree_accepted={d} agree_rejected={d} reference_failures={d} reference_panics={d} mismatches={d} o2_reruns={d} o2_row_order={d} witness_runs={d} witness_values={d} (zero={d} binary={d} mixed={d}) witness_rejected={d} witness_mismatches={d} signatures={d} runner_errors={d} runs={d} wall_ms={d}\n", .{
        jobs.items.len,     totals.variant_runs,  totals.agree_accepted, totals.agree_rejected,   totals.reference_failures, totals.reference_panics, totals.mismatches, totals.o2_reruns,             totals.o2_row_order, totals.witness_runs, totals.witness_values,
        totals.values_zero, totals.values_binary, totals.values_mixed,   totals.witness_rejected, totals.witness_mismatches, groups.items.len,        failures,          shared.runs.load(.monotonic), elapsed,
    });
}

/// Delta-reduces `finding`'s program while the same signature persists and writes OUT/reproducers/SEED-VARIANT.
fn reproduce(shared: *Shared, arena: std.mem.Allocator, out: Dir, entry: Job, finding: Finding) !void {
    const io = shared.io;
    const variant = variants[finding.variant];
    const name = try std.fmt.allocPrint(arena, "reduce-{d}", .{entry.seed});
    shared.work.deleteTree(io, name) catch {};
    try shared.work.createDirPath(io, name);
    var job = try shared.work.openDir(io, name, .{});
    defer {
        job.close(io);
        shared.work.deleteTree(io, name) catch {};
    }
    const reduction: Reduction = .{ .shared = shared, .job = job, .seed = entry.seed, .finding = finding };
    var stats: audit.reduce.Stats = .{};
    const reduced = try audit.reduce.reduce(shared.gpa, entry.program.source, &reduction, Reduction.still, .{ .max_tests = shared.config.reduce_budget }, &stats);
    defer shared.gpa.free(reduced);
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "main.circom", "--r1cs", "--sym" });
    try args.appendSlice(arena, variant.flags);
    try args.appendSlice(arena, &.{ "--prime", shared.config.prime });
    var input: ?[]const u8 = null;
    if (finding.input) |kind| {
        try stageSource(io, job, "inputs-final", reduced);
        if (try inputSizes(shared, arena, job, reduced)) |sizes| input = try inputJson(arena, sizes, entry.seed, kind);
    }
    const record: Reproducer = .{
        .seed = entry.seed,
        .variant = variant.name,
        .args = args.items,
        .kind = finding.kind,
        .input_kind = finding.input,
        .input = input,
        .signature = finding.signature,
        .satisfiable = entry.program.satisfiable,
        .detail = finding.detail,
        .reduction = .{ .tests = stats.tests, .lines_before = stats.lines_before, .lines_after = stats.lines_after },
        .source = reduced,
        .original_source = entry.program.source,
    };
    const stem = try std.fmt.allocPrint(arena, "reproducers/{d}-{s}", .{ entry.seed, variant.name });
    try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.json", .{stem}), .data = try std.json.Stringify.valueAlloc(arena, record, .{ .whitespace = .indent_2 }) });
    try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.circom", .{stem}), .data = reduced });
    if (input) |text| try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.input.json", .{stem}), .data = text });
    std.debug.print("  reduced {d} -> {d} lines in {d} tests: {s}.circom\n", .{ stats.lines_before, stats.lines_after, stats.tests, stem });
}

test "input JSON is seeded per kind and sized per input" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sizes = [_]struct { []const u8, usize }{ .{ "in0", 1 }, .{ "bin", 2 } };
    try std.testing.expectEqualStrings("{\"in0\": \"0\", \"bin\": [\"0\", \"0\"]}", try inputJson(arena, &sizes, 7, .zero));
    const mixed = try inputJson(arena, &sizes, 7, .mixed);
    try std.testing.expectEqualStrings(mixed, try inputJson(arena, &sizes, 7, .mixed));
    try std.testing.expect(!std.mem.eql(u8, mixed, try inputJson(arena, &sizes, 8, .mixed)));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, try inputJson(arena, &sizes, 7, .binary), .{});
    try std.testing.expectEqual(@as(usize, 2), parsed.object.get("bin").?.array.items.len);
}

test "failed lines come from circom's template trace and okcircom's span" {
    try std.testing.expectEqualStrings("8", failedLine("Error: Error: Assert Failed.\nError in template Main_0 line: 8\n", false).?);
    try std.testing.expectEqualStrings("12", failedLine("okcircom: error[witness/constraint_failed]: a === check failed at main.circom:12:5\n", true).?);
    try std.testing.expectEqual(@as(?[]const u8, null), failedLine("Error: Not enough values for input signal in0\n", false));
}

test "a reference panic is located and okcircom must compile past it or write what it wrote, then refuse" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stderr = "\nthread 'main' ({thread}) panicked at compiler/src/intermediate_representation/translate.rs:824:9:\ninternal error: entered unreachable code: This expression is syntactic sugar\n";
    try std.testing.expectEqualStrings("compiler/src/intermediate_representation/translate.rs:824:9", panicLocation(stderr).?);
    try std.testing.expectEqualStrings("a.rs:1:2", panicLocation("\nthread 'main' (16493894) panicked at a.rs:1:2:\nboom\n").?);
    try std.testing.expectEqual(@as(?[]const u8, null), panicLocation("error[T3001]: panicked at nothing\n"));
    const files = [_]File{ .{ .path = "main_c.r1cs", .bytes = "r" }, .{ .path = "main_c.sym", .bytes = "s" } };
    const theirs: Ran = .{ .class = .crash, .exit_code = 101, .stdout = "template instances: 1\n", .stderr = stderr, .files = &files };
    var ours: Ran = .{ .class = .rejected, .exit_code = 1, .stdout = theirs.stdout, .stderr = refusal ++ "--c for a call, so okcircom refuses it\n", .files = &files };
    try std.testing.expectEqual(@as(?Difference, null), try panicDiffers(arena, ours, theirs, &.{refusal}));
    ours.files = files[0..1];
    try std.testing.expectEqual(Kind.file_set, (try panicDiffers(arena, ours, theirs, &.{refusal})).?.kind);
    ours.files = &files;
    ours.stdout = "";
    try std.testing.expectEqual(Kind.stdout, (try panicDiffers(arena, ours, theirs, &.{refusal})).?.kind);
    ours.stdout = theirs.stdout;
    ours.stderr = "okcircom: error[UnsupportedFeature]: something else\n";
    try std.testing.expectEqual(Kind.stderr, (try panicDiffers(arena, ours, theirs, &.{refusal})).?.kind);
    ours.class = .accepted;
    ours.stderr = "";
    const generated = [_]File{ files[0], files[1], .{ .path = "main_c_js/", .bytes = "" } };
    ours.files = &generated;
    try std.testing.expectEqual(@as(?Difference, null), try panicDiffers(arena, ours, theirs, &.{refusal}));
    ours.files = generated[1..];
    try std.testing.expectEqual(Kind.file_set, (try panicDiffers(arena, ours, theirs, &.{refusal})).?.kind);
    ours.files = &generated;
    ours.stderr = refusal ++ "--c for a call, so okcircom refuses it\n";
    try std.testing.expectEqual(Kind.stderr, (try panicDiffers(arena, ours, theirs, &.{refusal})).?.kind);
    ours.class = .crash;
    try std.testing.expectEqual(Kind.okcircom_crash, (try panicDiffers(arena, ours, theirs, &.{refusal})).?.kind);
}
