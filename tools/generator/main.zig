//! Differential runner (B22): generates seeded programs with `language_audit.generate`, compiles each at
//! O0, O1 and O2 (B38) with okcircom and the pinned reference, and compares their outcomes and artifacts: `.r1cs`, `.sym`,
//! the `--json` constraints and the `--simplification_substitution` log (B37), whose entry order the reference
//! varies under O1, so it compares as `json_log.sameLog` does (by its entries alone under O2), then stdout and
//! stderr byte for byte with the scratch directory's canonical path written `{root}` (B41c). Where circom orders
//! reports by hash map iteration, a differing stderr is checked against up to `--stderr-runs` reference runs, and so
//! are differing O2 outputs, whose log entry set and leftover row order vary by run.
//! A `--malformed-percent` share of seeds also compiles, at O1, a token-level mutation of its program
//! (`language_audit.malform`), so parse errors are fuzzed too. Where the reference panics (exit 101), okcircom must
//! either compile, printing what the reference printed first and writing every output it wrote, byte for byte, or
//! write the same stdout and outputs and refuse as an unsupported feature (`panicMismatch`, counted in
//! `reference_panics`). A mismatch is delta-reduced while the same mismatch persists and written as a reproducer
//! manifest.
//!
//!   zig build differential -- --reference PATH [--seed N] [--cases N] [--invalid-percent P]
//!                             [--max-statements N] [--out DIR] [--timeout-ms N] [--reduce-budget N]
//!                             [--reduce-per-signature N] [--dump yes] [--prime NAME]
//!                             [--malformed-percent P] [--stderr-runs N] [--bus-percent P] [--program PATH]
//!                             [--multi-error-percent P] [--satisfiable-percent P] [--feature-percent P]
//!                             [--loop-percent P]
//!                             [--codegen yes [--jobs N] [--node PATH]]
//!
//! The reference path may come from CIRCOM instead of --reference. The build passes okcircom's path first.
//! When the build found no parser tables (`-Dcircom_source`), okcircom's parse errors are its own, so the runner
//! refuses a malformed share or a `--program` (B52).
//! Outputs: OUT/summary.json, OUT/reproducers/<seed>-<mode>.{json,circom} (`<seed>-malformed` for a mutated
//! program); OUT/work is reused scratch. A `--bus-percent` share of seeds (default 20) also declares buses and tagged
//! templates; `--bus-percent 0` gives every seed the program it gave before buses were generated. A
//! `--multi-error-percent` share (default 10) also declares two to four unused definitions that each fail, so circom
//! reports several errors in its hash map order; `--multi-error-percent 0` gives the programs from before. A
//! `--satisfiable-percent` share (default 0, 75 with `--codegen yes`) writes checks that hold for every input.
//! A `--feature-percent` share (default 0, 40 with `--codegen yes`) also uses `**` over signal accesses, calls with
//! signal arguments of functions with early or array returns, and inline arrays of buses.
//! A `--loop-percent` share (default 0 in both modes) also calls functions whose long or endless known loops return
//! or branch under an unknown condition, and writes long chains of branches on unknown conditions.
//! `--codegen yes` compares `--wasm`, `--wat` and `--c` outputs and witness values instead (codegen.zig), on `--jobs`
//! threads, with no malformed share.
const std = @import("std");
const audit = @import("language_audit");
const reference = @import("reference");
const options = @import("differential_options");
const codegen = @import("codegen.zig");

const Io = std.Io;
const Dir = Io.Dir;

const Mode = enum { O0, O1, O2 };

pub const Class = enum { accepted, rejected, crash, timeout };

const Outcome = struct {
    class: Class,
    exit_code: ?i32 = null,
    signal: ?u32 = null,
    /// The first `error[...]` tag of stderr (reference codes such as `T3001`, okcircom `stage/code`).
    code: []const u8 = "",
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    r1cs: []const u8 = "",
    sym: []const u8 = "",
    constraints: []const u8 = "",
    substitutions: []const u8 = "",
    /// The outputs a run that was not accepted left, for a reference panic's contract (`panicMismatch`).
    files: []const codegen.File = &.{},
};

const Kind = enum { okcircom_crash, okcircom_timeout, outcome, r1cs, sym, json_constraints, json_substitutions, stdout, stderr, file_set, file_bytes };

const outputs = [_][]const u8{ "out/main.r1cs", "out/main.sym", "out/main_constraints.json", "out/main_substitutions.json" };

const Mismatch = struct {
    kind: Kind,
    /// What must stay equal while reducing: kind, both classes and the reference's code.
    signature: []const u8,
};

