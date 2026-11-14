//! B33 lane tests: the generated Montgomery field against B03's language operations, generation
//! determinism and fail-closed rejections, and a few generated projects built (Debug) and run against
//! the interpreter. `zig build codegen-zig` runs the full ReleaseFast sweep.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const lane = @import("lane");
const field = @import("field");
const harness = @import("harness.zig");
const codegen_options = @import("codegen_options");

const testing = std.testing;
const mont = lane.field;
const p = api.field_modulus;
const Opcode = api.witness.Opcode;

test "registration is enabled" {
    try lane.checkSupport();
}

fn element(value: u256) api.FieldElement {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .little);
    return .{ .little_endian = bytes };
}

fn residue(value: api.FieldElement) u256 {
    return std.mem.readInt(u256, &value.little_endian, .little);
}

/// The interpreter's result for `opcode`, or null where it faults with division by zero.
fn reference(opcode: Opcode, a: u256, b: u256) ?u256 {
    const result = if (opcode.unary())
        field.unary(opcode.operator(), element(a))
    else
        field.binary(opcode.operator(), element(a), element(b));
    return residue(result catch |err| switch (err) {
        error.DivisionByZero => if (opcode == .shl or opcode == .shr or opcode == .div) return 0 else return null,
        else => unreachable,
    });
}

/// The generated code's result for `opcode`, through Montgomery form.
fn generated(opcode: Opcode, a: u256, b: u256) ?u256 {
    const x = mont.toMont(a);
    const y = mont.toMont(b);
    const result = switch (opcode) {
        .add => mont.add(x, y),
        .sub => mont.sub(x, y),
        .mul => mont.mul(x, y),
        .div => mont.div(x, y) catch return null,
        .pow => mont.power(x, y),
        .neg => mont.neg(x),
        .int_div => mont.intDiv(x, y) catch return null,
        .mod => mont.mod(x, y) catch return null,
        .shl => mont.shl(x, y),
        .shr => mont.shr(x, y),
        .bit_and => mont.bitAnd(x, y),
        .bit_or => mont.bitOr(x, y),
        .bit_xor => mont.bitXor(x, y),
        .complement => mont.complement(x),
        .eq => mont.eq(x, y),
        .ne => mont.ne(x, y),
        .lt => mont.lt(x, y),
        .le => mont.le(x, y),
        .gt => mont.gt(x, y),
        .ge => mont.ge(x, y),
        .bool_and => mont.boolAnd(x, y),
        .bool_or => mont.boolOr(x, y),
        .bool_not => mont.boolNot(x),
    };
    return mont.fromMont(result);
}

test "every opcode agrees with the interpreter's field operations" {
    const half = p / 2;
    const edges = [_]u256{ 0, 1, 2, 3, 7, 64, 253, 254, 255, 256, 1 << 64, (1 << 64) - 1, half - 1, half, half + 1, p - 1, p - 2, p - 254, p - 64, (1 << 253) + 5, ((1 << 254) - 1 - (1 << 200)) % p };
    var prng: std.Random.DefaultPrng = .init(0x8f3a_11c2);
    const random = prng.random();
    var values: [edges.len + 24]u256 = undefined;
    @memcpy(values[0..edges.len], &edges);
    for (values[edges.len..]) |*value| value.* = random.int(u256) % p;
    var checked: usize = 0;
    for (std.meta.tags(Opcode)) |opcode| {
        for (values) |a| for (values) |b| {
            const want = reference(opcode, a, b);
            const got = generated(opcode, a, b);
            if (want != got) {
                std.debug.print("{t}({d}, {d}): interpreter {?d}, generated {?d}\n", .{ opcode, a, b, want, got });
                return error.TestUnexpectedResult;
            }
            checked += 1;
        };
    }
    try testing.expect(checked > 0);
}

const sample =
    \\pragma circom 2.2.3;
    \\function sq(x) { return x * x; }
    \\template Inner() {
    \\    signal input a;
    \\    signal output b;
    \\    signal t;
    \\    t <-- sq(a);
    \\    t === a * a;
    \\    b <== t + sq(3);
    \\}
    \\template Outer(n) {
    \\    signal input in[n];
    \\    signal output out;
    \\    component c[n];
    \\    var sum = 0;
    \\    for (var i = 0; i < n; i++) {
    \\        c[i] = Inner();
    \\        c[i].a <== in[i];
    \\        sum += c[i].b;
    \\    }
    \\    assert(in[0] != 5);
    \\    out <== sum;
    \\}
    \\component main = Outer(3);
