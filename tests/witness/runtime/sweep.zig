//! Constraint-satisfaction sweep: every accepted capture in the repository (`tests/corpus/*/captures`,
//! `tests/features/*/captures`) is compiled and elaborated, its witness plan runs on simple deterministic
//! inputs, and every row of the produced `.r1cs` must hold over the witness extracted through the final
//! wire map. The check needs no reference runtime; the `.r1cs` is decoded here, independently of the writer.
//! Plans run under `strict`, so a signal read before it is assigned, assigned twice or never assigned is
//! a fault rather than the reference's zero or overwrite; only `unassigned` cases run the default policy.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const manifest = @import("manifest");
const field = @import("field");
const lane = @import("lane");
const parallel = @import("parallel");

const testing = std.testing;
const Io = std.Io;

const p: u256 = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

/// Cases the default input sets cannot satisfy, by capture ID without its `_o0`/`_o1` suffix.
const Special = union(enum) {
    /// Satisfiable on these inputs, in `input_signals` order.
    inputs: []const u256,
    /// Its own `===` rows hold on no input: every set fails a `===`, no small input satisfies it, and with
    /// checks skipped the run completes and violates a row.
    unsatisfiable,
    /// Never assigns some signal; run under the default policy, which leaves it zero, the witness
    /// satisfies every row.
    unassigned,
    /// Fails on every input set with this fault.
    fault: lane.Reason,
    /// Rejected by okcircom by design.
    uncompiled,
};

const specials = [_]struct { base: []const u8, special: Special }{
    // `1 === 2`.
    .{ .base = "constraint_false_known", .special = .unsatisfiable },
    // `fixed <== 1; fixed === 2`.
    .{ .base = "probe_conflicting_constants", .special = .unsatisfiable },
    // `pick` runs `pick(x - 1)` before its `x == 0 ? 7 : ...` (clean_sugar) and never returns; the reference's
    // wasm runs out of memory.
    .{ .base = "fn_witness", .special = .{ .fault = .depth_limit } },
    // `x * a === z` with x = 1 at a = 0, else x = 2 and z = 1 only at a = 1 or 2.
    .{ .base = "loop_condition_states", .special = .unsatisfiable },
    // `o * a === b` and `u * t === o` with o and u from witness-only loops.
    .{ .base = "loop_unknown", .special = .unsatisfiable },
    // a = -3, c = -b - 3 zeroes both sides of `u[5] * u[4] === u[3] + o[5]`.
    .{ .base = "row_grouping", .special = .{ .inputs = &.{ p - 3, 0, p - 3 } } },
    // a = c = 1, b = -5: s * t = 0 = z + x.
    .{ .base = "tuples", .special = .{ .inputs = &.{ 1, p - 5, 1 } } },
    // i = 0, in = [1, 0, 0], m[0][1] = 2: 1 * 3 === 1 + 0 + 2.
    .{ .base = "unknown_index_reads", .special = .{ .inputs = &.{ 0, 1, 0, 0, 0, 2, 0, 0 } } },
    // `p` is declared and never assigned.
    .{ .base = "output_unassigned", .special = .unassigned },
    // `o[i] <-- a` and `p[i] <-- ...` assign one cell each; the `===` reads both o[0] and p[1][1].
    .{ .base = "unknown_index_writes", .special = .{ .fault = .uninitialized_signal } },
};

fn special(id: []const u8) ?Special {
    const base = if (std.mem.endsWith(u8, id, "_o0") or std.mem.endsWith(u8, id, "_o1")) id[0 .. id.len - 3] else id;
    for (specials) |entry| {
        if (std.mem.eql(u8, entry.base, base)) return entry.special;
    }
    return null;
}

/// Default input sets, tried in order; a set that trips an assert, a `===` or a division by zero is
/// input-dependent.
const input_sets = 4;

fn inputValue(set: usize, position: usize) u256 {
    return switch (set) {
        0 => position + 1,
        1 => 0,
        2 => 1,
        else => 2 * position + 3,
    };
}

/// Values tried for each input of an unsatisfiable case with at most two inputs.
const grid = [_]u256{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, p - 1, p - 2, p - 3, p - 5 };