pub const Config = struct {
    okcircom: []const u8,
    reference: []const u8,
    seed: u64 = 1,
    cases: u32 = 300,
    invalid_percent: u8 = 25,
    max_statements: u8 = 14,
    out: []const u8 = "zig-out/differential",
    timeout_ms: u64 = 20_000,
    reduce_budget: u32 = 300,
    reduce_per_signature: u32 = 2,
    /// Also writes every generated program to OUT/programs/<seed>.circom.
    dump: bool = false,
    /// A file whose bytes go before every generated program, to aim the campaign at one surface.
    prepend: ?[]const u8 = null,
    /// A file compared instead of the generated programs, once per case and with no malformed share, to recheck
    /// a reproducer.
    program: ?[]const u8 = null,
    /// The `--prime` both compilers run with (B36).
    prime: []const u8 = "bn128",
    /// Share of seeds, in percent, whose token-level mutation also runs (B41c).
    malformed_percent: u8 = 20,
    /// Share of seeds, in percent, whose program also uses buses and tags (`generate.Options.bus_percent`).
    bus_percent: u8 = 20,
    /// Share of seeds, in percent, that also declare several failing definitions (`generate.Options.multi_error_percent`).
    multi_error_percent: u8 = 10,
    /// Reference runs a differing stderr is checked against, for reports in hash map order, and differing O2 outputs.
    stderr_runs: u32 = 8,
    /// Compares `--wasm`, `--wat` and `--c` outputs and witness values instead (codegen.zig).
    codegen: bool = false,
    /// Threads of the codegen mode; 0 picks one per core, up to 8.
    jobs: usize = 0,
    /// The node that runs circom's `generate_witness.js` in the codegen mode; NODE or the PATH otherwise.
    node: ?[]const u8 = null,
    /// `generate.Options.satisfiable_percent`; null gives 75 in the codegen mode and 0 otherwise.
    satisfiable_percent: ?u8 = null,
    /// `generate.Options.feature_percent`; null gives 40 in the codegen mode and 0 otherwise.
    feature_percent: ?u8 = null,
    /// `generate.Options.loop_percent`, in both modes.
    loop_percent: u8 = 0,
};

const Runner = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: Config,
    work: Dir,
    /// The scratch directory's canonical path, written `{root}` in both streams.
    root: []const u8,
    runs: u64 = 0,
    /// Accepted O2 comparisons whose rows matched no reference run's order (`o2Run`).
    o2_row_order: u64 = 0,
    /// Stderrs that matched no reference run but hold the same reports in another order (`someStderr`).
    stderr_order: u64 = 0,
    /// Those of `stderr_order` passed by the `someMissing` and `someUnassigned` fallbacks.
    missing_fallback: u64 = 0,
    unassigned_fallback: u64 = 0,

    /// Runs one tool on `source` in the reused scratch directory. Owned slices live in `arena`.
    fn run(self: *Runner, arena: std.mem.Allocator, tool: []const u8, source: []const u8, mode: Mode) !Outcome {
        self.runs += 1;
        const io = self.io;
        try self.work.writeFile(io, .{ .sub_path = "main.circom", .data = source });
        try self.work.createDirPath(io, "out");
        for (outputs) |stale| {
            self.work.deleteFile(io, stale) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        const argv = [_][]const u8{ tool, "main.circom", "--r1cs", "--sym", "--json", "--simplification_substitution", @as([]const u8, switch (mode) {
            .O0 => "--O0",
            .O1 => "--O1",
            .O2 => "--O2",
        }), "--prime", self.config.prime, "-o", "out" };
        const waited = waited: {
            const stdout = try self.work.createFile(io, "stdout", .{});
            defer stdout.close(io);
            const stderr = try self.work.createFile(io, "stderr", .{});
            defer stderr.close(io);
            var child = try std.process.spawn(io, .{
                .argv = &argv,
                .cwd = .{ .dir = self.work },
                .stdin = .ignore,
                .stdout = .{ .file = stdout },
                .stderr = .{ .file = stderr },
                .pgid = 0,
            });
            break :waited try reference.waitBounded(io, &child, .{ .timeout_ms = self.config.timeout_ms });
        };
        const stderr = try std.mem.replaceOwned(u8, arena, try self.work.readFileAlloc(io, "stderr", arena, .limited(1 << 20)), self.root, "{root}");
        const stdout = try std.mem.replaceOwned(u8, arena, try self.work.readFileAlloc(io, "stdout", arena, .limited(1 << 20)), self.root, "{root}");
        var outcome: Outcome = .{ .class = .crash, .stdout = stdout, .stderr = stderr, .code = errorTag(stderr) };
        if (waited.timed_out) {
            outcome.class = .timeout;
            return outcome;
        }
        switch (waited.term) {
            .exited => |code| {
                outcome.exit_code = code;
                outcome.class = switch (code) {
                    0 => .accepted,
                    1 => .rejected,
                    else => .crash,
                };
            },
            .signal => |signal| outcome.signal = std.math.cast(u32, @backingInt(signal)),
            else => {},
        }
        if (outcome.class != .accepted) {
            var files: std.ArrayList(codegen.File) = .empty;
            for (outputs) |path| {
                const bytes = self.work.readFileAlloc(io, path, arena, .limited(1 << 28)) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                try files.append(arena, .{ .path = path, .bytes = bytes });
            }
            outcome.files = files.items;
        } else {
            outcome.r1cs = try self.work.readFileAlloc(io, "out/main.r1cs", arena, .limited(1 << 28));
            outcome.sym = try self.work.readFileAlloc(io, "out/main.sym", arena, .limited(1 << 28));
            outcome.constraints = try self.work.readFileAlloc(io, "out/main_constraints.json", arena, .limited(1 << 28));
            outcome.substitutions = try self.work.readFileAlloc(io, "out/main_substitutions.json", arena, .limited(1 << 28));
        }
        return outcome;
    }

    const Pair = struct { ours: Outcome, theirs: Outcome };

    fn pair(self: *Runner, arena: std.mem.Allocator, source: []const u8, mode: Mode) !Pair {
        return .{
            .theirs = try self.run(arena, self.config.reference, source, mode),
            .ours = try self.run(arena, self.config.okcircom, source, mode),
        };
    }
};

/// The text inside the first `error[...]`, ANSI escapes and all, trimmed to the tag.
pub fn errorTag(stderr: []const u8) []const u8 {
    const start = (std.mem.indexOf(u8, stderr, "error[") orelse return "") + "error[".len;
    const end = std.mem.indexOfScalarPos(u8, stderr, start, ']') orelse return "";
    return stderr[start..end];
}