;

fn sampleSources() [1]api.Source {
    return .{.{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = sample }};
}

test "generation is deterministic and lays out the project" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const sources = sampleSources();
    const prepared = try harness.prepare(arena_state.allocator(), &sources, .O1, "sample");
    try testing.expect(!prepared.nondeterministic);
    try testing.expectEqualStrings("sample_zig", prepared.project.directory);
    const paths = [_][]const u8{ "build.zig", "build.zig.zon", "src/main.zig", "src/root.zig", "src/runtime.zig", "src/field.zig", "src/io/api.zig", "src/io/input.zig", "src/io/wtns.zig", "src/circuit.zig" };
    try testing.expectEqual(paths.len, prepared.project.files.len);
    for (paths, prepared.project.files) |path, file| try testing.expectEqualStrings(path, file.path);
    const circuit = prepared.project.files[paths.len - 1].bytes;
    // Components are direct calls, functions native functions, and constants Montgomery literals.
    try testing.expect(std.mem.indexOf(u8, circuit, "try body_") != null);
    try testing.expect(std.mem.indexOf(u8, circuit, "fn func_0(") != null);
    try testing.expect(std.mem.indexOf(u8, circuit, "0x") != null);
}

test "requests the generator cannot represent fail closed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sources = sampleSources();
    const compiled = try circom.compileSources(arena, &sources, .{}, null, null);
    const elaborated = try circom.elaborateSourcesWith(arena, &sources, null, &circom.registered_features);
    const good: lane.Request = .{ .plan = elaborated.value.witness, .signals = elaborated.value.circuit.signals, .wire_signals = compiled.value.wire_signals };
    var rejection: lane.Rejection = undefined;

    var broken = good;
    broken.plan.main = @fromBackingInt(@intCast(broken.plan.instances.len));
    try testing.expectError(error.InvalidCircuit, lane.generateZig(arena, broken, "x", &rejection));
    try testing.expectEqual(lane.Reason.invalid_plan, rejection.reason);
    try testing.expect(rejection.plan != null);

    var no_inputs = good;
    no_inputs.signals = &.{};
    try testing.expectError(error.InvalidCircuit, lane.generateZig(arena, no_inputs, "x", &rejection));
    try testing.expectEqual(lane.Reason.inputs_mismatch, rejection.reason);

    var no_wires = good;
    no_wires.wire_signals = &.{};
    try testing.expectError(error.InvalidCircuit, lane.generateZig(arena, no_wires, "x", &rejection));
    try testing.expectEqual(lane.Reason.invalid_wires, rejection.reason);
}

test "generated projects build and match the interpreter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const sources = sampleSources();
    const prepared = try harness.prepare(arena, &sources, .O1, "sample");
    const project = try harness.write(io, arena, parent, prepared.project);
    var child = try harness.startBuild(io, arena, codegen_options.zig_exe, project, "Debug");
    if (!try harness.finishBuild(io, &child)) {
        const log = try tmp.dir.readFileAlloc(io, "sample_zig/build.log", arena, .limited(1 << 20));
        std.debug.print("generated project failed to build:\n{s}\n", .{log});
        return error.TestUnexpectedResult;
    }
    const cases = [_][]const u8{
        "{\"in\": [\"1\", \"2\", \"3\"]}",
        "{\"in\": [\"-1\", \"0\", \"0x10\"]}",
        // Fails the assert in main.
        "{\"in\": [5, 0, 0]}",
        "{\"in\": [1, 2]}",
        "{\"in\": [1, 2, 3], \"x\": 1}",
        "{\"in\": [1, 2, 3.5]}",
        "{",
    };
    var kinds: [3]usize = @splat(0);
    for (cases) |json| {
        const want = try harness.expected(arena, prepared, json, null);
        const got = try harness.run(io, arena, project, "sample", json, null);
        if (!want.eql(got)) {
            std.debug.print("{s}: interpreter {s}, generated {s}\n", .{ json, try want.describe(arena), try got.describe(arena) });
            return error.TestUnexpectedResult;
        }
        kinds[
            switch (got) {
                .wtns => 0,
                .failed => |failed| failed.status,
            }
        ] += 1;
    }
    // Two witnesses, four input rejections and one assert fault.
    try testing.expectEqual([3]usize{ 2, 4, 1 }, kinds);
}
