const std = @import("std");
const api = @import("api");
const lane = @import("lane");
const semantic = @import("semantic");
const witness_plan = @import("witness_plan");
const lexer = @import("lexer");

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
    var tokens = try lexer.tokenize(allocator, src);
    defer tokens.deinit();
    var checked: semantic.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var typed = semantic.check(allocator, &.{src}, &.{tokens.value}, &checked) catch |err| {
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
    "alias_graph",            "arith_compound",    "cancellation_zero",       "components_simple",           "constants_folding", "io_private_only",
    "io_public_outputs_only", "linear_quadratic",  "numbering_65536",         "probe_conflicting_constants", "public_private_io", "alias_cancellation",
    "alias_cross_component",  "alias_cross_cycle", "alias_protected_cluster",
};

test "foundation programs elaborate to the O0 captures exactly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failures: usize = 0;
    for (accepted) |case| {
        var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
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

// ------------------------------------------------------------------ witness plans compute the circuit

/// Test-only interpreter of the plan contract (B23 is not implemented yet): children run when their
/// input counter reaches zero, or at creation without inputs.
const Machine = struct {
    gpa: std.mem.Allocator,
    plan: api.witness.Plan,
    values: []?api.FieldElement,
    remaining: []u32,

    const Error = error{ OutOfMemory, Unassigned, CheckFailed } || api.Failure;

    fn signal(self: *Machine, instance: api.witness.Instance, ref: api.witness.SignalRef) api.SignalId {
        std.debug.assert(ref.index == null);
        const owner = switch (ref.owner) {
            .self => instance,
            .component => |slot| self.plan.instances[instance.components[slot.index()].index()],
        };
        return owner.signals[ref.offset];
    }

    fn run(self: *Machine, id: api.InstanceId) Error!void {
        const instance = self.plan.instances[id.index()];
        const body = self.plan.bodies[instance.body.index()];
        const registers = try self.gpa.alloc(api.FieldElement, body.registers);
        defer self.gpa.free(registers);
        const locals = try self.gpa.alloc(api.FieldElement, body.locals);
        defer self.gpa.free(locals);
        try self.block(instance, body, registers, locals, 0);
    }

    fn block(self: *Machine, instance: api.witness.Instance, body: api.witness.Body, registers: []api.FieldElement, locals: []api.FieldElement, id: usize) Error!void {
        for (body.blocks[id]) |instruction| switch (instruction) {
            .constant => |op| registers[op.result.index()] = op.value,
            .load_local => |op| registers[op.result.index()] = locals[op.local.index()],
            .store_local => |op| locals[op.local.index()] = registers[op.value.index()],
            .load_signal => |op| registers[op.result.index()] = self.values[self.signal(instance, op.signal).index()] orelse return error.Unassigned,
            .store_signal => |op| {
                self.values[self.signal(instance, op.signal).index()] = registers[op.value.index()];
                if (op.trigger == .none) continue;
                const child = instance.components[op.signal.owner.component.index()];
                self.remaining[child.index()] -= 1;
                if (self.remaining[child.index()] == 0 and op.trigger != .not_last) try self.run(child);
            },
            .unary => |op| registers[op.result.index()] = try @import("field").unary(op.opcode.operator(), registers[op.operand.index()]),
            .binary => |op| registers[op.result.index()] = try @import("field").binary(op.opcode.operator(), registers[op.left.index()], registers[op.right.index()]),
            .check_constraint => |op| if (!std.meta.eql(registers[op.left.index()], registers[op.right.index()])) return error.CheckFailed,
            .assert => |op| if (std.mem.allEqual(u8, &registers[op.condition.index()].little_endian, 0)) return error.CheckFailed,
            .branch => |op| {
                if (!std.mem.allEqual(u8, &registers[op.condition.index()].little_endian, 0))
                    try self.block(instance, body, registers, locals, op.then.index())
                else if (op.otherwise) |other| try self.block(instance, body, registers, locals, other.index());
            },
            .loop, .call, .@"return" => unreachable,
            .create_component => |op| {
                const child = instance.components[op.slot.index()];
                const inputs = self.plan.bodies[self.plan.instances[child.index()].body.index()].inputCount();
                self.remaining[child.index()] = inputs;
                if (inputs == 0) try self.run(child);
            },
            .log => {},
        };
    }
};

fn combination(values: []const ?api.FieldElement, terms: api.LinearCombination) !api.FieldElement {
    const field = @import("field");
    var sum = try field.parse("0", 10);
    for (terms.terms) |term| {
        const value = values[term.signal.index()] orelse return error.Unassigned;
        sum = try field.binary(.add, sum, try field.binary(.mul, term.coefficient, value));
    }
    return sum;
}

/// Runs the plan on `inputs` and checks every raw row `A*B - C = 0`.
fn satisfies(elaborated: api.Elaborated, inputs: []const u64) !void {
    const field = @import("field");
    const plan = elaborated.witness;
    const values = try testing.allocator.alloc(?api.FieldElement, plan.signal_count);
    defer testing.allocator.free(values);
    @memset(values, null);
    values[0] = try field.parse("1", 10);
    for (plan.input_signals, 0..) |signal, index| {
        var digits: [24]u8 = undefined;
        values[signal.index()] = try field.parse(try std.fmt.bufPrint(&digits, "{d}", .{inputs[index % inputs.len]}), 10);
    }
    const remaining = try testing.allocator.alloc(u32, plan.instances.len);
    defer testing.allocator.free(remaining);
    var machine: Machine = .{ .gpa = testing.allocator, .plan = plan, .values = values, .remaining = remaining };
    try machine.run(plan.main);
    for (elaborated.circuit.constraints) |row| {
        const product = try field.binary(.mul, try combination(values, row.a), try combination(values, row.b));
        try testing.expectEqual(try combination(values, row.c), product);
    }
}

test "witness plans compute assignments that satisfy the raw rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (accepted) |case| {
        errdefer std.debug.print("case {s}\n", .{case});
        var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
        var result = try elaborate(testing.allocator, try readCapture(arena, case, "sources/main.circom"), &report);
        defer result.deinit();
        if (std.mem.eql(u8, case, "probe_conflicting_constants")) {
            // `fixed <== 1; fixed === 2;` is unsatisfiable; the plan's check fails.
            try testing.expectError(error.CheckFailed, satisfies(result.value, &.{ 3, 7, 11 }));
            continue;
        }
        // linear_quadratic constrains its inputs: `a * c === b + a * b`; alias_cross_cycle: `p1 === p2`.
        const inputs: []const u64 = if (std.mem.eql(u8, case, "linear_quadratic"))
            &.{ 3, 3, 4 }
        else if (std.mem.eql(u8, case, "alias_cross_cycle"))
            &.{ 3, 3, 7 }
        else
            &.{ 3, 7, 11, 13 };
        try satisfies(result.value, inputs);
    }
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
        var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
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