/// `json_log.sameLog`; under O2, whose linear passes also log constants in thread order, the entries alone.
fn sameLog(arena: std.mem.Allocator, ours: []const u8, theirs: []const u8, mode: Mode) !bool {
    if (mode != .O2) return reference.json_log.sameLog(arena, ours, theirs);
    if (std.mem.eql(u8, ours, theirs)) return true;
    const digest = try reference.json_log.entriesDigest(arena, theirs) orelse return false;
    return reference.json_log.matchesDigests(arena, ours, &digest, null);
}

/// Whether both runs wrote the same `.r1cs`, `--json` constraints and, under `sameLog`, log.
fn sameOutputs(arena: std.mem.Allocator, ours: Outcome, theirs: Outcome, mode: Mode) !bool {
    return std.mem.eql(u8, ours.r1cs, theirs.r1cs) and std.mem.eql(u8, ours.constraints, theirs.constraints) and
        try sameLog(arena, ours.substitutions, theirs.substitutions, mode);
}

/// Whether both runs wrote the same `.r1cs` and `--json` constraints up to row order (`json_log.rowsDigest`).
fn sameRows(arena: std.mem.Allocator, ours: Outcome, theirs: Outcome) !bool {
    const a = try reference.json_log.rowsDigest(arena, "main.r1cs", ours.r1cs) orelse return false;
    const b = try reference.json_log.rowsDigest(arena, "main.r1cs", theirs.r1cs) orelse return false;
    const c = try reference.json_log.rowsDigest(arena, "main_constraints.json", ours.constraints) orelse return false;
    const d = try reference.json_log.rowsDigest(arena, "main_constraints.json", theirs.constraints) orelse return false;
    return std.mem.eql(u8, &a, &b) and std.mem.eql(u8, &c, &d);
}

/// The reference run to compare an accepted O2 pair against: `first`, or, as the O2 log entry set and the order of
/// leftover linear rows vary by run (COMPATIBILITY.md section 9; under unbounded `--O2` too), the first of
/// `stderr_runs - 1` further runs of `source` whose outputs are okcircom's. Some orders come up in a few runs in a
/// hundred (one generated circuit: 3 of 150), so when none matches, okcircom's rows in another order with a log
/// one of the runs wrote also pass, counted in `o2_row_order`. While okcircom's rows are the first run's in another
/// order, the runs go on until one wrote okcircom's log (`reruns.more`).
fn o2Run(runner: *Runner, arena: std.mem.Allocator, source: []const u8, ours: Outcome, first: Outcome) !Outcome {
    if (try sameOutputs(arena, ours, first, .O2)) return first;
    var logged = try sameLog(arena, ours.substitutions, first.substitutions, .O2);
    const rows = try sameRows(arena, ours, first);
    var index: usize = 1;
    while (audit.reruns.more(index, runner.config.stderr_runs, rows, logged)) : (index += 1) {
        const again = try runner.run(arena, runner.config.reference, source, .O2);
        if (again.class != .accepted) continue;
        if (try sameOutputs(arena, ours, again, .O2)) return again;
        logged = logged or try sameLog(arena, ours.substitutions, again.substitutions, .O2);
    }
    if (logged and rows) {
        runner.o2_row_order += 1;
        var accepted = first;
        accepted.r1cs = ours.r1cs;
        accepted.constraints = ours.constraints;
        accepted.substitutions = ours.substitutions;
        return accepted;
    }
    return first;
}

/// Whether `ours` is the reference's stderr `first` or that of one of `stderr_runs - 1` further runs of `source`.
/// Circom walks definitions in hash map order, and with several of them reporting, one order can come up once in
/// dozens of runs (five templates with a T2021 each: 20 orders in 20 runs), so when the runs disagree among
/// themselves, `ours` also passes holding the same reports as `first` in another order, counted in `stderr_order`.
/// While `ours` holds the same reports, the runs go on until they disagree (`reruns.more`). Stderrs equal but for the
/// input named on a `Missing input` line go to `someMissing`, and those equal but for the component and span of a
/// `Component X is created but not all its inputs are initialized` report go to `someUnassigned`.
fn someStderr(runner: *Runner, arena: std.mem.Allocator, source: []const u8, mode: Mode, ours: []const u8, first: []const u8) !bool {
    if (std.mem.eql(u8, ours, first)) return true;
    if (audit.reruns.sameBesidesMissing(ours, first)) return someMissing(runner, arena, source, mode, ours, first);
    if (audit.reruns.sameBesidesUnassigned(ours, first)) return someUnassigned(runner, arena, source, mode, ours, first);
    const same = try sameReports(arena, ours, first);
    var varies = false;
    var index: usize = 1;
    while (audit.reruns.more(index, runner.config.stderr_runs, same, varies)) : (index += 1) {
        const again = try runner.run(arena, runner.config.reference, source, mode);
        if (std.mem.eql(u8, ours, again.stderr)) return true;
        varies = varies or !std.mem.eql(u8, first, again.stderr);
    }
    if (varies and same) {
        runner.stderr_order += 1;
        return true;
    }
    return false;
}

