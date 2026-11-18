//! `--json-bin` round-trip gate: runs okcircom on every accepted case of the `--json` goldens with `--json-bin`
//! (and `--r1cs`, for the sizes) added, and requires the reader's text for `<stem>_constraints.bin` to equal the
//! `<stem>_constraints.json` the same run wrote, byte for byte, and the `.bin` line to follow Circom's lines.
//!
//!   zig build constraints-bin-gate -Doptimize=ReleaseSafe [-- --circomlib PATH] [--only TEXT] [--out DIR] [--sizes FILE] [--jobs N]
//!
//! The sets are the json, o2, no_init and o2 variants goldens at every prime, and circomlib's `json.json`
//! (O0 and O1) and `o2.json`, staged from the clone. `--sizes FILE` writes `set case json bin r1cs` lines.
const std = @import("std");
const reference = @import("reference");
const reader = @import("output").constraints_bin.reader;

const Io = std.Io;
const Dir = Io.Dir;

const File = struct { path: []const u8, bytes: []const u8 };
const Output = struct { path: []const u8 };
const Case = struct { id: []const u8, dir: []const u8 = "", files: []const File = &.{}, directories: []const []const u8 = &.{}, args: []const []const u8, exit: u8, outputs: []const Output };
const Goldens = struct { cases: []const Case };
const Manifest = struct { sources: []const struct { file: struct { path: []const u8 } } };

const primes = [_][]const u8{ "bls12377", "bls12381", "goldilocks", "grumpkin", "pallas", "secq256r1", "vesta" };

const Config = struct {
    okcircom: []const u8,
    root: []const u8,
    circomlib: []const u8,
    only: []const u8 = "",
    out: []const u8 = "zig-out/constraints-bin",
    sizes: ?[]const u8 = null,
    jobs: usize = 0,
    timeout_ms: u64 = 300_000,
};

fn usage() noreturn {
    std.debug.print("usage: constraints-bin-gate OKCIRCOM ROOT CIRCOMLIB [--circomlib PATH] [--only TEXT] [--out DIR] [--sizes FILE] [--jobs N]\n", .{});
    std.process.exit(2);
}

const Job = struct { set: []const u8, case: Case };
const Outcome = struct { passed: bool = false, skipped: bool = false, note: []const u8 = "", json: u64 = 0, bin: u64 = 0, r1cs: u64 = 0 };

const Shared = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: Config,
    root: Dir,
    work: Dir,
    jobs: []const Job,
    outcomes: []Outcome,
    next: std.atomic.Value(usize) = .init(0),
};

fn worker(shared: *Shared) void {
    while (true) {
        const index = shared.next.fetchAdd(1, .monotonic);
        if (index >= shared.jobs.len) return;
        var arena_state: std.heap.ArenaAllocator = .init(shared.gpa);
        defer arena_state.deinit();
        shared.outcomes[index] = runCase(arena_state.allocator(), shared, index) catch |err| .{ .note = @errorName(err) };
        // Notes outlive the case arena.
        shared.outcomes[index].note = shared.gpa.dupe(u8, shared.outcomes[index].note) catch "";
    }
}

