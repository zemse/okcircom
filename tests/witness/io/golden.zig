//! Reference witness goldens: every case under `tests/witness/io/golden` (captured by
//! `tools/witness_reference/capture.sh`) is compiled by okcircom in its mode, its input JSON runs through
//! `generate`, and the outcome must match the reference's: the same `.wtns` bytes when accepted, the
//! same error line when the input protocol rejects, `Assert Failed` for a run-time check and `divide by zero`
//! for `\` or `%` by zero. `log` output must equal the reference's stdout (`stdout.txt`, absent when empty).
//! Each case also runs under `strict`: the cases in `strict_faults` must fault with their reason, every
//! other case must have the same outcome as under the default policy.
//!
//! B36: `tests/witness/io/primes/<prime>.json` records the reference outcome of the same cases at every
//! other prime (`PRIME=<prime> tools/witness_reference/capture.sh`, digested by
//! `tools/witness_reference/primes.py`): its `.wtns` and stdout by SHA-256. Each case reruns at that prime
//! under the same checks.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const lane = @import("lane");
const parallel = @import("parallel");

const testing = std.testing;
const Io = std.Io;
const golden_root = "tests/witness/io/golden";
const primes_root = "tests/witness/io/primes";

/// The repository root: the nearest ancestor of the working directory holding `build.zig` and the goldens.
fn repositoryRoot(arena: std.mem.Allocator) !Io.Dir {
    var path: []const u8 = try Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    while (true) {
        const probe = try std.fs.path.join(arena, &.{ path, golden_root });
        const build = try std.fs.path.join(arena, &.{ path, "build.zig" });
        if (Io.Dir.cwd().access(testing.io, probe, .{})) |_| {
            if (Io.Dir.cwd().access(testing.io, build, .{})) |_| return Io.Dir.cwd().openDir(testing.io, path, .{}) else |_| {}
        } else |_| {}
        path = std.fs.path.dirname(path) orelse return error.FileNotFound;
    }
}