/// Whether some run of `source` names the input `ours` names on its `Missing input` lines, `ours` being `first` but
/// for those names. Circom's name is not deterministic (`reruns.missing_variants`), so the runs go on until one prints
/// `ours`, and when none does, `ours` still passes if the runs named `reruns.missing_variants` inputs or more, counted
/// in `stderr_order`.
fn someMissing(runner: *Runner, arena: std.mem.Allocator, source: []const u8, mode: Mode, ours: []const u8, first: []const u8) !bool {
    var variants: std.ArrayList([]const u8) = .empty;
    try variants.append(arena, first);
    var index: usize = 1;
    while (audit.reruns.more(index, runner.config.stderr_runs, true, false)) : (index += 1) {
        const again = try runner.run(arena, runner.config.reference, source, mode);
        if (std.mem.eql(u8, ours, again.stderr)) return true;
        if (!audit.reruns.sameBesidesMissing(again.stderr, first)) continue;
        for (variants.items) |seen| {
            if (std.mem.eql(u8, seen, again.stderr)) break;
        } else try variants.append(arena, again.stderr);
    }
    if (variants.items.len < audit.reruns.missing_variants) return false;
    runner.stderr_order += 1;
    runner.missing_fallback += 1;
    return true;
}

/// Whether some run of `source` names the component `ours` names on its `Component X is created but not all its inputs
/// are initialized` report, with its span, `ours` being `first` but for those. Circom's component is not deterministic
/// (`reruns.unassigned_variants`), so the runs go on until one prints `ours`. When none does, `ours` still passes if
/// the runs named `reruns.unassigned_variants` components or more, none of them `ours`'s (circom gives a component one
/// span, so a component a run named with another span fails), and `ours`'s span is one circom could print for it in
/// `source` (`reruns.unassignedFits`), counted in `stderr_order`.
fn someUnassigned(runner: *Runner, arena: std.mem.Allocator, source: []const u8, mode: Mode, ours: []const u8, first: []const u8) !bool {
    var variants: std.ArrayList([]const u8) = .empty;
    try variants.append(arena, first);
    var index: usize = 1;
    while (audit.reruns.more(index, runner.config.stderr_runs, true, false)) : (index += 1) {
        const again = try runner.run(arena, runner.config.reference, source, mode);
        if (std.mem.eql(u8, ours, again.stderr)) return true;
        if (!audit.reruns.sameBesidesUnassigned(again.stderr, first)) continue;
        for (variants.items) |seen| {
            if (std.mem.eql(u8, seen, again.stderr)) break;
        } else try variants.append(arena, again.stderr);
    }
    if (variants.items.len < audit.reruns.unassigned_variants) return false;
    const name = audit.reruns.unassignedName(ours).?;
    for (variants.items) |seen| if (std.mem.eql(u8, audit.reruns.unassignedName(seen).?, name)) return false;
    if (!audit.reruns.unassignedFits(source, ours)) return false;
    runner.stderr_order += 1;
    runner.unassigned_fallback += 1;
    return true;
}