fn runCase(arena: std.mem.Allocator, shared: *Shared, index: usize) !Outcome {
    const io = shared.io;
    const job = shared.jobs[index];
    const case = job.case;
    const json_path = for (case.outputs) |output| {
        if (std.mem.endsWith(u8, output.path, "_constraints.json")) break output.path;
    } else return .{ .skipped = true };
    if (case.exit != 0) return .{ .skipped = true };
    const name = try std.fmt.allocPrint(arena, "{d}", .{index});
    shared.work.deleteTree(io, name) catch {};
    try shared.work.createDirPath(io, name);
    var stage = try shared.work.openDir(io, name, .{});
    defer stage.close(io);
    try stageCase(arena, io, shared.root, stage, shared.config.circomlib, case);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, shared.config.okcircom);
    try argv.appendSlice(arena, case.args);
    try argv.append(arena, "--json-bin");
    const has_r1cs = for (case.args) |arg| {
        if (std.mem.eql(u8, arg, "--r1cs")) break true;
    } else false;
    if (!has_r1cs) try argv.append(arena, "--r1cs");
    const waited = waited: {
        const stdout = try stage.createFile(io, "bin-stdout", .{});
        defer stdout.close(io);
        var child = try std.process.spawn(io, .{ .argv = argv.items, .cwd = .{ .dir = stage }, .stdin = .ignore, .stdout = .{ .file = stdout }, .stderr = .ignore, .pgid = 0 });
        break :waited try reference.waitBounded(io, &child, .{ .timeout_ms = shared.config.timeout_ms });
    };
    if (waited.timed_out) return .{ .note = "timeout" };
    if (!std.meta.eql(waited.term, std.process.Child.Term{ .exited = 0 })) return .{ .note = "exit code" };
    const stem = json_path[0 .. json_path.len - "_constraints.json".len];
    const json = stage.readFileAlloc(io, json_path, arena, .unlimited) catch return .{ .note = "no json" };
    const bin = stage.readFileAlloc(io, try std.mem.concat(arena, u8, &.{ stem, "_constraints.bin" }), arena, .unlimited) catch return .{ .note = "no bin" };
    const r1cs = stage.readFileAlloc(io, try std.mem.concat(arena, u8, &.{ stem, ".r1cs" }), arena, .unlimited) catch return .{ .note = "no r1cs" };
    const stdout = try stage.readFileAlloc(io, "bin-stdout", arena, .limited(1 << 24));
    var outcome: Outcome = .{ .json = json.len, .bin = bin.len, .r1cs = r1cs.len };
    // The `.bin` line comes last before `Everything went okay`, after Circom's lines.
    const tail = "_constraints.bin\n\x1b[32mEverything went okay\x1b[0m\n";
    if (!std.mem.endsWith(u8, stdout, tail)) {
        outcome.note = "console";
        return outcome;
    }
    var text: Io.Writer.Allocating = .init(arena);
    reader.writeJson(arena, bin, &text.writer) catch |err| {
        outcome.note = @errorName(err);
        return outcome;
    };
    if (std.mem.indexOfDiff(u8, text.written(), json)) |offset| {
        outcome.note = try std.fmt.allocPrint(arena, "decoded text differs at byte {d}", .{offset});
        return outcome;
    }
    shared.work.deleteTree(io, name) catch {};
    outcome.passed = true;
    return outcome;
}

