const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const semantic = @import("semantic");
const witness_plan = @import("witness_plan");
const scan = @import("scan.zig");

const testing = std.testing;

// Reference-derived differential check. Every B04 foundation program that B10 accepts and the reference
// compiles is elaborated from its captured source and compared with the decoded `--O0` capture, which is
// the reference DAG exported without simplification: header counts, every row in order with every A/B/C
// entry and coefficient, and every `.sym` line (label, wire, DAG node, name). Entries within a factor
// compare as a map because the reference writer orders them by byte key. No row is sorted, rescaled or
// cleaned here. The four B10-accepted programs the reference rejects during constraint generation must
// fail with the reference's T3001 report at the same span.

test "lane is registered as implemented" {
    try lane.checkSupport();
    try testing.expect(!lane.bootstrap_stub);
}

/// Test runs inherit the `zig build` working directory, which may be below the build root.
fn readCapture(arena: std.mem.Allocator, case: []const u8, file: []const u8) ![]const u8 {
    for ([_][]const u8{ "", "../", "../../", "../../../" }) |prefix| {
        const path = try std.fmt.allocPrint(arena, "{s}tests/corpus/foundation/captures/{s}_o0/{s}", .{ prefix, case, file });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 24)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    return error.FileNotFound;
}

fn elaborate(allocator: std.mem.Allocator, source: []const u8, report: *lane.Report) !api.Owned(api.Elaborated) {
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = source };
    const tokens = try scan.tokenize(allocator, src);
    defer allocator.free(tokens);
    var checked: semantic.Report = undefined;
    var typed = semantic.check(allocator, &.{src}, &.{tokens}, &checked) catch |err| {
        std.debug.print("semantic {s}: {s}\n", .{ @tagName(checked.code), checked.diagnostic.message });
        return err;
    };
    defer typed.deinit();
    return lane.elaborateReport(allocator, typed.value, report);
}

// ------------------------------------------------------------------ independent artifact readers

const Term = struct { wire: u32, coefficient: [32]u8 };
const Row = [3][]const Term;
const Decoded = struct {
    wires: u32,
    public_outputs: u32,
    public_inputs: u32,
    private_inputs: u32,
    labels: u64,
    rows: []const Row,
    wire_to_label: []const u64,
};

/// Minimal R1CS v1 reader for BN128 (32-byte field elements), independent of B02.
fn decodeR1cs(arena: std.mem.Allocator, bytes: []const u8) !Decoded {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "r1cs")) return error.InvalidCircuit;
    var result: Decoded = undefined;
    var header: ?[]const u8 = null;
    var constraints: ?[]const u8 = null;
    var labels: ?[]const u8 = null;
    const sections = std.mem.readInt(u32, bytes[8..12], .little);
    var at: usize = 12;
    for (0..sections) |_| {
        const kind = std.mem.readInt(u32, bytes[at..][0..4], .little);
        const size: usize = @intCast(std.mem.readInt(u64, bytes[at + 4 ..][0..8], .little));
        const body = bytes[at + 12 .. at + 12 + size];
        switch (kind) {
            1 => header = body,
            2 => constraints = body,
            3 => labels = body,
            else => {},
        }
        at += 12 + size;
    }
    const h = header orelse return error.InvalidCircuit;
    if (std.mem.readInt(u32, h[0..4], .little) != 32) return error.InvalidCircuit;
    const fields = h[36..];
    result.wires = std.mem.readInt(u32, fields[0..4], .little);
    result.public_outputs = std.mem.readInt(u32, fields[4..8], .little);
    result.public_inputs = std.mem.readInt(u32, fields[8..12], .little);
    result.private_inputs = std.mem.readInt(u32, fields[12..16], .little);
    result.labels = std.mem.readInt(u64, fields[16..24], .little);
    const count = std.mem.readInt(u32, fields[24..28], .little);
    const rows = try arena.alloc(Row, count);
    const c = constraints orelse return error.InvalidCircuit;
    var position: usize = 0;
    for (rows) |*row| {
        for (row) |*factor| {
            const terms = try arena.alloc(Term, std.mem.readInt(u32, c[position..][0..4], .little));
            position += 4;
            for (terms) |*term| {
                term.wire = std.mem.readInt(u32, c[position..][0..4], .little);
                term.coefficient = c[position + 4 ..][0..32].*;
                position += 36;
            }
            factor.* = terms;
        }
    }
    result.rows = rows;
    const l = labels orelse return error.InvalidCircuit;
    const map = try arena.alloc(u64, result.wires);
    for (map, 0..) |*label, index| label.* = std.mem.readInt(u64, l[index * 8 ..][0..8], .little);
    result.wire_to_label = map;
    return result;
}