/// Whether `a` and `b` hold the same reports, each starting at a line that opens with circom's bold escape, in any
/// order.
pub fn sameReports(arena: std.mem.Allocator, a: []const u8, b: []const u8) !bool {
    const left = try reports(arena, a);
    const right = try reports(arena, b);
    if (left.len != right.len) return false;
    for (left, right) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// `stderr` cut before every line opening a report and before the closing `previous errors were found`, sorted.
fn reports(arena: std.mem.Allocator, stderr: []const u8) ![]const []const u8 {
    const opening = "\x1b[0m\x1b[1m\x1b[";
    var parts: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var line: usize = 0;
    while (line < stderr.len) {
        const next = if (std.mem.indexOfScalarPos(u8, stderr, line, '\n')) |end| end + 1 else stderr.len;
        const text = stderr[line..next];
        if (line > start and (std.mem.startsWith(u8, text, opening) or std.mem.indexOf(u8, text, "previous errors were found") != null)) {
            try parts.append(arena, stderr[start..line]);
            start = line;
        }
        line = next;
    }
    if (start < stderr.len) try parts.append(arena, stderr[start..]);
    std.mem.sort([]const u8, parts.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);
    return parts.items;
}

/// okcircom's refusals where the reference panics: before code generation its stage's `unsupported_feature` error
/// (`semantic/`, `elaborate/`), worded per construct, and `codegen.refusal` from the code generators.
const panic_refusals = [_][]const u8{ codegen.refusal, "/unsupported_feature]: " };

/// Null when okcircom keeps COMPATIBILITY.md section 9's contract where the reference panicked at `location`
/// (`codegen.panicDiffers`): exit 0 with the reference's stdout and stderr up to the panic first and every output it
/// wrote, byte for byte, or the reference's stdout and the outputs it wrote before panicking, then one of
/// `panic_refusals` and exit 1.
fn panicMismatch(arena: std.mem.Allocator, ours: Outcome, theirs: Outcome, location: []const u8) !?Mismatch {
    const ran = struct {
        fn of(outcome: Outcome) codegen.Ran {
            return .{ .class = outcome.class, .exit_code = outcome.exit_code, .stdout = outcome.stdout, .stderr = outcome.stderr, .files = outcome.files };
        }
    }.of;
    const difference = (try codegen.panicDiffers(arena, ran(ours), ran(theirs), &panic_refusals)) orelse return null;
    const kind: Kind = switch (difference.kind) {
        .okcircom_crash => .okcircom_crash,
        .okcircom_timeout => .okcircom_timeout,
        .outcome => .outcome,
        .stdout => .stdout,
        .stderr => .stderr,
        .file_set => .file_set,
        .file_bytes => .file_bytes,
        .witness_status, .witness_values, .witness_log, .witness_line => unreachable,
    };
    return .{ .kind = kind, .signature = try std.fmt.allocPrint(arena, "{t} reference=panic[{s}] okcircom={t}", .{ kind, location, ours.class }) };
}

/// Null when the pair agrees, when okcircom compiled or refused where the reference panicked (`panicMismatch`), or
/// when the reference otherwise crashed or timed out (counted separately).
fn compare(runner: *Runner, arena: std.mem.Allocator, source: []const u8, pair: Runner.Pair, mode: Mode) !?Mismatch {
    const ours = pair.ours;
    if (pair.theirs.class == .crash) if (codegen.panicLocation(pair.theirs.stderr)) |location| return panicMismatch(arena, ours, pair.theirs, location);
    if (pair.theirs.class == .crash or pair.theirs.class == .timeout) return null;
    const theirs = if (mode == .O2 and ours.class == .accepted and pair.theirs.class == .accepted) try o2Run(runner, arena, source, ours, pair.theirs) else pair.theirs;
    const kind: Kind = if (ours.class == .crash)
        .okcircom_crash
    else if (ours.class == .timeout)
        .okcircom_timeout
    else if (ours.class != theirs.class)
        .outcome
    else if (ours.class == .accepted and !std.mem.eql(u8, ours.r1cs, theirs.r1cs))
        .r1cs
    else if (ours.class == .accepted and !std.mem.eql(u8, ours.sym, theirs.sym))
        .sym
    else if (ours.class == .accepted and !std.mem.eql(u8, ours.constraints, theirs.constraints))
        .json_constraints
    else if (ours.class == .accepted and !try sameLog(arena, ours.substitutions, theirs.substitutions, mode))
        .json_substitutions
    else if (!std.mem.eql(u8, ours.stdout, theirs.stdout))
        .stdout
    else if (!try someStderr(runner, arena, source, mode, ours.stderr, theirs.stderr))
        .stderr
    else
        return null;
    return .{ .kind = kind, .signature = try std.fmt.allocPrint(arena, "{t} reference={t}[{s}] okcircom={t}", .{ kind, theirs.class, if (theirs.class == .rejected) theirs.code else "", ours.class }) };
}

const Reduction = struct {
    runner: *Runner,
    mode: Mode,
    signature: []const u8,

    fn still(self: *const Reduction, source: []const u8) anyerror!bool {
        var arena_state: std.heap.ArenaAllocator = .init(self.runner.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const mismatch = (try compare(self.runner, arena, source, try self.runner.pair(arena, source, self.mode), self.mode)) orelse return false;
        return std.mem.eql(u8, mismatch.signature, self.signature);
    }
};

fn usage() noreturn {
    std.debug.print(
        \\usage: differential OKCIRCOM --reference PATH [--seed N] [--cases N] [--invalid-percent P]
        \\       [--max-statements N] [--out DIR] [--timeout-ms N] [--reduce-budget N] [--reduce-per-signature N] [--dump yes]
        \\       [--prime NAME] [--malformed-percent P] [--stderr-runs N] [--bus-percent P] [--program PATH]
        \\       [--multi-error-percent P] [--satisfiable-percent P] [--feature-percent P] [--loop-percent P] [--codegen yes [--jobs N] [--node PATH]]
        \\
    , .{});
    std.process.exit(2);
}

fn parse(args: []const []const u8, environ: *std.process.Environ.Map) !Config {
    if (args.len < 2) usage();
    var config: Config = .{ .okcircom = args[1], .reference = environ.get("CIRCOM") orelse "" };
    var index: usize = 2;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) usage();
        const flag = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--reference")) {
            config.reference = value;
        } else if (std.mem.eql(u8, flag, "--seed")) {
            config.seed = try std.fmt.parseUnsigned(u64, value, 0);
        } else if (std.mem.eql(u8, flag, "--cases")) {
            config.cases = try std.fmt.parseUnsigned(u32, value, 10);
        } else if (std.mem.eql(u8, flag, "--invalid-percent")) {
            config.invalid_percent = @min(100, try std.fmt.parseUnsigned(u8, value, 10));
        } else if (std.mem.eql(u8, flag, "--out")) {
            config.out = value;
        } else if (std.mem.eql(u8, flag, "--timeout-ms")) {
            config.timeout_ms = try std.fmt.parseUnsigned(u64, value, 10);
        } else if (std.mem.eql(u8, flag, "--prime")) {
            config.prime = value;
        } else if (std.mem.eql(u8, flag, "--reduce-budget")) {
            config.reduce_budget = try std.fmt.parseUnsigned(u32, value, 10);
        } else if (std.mem.eql(u8, flag, "--max-statements")) {
            config.max_statements = try std.fmt.parseUnsigned(u8, value, 10);
        } else if (std.mem.eql(u8, flag, "--program")) {
            config.program = value;
        } else if (std.mem.eql(u8, flag, "--prepend")) {
            config.prepend = value;
        } else if (std.mem.eql(u8, flag, "--dump")) {
            config.dump = std.mem.eql(u8, value, "yes");
        } else if (std.mem.eql(u8, flag, "--malformed-percent")) {
            config.malformed_percent = @min(100, try std.fmt.parseUnsigned(u8, value, 10));
        } else if (std.mem.eql(u8, flag, "--bus-percent")) {
            config.bus_percent = @min(100, try std.fmt.parseUnsigned(u8, value, 10));
        } else if (std.mem.eql(u8, flag, "--multi-error-percent")) {
            config.multi_error_percent = @min(100, try std.fmt.parseUnsigned(u8, value, 10));
        } else if (std.mem.eql(u8, flag, "--stderr-runs")) {
            config.stderr_runs = @max(1, try std.fmt.parseUnsigned(u32, value, 10));
        } else if (std.mem.eql(u8, flag, "--codegen")) {
            config.codegen = std.mem.eql(u8, value, "yes");
        } else if (std.mem.eql(u8, flag, "--jobs")) {
            config.jobs = try std.fmt.parseUnsigned(usize, value, 10);
        } else if (std.mem.eql(u8, flag, "--node")) {
            config.node = value;
        } else if (std.mem.eql(u8, flag, "--satisfiable-percent")) {
            config.satisfiable_percent = @min(100, try std.fmt.parseUnsigned(u8, value, 10));
        } else if (std.mem.eql(u8, flag, "--feature-percent")) {
            config.feature_percent = @min(100, try std.fmt.parseUnsigned(u8, value, 10));
        } else if (std.mem.eql(u8, flag, "--loop-percent")) {
            config.loop_percent = @min(100, try std.fmt.parseUnsigned(u8, value, 10));
        } else if (std.mem.eql(u8, flag, "--reduce-per-signature")) {
            config.reduce_per_signature = try std.fmt.parseUnsigned(u32, value, 10);
        } else usage();
    }
    if (config.reference.len == 0) {
        std.debug.print("differential: set --reference or CIRCOM to the pinned reference binary\n", .{});
        std.process.exit(2);
    }
    if (config.node == null) config.node = environ.get("NODE");
    if (!options.parser_tables and ((config.malformed_percent > 0 and !config.codegen) or config.program != null)) {
        std.debug.print("differential: okcircom was built without circom's parser tables (no reference build under {s}), so its parse errors are its own; build with -Dcircom_source=PATH, or pass --malformed-percent 0 without --program\n", .{options.circom_source});
        std.process.exit(2);
    }
    return config;
}