// ------------------------------------------------------------------ targeted cases
// Expectations below transcribe execute.rs, executed_template.rs and dag/src/lib.rs at the pinned revision;
// they are reading-derived until B22 captures them.

fn names(circuit: api.RawCircuit, buffer: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (circuit.signals[1..]) |signal| try writer.print("{d}:{s} ", .{ signal.instance.index(), signal.name });
    return writer.buffered();
}

fn expectNames(source: []const u8, expected: []const u8) !void {
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var result = try elaborate(testing.allocator, source, &report);
    defer result.deinit();
    try checkProducts(result.value);
    try satisfies(result.value, &.{ 3, 7, 11, 13 });
    var buffer: [2048]u8 = undefined;
    try testing.expectEqualStrings(expected, try names(result.value.circuit, &buffer));
}

test "subcomponents follow name and index order; nodes follow completion order" {
    // `b` runs first (node 0) but `a` sorts first; c[10] reuses a's node; c[2] sorts before c[10] by index
    // vector.
    try expectNames(
        \\template P() { signal input i; signal output o; o <== i; }
        \\template S(k) { signal input i; signal output o; o <== k * i; }
        \\template Main() {
        \\    signal input x;
        \\    signal output y;
        \\    component b = P();
        \\    component a = S(2);
        \\    component c[11];
        \\    c[10] = S(2);
        \\    c[2] = S(5);
        \\    b.i <== x;
        \\    a.i <== b.o;
        \\    c[10].i <== a.o;
        \\    c[2].i <== c[10].o;
        \\    y <== c[2].o;
        \\}
        \\component main = Main();
    , "3:main.y 3:main.x 1:main.a.o 1:main.a.i 0:main.b.o 0:main.b.i 2:main.c[2].o 2:main.c[2].i 1:main.c[10].o 1:main.c[10].i ");
}