/// Bounds for runs on arbitrary inputs, where witness-only loops and recursion may not terminate.
const grid_limits: lane.Limits = .{ .max_steps = 1 << 20, .max_depth = 1 << 12 };

fn number(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

/// The repository root: the nearest ancestor of the working directory holding `build.zig` and `tests/corpus`.
fn repositoryRoot(arena: std.mem.Allocator) !Io.Dir {
    var path: []const u8 = try Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    while (true) {
        const probe = try std.fs.path.join(arena, &.{ path, "tests", "corpus" });
        const build = try std.fs.path.join(arena, &.{ path, "build.zig" });
        if (Io.Dir.cwd().access(testing.io, probe, .{})) |_| {
            if (Io.Dir.cwd().access(testing.io, build, .{})) |_| return Io.Dir.cwd().openDir(testing.io, path, .{}) else |_| {}
        } else |_| {}
        path = std.fs.path.dirname(path) orelse return error.FileNotFound;
    }
}

fn sortedChildren(arena: std.mem.Allocator, dir: Io.Dir, sub_path: []const u8) ![]const []const u8 {
    var opened = dir.openDir(testing.io, sub_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer opened.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = opened.iterate();
    while (try iterator.next(testing.io)) |entry| {
        if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return names.items;
}

/// Capture directories relative to the repository root.
fn captureDirectories(arena: std.mem.Allocator, root: Io.Dir) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "tests/corpus", "tests/features" }) |group| {
        for (try sortedChildren(arena, root, group)) |suite| {
            const captures = try std.fs.path.join(arena, &.{ group, suite, "captures" });
            for (try sortedChildren(arena, root, captures)) |case| try out.append(arena, try std.fs.path.join(arena, &.{ captures, case }));
        }
    }
    return out.items;
}

const R1cs = struct {
    wires: u32,
    rows: []const [3][]const Term,

    const Term = struct { wire: u32, coefficient: api.FieldElement };
};

/// Decodes the header and constraint sections of a BN128 `.r1cs` file.
fn decode(arena: std.mem.Allocator, bytes: []const u8) !R1cs {
    var reader: Io.Reader = .fixed(bytes);
    if (!std.mem.eql(u8, try reader.takeArray(4), "r1cs")) return error.InvalidCircuit;
    if (try reader.takeInt(u32, .little) != 1) return error.InvalidCircuit;
    const sections = try reader.takeInt(u32, .little);
    var header: ?[]const u8 = null;
    var constraints: ?[]const u8 = null;
    for (0..sections) |_| {
        const kind = try reader.takeInt(u32, .little);
        const length = try reader.takeInt(u64, .little);
        const body = try reader.take(@intCast(length));
        switch (kind) {
            1 => header = body,
            2 => constraints = body,
            else => {},
        }
    }
    var head: Io.Reader = .fixed(header orelse return error.InvalidCircuit);
    if (try head.takeInt(u32, .little) != 32) return error.InvalidCircuit;
    if (std.mem.readInt(u256, try head.takeArray(32), .little) != p) return error.InvalidCircuit;
    const wires = try head.takeInt(u32, .little);
    _ = try head.takeArray(12);
    _ = try head.takeInt(u64, .little);
    const count = try head.takeInt(u32, .little);
    var body: Io.Reader = .fixed(constraints orelse return error.InvalidCircuit);
    const rows = try arena.alloc([3][]const R1cs.Term, count);
    for (rows) |*row| {
        for (row) |*combination| {
            const terms = try arena.alloc(R1cs.Term, try body.takeInt(u32, .little));
            for (terms) |*term| term.* = .{ .wire = try body.takeInt(u32, .little), .coefficient = .{ .little_endian = (try body.takeArray(32)).* } };
            combination.* = terms;
        }
    }
    if (body.bufferedLen() != 0) return error.InvalidCircuit;
    return .{ .wires = wires, .rows = rows };
}

