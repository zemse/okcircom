//! B26a circomlib witness gate: runs okcircom's witness interpreter on every committed circomlib witness golden
//! (`circomlib/witness/<fixture>.<set>`) and compares the outcome with the reference capture. No node.
//!
//!   zig build circomlib-witness -Doptimize=ReleaseSafe [-- --circomlib PATH] [--only TEXT]
//!
//! The build passes this directory and the clone `-Dcircomlib` names (default the main checkout's
//! `tools/local/circomlib`); `--circomlib` or CIRCOMLIB replaces the clone path. Each fixture is staged in memory
//! as the B24 gate stages it (wrapper, then the circomlib files its plan names, checked against their digests),
//! compiled and elaborated once, then every input set runs through `witness_io.generate`. An accepted golden
//! matches when the `.wtns` bytes equal `witness.wtns`, or, where only the digest is committed (witnesses above 64
//! KiB), when the SHA-256 and length equal `outcome.json`'s. A rejected golden matches on the same input error
//! line, or on `Assert Failed` for a run-time check.
//! `divergences` pins every known mismatch with its exact problem; one that changes or disappears fails.
//! An unfiltered run fails below `minimum_identical` identical witnesses.
//! B38: a `<fixture>.o2-<set>` golden runs under `--O2`; its fixture compiles again at O2 and its `.r1cs` must be
//! `o2.json`'s for `circomlib/<fixture>_o2`. `<fixture>.o2r1-<set>`, `.o2r2-<set>` and `.o2old-<set>` run the same
//! under `--O2round 1`, `--O2round 2` and the old heuristics (`flags` in case.json), against `_o2r1`, `_o2r2` and
//! `_o2old`; under `--O2round 2` the rows may come in another order (`rows_sha256`).
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const manifest = @import("manifest");
const json_log = @import("reference").json_log;
const witness_io = @import("witness_io");

const Io = std.Io;
const Dir = Io.Dir;

const Config = struct {
    corpus: []const u8,
    circomlib: []const u8,
    only: []const u8 = "",
};

/// The fewest goldens whose witness is identical to the reference's in an unfiltered run; a change that loses
/// one fails the gate.
const minimum_identical = 506;

/// Goldens whose okcircom outcome is known to differ from the reference's, with the exact problem and a
/// diagnosis. Fixing one makes the gate fail until its entry is removed.
const divergences = [_]Divergence{};

const Divergence = struct { case: []const u8, problem: []const u8, diagnosis: []const u8 };

fn usage() noreturn {
    std.debug.print("usage: circomlib-witness CORPUS CIRCOMLIB [--circomlib PATH] [--only TEXT]\n", .{});
    std.process.exit(2);
}

fn parse(args: []const []const u8, environ: *std.process.Environ.Map) Config {
    if (args.len < 3) usage();
    var config: Config = .{ .corpus = args[1], .circomlib = environ.get("CIRCOMLIB") orelse args[2] };
    var index: usize = 3;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) usage();
        const flag = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--circomlib")) {
            config.circomlib = value;
        } else if (std.mem.eql(u8, flag, "--only")) {
            config.only = value;
        } else usage();
    }
    return config;
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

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

const Kind = enum { identical, input_rejection, runtime_rejection, divergent };
const Verdict = union(enum) { matched: Kind, problem: []const u8 };

/// The fixture's circuit, compiled and elaborated once for all its input sets.
const Fixture = struct {
    compiled: api.Owned(circom.Compiled),
    elaborated: api.Owned(api.Elaborated),

    fn deinit(self: *Fixture) void {
        self.compiled.deinit();
        self.elaborated.deinit();
    }
};

const R1csOutput = struct { path: []const u8, sha256: []const u8, rows_sha256: ?[]const u8 = null };
const O2Goldens = struct { cases: []const struct { id: []const u8, outputs: []const R1csOutput } };

/// The `.r1cs` record `o2.json` holds for `id`.
fn o2R1cs(goldens: O2Goldens, id: []const u8) ?R1csOutput {
    for (goldens.cases) |case| {
        if (!std.mem.eql(u8, case.id, id)) continue;
        for (case.outputs) |output| if (std.mem.endsWith(u8, output.path, ".r1cs")) return output;
    }
    return null;
}

/// An O2 input set's simplification: its directory infix, as `o2.json`'s label, and its case.json `flags`.
const Variant = struct { name: []const u8, flags: ?[]const u8 = null, rounds: usize = std.math.maxInt(usize), old_heuristics: bool = false };
const variants = [_]Variant{
    .{ .name = "o2" },
    .{ .name = "o2old", .flags = "--use_old_simplification_heuristics", .old_heuristics = true },
    .{ .name = "o2r1", .flags = "--O2round 1", .rounds = 1 },
    .{ .name = "o2r2", .flags = "--O2round 2", .rounds = 2 },
};