const SideJson = struct {
    classification: Class,
    exit_code: ?i32,
    signal: ?u32,
    code: []const u8,
    stderr_head: []const u8,
    r1cs_sha256: ?[]const u8,
    sym_sha256: ?[]const u8,
};

fn side(arena: std.mem.Allocator, outcome: Outcome) !SideJson {
    var clean: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    // Drops ANSI colour sequences and keeps the first lines.
    while (index < outcome.stderr.len and clean.items.len < 600) : (index += 1) {
        const byte = outcome.stderr[index];
        if (byte == 0x1b) {
            while (index < outcome.stderr.len and outcome.stderr[index] != 'm') index += 1;
            continue;
        }
        try clean.append(arena, byte);
    }
    const accepted = outcome.class == .accepted;
    return .{
        .classification = outcome.class,
        .exit_code = outcome.exit_code,
        .signal = outcome.signal,
        .code = outcome.code,
        .stderr_head = clean.items,
        .r1cs_sha256 = if (accepted) try hexDigest(arena, outcome.r1cs) else null,
        .sym_sha256 = if (accepted) try hexDigest(arena, outcome.sym) else null,
    };
}

/// `node`'s real path, searched on `path` when it has no slash. Exits when there is none.
fn findNode(io: Io, arena: std.mem.Allocator, node: ?[]const u8, path: []const u8) ![]const u8 {
    const name = node orelse "node";
    if (std.mem.indexOfScalar(u8, name, '/') != null) return Dir.cwd().realPathFileAlloc(io, name, arena);
    var entries = std.mem.tokenizeScalar(u8, path, ':');
    while (entries.next()) |entry| {
        const candidate = try std.fs.path.join(arena, &.{ entry, name });
        if (Dir.cwd().access(io, candidate, .{ .execute = true })) |_| return Dir.cwd().realPathFileAlloc(io, candidate, arena) else |_| {}
    }
    std.debug.print("differential: --codegen yes runs circom's generate_witness.js under node; none on PATH, set --node or NODE\n", .{});
    std.process.exit(2);
}

pub fn hexDigest(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(sum, .lower));
}

const Reproducer = struct {
    seed: u64,
    mode: Mode,
    invalid_percent: u8,
    mutation: audit.generate.Mutation,
    bus_percent: u8,
    bus_mutation: audit.generate.BusMutation,
    multi_error_percent: u8,
    /// How many extra failing definitions the program declares.
    extra_errors: u8,
    /// The first token edit of a malformed program, null for the generated one.
    malformed: ?audit.malform.Edit,
    kind: Kind,
    signature: []const u8,
    reduction: struct { tests: u32, lines_before: usize, lines_after: usize },
    reference: SideJson,
    okcircom: SideJson,
    source: []const u8,
    original_source: []const u8,
};

const Group = struct { signature: []const u8, seeds: std.ArrayList(u64) = .empty, reduced: u32 = 0 };

const Totals = struct { programs: u32 = 0, malformed: u32 = 0, multi_error: u32 = 0, compared: u32 = 0, agree_accepted: u32 = 0, agree_rejected: u32 = 0, reference_failures: u32 = 0, reference_panics: u32 = 0, mismatches: u32 = 0 };