test "nested components number depth first with their intermediates" {
    try expectNames(
        \\template In() { signal input x; signal t; signal output y; t <== x * x; y <== t + 1; }
        \\template Mid() { signal input x; signal output y; component n = In(); n.x <== x; signal s; s <== n.y; y <== s; }
        \\template Main() { signal input a; signal output b; signal m; component k = Mid(); k.x <== a; m <== k.y; b <== m; }
        \\component main {public [a]} = Main();
    , "2:main.b 2:main.a 2:main.m 1:main.k.y 1:main.k.x 1:main.k.s 0:main.k.n.y 0:main.k.n.x 0:main.k.n.t ");
}

test "main lists public inputs before private ones, each in declaration order" {
    try expectNames(
        \\template T() {
        \\    signal input p;
        \\    signal input q[2];
        \\    signal output o;
        \\    signal input r;
        \\    o <== p + q[0] + q[1] + r;
        \\}
        \\component main {public [r, p]} = T();
    , "0:main.o 0:main.p 0:main.r 0:main.q[0] 0:main.q[1] ");
}

fn render(allocator: std.mem.Allocator, plan: api.witness.Plan) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    try witness_plan.write(&writer.writer, plan);
    return writer.toOwnedSlice();
}

test "witness plan mirrors statements, triggers and slots" {
    const source =
        \\template M() { signal input a; signal input b; signal output c; c <== a * b; }
        \\template Main() {
        \\    signal input x;
        \\    signal output z;
        \\    var k = 3;
        \\    component m = M();
        \\    m.a <== x;
        \\    m.b <-- k;
        \\    z <== m.c;
        \\    z === m.c;
        \\    assert(k == 3);
        \\}
        \\component main = Main();
    ;
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var result = try elaborate(testing.allocator, source, &report);
    defer result.deinit();
    try checkProducts(result.value);
    const text = try render(testing.allocator, result.value.witness);
    defer testing.allocator.free(text);
    // Spans vary with the source; compare the instruction shapes in order.
    const expected = [_][]const u8{
        "plan signals=6 main=i0 inputs=[s2] constraint_checks=enforce",
        "body b0 \"M\" template=t0",
        "  signals [output input input]",
        "body b1 \"Main\" template=t1",
        "  signals [output input]",
        "  slots [b0]",
        "create c0",
        "store.constrained c0[1] = r",
        "trigger=not_last",
        "store.witness c0[2] = r",
        "trigger=last",
        "check_constraint ",
        "assert ",
        "instance i0 body=b1 signals=[s1 s2] components=[i1]",
        "instance i1 body=b0 signals=[s3 s4 s5] components=[]",
    };
    var from: usize = 0;
    for (expected) |fragment| {
        const found = std.mem.indexOfPos(u8, text, from, fragment) orelse {
            std.debug.print("missing {s} in\n{s}\n", .{ fragment, text });
            return error.TestUnexpectedResult;
        };
        from = found + fragment.len;
    }
    // `m.b <-- k` adds no row; `c <== a * b`, `m.a <== x`, `z <== m.c` and `z === m.c` do.
    try testing.expectEqual(@as(usize, 4), result.value.circuit.constraints.len);
}

test "unknown conditions branch the witness and only allow witness assignments" {
    const source =
        \\template T() {
        \\    signal input a;
        \\    signal output o;
        \\    signal inv;
        \\    var v = 0;
        \\    if (a == 0) { inv <-- 0; v = 1; } else { inv <-- 1 / a; }
        \\    o <-- a != 0 ? v : 2;
        \\    o * a === inv;
        \\}
        \\component main = T();
    ;
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var result = try elaborate(testing.allocator, source, &report);
    defer result.deinit();
    try checkProducts(result.value);
    try testing.expectEqual(@as(usize, 1), result.value.circuit.constraints.len);
    const text = try render(testing.allocator, result.value.witness);
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "branch "));
}