const Sym = struct { label: u64, wire: i64, node: u64, name: []const u8 };

fn parseSym(arena: std.mem.Allocator, bytes: []const u8) ![]const Sym {
    var list: std.ArrayList(Sym) = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, ',');
        try list.append(arena, .{
            .label = try std.fmt.parseInt(u64, parts.next() orelse return error.InvalidCircuit, 10),
            .wire = try std.fmt.parseInt(i64, parts.next() orelse return error.InvalidCircuit, 10),
            .node = try std.fmt.parseInt(u64, parts.next() orelse return error.InvalidCircuit, 10),
            .name = parts.rest(),
        });
    }
    return list.items;
}

// ------------------------------------------------------------------ comparison

fn sameFactor(actual: api.LinearCombination, expected: []const Term) bool {
    if (actual.terms.len != expected.len) return false;
    for (actual.terms) |term| {
        const found = for (expected) |candidate| {
            if (candidate.wire == term.signal.index()) break candidate;
        } else return false;
        if (!std.mem.eql(u8, &found.coefficient, &term.coefficient.little_endian)) return false;
    }
    return true;
}

/// Null when the raw circuit is the `--O0` capture exactly, else the first difference.
fn difference(arena: std.mem.Allocator, circuit: api.RawCircuit, golden: Decoded, symbols: []const Sym) !?[]const u8 {
    if (golden.labels != circuit.label_count or golden.wires != circuit.label_count)
        return try std.fmt.allocPrint(arena, "labels {d} vs golden {d}", .{ circuit.label_count, golden.labels });
    if (golden.public_outputs != circuit.public_outputs or golden.public_inputs != circuit.public_inputs or golden.private_inputs != circuit.private_inputs)
        return "header interface counts differ";
    for (golden.wire_to_label, 0..) |label, wire| if (label != wire) return "O0 wire map is not the identity";
    for (golden.rows, 0..) |expected, index| {
        if (index >= circuit.constraints.len) return try std.fmt.allocPrint(arena, "row {d} missing ({d} vs golden {d})", .{ index, circuit.constraints.len, golden.rows.len });
        const row = circuit.constraints[index];
        for ([_]api.LinearCombination{ row.a, row.b, row.c }, expected, "abc") |actual, terms, name| {
            if (!sameFactor(actual, terms)) return try std.fmt.allocPrint(arena, "row {d} factor {c} differs", .{ index, name });
        }
    }
    if (circuit.constraints.len != golden.rows.len) return try std.fmt.allocPrint(arena, "rows {d} vs golden {d}", .{ circuit.constraints.len, golden.rows.len });
    if (symbols.len + 1 != circuit.signals.len) return try std.fmt.allocPrint(arena, "symbols {d} vs signals {d}", .{ symbols.len, circuit.signals.len });
    for (symbols, circuit.signals[1..]) |symbol, signal| {
        if (symbol.label != signal.label or symbol.wire != @as(i64, @intCast(signal.id.index())) or symbol.node != signal.instance.index() or !std.mem.eql(u8, symbol.name, signal.name))
            return try std.fmt.allocPrint(arena, "symbol {d},{d},{d},{s} vs {d},{d},{d},{s}", .{ symbol.label, symbol.wire, symbol.node, symbol.name, signal.label, signal.id.index(), signal.instance.index(), signal.name });
    }
    return null;
}