/// One program at one mode: compares, counts, and reduces and records a new mismatch.
fn check(runner: *Runner, out: Dir, arena: std.mem.Allocator, groups: *std.ArrayList(Group), totals: *Totals, seed: u64, program: audit.generate.Program, malformed: ?audit.malform.Edit, source: []const u8, mode: Mode) !void {
    const gpa = runner.gpa;
    const io = runner.io;
    const config = runner.config;
    var case_arena: std.heap.ArenaAllocator = .init(gpa);
    defer case_arena.deinit();
    const scratch = case_arena.allocator();
    const result = try runner.pair(scratch, source, mode);
    totals.compared += 1;
    const found = (try compare(runner, scratch, source, result, mode)) orelse {
        const panicked = if (result.theirs.class == .crash) codegen.panicLocation(result.theirs.stderr) else null;
        if (panicked) |location| {
            totals.reference_panics += 1;
            std.debug.print("seed {d} {t}: reference panicked at {s}, okcircom {s}{s}\n", .{ seed, mode, location, if (result.ours.class == .accepted) "compiled" else "refused", if (malformed != null) " (malformed)" else "" });
        } else if (result.theirs.class == .crash or result.theirs.class == .timeout) {
            totals.reference_failures += 1;
            std.debug.print("seed {d} {t}: reference {t}{s}\n", .{ seed, mode, result.theirs.class, if (malformed != null) " (malformed)" else "" });
        } else if (result.theirs.class == .accepted) {
            totals.agree_accepted += 1;
        } else {
            totals.agree_rejected += 1;
        }
        return;
    };
    const mismatch: Mismatch = .{ .kind = found.kind, .signature = if (malformed != null) try std.fmt.allocPrint(scratch, "malformed {s}", .{found.signature}) else found.signature };
    totals.mismatches += 1;
    const group = for (groups.items) |*group| {
        if (std.mem.eql(u8, group.signature, mismatch.signature)) break group;
    } else blk: {
        try groups.append(arena, .{ .signature = try arena.dupe(u8, mismatch.signature) });
        break :blk &groups.items[groups.items.len - 1];
    };
    try group.seeds.append(arena, seed);
    std.debug.print("seed {d} {s}: {s}\n", .{ seed, if (malformed != null) "malformed" else @tagName(mode), mismatch.signature });
    if (group.reduced >= config.reduce_per_signature) return;
    group.reduced += 1;

    const reduction: Reduction = .{ .runner = runner, .mode = mode, .signature = found.signature };
    var stats: audit.reduce.Stats = .{};
    const reduced = try audit.reduce.reduce(gpa, source, &reduction, Reduction.still, .{ .max_tests = config.reduce_budget }, &stats);
    defer gpa.free(reduced);
    const final = try runner.pair(scratch, reduced, mode);
    const record: Reproducer = .{
        .seed = seed,
        .mode = mode,
        .invalid_percent = config.invalid_percent,
        .mutation = program.mutation,
        .bus_percent = config.bus_percent,
        .bus_mutation = program.bus_mutation,
        .multi_error_percent = config.multi_error_percent,
        .extra_errors = program.extra_count,
        .malformed = malformed,
        .kind = mismatch.kind,
        .signature = mismatch.signature,
        .reduction = .{ .tests = stats.tests, .lines_before = stats.lines_before, .lines_after = stats.lines_after },
        .reference = try side(scratch, final.theirs),
        .okcircom = try side(scratch, final.ours),
        .source = reduced,
        .original_source = source,
    };
    const name = if (malformed != null) try std.fmt.allocPrint(scratch, "reproducers/{d}-malformed", .{seed}) else try std.fmt.allocPrint(scratch, "reproducers/{d}-{t}", .{ seed, mode });
    const json = try std.json.Stringify.valueAlloc(scratch, record, .{ .whitespace = .indent_2 });
    try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(scratch, "{s}.json", .{name}), .data = json });
    try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(scratch, "{s}.circom", .{name}), .data = reduced });
    std.debug.print("  reduced {d} -> {d} lines in {d} tests: {s}.circom\n", .{ stats.lines_before, stats.lines_after, stats.tests, name });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var config = try parse(args, init.environ_map);
    const cwd = Dir.cwd();
    // Both tools run inside the scratch directory, so their paths must not be relative.
    config.okcircom = try cwd.realPathFileAlloc(io, config.okcircom, arena);
    config.reference = try cwd.realPathFileAlloc(io, config.reference, arena);
    // As the capture runner does, refuse a reference that is not the pinned oracle.
    const oracle = try std.json.parseFromSliceLeaky(std.json.Value, arena, reference.oracle_json, .{});
    const pinned = oracle.object.get("binary_sha256").?.string;
    const actual = try hexDigest(arena, try cwd.readFileAlloc(io, config.reference, arena, .limited(1 << 30)));
    if (!std.mem.eql(u8, pinned, actual)) {
        std.debug.print("differential: {s} has SHA-256 {s}, not the pinned oracle's {s}\n", .{ config.reference, actual, pinned });
        std.process.exit(2);
    }

    try cwd.createDirPath(io, config.out);
    var out = try cwd.openDir(io, config.out, .{});
    defer out.close(io);
    try out.createDirPath(io, "work");
    try out.createDirPath(io, "reproducers");
    const work = try out.openDir(io, "work", .{});
    var runner: Runner = .{ .gpa = gpa, .io = io, .config = config, .work = work, .root = try work.realPathFileAlloc(io, ".", arena) };
    defer runner.work.close(io);

    const prefix = if (config.prepend) |path| try cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) else "";
    const fixed = if (config.program) |path| try cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) else null;
    if (config.codegen) {
        const node = try findNode(io, arena, config.node, init.environ_map.get("PATH") orelse "");
        return codegen.main(gpa, io, arena, config, node, out, prefix, fixed);
    }
    var groups: std.ArrayList(Group) = .empty;
    var totals: Totals = .{};
    const start = Io.Timestamp.now(io, .awake);

    for (0..config.cases) |offset| {
        const seed = config.seed + offset;
        var program = try audit.generate.generate(gpa, seed, .{ .invalid_percent = config.invalid_percent, .max_statements = config.max_statements, .bus_percent = config.bus_percent, .multi_error_percent = config.multi_error_percent, .satisfiable_percent = config.satisfiable_percent orelse 0, .feature_percent = config.feature_percent orelse 0, .loop_percent = config.loop_percent });
        if (fixed) |source| {
            gpa.free(program.source);
            program.source = try gpa.dupe(u8, source);
        }
        if (prefix.len > 0) {
            const joined = try std.mem.concat(gpa, u8, &.{ prefix, program.source });
            gpa.free(program.source);
            program.source = joined;
        }
        defer gpa.free(program.source);
        totals.programs += 1;
        if (fixed == null and program.extra_count > 0) totals.multi_error += 1;
        if (config.dump) {
            try out.createDirPath(io, "programs");
            var name_buffer: [64]u8 = undefined;
            try out.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name_buffer, "programs/{d}.circom", .{seed}), .data = program.source });
        }
        for ([_]Mode{ .O0, .O1, .O2 }) |mode| try check(&runner, out, arena, &groups, &totals, seed, program, null, program.source, mode);
        // The malformed share draws from its own stream, so the generated programs stay what they were.
        var draw: std.Random.DefaultPrng = .init(seed ^ 0xbb67ae8584caa73b);
        if (fixed != null or draw.random().uintLessThan(u8, 100) >= config.malformed_percent) continue;
        const malformed = try audit.malform.malform(gpa, seed, program.source);
        defer gpa.free(malformed.source);
        totals.malformed += 1;
        if (config.dump) {
            var name_buffer: [64]u8 = undefined;
            try out.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name_buffer, "programs/{d}-malformed.circom", .{seed}), .data = malformed.source });
        }
        try check(&runner, out, arena, &groups, &totals, seed, program, malformed.edit, malformed.source, .O1);
    }

    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    const Signature = struct { signature: []const u8, seeds: []const u64 };
    const signatures = try arena.alloc(Signature, groups.items.len);
    for (groups.items, signatures) |group, *entry| entry.* = .{ .signature = group.signature, .seeds = group.seeds.items };
    const summary = .{
        .first_seed = config.seed,
        .cases = config.cases,
        .invalid_percent = config.invalid_percent,
        .malformed_percent = config.malformed_percent,
        .bus_percent = config.bus_percent,
        .multi_error_percent = config.multi_error_percent,
        .loop_percent = config.loop_percent,
        .max_statements = config.max_statements,
        .reference = config.reference,
        .timeout_ms = config.timeout_ms,
        .runs = runner.runs,
        .wall_ms = elapsed,
        .programs = totals.programs,
        .malformed = totals.malformed,
        .multi_error = totals.multi_error,
        .compared = totals.compared,
        .agree_accepted = totals.agree_accepted,
        .agree_rejected = totals.agree_rejected,
        .reference_failures = totals.reference_failures,
        .reference_panics = totals.reference_panics,
        .mismatches = totals.mismatches,
        .o2_row_order = runner.o2_row_order,
        .stderr_order = runner.stderr_order,
        .missing_fallback = runner.missing_fallback,
        .unassigned_fallback = runner.unassigned_fallback,
        .signatures = signatures,
    };
    const json = try std.json.Stringify.valueAlloc(arena, summary, .{ .whitespace = .indent_2 });
    try out.writeFile(io, .{ .sub_path = "summary.json", .data = json });
    std.debug.print("programs={d} malformed={d} multi_error={d} compared={d} agree_accepted={d} agree_rejected={d} reference_failures={d} reference_panics={d} mismatches={d} signatures={d} o2_row_order={d} stderr_order={d} (missing={d} unassigned={d}) runs={d} wall_ms={d}\n", .{
        totals.programs, totals.malformed, totals.multi_error, totals.compared, totals.agree_accepted, totals.agree_rejected, totals.reference_failures, totals.reference_panics, totals.mismatches, groups.items.len, runner.o2_row_order, runner.stderr_order, runner.missing_fallback, runner.unassigned_fallback, runner.runs, elapsed,
    });
}