fn sortedChildren(arena: std.mem.Allocator, dir: Io.Dir, sub_path: []const u8, kind: Io.File.Kind) ![]const []const u8 {
    var opened = try dir.openDir(testing.io, sub_path, .{ .iterate = true });
    defer opened.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = opened.iterate();
    while (try iterator.next(testing.io)) |entry| {
        if (entry.kind == kind) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return names.items;
}

const CaseFile = struct { case_id: []const u8, mode: []const u8, provenance: []const u8 };
const Outcome = struct {
    case_id: []const u8,
    mode: []const u8,
    repetitions: u32,
    exit_code: u8,
    @"error": ?[]const u8,
    wasm_sha256: []const u8,
    wtns_sha256: ?[]const u8,
    wtns_bytes: u64,
};

const Kind = enum { identical, input_rejection, runtime_rejection, divergent };

/// One case of a per-prime record: its reference outcome, the `.wtns` and stdout by digest.
const Recorded = struct {
    case_id: []const u8,
    mode: []const u8,
    repetitions: u32,
    exit_code: u8,
    @"error": ?[]const u8,
    wasm_sha256: []const u8,
    wtns_sha256: ?[]const u8,
    wtns_bytes: u64,
    stdout_sha256: []const u8,
};

const PrimeRecord = struct { record_version: u32, prime: []const u8, capture: []const u8, cases: []const Recorded };

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// Accepted cases whose okcircom witness is known to differ from the reference's, with the exact
/// mismatch. The input protocol and encoding agree; the difference is in the B23 run of the plan.
const divergences = [_]struct { name: []const u8, problem: []const u8 }{
    // `x[i]` with i = 4 past `signal input x[4]`: the reference's generated code does not bounds-check
    // run-time indexes and reads the next signal in memory (input `i`, so a = 4) and a stale variable
    // slot for `t[4]`; okcircom faults with `index_out_of_range` by design.
    .{ .name = "runtime_unknown_index_range_o1", .problem = "the reference accepts; okcircom fails with InvalidCircuit" },
};

const Reason = @FieldType(@FieldType(lane.Failed, "runtime"), "reason");

/// Accepted cases whose reference witness relies on the default (Circom) policy for signals: a read
/// before any store gives zero, a second store overwrites, a signal never assigned stays zero. Under
/// `strict` each fails with the listed reason.
const strict_faults = [_]struct { name: []const u8, reason: Reason }{
    .{ .name = "runtime_policy_bus_loop_reassign_o1", .reason = .signal_reassigned },
    .{ .name = "runtime_policy_bus_read_unassigned_o1", .reason = .uninitialized_signal },
    .{ .name = "runtime_policy_bus_reassign_o0", .reason = .signal_reassigned },
    .{ .name = "runtime_policy_bus_reassign_o1", .reason = .signal_reassigned },
    .{ .name = "runtime_policy_child_never_runs_o0", .reason = .uninitialized_signal },
    .{ .name = "runtime_policy_child_never_runs_o1", .reason = .uninitialized_signal },
    .{ .name = "runtime_policy_read_unassigned_o0", .reason = .uninitialized_signal },
    .{ .name = "runtime_policy_read_unassigned_o1", .reason = .uninitialized_signal },
    .{ .name = "runtime_policy_unassigned_branch_o1", .reason = .signal_unassigned },
    .{ .name = "runtime_policy_unassigned_row_o0", .reason = .signal_unassigned },
    .{ .name = "runtime_policy_unassigned_row_o1", .reason = .signal_unassigned },
};

/// How the `strict` run of case `name` departs from its listing in `strict_faults`, or from the default
/// run's outcome when unlisted; null when it does not.
fn strictProblem(arena: std.mem.Allocator, name: []const u8, default: api.Failure![]const u8, default_failed: lane.Failed, strict: api.Failure![]const u8, strict_failed: lane.Failed) !?[]const u8 {
    for (strict_faults) |entry| if (std.mem.eql(u8, entry.name, name)) {
        _ = strict catch {
            if (strict_failed == .runtime and strict_failed.runtime.reason == entry.reason) return null;
            return "under strict fails other than listed";
        };
        return try std.fmt.allocPrint(arena, "under strict accepts; listed as failing with {t}", .{entry.reason});
    };
    const bytes = default catch {
        _ = strict catch {
            const same = switch (default_failed) {
                .input => |rejection| strict_failed == .input and strict_failed.input.reason == rejection.reason,
                .runtime => |fault| strict_failed == .runtime and strict_failed.runtime.reason == fault.reason,
            };
            return if (same) null else "under strict fails differently";
        };
        return "accepts only under strict";
    };
    const strict_bytes = strict catch {
        if (strict_failed == .runtime) return try std.fmt.allocPrint(arena, "under strict fails with {t} and is not listed", .{strict_failed.runtime.reason});
        return "under strict rejects its input";
    };
    return if (std.mem.eql(u8, bytes, strict_bytes)) null else "under strict the witness differs";
}

fn read(arena: std.mem.Allocator, root: Io.Dir, parts: []const []const u8) ![]const u8 {
    return root.readFileAlloc(testing.io, try std.fs.path.join(arena, parts), arena, .limited(1 << 24));
}

/// Checks one case at `prime`; returns how it matched, or a description of the mismatch. Without `recorded`
/// the outcome is the golden's own (BN128) files.
fn check(gpa: std.mem.Allocator, arena: std.mem.Allocator, root: Io.Dir, name: []const u8, prime: api.Prime, recorded: ?Recorded) !union(enum) { matched: Kind, problem: []const u8 } {
    const dir = try std.fs.path.join(arena, &.{ golden_root, name });
    const case = try std.json.parseFromSliceLeaky(CaseFile, arena, try read(arena, root, &.{ dir, "case.json" }), .{});
    const outcome: Outcome = if (recorded) |entry| .{
        .case_id = entry.case_id,
        .mode = entry.mode,
        .repetitions = entry.repetitions,
        .exit_code = entry.exit_code,
        .@"error" = entry.@"error",
        .wasm_sha256 = entry.wasm_sha256,
        .wtns_sha256 = entry.wtns_sha256,
        .wtns_bytes = entry.wtns_bytes,
    } else try std.json.parseFromSliceLeaky(Outcome, arena, try read(arena, root, &.{ dir, "outcome.json" }), .{});
    if (!std.mem.eql(u8, case.case_id, name) or !std.mem.eql(u8, outcome.case_id, name)) return .{ .problem = "case_id differs from its directory" };
    if (!std.mem.eql(u8, case.mode, outcome.mode)) return .{ .problem = "outcome mode differs from case.json" };
    const json = try read(arena, root, &.{ dir, "input.json" });

    // main.circom first, then the other sources by name.
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(arena, "main.circom");
    for (try sortedChildren(arena, root, try std.fs.path.join(arena, &.{ dir, "sources" }), .file)) |file| {
        if (!std.mem.eql(u8, file, "main.circom")) try files.append(arena, file);
    }
    const sources = try arena.alloc(api.Source, files.items.len);
    for (sources, files.items, 0..) |*source, file, index| source.* = .{
        .id = try api.SourceId.fromIndex(index),
        .path = try std.fs.path.join(arena, &.{ "sources", file }),
        .bytes = try read(arena, root, &.{ dir, "sources", file }),
    };

    var compiled = try circom.compileSources(gpa, sources, .{ .optimization = if (std.mem.eql(u8, case.mode, "O0")) .O0 else .O1, .field = prime }, null, null);
    defer compiled.deinit();
    var elaborated = try circom.elaborateSourcesWith(gpa, sources, null, &circom.registered_features);
    defer elaborated.deinit();
    const stdout = root.readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ dir, "stdout.txt" }), arena, .limited(1 << 24)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var logged: std.Io.Writer.Allocating = .init(arena);
    var failed: lane.Failed = undefined;
    const result = lane.generate(gpa, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, json, .{ .log = &logged.writer }, &failed);
    var strict_failed: lane.Failed = undefined;
    const strict = lane.generate(gpa, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, json, .{ .strict = true }, &strict_failed);
    defer if (strict) |owned| {
        var bytes = owned;
        bytes.deinit();
    } else |_| {};
    const default_bytes: api.Failure![]const u8 = if (result) |owned| owned.value else |err| err;
    const strict_bytes: api.Failure![]const u8 = if (strict) |owned| owned.value else |err| err;
    if (try strictProblem(arena, name, default_bytes, failed, strict_bytes, strict_failed)) |problem| {
        if (result) |owned| {
            var bytes = owned;
            bytes.deinit();
        } else |_| {}
        return .{ .problem = problem };
    }
    const logs_differ = if (recorded) |entry| !std.mem.eql(u8, &hexDigest(logged.written()), entry.stdout_sha256) else !std.mem.eql(u8, logged.written(), stdout);
    if (logs_differ) {
        if (result) |owned| {
            var bytes = owned;
            bytes.deinit();
        } else |_| {}
        return .{ .problem = try std.fmt.allocPrint(arena, "logs '{s}', the reference '{s}'", .{ logged.written(), stdout }) };
    }
    var generated = result catch |err| {
        const expected = outcome.@"error" orelse return .{ .problem = try std.fmt.allocPrint(arena, "the reference accepts; okcircom fails with {t}", .{err}) };
        switch (failed) {
            .input => |rejection| {
                const message = try std.fmt.allocPrint(arena, "{f}", .{rejection});
                // The reference's line is the first of the message.
                const same = std.mem.eql(u8, message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len], expected);
                if (!same) return .{ .problem = try std.fmt.allocPrint(arena, "rejects with '{s}', the reference with '{s}'", .{ message, expected }) };
                return .{ .matched = .input_rejection };
            },
            .runtime => |fault| {
                const reference: []const u8 = switch (fault.reason) {
                    .assert_failed, .constraint_failed => "Error: Error: Assert Failed.",
                    .division_by_zero => "Error: RuntimeError: divide by zero",
                    else => "",
                };
                if (!std.mem.eql(u8, expected, reference)) return .{ .problem = try std.fmt.allocPrint(arena, "faults with {t}, the reference with '{s}'", .{ fault.reason, expected }) };
                return .{ .matched = .runtime_rejection };
            },
        }
    };
    defer generated.deinit();
    if (outcome.@"error") |expected| return .{ .problem = try std.fmt.allocPrint(arena, "okcircom accepts; the reference fails with '{s}'", .{expected}) };
    if (recorded) |entry| {
        if (generated.value.len != entry.wtns_bytes or !std.mem.eql(u8, &hexDigest(generated.value), entry.wtns_sha256 orelse "")) return .{ .problem = "the .wtns differs from the recorded digest" };
        var decoded = try lane.decodeWtns(gpa, generated.value);
        defer decoded.deinit();
        if (decoded.value.len != compiled.value.wire_signals.len) return .{ .problem = "the witness count differs from the wire count" };
        return .{ .matched = .identical };
    }
    const wtns = try read(arena, root, &.{ dir, "witness.wtns" });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wtns, &digest, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), outcome.wtns_sha256 orelse "") or wtns.len != outcome.wtns_bytes) return .{ .problem = "witness.wtns does not match its outcome hash" };
    if (!std.mem.eql(u8, wtns, generated.value)) {
        const at = std.mem.indexOfDiff(u8, wtns, generated.value).?;
        if (at < lane.headerLen() or wtns.len != generated.value.len) return .{ .problem = "the .wtns headers differ" };
        const wire = (at - lane.headerLen()) / 32;
        const start = lane.headerLen() + wire * 32;
        var differing: usize = 0;
        for (0..compiled.value.wire_signals.len) |w| {
            const offset = lane.headerLen() + w * 32;
            if (!std.mem.eql(u8, wtns[offset..][0..32], generated.value[offset..][0..32])) differing += 1;
        }
        return .{ .problem = try std.fmt.allocPrint(arena, "{d} wires differ, first wire {d} (signal {d}) is {d}, the reference's {d}", .{
            differing,
            wire,
            compiled.value.wire_signals[wire].index(),
            std.mem.readInt(u256, generated.value[start..][0..32], .little),
            std.mem.readInt(u256, wtns[start..][0..32], .little),
        }) };
    }
    var decoded = try lane.decodeWtns(gpa, wtns);
    defer decoded.deinit();
    if (decoded.value.len != compiled.value.wire_signals.len) return .{ .problem = "the reference witness count differs from the wire count" };
    return .{ .matched = .identical };
}