/// The variant of golden directory `name` of `fixture`, or null for an O0 or O1 set.
fn variantOf(name: []const u8, fixture: []const u8) ?*const Variant {
    for (&variants) |*variant| {
        const rest = name[fixture.len..];
        if (rest.len > variant.name.len + 1 and rest[0] == '.' and std.mem.startsWith(u8, rest[1..], variant.name) and rest[1 + variant.name.len] == '-') return variant;
    }
    return null;
}

fn load(gpa: std.mem.Allocator, scratch: std.mem.Allocator, io: Io, corpus: Dir, library: Dir, fixture: []const u8, o2: ?O2Goldens, variant: ?*const Variant) !Fixture {
    const plan = (try manifest.parse(scratch, try corpus.readFileAlloc(io, try std.fmt.allocPrint(scratch, "circomlib/fixtures/{s}/manifest.json", .{fixture}), scratch, .limited(1 << 22)))).value;
    // Sources in plan order: the wrapper is main, and include paths resolve against the staged tree's paths.
    const sources = try scratch.alloc(api.Source, plan.sources.len);
    for (plan.sources, sources, 0..) |planned, *source, index| {
        const bytes = if (index == 0)
            try corpus.readFileAlloc(io, try std.fmt.allocPrint(scratch, "circomlib/fixtures/{s}/{s}", .{ fixture, planned.file.path }), scratch, .limited(1 << 20))
        else
            try library.readFileAlloc(io, planned.file.path["circomlib/".len..], scratch, .limited(1 << 24));
        if (bytes.len != planned.file.byte_length or !std.mem.eql(u8, &hexDigest(bytes), planned.file.sha256)) return error.InvalidManifest;
        source.* = .{ .id = try api.SourceId.fromIndex(index), .path = planned.file.path, .bytes = bytes };
    }
    var compiled = if (variant) |simplification|
        try circom.compileSources(gpa, sources, .{ .optimization = .O2, .rounds = simplification.rounds, .old_heuristics = simplification.old_heuristics }, null, null)
    else
        try circom.compileSources(gpa, sources, .{ .optimization = if (plan.mode == .O0) .O0 else .O1 }, null, null);
    errdefer compiled.deinit();
    if (variant) |simplification| {
        const expected = o2R1cs(o2.?, try std.fmt.allocPrint(scratch, "circomlib/{s}_{s}", .{ fixture, simplification.name })) orelse return error.InvalidManifest;
        if (!std.mem.eql(u8, &hexDigest(compiled.value.r1cs), expected.sha256)) {
            // A bounded `--O2round N > 1` leaves its last linear rows in the reference's thread order.
            if (simplification.rounds < 2 or simplification.rounds == std.math.maxInt(usize)) return error.R1csDiffers;
            const rows = (try json_log.rowsDigest(scratch, "main.r1cs", compiled.value.r1cs)) orelse return error.R1csDiffers;
            if (!std.mem.eql(u8, &rows, expected.rows_sha256 orelse return error.R1csDiffers)) return error.R1csDiffers;
        }
        return .{ .compiled = compiled, .elaborated = try circom.elaborateSourcesWith(gpa, sources, null, &circom.registered_features) };
    }
    // The wires are the captured R1CS's: its digest must be the B24 capture's.
    const golden = (try manifest.parse(scratch, try corpus.readFileAlloc(io, try std.fmt.allocPrint(scratch, "circomlib/captures/{s}/manifest.json", .{fixture}), scratch, .limited(1 << 22)))).value;
    for (golden.capture.?.artifacts) |artifact| {
        if (artifact.kind == .r1cs and !std.mem.eql(u8, &hexDigest(compiled.value.r1cs), artifact.file.sha256)) return error.R1csDiffers;
    }
    const elaborated = try circom.elaborateSourcesWith(gpa, sources, null, &circom.registered_features);
    return .{ .compiled = compiled, .elaborated = elaborated };
}