fn evaluate(terms: []const R1cs.Term, wires: []const api.FieldElement) !api.FieldElement {
    var sum = number(0);
    for (terms) |term| {
        if (term.wire >= wires.len) return error.InvalidCircuit;
        sum = try field.binary(.add, sum, try field.binary(.mul, term.coefficient, wires[term.wire]));
    }
    return sum;
}

const Kind = enum { satisfied, unsatisfiable, unassigned, fault, uncompiled };

const Result = struct {
    kind: Kind = .satisfied,
    rows: usize = 0,
    /// Why the case does not meet its expectation.
    problem: ?[]const u8 = null,
};

const Case = struct {
    plan: api.witness.Plan,
    wire_signals: []const api.SignalId,
    r1cs: R1cs,
};

const Failed = struct { err: anyerror, fault: lane.Fault };

const Run = union(enum) {
    failed: Failed,
    /// The first violated row, if any.
    checked: ?usize,
};

fn runCase(gpa: std.mem.Allocator, case: Case, values: []const u256, options: lane.Options) !Run {
    const inputs = try gpa.alloc(api.SignalValue, case.plan.input_signals.len);
    defer gpa.free(inputs);
    for (inputs, case.plan.input_signals, values) |*slot, signal, value| slot.* = .{ .signal = signal, .value = number(value) };
    var fault: lane.Fault = .{ .reason = .invalid_plan };
    var witness = lane.executeWith(gpa, case.plan, inputs, options, &fault) catch |err| return .{ .failed = .{ .err = err, .fault = fault } };
    defer witness.deinit();
    var extracted = try lane.wires(gpa, witness.value, case.wire_signals);
    defer extracted.deinit();
    for (case.r1cs.rows, 0..) |row, index| {
        const a = try evaluate(row[0], extracted.value);
        const b = try evaluate(row[1], extracted.value);
        const c = try evaluate(row[2], extracted.value);
        const product = try field.binary(.mul, a, b);
        if (!std.mem.eql(u8, &product.little_endian, &c.little_endian)) return .{ .checked = index };
    }
    return .{ .checked = null };
}

fn describe(arena: std.mem.Allocator, prefix: []const u8, failure: Failed) ![]const u8 {
    const fault = failure.fault;
    return std.fmt.allocPrint(arena, "{s}: {s} {s} instance {?d} function {?d} block {?d} instruction {?d} signal {?d} rejection {?s}", .{
        prefix,
        @errorName(failure.err),
        @tagName(fault.reason),
        if (fault.instance) |x| x.index() else null,
        if (fault.function) |x| x.index() else null,
        if (fault.block) |x| x.index() else null,
        fault.instruction,
        if (fault.signal) |x| x.index() else null,
        if (fault.rejection) |x| @tagName(x.reason) else null,
    });
}