test "okcircom reproduces every reference witness golden" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var untraced: parallel.Untraced = .init();
    var counts: std.EnumArray(Kind, usize) = .initFill(0);
    var problems: usize = 0;
    const names = try sortedChildren(arena, root, golden_root, .directory);
    for (strict_faults) |entry| {
        for (names) |name| {
            if (std.mem.eql(u8, name, entry.name)) break;
        } else {
            std.debug.print("witness golden {s}: listed under strict_faults but missing\n", .{entry.name});
            problems += 1;
        }
    }
    for (names) |name| {
        switch (try check(untraced.allocator(), arena, root, name, .bn128, null)) {
            .matched => |kind| counts.getPtr(kind).* += 1,
            .problem => |problem| for (divergences) |known| {
                if (std.mem.eql(u8, known.name, name) and std.mem.eql(u8, known.problem, problem)) {
                    counts.getPtr(.divergent).* += 1;
                    break;
                }
            } else {
                std.debug.print("witness golden {s}: {s}\n", .{ name, problem });
                problems += 1;
            },
        }
    }
    try untraced.deinit();
    try testing.expectEqual(0, problems);
    // 151 goldens: 112 byte-identical witnesses (13 of B42's custom templates), 28 input rejections matching
    // the reference's error line, 10 run-time check failures or divisions by zero and the listed divergences.
    try testing.expectEqual(112, counts.get(.identical));
    try testing.expectEqual(28, counts.get(.input_rejection));
    try testing.expectEqual(10, counts.get(.runtime_rejection));
    try testing.expectEqual(divergences.len, counts.get(.divergent));
}