test "repeated specializations share one node and body" {
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var result = try elaborate(testing.allocator,
        \\template S(k) { signal input i; signal output o; o <== k * i; }
        \\template Main() {
        \\    signal input x;
        \\    signal output y;
        \\    component p = S(3);
        \\    component q = S(3);
        \\    component r = S(4);
        \\    p.i <== x; q.i <== p.o; r.i <== q.o; y <== r.o;
        \\}
        \\component main = Main();
    , &report);
    defer result.deinit();
    try checkProducts(result.value);
    const plan = result.value.witness;
    try testing.expectEqual(@as(usize, 3), plan.bodies.len);
    try testing.expectEqual(@as(usize, 4), plan.instances.len);
    try testing.expectEqual(plan.instances[1].body, plan.instances[2].body);
    try testing.expect(plan.instances[1].body != plan.instances[3].body);
    try testing.expectEqual(@as(usize, 7), result.value.circuit.constraints.len);
}

const Expected = struct { source: []const u8, code: lane.Code, at: []const u8 };

fn expectRejected(case: Expected) !void {
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    const result = elaborate(testing.allocator, case.source, &report);
    if (result) |value| {
        var owned = value;
        owned.deinit();
        return error.TestExpectedError;
    } else |err| {
        if (report.code != case.code) std.debug.print("expected {s}, got {s}\n", .{ @tagName(case.code), @tagName(report.code) });
        try testing.expectEqual(error.InvalidSource, err);
        try testing.expectEqual(case.code, report.code);
        try testing.expectEqualStrings("T3001", report.code.reference());
        const span = report.diagnostic.span.?;
        try testing.expectEqualStrings(case.at, case.source[span.start..span.end]);
    }
}

test "runtime errors carry the reference report and span" {
    const cases = [_]Expected{
        .{ .source = "template T() { signal input a; signal output o[2]; var i = 0; o[i] <== a; o[0] <== a; o[1] <== a; } component main = T();", .code = .signal_assigned_twice, .at = "o[0] <== a" },
        .{ .source = "template T() { signal input a; signal output o[2]; o[2] <== a; o[0] <== a; o[1] <== a; } component main = T();", .code = .out_of_bounds, .at = "o[2] <== a" },
        .{ .source = "template T() { signal input a; signal output o; o <== a; o * o === a * a * a; } component main = T();", .code = .non_quadratic, .at = "o * o === a * a * a;" },
        .{ .source = "template T() { signal input a; signal output o; assert(1 == 2); o <== a; } component main = T();", .code = .false_assert, .at = "assert(1 == 2);" },
        .{ .source = "template T() { signal input a; signal output o; var z = 0; o <== a / z; } component main = T();", .code = .division_by_zero, .at = "a / z" },
        .{ .source = "template T() { signal input a; signal output o; o <== a + 1 \\ 0; } component main = T();", .code = .division_by_zero, .at = "1 \\ 0" },
        .{ .source = "template P() { signal input i; signal output o; o <== i; } template T() { signal input a; signal output o; component p = P(); o <== p.o; p.i <== a; } component main = T();", .code = .missing_inputs, .at = "p.o" },
        .{ .source = "template P() { signal input i; signal output o; o <== i; } template T() { signal input a; signal output o; component p = P(); o <== a; } component main = T();", .code = .unassigned_component_inputs, .at = "component p = P()" },
        .{ .source = "template T() { signal input a; signal output o; signal t; o <== t; t <== a; } component main = T();", .code = .uninitialized_signal, .at = "t" },
        .{ .source = "template P() { signal input i; signal output o; o <== i; } template T() { signal input a; signal output o; component p; var f = 0; if (f == 1) { p = P(); p.i <== a; } o <== p.o; } component main = T();", .code = .uninitialized_component, .at = "p.o" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.source});
        try expectRejected(case);
    }
}