fn check(gpa: std.mem.Allocator, scratch: std.mem.Allocator, io: Io, cases: Dir, name: []const u8, fixture: *const Fixture, flags: ?[]const u8) !Verdict {
    var dir = try cases.openDir(io, name, .{});
    defer dir.close(io);
    const case = try std.json.parseFromSliceLeaky(CaseFile, scratch, try dir.readFileAlloc(io, "case.json", scratch, .limited(1 << 16)), .{});
    const outcome = try std.json.parseFromSliceLeaky(Outcome, scratch, try dir.readFileAlloc(io, "outcome.json", scratch, .limited(1 << 16)), .{});
    if (!std.mem.eql(u8, case.case_id, name) or !std.mem.eql(u8, outcome.case_id, name)) return .{ .problem = "case_id differs from its directory" };
    if (!std.mem.eql(u8, case.mode, outcome.mode)) return .{ .problem = "outcome mode differs from case.json" };
    if (!sameFlags(case.flags, flags) or !sameFlags(outcome.flags, flags)) return .{ .problem = "case.json or outcome.json flags differ from the directory's variant" };
    const json = try dir.readFileAlloc(io, "input.json", scratch, .limited(1 << 24));
    const compiled = fixture.compiled.value;

    var failed: witness_io.Failed = undefined;
    var generated = witness_io.generate(gpa, fixture.elaborated.value.witness, fixture.elaborated.value.circuit.signals, compiled.wire_signals, json, .{}, &failed) catch |err| {
        const expected = outcome.@"error" orelse return .{ .problem = try std.fmt.allocPrint(scratch, "the reference accepts; okcircom fails with {t} ({s})", .{ err, switch (failed) {
            .input => "input",
            .runtime => |fault| @tagName(fault.reason),
        } }) };
        switch (failed) {
            .input => |rejection| {
                const message = try std.fmt.allocPrint(scratch, "{f}", .{rejection});
                // The reference's line is the first of the message.
                const same = std.mem.eql(u8, message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len], expected);
                if (!same) return .{ .problem = try std.fmt.allocPrint(scratch, "rejects with '{s}', the reference with '{s}'", .{ message, expected }) };
                return .{ .matched = .input_rejection };
            },
            .runtime => |fault| {
                const check_failed = fault.reason == .assert_failed or fault.reason == .constraint_failed;
                if (!check_failed or !std.mem.eql(u8, expected, "Error: Error: Assert Failed.")) return .{ .problem = try std.fmt.allocPrint(scratch, "faults with {t}, the reference with '{s}'", .{ fault.reason, expected }) };
                return .{ .matched = .runtime_rejection };
            },
        }
    };
    defer generated.deinit();
    const bytes = generated.value;
    if (outcome.@"error") |expected| return .{ .problem = try std.fmt.allocPrint(scratch, "okcircom accepts; the reference fails with '{s}'", .{expected}) };
    const wtns: ?[]const u8 = dir.readFileAlloc(io, "witness.wtns", scratch, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (wtns) |reference| {
        if (reference.len != outcome.wtns_bytes or !std.mem.eql(u8, &hexDigest(reference), outcome.wtns_sha256 orelse "")) return .{ .problem = "witness.wtns does not match its outcome hash" };
        if (std.mem.eql(u8, reference, bytes)) return .{ .matched = .identical };
        if (reference.len != bytes.len or std.mem.indexOfDiff(u8, reference, bytes).? < witness_io.headerLen()) return .{ .problem = "the .wtns headers differ" };
        var differing: usize = 0;
        var first: ?usize = null;
        for (0..compiled.wire_signals.len) |w| {
            const offset = witness_io.headerLen() + w * 32;
            if (!std.mem.eql(u8, reference[offset..][0..32], bytes[offset..][0..32])) {
                differing += 1;
                if (first == null) first = w;
            }
        }
        const wire = first.?;
        return .{ .problem = try std.fmt.allocPrint(scratch, "{d} wires differ, first wire {d} (signal {d})", .{ differing, wire, compiled.wire_signals[wire].index() }) };
    }
    if (bytes.len == outcome.wtns_bytes and std.mem.eql(u8, &hexDigest(bytes), outcome.wtns_sha256 orelse "")) return .{ .matched = .identical };
    if (bytes.len != outcome.wtns_bytes) return .{ .problem = "the .wtns lengths differ" };
    return .{ .problem = "the .wtns digests differ" };
}

