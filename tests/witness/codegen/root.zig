//! B33/B34 lane tests: the generated Zig and Rust Montgomery fields of every prime against B03's language operations,
//! generation determinism and fail-closed rejections, and generated Zig and cargo projects built (debug)
//! and run against the interpreter. `zig build codegen-zig` and `zig build codegen-rust` run the full
//! release sweeps. The Rust tests skip when `-Dcargo` (default `cargo` on PATH) cannot be started.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const lane = @import("lane");
const field = @import("field");
const harness = @import("harness.zig");
const parallel = @import("parallel");
const codegen_options = @import("codegen_options");

const testing = std.testing;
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

/// The generated code's result for `opcode` in `mont`, through Montgomery form.
fn generated(comptime mont: type, opcode: Opcode, a: u256, b: u256) ?u256 {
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

/// Boundary operands for `prime`: small values, shift widths, `p / 2` and its neighbours, the top
/// residues and a few wide values, each reduced below p.
fn edgeValues(prime: api.Prime) [27]u256 {
    const p = prime.modulus();
    const half = p / 2;
    const bits = prime.bits();
    const wide = [_]u256{ 0, 1, 2, 3, 7, 64, 253, 254, 255, 256, bits - 1, bits, bits + 1, 1 << 64, (1 << 64) - 1, (1 << 128) + 3, (1 << 127) - 1, half - 1, half, half + 1, p - 1, p - 2, p - 254, p - 64, (1 << 253) + 5, (@as(u256, std.math.maxInt(u256)) >> @as(u8, @intCast(256 - bits))) - (@as(u256, 1) << @intCast(bits - 56)), std.math.maxInt(u256) };
    var out: [wide.len]u256 = undefined;
    for (&out, wide) |*value, edge| value.* = edge % p;
    return out;
}

test "every opcode agrees with the interpreter's field operations for every prime" {
    const previous = api.prime;
    defer api.prime = previous;
    inline for (comptime std.enums.values(api.Prime)) |prime| {
        api.prime = prime;
        const p = comptime prime.modulus();
        const edges = edgeValues(prime);
        var prng: std.Random.DefaultPrng = .init(0x8f3a_11c2);
        const random = prng.random();
        var values: [edges.len + 24]u256 = undefined;
        @memcpy(values[0..edges.len], &edges);
        for (values[edges.len..]) |*value| value.* = random.int(u256) % p;
        var checked: usize = 0;
        for (std.meta.tags(Opcode)) |opcode| {
            for (values) |a| for (values) |b| {
                const want = reference(opcode, a, b);
                const got = generated(lane.Field(p), opcode, a, b);
                if (want != got) {
                    std.debug.print("{t} {t}({d}, {d}): interpreter {?d}, generated {?d}\n", .{ prime, opcode, a, b, want, got });
                    return error.TestUnexpectedResult;
                }
                checked += 1;
            };
        }
        try testing.expect(checked > 0);
    }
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
    const prepared = try harness.prepare(arena_state.allocator(), &sources, .O1, "sample", .zig);
    try testing.expect(!prepared.nondeterministic);
    try testing.expectEqualStrings("sample_zig", prepared.project.directory);
    const paths = [_][]const u8{ "build.zig", "build.zig.zon", "src/main.zig", "src/root.zig", "src/runtime.zig", "src/field.zig", "src/io/api.zig", "src/io/input.zig", "src/io/wtns.zig", "src/prime.zig", "src/circuit.zig" };
    try testing.expectEqual(paths.len, prepared.project.files.len);
    for (paths, prepared.project.files) |path, file| try testing.expectEqualStrings(path, file.path);
    const circuit = prepared.project.files[paths.len - 1].bytes;
    // Components are direct calls, functions native functions, and constants Montgomery literals.
    try testing.expect(std.mem.indexOf(u8, circuit, "try body_") != null);
    try testing.expect(std.mem.indexOf(u8, circuit, "fn func_0(") != null);
    try testing.expect(std.mem.indexOf(u8, circuit, "0x") != null);
}

test "codegen elaborates under --no_init and refuses what the reference rejects" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The diagnostics golden `no_init_unset`: under `--no_init` the unset `x` makes `a * x` unknown, so the
    // reference rejects it with T3001; without the flag `x` is 0.
    const sources = [_]api.Source{.{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = "pragma circom 2.0.0;\ntemplate T() { signal input a; signal output c; var x; c <== a * x; }\ncomponent main = T();\n" }};
    _ = try circom.elaborateSourcesOptions(arena, &sources, .{}, null, &circom.registered_features);
    var report: circom.Report = .{ .arena = arena };
    try testing.expectError(error.InvalidSource, circom.elaborateSourcesOptions(arena, &sources, .{ .no_init = true }, &report, &circom.registered_features));
    try testing.expect(std.mem.indexOf(u8, report.console, "error[T3001]") != null);
    try testing.expect(std.mem.indexOf(u8, report.console, "Non quadratic constraints are not allowed!") != null);

    // `generateZig` and `generateRust` elaborate under the request's options too.
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.circom", .data = sources[0].bytes });
    const entry = try tmp.dir.realPathFileAlloc(io, "main.circom", arena);
    for ([_]bool{ false, true }) |no_init| {
        const request: circom.Request = .{ .entry = entry, .options = .{ .no_init = no_init } };
        var zig_report: circom.Report = .{ .arena = arena };
        const zig_project = circom.generateZig(arena, io, request, &zig_report, null);
        var rust_report: circom.Report = .{ .arena = arena };
        const rust_project = circom.generateRust(arena, io, request, &rust_report, null);
        if (!no_init) {
            _ = try zig_project;
            _ = try rust_project;
            continue;
        }
        try testing.expectError(error.InvalidSource, zig_project);
        try testing.expectError(error.InvalidSource, rust_project);
        try testing.expect(std.mem.indexOf(u8, zig_report.console, "error[T3001]") != null);
        try testing.expect(std.mem.indexOf(u8, rust_report.console, "error[T3001]") != null);
    }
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
    const prepared = try harness.prepare(arena, &sources, .O1, "sample", .zig);
    const project = try harness.write(io, arena, parent, prepared.project);
    var child = try harness.startBuild(io, arena, .zig, codegen_options.zig_exe, project, "Debug");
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
        const want = try harness.expected(arena, prepared, json, false, null);
        const got = try harness.run(io, arena, project, try harness.binary(arena, .zig, "Debug", "sample"), json, false, null);
        if (!want.eql(got)) {
            std.debug.print("{s}: interpreter {s}, generated {s}\n", .{ json, try want.describe(arena), try got.describe(arena) });
            return error.TestUnexpectedResult;
        }
        // The sample assigns every signal once, so `--strict` changes nothing.
        const strict = try harness.run(io, arena, project, try harness.binary(arena, .zig, "Debug", "sample"), json, true, null);
        if (!want.eql(strict)) {
            std.debug.print("{s}: interpreter {s}, generated --strict {s}\n", .{ json, try want.describe(arena), try strict.describe(arena) });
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

/// A cargo project around the generated Rust field that evaluates `opcode a b` lines (hex residues)
/// and prints each result in hex, or `-` where it reports division by zero.
const field_driver =
    \\mod field;
    \\mod prime;
    \\use std::io::{BufRead, Write};
    \\
    \\fn parse(text: &str) -> field::Fe {
    \\    let padded = format!("{text:0>64}");
    \\    let mut out = field::ZERO;
    \\    for (limb, word) in out.iter_mut().enumerate() {
    \\        *word = u64::from_str_radix(&padded[64 - 16 * (limb + 1)..64 - 16 * limb], 16).unwrap();
    \\    }
    \\    out
    \\}
    \\
    \\fn main() {
    \\    let input = std::fs::File::open(std::env::args().nth(1).unwrap()).unwrap();
    \\    let mut out = std::io::BufWriter::new(std::io::stdout().lock());
    \\    for line in std::io::BufReader::new(input).lines() {
    \\        let line = line.unwrap();
    \\        let parts: Vec<&str> = line.split(' ').collect();
    \\        let (x, y) = (field::to_mont(parse(parts[1])), field::to_mont(parse(parts[2])));
    \\        let result = match parts[0] {
    \\            "add" => Ok(field::add(x, y)),
    \\            "sub" => Ok(field::sub(x, y)),
    \\            "mul" => Ok(field::mul(x, y)),
    \\            "div" => Ok(field::div(x, y)),
    \\            "pow" => Ok(field::power(x, y)),
    \\            "neg" => Ok(field::neg(x)),
    \\            "int_div" => field::int_div(x, y),
    \\            "mod" => field::modulo(x, y),
    \\            "shl" => Ok(field::shl(x, y)),
    \\            "shr" => Ok(field::shr(x, y)),
    \\            "bit_and" => Ok(field::bit_and(x, y)),
    \\            "bit_or" => Ok(field::bit_or(x, y)),
    \\            "bit_xor" => Ok(field::bit_xor(x, y)),
    \\            "complement" => Ok(field::complement(x)),
    \\            "eq" => Ok(field::eq(x, y)),
    \\            "ne" => Ok(field::ne(x, y)),
    \\            "lt" => Ok(field::lt(x, y)),
    \\            "le" => Ok(field::le(x, y)),
    \\            "gt" => Ok(field::gt(x, y)),
    \\            "ge" => Ok(field::ge(x, y)),
    \\            "bool_and" => Ok(field::bool_and(x, y)),
    \\            "bool_or" => Ok(field::bool_or(x, y)),
    \\            "bool_not" => Ok(field::bool_not(x)),
    \\            other => panic!("unknown opcode {other}"),
    \\        };
    \\        // The canonical-form operations agree with the Montgomery ones.
    \\        let (a, b) = (parse(parts[1]), parse(parts[2]));
    \\        let canonical = match parts[0] {
    \\            "mul" => {
    \\                assert_eq!(field::mul_to_mont(a, b), field::mul(x, y), "{line}");
    \\                assert_eq!(field::mul(a, y), field::from_mont(field::mul(x, y)), "{line}");
    \\                Some(Ok(field::mul_canonical(a, b)))
    \\            }
    \\            "pow" => Some(Ok(field::from_mont(field::pow(x, b)))),
    \\            "int_div" => Some(field::int_div_canonical(a, b)),
    \\            "mod" => Some(field::modulo_canonical(a, b)),
    \\            "shl" => Some(Ok(field::shl_canonical(a, b))),
    \\            "shr" => Some(Ok(field::shr_canonical(a, b))),
    \\            "bit_and" => Some(Ok(field::bit_and_canonical(a, b))),
    \\            "bit_or" => Some(Ok(field::bit_or_canonical(a, b))),
    \\            "bit_xor" => Some(Ok(field::bit_xor_canonical(a, b))),
    \\            "complement" => Some(Ok(field::complement_canonical(a))),
    \\            "lt" => Some(Ok(field::flag(field::lt_canonical(a, b)))),
    \\            "le" => Some(Ok(field::flag(field::le_canonical(a, b)))),
    \\            "gt" => Some(Ok(field::flag(field::gt_canonical(a, b)))),
    \\            "ge" => Some(Ok(field::flag(field::ge_canonical(a, b)))),
    \\            _ => None,
    \\        };
    \\        if let Some(canonical) = canonical {
    \\            assert_eq!(canonical, result.map(field::from_mont), "{line}");
    \\        }
    \\        match result {
    \\            Ok(value) => {
    \\                let bytes = field::to_bytes(&field::from_mont(value));
    \\                let hex: String = bytes.iter().rev().map(|byte| format!("{byte:02x}")).collect();
    \\                writeln!(out, "{hex}").unwrap();
    \\            }
    \\            Err(_) => writeln!(out, "-").unwrap(),
    \\        }
    \\    }
    \\}
    \\
;

/// Runs `cargo <arguments>` in `project` and returns its stdout, or null when cargo cannot be started.
fn cargo(io: std.Io, arena: std.mem.Allocator, project: []const u8, arguments: []const []const u8) !?[]const u8 {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{codegen_options.cargo_exe}, arguments });
    const result = std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .path = project } }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("cargo {s} failed:\n{s}\n", .{ arguments[0], result.stderr });
        return error.TestUnexpectedResult;
    }
    return result.stdout;
}