fn sweepCase(gpa: std.mem.Allocator, arena: std.mem.Allocator, root: Io.Dir, directory: []const u8) !?Result {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const manifest_path = try std.fs.path.join(scratch, &.{ directory, "manifest.json" });
    const manifest_bytes = root.readFileAlloc(testing.io, manifest_path, scratch, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const parsed = try manifest.parse(scratch, manifest_bytes);
    const record = parsed.value;
    const capture = record.capture orelse return null;
    if (capture.classification != .accepted) return null;
    const expected = special(record.case_id);

    // The entry first, the other sources in manifest order.
    const sources = try scratch.alloc(api.Source, record.sources.len);
    var next: usize = 1;
    for (record.sources) |entry| {
        const position = if (std.mem.eql(u8, entry.file.path, record.entry)) 0 else blk: {
            next += 1;
            break :blk next - 1;
        };
        const bytes = try root.readFileAlloc(testing.io, try std.fs.path.join(scratch, &.{ directory, entry.file.path }), scratch, .limited(1 << 24));
        sources[position] = .{ .id = try api.SourceId.fromIndex(position), .path = entry.file.path, .bytes = bytes };
    }
    var golden: []const u8 = "";
    for (capture.artifacts) |artifact| {
        if (artifact.kind == .r1cs) golden = try root.readFileAlloc(testing.io, try std.fs.path.join(scratch, &.{ directory, artifact.file.path }), scratch, .limited(1 << 28));
    }

    var compiled = circom.compileSources(gpa, sources, .{ .optimization = switch (record.mode) {
        .O0 => .O0,
        .O1 => .O1,
    } }, null, null) catch |err| {
        if (expected != null and expected.? == .uncompiled) return .{ .kind = .uncompiled };
        return .{ .problem = try std.fmt.allocPrint(arena, "does not compile: {s}", .{@errorName(err)}) };
    };
    defer compiled.deinit();
    if (expected != null and expected.? == .uncompiled) return .{ .problem = "compiles but is listed as uncompiled" };
    // Reproducing the golden shows the decoded rows are the captured artifact's.
    if (!std.mem.eql(u8, compiled.value.r1cs, golden)) return .{ .problem = "does not reproduce its captured .r1cs" };
    var elaborated = try circom.elaborateSourcesWith(gpa, sources, null, &circom.registered_features);
    defer elaborated.deinit();
    const case: Case = .{ .plan = elaborated.value.witness, .wire_signals = compiled.value.wire_signals, .r1cs = try decode(scratch, compiled.value.r1cs) };
    if (case.r1cs.wires != case.wire_signals.len) return .{ .problem = "wire count differs from the extraction map" };
    const inputs = case.plan.input_signals.len;

    var sets: std.ArrayList([]const u256) = .empty;
    if (expected != null and expected.? == .inputs) {
        if (expected.?.inputs.len != inputs) return .{ .problem = "listed inputs do not match the input count" };
        try sets.append(scratch, expected.?.inputs);
    } else for (0..input_sets) |set| {
        const values = try scratch.alloc(u256, inputs);
        for (values, 0..) |*value, position| value.* = inputValue(set, position);
        try sets.append(scratch, values);
    }
    const unassigned = expected != null and expected.? == .unassigned;
    const options: lane.Options = .{ .strict = !unassigned };
    var first: ?Failed = null;
    var all_constraints = true;
    for (sets.items, 0..) |values, set| switch (try runCase(gpa, case, values, options)) {
        .failed => |failure| {
            if (first == null) first = failure;
            all_constraints = all_constraints and failure.fault.reason == .constraint_failed;
        },
        .checked => |violated| {
            if (violated) |row| return .{ .problem = try std.fmt.allocPrint(arena, "witness of input set {d} violates row {d}", .{ set, row }) };
            if (expected) |listed| switch (listed) {
                .inputs, .unassigned => {},
                else => return .{ .problem = "satisfies its R1CS but is listed as failing" },
            };
            return .{ .kind = if (unassigned) .unassigned else .satisfied, .rows = case.r1cs.rows.len };
        },
    };
    const failure = first.?;
    const listed = expected orelse return .{ .problem = try describe(arena, "fails on every input set", failure) };
    switch (listed) {
        .fault => |reason| {
            if (failure.fault.reason != reason) return .{ .problem = try describe(arena, "fails differently", failure) };
            return .{ .kind = .fault };
        },
        .unsatisfiable => {
            if (!all_constraints) return .{ .problem = try describe(arena, "fails other than at a ===", failure) };
            if (inputs <= 2) {
                var values: [2]u256 = undefined;
                for (0..std.math.pow(usize, grid.len, inputs)) |cell| {
                    var rest = cell;
                    for (values[0..inputs]) |*value| {
                        value.* = grid[rest % grid.len];
                        rest /= grid.len;
                    }
                    switch (try runCase(gpa, case, values[0..inputs], .{ .limits = grid_limits, .strict = true })) {
                        .checked => return .{ .problem = "listed as unsatisfiable but a grid input satisfies it" },
                        .failed => {},
                    }
                }
            }
            var skipped = case;
            skipped.plan.policy.constraint_checks = .skip;
            switch (try runCase(gpa, skipped, sets.items[0], .{ .strict = true })) {
                .failed => |other| return .{ .problem = try describe(arena, "fails with checks skipped", other) },
                .checked => |violated| if (violated == null) return .{ .problem = "a === failed but the witness satisfies every row" },
            }
            return .{ .kind = .unsatisfiable };
        },
        else => return .{ .problem = try describe(arena, "fails on every input set", failure) },
    }
}

test "every accepted capture's plan satisfies its produced R1CS" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    const directories = try captureDirectories(arena, root);

    var counts: std.EnumArray(Kind, usize) = .initFill(0);
    var rows: usize = 0;
    var problems: usize = 0;
    var untraced: parallel.Untraced = .init();
    for (directories) |directory| {
        const result = (try sweepCase(untraced.allocator(), arena, root, directory)) orelse continue;
        if (result.problem) |problem| {
            std.debug.print("sweep: {s} {s}\n", .{ std.fs.path.basename(directory), problem });
            problems += 1;
            continue;
        }
        counts.getPtr(result.kind).* += 1;
        rows += result.rows;
    }
    try untraced.deinit();
    try testing.expectEqual(0, problems);
    // Every listed case is present in both modes.
    var listed: std.EnumArray(Kind, usize) = .initFill(0);
    for (specials) |entry| listed.getPtr(switch (entry.special) {
        .inputs => .satisfied,
        .unsatisfiable => .unsatisfiable,
        .unassigned => .unassigned,
        .fault => .fault,
        .uncompiled => .uncompiled,
    }).* += 2;
    for ([_]Kind{ .unsatisfiable, .unassigned, .fault, .uncompiled }) |kind| try testing.expectEqual(listed.get(kind), counts.get(kind));
    // 234 accepted captures at B23; discovery finding fewer would hide cases.
    try testing.expect(counts.get(.satisfied) >= 200);
    try testing.expect(rows > 0);
}