fn sameFlags(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |x| (if (b) |y| std.mem.eql(u8, x, y) else false) else b == null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const config = parse(try init.minimal.args.toSlice(arena), init.environ_map);
    const cwd = Dir.cwd();

    var library = cwd.openDir(io, config.circomlib, .{}) catch |err| {
        std.debug.print("circomlib-witness: no clone at {s} ({t}); see `zig build circomlib`, or pass --circomlib PATH (or CIRCOMLIB)\n", .{ config.circomlib, err });
        std.process.exit(2);
    };
    defer library.close(io);
    var corpus = try cwd.openDir(io, config.corpus, .{});
    defer corpus.close(io);
    const o2_goldens = try std.json.parseFromSliceLeaky(O2Goldens, arena, try corpus.readFileAlloc(io, "o2.json", arena, .limited(1 << 26)), .{ .ignore_unknown_fields = true });
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (o2_goldens.cases) |case| if (try seen.fetchPut(arena, case.id, {}) != null) {
        std.debug.print("FAIL duplicate case id {s} in {s}/o2.json\n", .{ case.id, config.corpus });
        std.process.exit(1);
    };
    for (divergences, 0..) |known, position| for (divergences[0..position]) |earlier| if (std.mem.eql(u8, known.case, earlier.case)) {
        std.debug.print("FAIL duplicate case id {s} in divergences\n", .{known.case});
        std.process.exit(1);
    };
    var cases = try corpus.openDir(io, "circomlib/witness", .{ .iterate = true });
    defer cases.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    {
        var entries = cases.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .directory or std.mem.indexOf(u8, entry.name, config.only) == null) continue;
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var counts: std.EnumArray(Kind, u32) = .initFill(0);
    var failures: u32 = 0;
    var compile_ms: i64 = 0;
    var witness_ms: i64 = 0;
    var index: usize = 0;
    while (index < names.items.len) {
        // Cases are sorted, so one fixture's input sets are adjacent, its O2 sets (`.o2-`, `.o2r1-`, ...) among
        // them; a run takes one fixture's sets of one mode and variant.
        const fixture_name = names.items[index][0 .. std.mem.indexOfScalar(u8, names.items[index], '.') orelse return error.InvalidManifest];
        const variant = variantOf(names.items[index], fixture_name);
        const label = if (variant) |simplification| try std.fmt.allocPrint(arena, " ({s})", .{simplification.name}) else "";
        var end = index;
        while (end < names.items.len and std.mem.startsWith(u8, names.items[end], fixture_name) and names.items[end][fixture_name.len] == '.' and
            variantOf(names.items[end], fixture_name) == variant) end += 1;

        var fixture_arena: std.heap.ArenaAllocator = .init(gpa);
        defer fixture_arena.deinit();
        const start = Io.Timestamp.now(io, .awake);
        var fixture = load(gpa, fixture_arena.allocator(), io, corpus, library, fixture_name, o2_goldens, variant) catch |err| {
            std.debug.print("{s}{s}: okcircom cannot compile the fixture: {t} FAIL\n", .{ fixture_name, label, err });
            failures += @intCast(end - index);
            index = end;
            continue;
        };
        defer fixture.deinit();
        const compiled_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        compile_ms += compiled_ms;

        for (names.items[index..end]) |name| {
            var case_arena: std.heap.ArenaAllocator = .init(gpa);
            defer case_arena.deinit();
            const begin = Io.Timestamp.now(io, .awake);
            const verdict = try check(gpa, case_arena.allocator(), io, cases, name, &fixture, if (variant) |simplification| simplification.flags else null);
            const elapsed = begin.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
            witness_ms += elapsed;
            switch (verdict) {
                .matched => |kind| {
                    counts.getPtr(kind).* += 1;
                    if (findDivergence(name)) |known| {
                        failures += 1;
                        std.debug.print("{s} {t} {d}ms FAIL; pinned divergence now matches, remove it: {s}\n", .{ name, kind, elapsed, known.problem });
                    } else std.debug.print("{s} {t} {d}ms\n", .{ name, kind, elapsed });
                },
                .problem => |problem| if (findDivergence(name)) |known| {
                    if (std.mem.eql(u8, known.problem, problem)) {
                        counts.getPtr(.divergent).* += 1;
                        std.debug.print("{s} divergent {d}ms (pinned: {s})\n", .{ name, elapsed, known.diagnosis });
                    } else {
                        failures += 1;
                        std.debug.print("{s} {d}ms FAIL; pinned divergence changed: {s} (pinned: {s})\n", .{ name, elapsed, problem, known.problem });
                    }
                } else {
                    failures += 1;
                    std.debug.print("{s} {d}ms FAIL: {s}\n", .{ name, elapsed, problem });
                },
            }
        }
        std.debug.print("  {s}{s}: compile and elaborate {d}ms\n", .{ fixture_name, label, compiled_ms });
        index = end;
    }
    // A pinned case that no longer exists is stale.
    if (config.only.len == 0) for (divergences) |known| {
        const present = for (names.items) |name| {
            if (std.mem.eql(u8, name, known.case)) break true;
        } else false;
        if (!present) {
            failures += 1;
            std.debug.print("{s}: pinned divergence names no golden FAIL\n", .{known.case});
        }
    };
    std.debug.print("circomlib witness: cases={d} identical={d} input_rejections={d} runtime_rejections={d} divergent={d} failures={d} compile_ms={d} witness_ms={d}\n", .{
        names.items.len,
        counts.get(.identical),
        counts.get(.input_rejection),
        counts.get(.runtime_rejection),
        counts.get(.divergent),
        failures,
        compile_ms,
        witness_ms,
    });
    if (failures > 0 or names.items.len == 0) std.process.exit(1);
    if (config.only.len == 0 and counts.get(.identical) < minimum_identical) {
        std.debug.print("circomlib-witness: identical={d} is below the floor {d}\n", .{ counts.get(.identical), minimum_identical });
        std.process.exit(1);
    }
}

fn findDivergence(name: []const u8) ?Divergence {
    for (divergences) |known| if (std.mem.eql(u8, known.case, name)) return known;
    return null;
}
