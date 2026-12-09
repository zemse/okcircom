//! B39 witness gate, `zig build wasm-witness`: compiles every case of the witness corpora
//! (`tests/corpus/real/circomlib/witness`, `tests/witness/io/golden`, `tests/witness/io/o2`,
//! `tests/features/arrays/witness`, `tests/features/functions/witness`, `tests/features/functions/moved`, `tests/witness/io/no_init`) with
//! okcircom as `tools/witness_reference/capture.sh` compiles them with the reference (`--wasm --r1cs --sym`,
//! the case's mode and flags, bn128), checks the `main.wasm` digest against the captured one, then runs the
//! generated `generate_witness.js` under node and compares the exit status, the error line and the
//! `.wtns` digest with `outcome.json`. A case okcircom rejects naming a bucket is a gap and must write no
//! wasm; anything else that differs is a failure. `--prime NAME` compiles the cases of `tests/witness/io/golden`
//! at that prime and compares with its record, `tests/witness/io/primes/NAME.json`; `--shard K/N` runs the
//! cases whose position is K modulo N. A missing clone fails the first circomlib case, naming the path.
//!
//!   wasm-witness OKCIRCOM REPO_ROOT CIRCOMLIB NODE WORK_DIR [FILTER] [--prime NAME] [--shard K/N]
const std = @import("std");

const Dir = std.Io.Dir;

const Outcome = struct { case_id: []const u8, mode: []const u8, flags: ?[]const u8 = null, exit_code: u8, @"error": ?[]const u8, wasm_sha256: []const u8, wtns_sha256: ?[]const u8 };
const Record = struct { prime: []const u8, cases: []const Outcome };
const Manifest = struct { sources: []const struct { file: struct { path: []const u8 } } };

/// The fewest cases whose witness matches; a change that loses one fails the gate.
const minimum_exact = 861;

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

const corpora = [_][]const u8{ "tests/corpus/real/circomlib/witness", "tests/witness/io/golden", o2_corpus, "tests/features/arrays/witness", "tests/features/functions/witness", "tests/features/functions/moved", "tests/witness/io/no_init" };

/// Holds the O2 outcomes of `tests/witness/io/golden` cases: `<golden>.<variant>` takes its sources and input
/// from `tests/witness/io/golden/<golden>`.
const o2_corpus = "tests/witness/io/o2";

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

fn firstError(stderr: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOf(u8, line, "Error: ") orelse continue;
        const name = line[0..colon];
        const letters = for (name) |c| {
            if (!std.ascii.isAlphabetic(c)) break false;
        } else true;
        if (letters) return line;
    }
    return null;
}