/// Stages a case as the json integration test does; a source under `circomlib/` comes from the clone.
fn stageCase(arena: std.mem.Allocator, io: Io, root: Dir, stage: Dir, circomlib: []const u8, case: Case) !void {
    var files: std.ArrayList(File) = .empty;
    if (case.dir.len > 0) {
        var source = try root.openDir(io, case.dir, .{});
        defer source.close(io);
        const plan = try std.json.parseFromSliceLeaky(Manifest, arena, try source.readFileAlloc(io, "manifest.json", arena, .limited(1 << 22)), .{ .ignore_unknown_fields = true });
        for (plan.sources) |entry| {
            const path = entry.file.path;
            const bytes = if (std.mem.startsWith(u8, path, "circomlib/"))
                try Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ circomlib, path["circomlib/".len..] }), arena, .limited(1 << 24))
            else
                try source.readFileAlloc(io, path, arena, .limited(1 << 24));
            try files.append(arena, .{ .path = path, .bytes = bytes });
        }
    } else try files.appendSlice(arena, case.files);
    for (files.items) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try stage.createDirPath(io, parent);
        try stage.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
    }
    for (case.directories) |path| try stage.createDirPath(io, path);
    for (case.args, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "-o") and index + 1 < case.args.len) try stage.createDirPath(io, case.args[index + 1]);
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) usage();
    var config: Config = .{ .okcircom = args[1], .root = args[2], .circomlib = init.environ_map.get("CIRCOMLIB") orelse args[3] };
    var index: usize = 4;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) usage();
        const flag = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--circomlib")) {
            config.circomlib = value;
        } else if (std.mem.eql(u8, flag, "--only")) {
            config.only = value;
        } else if (std.mem.eql(u8, flag, "--out")) {
            config.out = value;
        } else if (std.mem.eql(u8, flag, "--sizes")) {
            config.sizes = value;
        } else if (std.mem.eql(u8, flag, "--jobs")) {
            config.jobs = try std.fmt.parseUnsigned(usize, value, 10);
        } else usage();
    }
    const cwd = Dir.cwd();
    config.okcircom = try cwd.realPathFileAlloc(io, config.okcircom, arena);
    config.circomlib = try cwd.realPathFileAlloc(io, config.circomlib, arena);
    // Golden paths and case directories are relative to the repository root.
    var root = try cwd.openDir(io, config.root, .{});
    defer root.close(io);

    var sets: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
    for ([_][]const u8{ "json", "o2", "json/no_init", "o2/variants" }) |set| {
        try sets.append(arena, .{ set, try std.fmt.allocPrint(arena, "tests/corpus/{s}/goldens.json", .{set}) });
    }
    for ([_][]const u8{ "json", "o2", "o2/variants" }) |set| for (primes) |prime| {
        try sets.append(arena, .{ try std.fmt.allocPrint(arena, "{s} {s}", .{ set, prime }), try std.fmt.allocPrint(arena, "tests/corpus/{s}/primes/{s}.json", .{ set, prime }) });
    };
    try sets.append(arena, .{ "circomlib", "tests/corpus/real/json.json" });
    try sets.append(arena, .{ "circomlib o2", "tests/corpus/real/o2.json" });

    var jobs: std.ArrayList(Job) = .empty;
    for (sets.items) |entry| {
        const goldens = try std.json.parseFromSliceLeaky(Goldens, arena, try root.readFileAlloc(io, entry[1], arena, .limited(1 << 28)), .{ .ignore_unknown_fields = true });
        for (goldens.cases) |case| {
            if (std.mem.indexOf(u8, case.id, config.only) == null) continue;
            try jobs.append(arena, .{ .set = entry[0], .case = case });
        }
    }

    try cwd.createDirPath(io, config.out);
    var out = try cwd.openDir(io, config.out, .{});
    defer out.close(io);
    try out.createDirPath(io, "work");
    var work = try out.openDir(io, "work", .{});
    defer work.close(io);
    const outcomes = try arena.alloc(Outcome, jobs.items.len);
    @memset(outcomes, .{});
    var shared: Shared = .{ .gpa = gpa, .io = io, .config = config, .root = root, .work = work, .jobs = jobs.items, .outcomes = outcomes };
    const count = if (config.jobs > 0) config.jobs else @min(8, @max(1, (std.Thread.getCpuCount() catch 2) - 1));
    const threads = try arena.alloc(std.Thread, count);
    for (threads) |*thread| thread.* = try std.Thread.spawn(.{}, worker, .{&shared});
    for (threads) |thread| thread.join();

    var sizes: Io.Writer.Allocating = .init(arena);
    var totals = struct { cases: u32 = 0, passed: u32 = 0, skipped: u32 = 0, failures: u32 = 0, json: u64 = 0, bin: u64 = 0, r1cs: u64 = 0 }{};
    for (jobs.items, outcomes, 0..) |job, outcome, position| {
        if (outcome.skipped) {
            totals.skipped += 1;
            continue;
        }
        totals.cases += 1;
        if (outcome.passed) {
            totals.passed += 1;
            totals.json += outcome.json;
            totals.bin += outcome.bin;
            totals.r1cs += outcome.r1cs;
            try sizes.writer.print("{s}\t{s}\t{d}\t{d}\t{d}\n", .{ job.set, job.case.id, outcome.json, outcome.bin, outcome.r1cs });
        } else {
            totals.failures += 1;
            std.debug.print("{s} {s} FAIL: {s} ({s}/work/{d})\n", .{ job.set, job.case.id, outcome.note, config.out, position });
        }
    }
    if (config.sizes) |path| try cwd.writeFile(io, .{ .sub_path = path, .data = sizes.written() });
    std.debug.print("constraints-bin: cases={d} round_trip={d} failures={d} skipped={d} json_bytes={d} bin_bytes={d} r1cs_bytes={d}\n", .{ totals.cases, totals.passed, totals.failures, totals.skipped, totals.json, totals.bin, totals.r1cs });
    if (totals.failures > 0 or totals.cases == 0) std.process.exit(1);
}