test {
    _ = codegen;
}

test "where the reference panics, okcircom must compile past it or write the same stdout and outputs and refuse" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stderr = "\nthread 'main' ({thread}) panicked at program_structure/src/abstract_syntax_tree/ast.rs:437:13:\nreduces_to knowledge is been look at without being initialized\n";
    const location = codegen.panicLocation(stderr).?;
    const theirs: Outcome = .{ .class = .crash, .exit_code = 101, .stderr = stderr };
    var ours: Outcome = .{ .class = .rejected, .exit_code = 1, .stderr = "okcircom: error[semantic/unsupported_feature]: circom panics on a parallel operator over an expression at main.circom:44:26\n" };
    try std.testing.expectEqual(@as(?Mismatch, null), try panicMismatch(arena, ours, theirs, location));
    ours.stderr = codegen.refusal ++ "--c for a call, so okcircom refuses it\n";
    try std.testing.expectEqual(@as(?Mismatch, null), try panicMismatch(arena, ours, theirs, location));
    ours.files = &.{.{ .path = "out/main.r1cs", .bytes = "r" }};
    try std.testing.expectEqual(Kind.file_set, (try panicMismatch(arena, ours, theirs, location)).?.kind);
    ours.files = &.{};
    ours.stderr = "okcircom: error[semantic/T2021]: undeclared symbol\n";
    const found = (try panicMismatch(arena, ours, theirs, location)).?;
    try std.testing.expectEqual(Kind.stderr, found.kind);
    try std.testing.expectEqualStrings("stderr reference=panic[program_structure/src/abstract_syntax_tree/ast.rs:437:13] okcircom=rejected", found.signature);
    ours.class = .accepted;
    try std.testing.expectEqual(Kind.stderr, (try panicMismatch(arena, ours, theirs, location)).?.kind);
    ours.stderr = "";
    ours.files = &.{.{ .path = "out/main.r1cs", .bytes = "r" }};
    try std.testing.expectEqual(@as(?Mismatch, null), try panicMismatch(arena, ours, theirs, location));
    ours.class = .crash;
    try std.testing.expectEqual(Kind.okcircom_crash, (try panicMismatch(arena, ours, theirs, location)).?.kind);
}