test "known arithmetic errors match the B04 division probes" {
    // Loop-free forms of reject_field_div_zero, reject_int_div_zero and probe_shift_left_2pow64, whose
    // captures report T3001 "Division by zero" at the operation.
    const cases = [_]Expected{
        .{ .source = "template T() { signal input x; signal output o[1]; var k[1]; k[0] = 5 / 0; o[0] <== k[0] * x; } component main = T();", .code = .division_by_zero, .at = "5 / 0" },
        .{ .source = "template T() { signal input x; signal output o[1]; var k[1]; k[0] = 5 \\ 0; o[0] <== k[0] * x; } component main = T();", .code = .division_by_zero, .at = "5 \\ 0" },
        .{ .source = "template T() { signal input x; signal output o[1]; var k[1]; k[0] = 3 << 18446744073709551616; o[0] <== k[0] * x; } component main = T();", .code = .division_by_zero, .at = "3 << 18446744073709551616" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.source});
        try expectRejected(case);
    }
    // probe_mod_zero crashes the reference (exit 101); it is rejected without a reference report code.
    const source = "template T() { signal input x; signal output o[1]; var k[1]; k[0] = 5 % 0; o[0] <== k[0] * x; } component main = T();";
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    try testing.expectError(error.InvalidSource, elaborate(testing.allocator, source, &report));
    try testing.expectEqual(lane.Code.remainder_by_zero, report.code);
    try testing.expectEqualStrings("", report.code.reference());
}

test "unsupported shapes fail explicitly" {
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    try testing.expectError(error.UnsupportedFeature, elaborate(testing.allocator,
        \\template T() { signal input a[2]; signal input i; signal output o; o <-- a[i]; o * o === o * o; }
        \\component main = T();
    , &report));
    try testing.expectEqual(lane.Code.unsupported_feature, report.code);
    try testing.expectEqual(.unsupported, report.diagnostic.kind);
    try testing.expectEqualStrings("", report.code.reference());
}

test "an uninitialized scalar variable is zero, so it keeps constraints quadratic" {
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var result = try elaborate(testing.allocator,
        \\template T() { signal input a; signal output o; var x; o <== a * x + 1; }
        \\component main = T();
    , &report);
    defer result.deinit();
    // `o - 1 = 0`: the product folds away with `x = 0`.
    try testing.expectEqual(@as(usize, 1), result.value.circuit.constraints.len);
    try testing.expectEqual(@as(usize, 0), result.value.circuit.constraints[0].a.terms.len);
}

test "elaboration is deterministic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = try readCapture(arena_state.allocator(), "components_simple", "sources/main.circom");
    var report: lane.Report = .{ .code = .malformed_program, .diagnostic = .{ .kind = .invalid_source, .span = null, .message = "" } };
    var first = try elaborate(testing.allocator, source, &report);
    defer first.deinit();
    var second = try elaborate(testing.allocator, source, &report);
    defer second.deinit();
    const a = try render(testing.allocator, first.value.witness);
    defer testing.allocator.free(a);
    const b = try render(testing.allocator, second.value.witness);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings(a, b);
    try testing.expectEqual(first.value.circuit.constraints.len, second.value.circuit.constraints.len);
    for (first.value.circuit.signals, second.value.circuit.signals) |x, y| try testing.expectEqualStrings(x.name, y.name);
}