test "every other prime reproduces the reference witness records" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var untraced: parallel.Untraced = .init();
    const previous = api.prime;
    defer api.prime = previous;
    const names = try sortedChildren(arena, root, golden_root, .directory);
    var problems: usize = 0;
    var identical: usize = 0;
    for (std.enums.values(api.Prime)) |prime| {
        if (prime == .bn128) continue;
        const path = try std.fmt.allocPrint(arena, "{s}/{t}.json", .{ primes_root, prime });
        const record = try std.json.parseFromSliceLeaky(PrimeRecord, arena, try root.readFileAlloc(testing.io, path, arena, .limited(1 << 24)), .{});
        try testing.expectEqualStrings(@tagName(prime), record.prime);
        // The record covers every golden, in name order.
        try testing.expectEqual(names.len, record.cases.len);
        for (names, record.cases) |name, entry| {
            try testing.expectEqualStrings(name, entry.case_id);
            switch (try check(untraced.allocator(), arena, root, name, prime, entry)) {
                .matched => |kind| identical += @intFromBool(kind == .identical),
                .problem => |problem| for (divergences) |known| {
                    if (std.mem.eql(u8, known.name, name) and std.mem.eql(u8, known.problem, problem)) break;
                } else {
                    std.debug.print("witness golden {s} at {t}: {s}\n", .{ name, prime, problem });
                    problems += 1;
                },
            }
        }
    }
    try untraced.deinit();
    try testing.expectEqual(0, problems);
    try testing.expect(identical > 0);
}