test "the Rust field agrees with the interpreter on every opcode for every prime" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const primes = std.enums.values(api.Prime);
    const checks = try arena.alloc(RustField, primes.len);
    // The interpreter reads the process-wide `api.prime`, so the expected results are computed here, one prime
    // at a time; the cargo builds read nothing of it and run on threads.
    const previous = api.prime;
    for (checks, primes) |*check, prime| {
        api.prime = prime;
        check.* = RustField.prepare(arena, tmp.dir, prime) catch |err| {
            api.prime = previous;
            return err;
        };
    }
    api.prime = previous;
    parallel.forEach(checks.len, checks, RustField.run);
    defer for (checks) |*check| check.arena.deinit();
    for (checks) |check| if ((try check.output) == null) return error.SkipZigTest;
    for (checks) |check| try check.compare();
}

/// One prime's cargo project around the generated Rust field, the operands it evaluates and the interpreter's
/// results for them.
const RustField = struct {
    prime: api.Prime,
    project: []const u8,
    values: [edge_count + 24]u256,
    expected: []const ?u256,
    /// Backs the cargo runs of this prime's thread.
    arena: std.heap.ArenaAllocator,
    /// The driver's stdout, or null when cargo cannot be started.
    output: anyerror!?[]const u8 = null,

    const edge_count = @typeInfo(@TypeOf(edgeValues(.bn128))).array.len;

    fn prepare(arena: std.mem.Allocator, dir: std.Io.Dir, prime: api.Prime) !RustField {
        const io = testing.io;
        try dir.createDirPath(io, try std.fmt.allocPrint(arena, "{t}/src", .{prime}));
        const field_source = for (lane.rust.static_files) |file| {
            if (std.mem.eql(u8, file.path, "src/field.rs")) break file.bytes;
        } else unreachable;
        try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{t}/Cargo.toml", .{prime}), .data = "[package]\nname = \"field-check\"\nversion = \"0.0.0\"\nedition = \"2021\"\n\n[workspace]\n" });
        try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{t}/src/field.rs", .{prime}), .data = field_source });
        try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{t}/src/prime.rs", .{prime}), .data = try lane.rust.primeFile(arena, prime) });
        try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{t}/src/main.rs", .{prime}), .data = field_driver });

        const p = prime.modulus();
        const edges = edgeValues(prime);
        var prng: std.Random.DefaultPrng = .init(0x5eed_b34);
        const random = prng.random();
        var check: RustField = .{ .prime = prime, .project = undefined, .values = undefined, .expected = undefined, .arena = .init(testing.allocator) };
        @memcpy(check.values[0..edges.len], &edges);
        for (check.values[edges.len..], 0..) |*value, index| value.* = (random.int(u256) >> @intCast(index * 9)) % p;
        var vectors: std.Io.Writer.Allocating = .init(arena);
        var expected: std.ArrayList(?u256) = .empty;
        for (std.meta.tags(Opcode)) |opcode| {
            for (check.values) |a| for (check.values) |b| {
                try vectors.writer.print("{t} {s} {s}\n", .{ opcode, &hex(a), &hex(b) });
                // The interpreter gives zero for field `/` by zero at run time.
                try expected.append(arena, reference(opcode, a, b) orelse if (opcode == .div) 0 else null);
            };
        }
        try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{t}/vectors", .{prime}), .data = vectors.written() });
        check.project = try dir.realPathFileAlloc(io, @tagName(prime), arena);
        check.expected = expected.items;
        return check;
    }

    fn run(checks: []RustField, index: usize) void {
        checks[index].output = checks[index].build();
    }

    fn build(check: *RustField) !?[]const u8 {
        const arena = check.arena.allocator();
        _ = try cargo(testing.io, arena, check.project, &.{ "test", "--quiet" }) orelse return null;
        return try cargo(testing.io, arena, check.project, &.{ "run", "--quiet", "--", "vectors" });
    }

    /// `value` as the 64 hex digits the driver reads and prints. `{x}` divides a u256 once per digit, which is slow in Debug.
    fn hex(value: u256) [64]u8 {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        return std.fmt.bytesToHex(bytes, .lower);
    }

    fn unhex(digits: []const u8) !u256 {
        var bytes: [32]u8 = undefined;
        if (digits.len != 2 * bytes.len) return error.TestUnexpectedResult;
        _ = try std.fmt.hexToBytes(&bytes, digits);
        return std.mem.readInt(u256, &bytes, .big);
    }

    fn compare(check: RustField) !void {
        var lines = std.mem.splitScalar(u8, (try check.output).?, '\n');
        var checked: usize = 0;
        for (std.meta.tags(Opcode)) |opcode| {
            for (check.values) |a| for (check.values) |b| {
                const line = lines.next() orelse return error.TestUnexpectedResult;
                const got: ?u256 = if (std.mem.eql(u8, line, "-")) null else try unhex(line);
                const want = check.expected[checked];
                if (want != got) {
                    std.debug.print("{t} {t}({d}, {d}): interpreter {?d}, Rust {?d}\n", .{ check.prime, opcode, a, b, want, got });
                    return error.TestUnexpectedResult;
                }
                checked += 1;
            };
        }
        try testing.expect(checked > 0);
    }
};