test "laterWire finds the template each body assigns a component name, the same once remembered" {
    const source =
        \\template A() { signal input x[2]; }
        \\template B() { signal input y; }
        \\template P() { component c; c = A(); }
        \\template Q(n) { component c; if (n == 1) { c = A(); } else { c = B(); } }
        \\component main = P();
    ;
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = source };
    var tokens = try lexer.tokenize(testing.allocator, src);
    defer tokens.deinit();
    var typed = try semantic.check(testing.allocator, &.{src}, &.{tokens.value}, null);
    defer typed.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ex: lane.Executor = .{ .scratch = arena.allocator(), .program = typed.value.program, .report = null };
    _ = try ex.prepare();
    const named = struct {
        fn id(executor: *lane.Executor, text: []const u8) !api.NameId {
            for (executor.program.names, 0..) |name, index| {
                if (std.mem.eql(u8, name, text)) return executor.canon(try api.NameId.fromIndex(index), null);
            }
            return error.TestUnexpectedResult;
        }
    };
    const c = try named.id(&ex, "c");
    const x = try named.id(&ex, "x");
    const y = try named.id(&ex, "y");
    var p: lane.Frame = .{ .template = ex.templateNamed(try named.id(&ex, "P")).?, .params = &.{}, .public = &.{}, .is_main = false };
    var q: lane.Frame = .{ .template = ex.templateNamed(try named.id(&ex, "Q")).?, .params = &.{}, .public = &.{}, .is_main = false };
    for (0..2) |_| {
        // `c` of P is an A; `c` of Q is a B, the last call of its branches.
        const in_p = (try ex.laterWire(&p, c, &.{x})).?;
        try testing.expectEqual(@as(usize, 1), in_p.dimensions.len);
        try testing.expect(!in_p.bus);
        try testing.expect(try ex.laterWire(&p, c, &.{y}) == null);
        try testing.expectEqual(@as(usize, 0), (try ex.laterWire(&q, c, &.{y})).?.dimensions.len);
        try testing.expect(try ex.laterWire(&q, c, &.{x}) == null);
        try testing.expect(try ex.laterWire(&q, x, &.{y}) == null);
    }
    try testing.expectEqual(@as(u32, 2), ex.assigned.count());
    try testing.expectEqual(@as(u32, 2), ex.walked.count());
}

test "a frame finds what a linear scan finds through shadowing and truncation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var frame: lane.Frame = .{ .template = 0, .params = &.{}, .public = &.{}, .is_main = false };
    var prng: std.Random.DefaultPrng = .init(13);
    const random = prng.random();
    for (0..20_000) |step| {
        switch (random.uintLessThan(u8, 8)) {
            0 => frame.truncate(random.uintLessThan(usize, frame.symbols.items.len + 1)),
            else => try frame.declare(gpa, .{ .name = @fromBackingInt(random.uintLessThan(u32, 300)), .data = .{ .signal = @intCast(step) } }),
        }
        const name: api.NameId = @fromBackingInt(random.uintLessThan(u32, 300));
        var expected: ?usize = null;
        var index = frame.symbols.items.len;
        while (index > 0) {
            index -= 1;
            if (frame.symbols.items[index].name == name) {
                expected = index;
                break;
            }
        }
        const found = frame.find(name);
        try testing.expectEqual(expected, if (found) |symbol| symbol - frame.symbols.items.ptr else null);
    }
}

test "an anonymous component array grows in amortised steps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ex: lane.Executor = .{ .scratch = arena.allocator(), .program = undefined, .report = null };
    var component: lane.execute.Component = .{ .name = @fromBackingInt(0), .dims = &.{}, .cells = &.{}, .anonymous = true };
    component.dims = &component.length;
    const count = 100_000;
    for (0..count) |index| {
        try ex.reserveAnonymous(&component, &.{index});
        try testing.expectEqual(index + 1, component.cells.len);
        try testing.expectEqualSlices(usize, &.{index + 1}, component.dims);
        try testing.expect(component.cells[index].node == null);
        component.cells[index].slot = @intCast(index);
    }
    for (component.cells, 0..) |cell, index| try testing.expectEqual(@as(u32, @intCast(index)), cell.slot);
    // One cell at a time would allocate about count * count / 2 cells.
    try testing.expect(arena.queryCapacity() < 8 * count * @sizeOf(lane.execute.ComponentCell));
}

fn elaborateTyped(allocator: std.mem.Allocator, typed: api.TypedProgram) !void {
    var result = try lane.elaborate(allocator, typed);
    result.deinit();
}

test "allocation failures propagate" {
    const source =
        \\template P(k) { signal input i; signal output o; o <== k * i * i; }
        \\template T() { signal input a; signal output o; component p = P(2); p.i <== a; o <== p.o; }
        \\component main = T();
    ;
    const src: api.Source = .{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = source };
    var tokens = try lexer.tokenize(testing.allocator, src);
    defer tokens.deinit();
    var typed = try semantic.check(testing.allocator, &.{src}, &.{tokens.value}, null);
    defer typed.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, elaborateTyped, .{typed.value});
}