fn usage() noreturn {
    std.log.err("usage: wasm-witness OKCIRCOM REPO_ROOT CIRCOMLIB NODE WORK_DIR [FILTER] [--prime NAME] [--shard K/N]", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 6) usage();
    const cwd = Dir.cwd();
    const exe = try cwd.realPathFileAlloc(io, args[1], arena);
    var repo = try cwd.openDir(io, args[2], .{});
    defer repo.close(io);
    var library: ?Dir = cwd.openDir(io, args[3], .{}) catch null;
    defer if (library) |*l| l.close(io);
    const node = args[4];
    try cwd.createDirPath(io, args[5]);
    var work = try cwd.openDir(io, args[5], .{});
    defer work.close(io);
    var filter: ?[]const u8 = null;
    var prime: []const u8 = "bn128";
    var shard: usize = 0;
    var shards: usize = 1;
    var rest: usize = 6;
    while (rest < args.len) : (rest += 1) {
        if (std.mem.eql(u8, args[rest], "--prime") and rest + 1 < args.len) {
            rest += 1;
            prime = args[rest];
        } else if (std.mem.eql(u8, args[rest], "--shard") and rest + 1 < args.len) {
            rest += 1;
            const slash = std.mem.indexOfScalar(u8, args[rest], '/') orelse usage();
            shard = std.fmt.parseUnsigned(usize, args[rest][0..slash], 10) catch usage();
            shards = std.fmt.parseUnsigned(usize, args[rest][slash + 1 ..], 10) catch usage();
            if (shards == 0 or shard >= shards) usage();
        } else if (filter == null) filter = args[rest] else usage();
    }
    const bn128 = std.mem.eql(u8, prime, "bn128");
    var record: ?Record = null;
    if (!bn128) {
        const path = try std.fmt.allocPrint(arena, "tests/witness/io/primes/{s}.json", .{prime});
        record = try std.json.parseFromSliceLeaky(Record, arena, try repo.readFileAlloc(io, path, arena, .limited(1 << 26)), .{ .ignore_unknown_fields = true });
    }
    var position: usize = 0;

    var totals = struct { cases: u32 = 0, wasm_exact: u32 = 0, exact: u32 = 0, gaps: u32 = 0, failures: u32 = 0 }{};
    // Only `tests/witness/io/golden` has records at the other primes.
    const listed: []const []const u8 = if (bn128) &corpora else corpora[1..2];
    for (listed) |corpus| {
        var names: std.ArrayList([]const u8) = .empty;
        var listing = try repo.openDir(io, corpus, .{ .iterate = true });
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
            if (std.mem.startsWith(u8, corpus, "tests/corpus/real/") and library == null) {
                std.debug.print("wasm-witness: no circomlib clone at {s} for {s}; pass -Dcircomlib=PATH\n", .{ args[3], name });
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
            work.deleteTree(io, "stage") catch {};
            try work.createDirPath(io, "stage");
            var dir = try work.openDir(io, "stage", .{});
            defer dir.close(io);
            try stage(scratch, io, repo, library, corpus, name, dir);
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(scratch, &.{ exe, "sources/main.circom", "--wasm", "--r1cs", "--sym", try std.fmt.allocPrint(scratch, "--{s}", .{outcome.mode}) });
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
            const wasm = dir.readFileAlloc(io, "build/main_js/main.wasm", scratch, .limited(1 << 30)) catch null;
            if (!compiled) {
                if (std.mem.indexOf(u8, compile.stderr, "not implemented yet (owner B") != null and wasm == null) {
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
            const bytes = wasm orelse {
                totals.failures += 1;
                std.debug.print("FAIL {s}: no main.wasm\n", .{name});
                continue;
            };
            if (!std.mem.eql(u8, &hexDigest(bytes), outcome.wasm_sha256)) {
                totals.failures += 1;
                std.debug.print("FAIL {s}: main.wasm differs from the reference's\n", .{name});
                continue;
            }
            totals.wasm_exact += 1;
            const run = try std.process.run(scratch, io, .{
                .argv = &.{ node, "build/main_js/generate_witness.js", "build/main_js/main.wasm", "input.json", "witness.wtns" },
                .cwd = .{ .dir = dir },
                .stdout_limit = .limited(1 << 26),
                .stderr_limit = .limited(1 << 26),
            });
            const status: u8 = switch (run.term) {
                .exited => |code| code,
                else => 255,
            };
            const wtns = dir.readFileAlloc(io, "witness.wtns", scratch, .limited(1 << 30)) catch null;
            const why: ?[]const u8 = blk: {
                if (status != outcome.exit_code) break :blk try std.fmt.allocPrint(scratch, "node exit {d}, the reference's {d}\n{s}", .{ status, outcome.exit_code, run.stderr });
                if (outcome.wtns_sha256) |expected| {
                    const got = wtns orelse break :blk "no witness.wtns";
                    if (!std.mem.eql(u8, &hexDigest(got), expected)) break :blk "witness.wtns differs";
                } else {
                    if (wtns != null) break :blk "a rejected run wrote witness.wtns";
                    const expected = outcome.@"error" orelse "";
                    const got = firstError(run.stderr) orelse "";
                    if (!std.mem.eql(u8, got, expected)) break :blk try std.fmt.allocPrint(scratch, "error {s}, the reference's {s}", .{ got, expected });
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
    std.debug.print("wasm-witness {s}: cases={d} wasm_exact={d} witness_exact={d} gaps={d} failures={d}\n", .{ prime, totals.cases, totals.wasm_exact, totals.exact, totals.gaps, totals.failures });
    if (totals.failures != 0) std.process.exit(1);
    const floor: u32 = if (bn128) minimum_exact else for (minimum_exact_at) |entry| {
        if (std.mem.eql(u8, entry[0], prime)) break entry[1];
    } else 0;
    if (filter == null and shards == 1 and totals.exact < floor) {
        std.debug.print("wasm-witness: witness_exact={d} is below the floor {d}\n", .{ totals.exact, floor });
        std.process.exit(1);
    }
}