test "Rust generation is deterministic and lays out the project" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const sources = sampleSources();
    const prepared = try harness.prepare(arena_state.allocator(), &sources, .O1, "sample", .rust);
    try testing.expect(!prepared.nondeterministic);
    try testing.expectEqualStrings("sample_rust", prepared.project.directory);
    const paths = [_][]const u8{ "Cargo.toml", "src/main.rs", "src/lib.rs", "src/runtime.rs", "src/field.rs", "src/input.rs", "src/wtns.rs", "src/prime.rs", "src/circuit.rs" };
    try testing.expectEqual(paths.len, prepared.project.files.len);
    for (paths, prepared.project.files) |path, file| try testing.expectEqualStrings(path, file.path);
    const circuit = prepared.project.files[paths.len - 1].bytes;
    try testing.expect(std.mem.indexOf(u8, circuit, "body_") != null);
    try testing.expect(std.mem.indexOf(u8, circuit, "fn func_0(") != null);
    try testing.expect(std.mem.indexOf(u8, circuit, " + 0") == null);
    try testing.expectEqualStrings("a_b-c", try lane.rust.executableName(arena_state.allocator(), "a.b-c"));
    try testing.expectEqualStrings("build_", try lane.rust.executableName(arena_state.allocator(), "build"));
}