// O1 eliminates the aliases b, c and the unused private input u; the extracted vector keeps the
// surviving originals' values in wire order and still satisfies every row.
const aliases =
    \\pragma circom 2.2.3;
    \\template Aliases() {
    \\    signal input x;
    \\    signal input y;
    \\    signal input u;
    \\    signal output o;
    \\    signal b;
    \\    signal c;
    \\    b <== x;
    \\    c <== b;
    \\    o <== c * y;
    \\}
    \\component main = Aliases();
;

test "O1 extraction keeps surviving signals in wire order" {
    const sources = [_]api.Source{.{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = aliases }};
    var elaborated = try circom.elaborateSourcesWith(testing.allocator, &sources, null, &circom.registered_features);
    defer elaborated.deinit();
    const plan = elaborated.value.witness;
    // Original order: one, o, x, y, u, b, c.
    var witness = try lane.execute(testing.allocator, plan, &.{
        .{ .signal = plan.input_signals[0], .value = number(4) },
        .{ .signal = plan.input_signals[1], .value = number(3) },
        .{ .signal = plan.input_signals[2], .value = number(9) },
    });
    defer witness.deinit();
    const original = [_]u256{ 1, 12, 4, 3, 9, 4, 4 };
    try testing.expectEqual(original.len, witness.value.len);
    for (original, witness.value) |want, got| try testing.expectEqual(number(want), got);

    for ([_]@FieldType(api.CompileOptions, "optimization"){ .O0, .O1 }) |mode| {
        var compiled = try circom.compileSources(testing.allocator, &sources, .{ .optimization = mode }, null, null);
        defer compiled.deinit();
        var extracted = try lane.wires(testing.allocator, witness.value, compiled.value.wire_signals);
        defer extracted.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const case: Case = .{ .plan = plan, .wire_signals = compiled.value.wire_signals, .r1cs = try decode(arena_state.allocator(), compiled.value.r1cs) };
        try testing.expectEqual(case.r1cs.wires, extracted.value.len);
        const expected: []const u256 = switch (mode) {
            .O0 => &original,
            // b and c are substituted away and u occurs in no row: wires are one, o, x, y.
            .O1 => &.{ 1, 12, 4, 3 },
            .O2 => unreachable,
        };
        try testing.expectEqual(expected.len, extracted.value.len);
        for (expected, extracted.value) |want, got| try testing.expectEqual(number(want), got);
        const result = try runCase(testing.allocator, case, &.{ 4, 3, 9 }, .{});
        try testing.expectEqual(@as(?usize, null), result.checked);
    }
}