/// Kinds, protected signals and the witness plan agree with the circuit.
fn checkProducts(elaborated: api.Elaborated) !void {
    const circuit = elaborated.circuit;
    for (circuit.signals, 0..) |signal, index| try testing.expectEqual(index, signal.id.index());
    try testing.expectEqual(.constant, circuit.signals[0].kind);
    var expected: u32 = 1;
    for (circuit.signals[1..], 1..) |signal, index| {
        const kind: @FieldType(api.Signal, "kind") = if (index <= circuit.public_outputs)
            .public_output
        else if (index <= circuit.public_outputs + circuit.public_inputs)
            .public_input
        else if (index <= circuit.public_outputs + circuit.public_inputs + circuit.private_inputs)
            .private_input
        else
            .internal;
        try testing.expectEqual(kind, signal.kind);
        expected += @intFromBool(kind == .public_output or kind == .public_input);
    }
    try testing.expectEqual(@as(usize, expected), circuit.protected_signals.len);
    for (circuit.protected_signals, 0..) |signal, index| try testing.expectEqual(index, signal.index());
    for (circuit.constraints) |row| {
        try row.a.validate();
        try row.b.validate();
        try row.c.validate();
    }
    var rejection: api.witness.Rejection = undefined;
    witness_plan.validate(testing.allocator, elaborated.witness, &rejection) catch |err| {
        std.debug.print("plan rejected: {s}\n", .{@tagName(rejection.reason)});
        return err;
    };
    try testing.expectEqual(@as(u64, elaborated.witness.signal_count), circuit.label_count);
    try testing.expectEqual(@as(usize, circuit.public_inputs + circuit.private_inputs), elaborated.witness.input_signals.len);
    for (elaborated.witness.input_signals, 0..) |signal, index| try testing.expectEqual(1 + circuit.public_outputs + index, signal.index());
}

const accepted = [_][]const u8{
    "alias_graph",            "cancellation_zero", "components_simple", "constants_folding",           "io_private_only",
    "io_public_outputs_only", "linear_quadratic",  "numbering_65536",   "probe_conflicting_constants", "public_private_io",
};

test "foundation programs elaborate to the O0 captures exactly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failures: usize = 0;
    for (accepted) |case| {
        var report: lane.Report = undefined;
        var result = elaborate(testing.allocator, try readCapture(arena, case, "sources/main.circom"), &report) catch |err| {
            std.debug.print("{s}: {s} {s}: {s}\n", .{ case, @errorName(err), @tagName(report.code), report.diagnostic.message });
            failures += 1;
            continue;
        };
        defer result.deinit();
        const golden = try decodeR1cs(arena, try readCapture(arena, case, "out/main.r1cs"));
        const symbols = try parseSym(arena, try readCapture(arena, case, "out/main.sym"));
        if (try difference(arena, result.value.circuit, golden, symbols)) |what| {
            std.debug.print("O0 mismatch {s}: {s}\n", .{ case, what });
            failures += 1;
        }
        errdefer std.debug.print("case {s}\n", .{case});
        try checkProducts(result.value);
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

const Rejection = struct { case: []const u8, code: lane.Code, at: []const u8 };

/// Classifications, codes and spans from the captured stderr of each `--O0` run.
const rejected = [_]Rejection{
    .{ .case = "reject_dimension_mismatch", .code = .mismatched_dimensions, .at = "o <== a" },
    .{ .case = "reject_index_out_of_bounds", .code = .out_of_bounds, .at = "a[2]" },
    .{ .case = "reject_nonquadratic", .code = .non_quadratic, .at = "o <== a * b * c" },
    .{ .case = "reject_unknown_division", .code = .non_quadratic, .at = "o <== a \\ b" },
};

test "constraint-generation rejections match the reference reports" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (rejected) |expected| {
        errdefer std.debug.print("case {s}\n", .{expected.case});
        const source = try readCapture(arena, expected.case, "sources/main.circom");
        var report: lane.Report = undefined;
        try testing.expectError(error.InvalidSource, elaborate(testing.allocator, source, &report));
        try testing.expectEqual(expected.code, report.code);
        try testing.expectEqualStrings("T3001", report.code.reference());
        try testing.expectEqual(lane.Code.Stage.constraint_generation, report.code.stage());
        try testing.expectEqual(.invalid_source, report.diagnostic.kind);
        const span = report.diagnostic.span.?;
        try testing.expectEqualStrings(expected.at, source[span.start..span.end]);
        const stderr = try readCapture(arena, expected.case, "capture/stderr");
        try testing.expect(std.mem.indexOf(u8, stderr, "error[T3001]") != null);
        try testing.expect(std.mem.indexOf(u8, stderr, report.code.message()) != null);
    }
}