test "generated Rust projects build, pass clippy and match the interpreter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const sources = sampleSources();
    const prepared = try harness.prepare(arena, &sources, .O1, "sample", .rust);
    const project = try harness.write(io, arena, parent, prepared.project);
    _ = try cargo(io, arena, project, &.{ "test", "--quiet" }) orelse return error.SkipZigTest;
    var child = try harness.startBuild(io, arena, .rust, codegen_options.cargo_exe, project, "debug");
    if (!try harness.finishBuild(io, &child)) {
        const log = try tmp.dir.readFileAlloc(io, "sample_rust/build.log", arena, .limited(1 << 20));
        std.debug.print("generated project failed to build:\n{s}\n", .{log});
        return error.TestUnexpectedResult;
    }
    // The B33 inputs, then input-protocol edge cases for the Rust port of the JSON reader.
    const cases = [_][]const u8{
        "{\"in\": [\"1\", \"2\", \"3\"]}",
        "{\"in\": [\"-1\", \"0\", \"0x10\"]}",
        "{\"in\": [5, 0, 0]}",
        "{\"in\": [1, 2]}",
        "{\"in\": [1, 2, 3], \"x\": 1}",
        "{\"in\": [1, 2, 3.5]}",
        "{",
        " \t\r\n{\"in\":[\"0b101\",\"0O17\",\" 9 \"]} \n",
        "{\"in\": [1e3, -0, 21888242871839275222246405745257275088548364400416034343698204186575808495617]}",
        "{\"in\": [1, 2, 1e400]}",
        "{\"in\": [1, 2, -1.5e-7]}",
        "{\"in\": [1, 2, 123456789012345678901234567]}",
        "{\"in\": [true, false, \"\"]}",
        "{\"in\": [\"1\", \"2\", \"x\"]}",
        "{\"in\": [\"1\", \"2\", \"-0x1\"]}",
        "{\"in\": [\"1\", \"2\", \"\\u0033\"]}",
        "{\"in\": [\"1\", \"2\", \"\\ud83d\\ude00\"]}",
        "{\"in\": [\"1\", \"2\", \"\\ud83d\"]}",
        "{\"in\": [\"1\", \"2\", \"\\udc00\"]}",
        "{\"in\": [\"1\", \"2\", \"\\x\"]}",
        "{\"in\": [\"1\", \"2\", \"a\tb\"]}",
        "{\"in\": [1, [2, [3]]]}",
        "{\"in\": [1, 2, \"3\"]}",
        "{\"in\": [1, 2, null]}",
        "{\"in\": null}",
        "{\"in\": [1, 2, 3], \"in\": [4, 5, 6]}",
        "{\"in\": [1, 2, 3], \"__proto__\": [1]}",
        "{\"1_0\": 1, \"in\": [1, 2, 3]}",
        "{\"in\": [1, 2, 3],}",
        "[1, 2, 3]",
        "{\"in\": [01, 2, 3]}",
        "{\"in\": [1, 2, 3]} x",
        "{\"in\": [\"-1\", 2, 3], \"zz\": [1]}",
        "{\"in\": [1, 2, 3], \"zz\": []}",
        "{\"in\": [{\"a\": 1}, {\"a\": 2}, {\"a\": 3}]}",
        "\xff",
        "",
        "{\"in\": [1, 2, 0.5e1]}",
        "{\"in\": [1, 2, 1E2]}",
        "{\"in\": [1, 2, 4294967296]}",
        "{\"in\": [1, 2, \"\\u00a0 7\\u3000\"]}",
    };
    var kinds: [3]usize = @splat(0);
    const exe = try harness.binary(arena, .rust, "debug", "sample");
    for (cases) |json| {
        var want_log: []const u8 = undefined;
        var got_log: []const u8 = undefined;
        const want = try harness.expected(arena, prepared, json, false, &want_log);
        const got = try harness.run(io, arena, project, exe, json, false, &got_log);
        if (!want.eql(got) or !std.mem.eql(u8, want_log, got_log)) {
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
    // Witnesses, input rejections and the assert fault all occur.
    try testing.expect(kinds[0] > 2 and kinds[1] > 4 and kinds[2] > 0);
}
