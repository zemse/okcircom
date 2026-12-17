//! B17 arrays lane, witness side: stale cells (`Fold` in src/features/arrays/elaborate.zig), a main with
//! inline-array arguments whose `parallel` template uses anonymous components, and inline switches with an
//! unknown condition over arrays (call arms, nested arms, function bodies, component outputs, components created
//! later or waiting for tagged inputs, whole arrays and bus fields of components created later, also of fewer
//! or more cells than the variable or signal array they are stored to, or read in an arm of a switch nested in
//! such an arm at any depth or in the arm a known condition selects, switches whose known condition takes
//! their second arm keeping the length of the first, switches stored through an unknown index into a row,
//! constant indexes past a signal of one, call arms stored into signal arrays), and whole signals of a mixed component array read through an unknown index. Each case under `witness/` was captured from the pinned
//! reference's `--wasm` witness by `tools/witness_reference/capture.sh` and must give the reference's `.wtns`
//! bytes. Run from `tests/all.zig`, which links the witness lanes the lane's own tests do not.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const witness_io = @import("witness_io");

const testing = std.testing;

const Case = struct { id: []const u8, source: []const u8, input: []const u8, wtns: []const u8, outcome: []const u8 };

fn embed(comptime id: []const u8) Case {
    const dir = "witness/" ++ id ++ "/";
    return .{
        .id = id,
        .source = @embedFile(dir ++ "sources/main.circom"),
        .input = @embedFile(dir ++ "input.json"),
        .wtns = @embedFile(dir ++ "witness.wtns"),
        .outcome = @embedFile(dir ++ "outcome.json"),
    };
}

const cases = [_]Case{
    embed("stale_rows_o0"),
    embed("stale_rows_o1"),
    embed("stale_nested_o0"),
    embed("stale_nested_o1"),
    embed("inline_main_parallel_o0"),
    embed("inline_main_parallel_o1"),
    embed("arm_call_template_o0"),
    embed("arm_call_template_o1"),
    embed("arm_call_function_o0"),
    embed("arm_call_function_o1"),
    embed("arm_component_output_o0"),
    embed("arm_component_output_o1"),
    embed("arm_later_component_o0"),
    embed("arm_later_component_o1"),
    embed("arm_tagged_component_o0"),
    embed("arm_tagged_component_o1"),
    embed("arm_call_signal_array_o0"),
    embed("arm_call_signal_array_o1"),
    embed("arm_later_array_o0"),
    embed("arm_later_array_o1"),
    embed("arm_later_bus_field_o0"),
    embed("arm_later_bus_field_o1"),
    embed("arm_later_shrink_o0"),
    embed("arm_later_shrink_o1"),
    embed("arm_later_out_of_bounds_o0"),
    embed("arm_later_out_of_bounds_o1"),
    embed("arm_later_signal_o0"),
    embed("arm_later_signal_o1"),
    embed("arm_later_longer_o0"),
    embed("arm_later_longer_o1"),
    embed("arm_later_nested_o0"),
    embed("arm_later_nested_o1"),
    embed("arm_later_nested_literal_o1"),
    embed("arm_known_nested_o1"),
    embed("arm_later_deep_o0"),
    embed("arm_later_deep_o1"),
    embed("arm_later_deep_second_o1"),
    embed("arm_known_second_o0"),
    embed("arm_known_second_o1"),
    embed("arm_later_longer_taken_o1"),
    embed("arm_unknown_row_o0"),
    embed("arm_unknown_row_o1"),
    embed("arm_unknown_row_deep_o0"),
    embed("arm_unknown_row_deep_o1"),
    embed("arm_unknown_row_known_o1"),
    embed("unknown_mixed_index_o0"),
    embed("unknown_mixed_index_o1"),
    embed("unknown_mixed_index_first_o1"),
};

const Outcome = struct { case_id: []const u8, mode: []const u8, wtns_sha256: []const u8, wtns_bytes: u64 };

test "arrays cases give the reference witness" {
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.id});
        const outcome = try std.json.parseFromSlice(Outcome, testing.allocator, case.outcome, .{ .ignore_unknown_fields = true });
        defer outcome.deinit();
        try testing.expectEqualStrings(case.id, outcome.value.case_id);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(case.wtns, &digest, .{});
        try testing.expectEqualStrings(outcome.value.wtns_sha256, &std.fmt.bytesToHex(digest, .lower));

        const sources = [_]api.Source{.{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source }};
        const optimization: @FieldType(api.CompileOptions, "optimization") = if (std.mem.eql(u8, outcome.value.mode, "O0")) .O0 else .O1;
        var compiled = try circom.compileSources(testing.allocator, &sources, .{ .optimization = optimization }, null, null);
        defer compiled.deinit();
        var elaborated = try circom.elaborateSourcesWith(testing.allocator, &sources, null, &circom.registered_features);
        defer elaborated.deinit();
        var generated = try witness_io.generate(testing.allocator, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, case.input, .{}, null);
        defer generated.deinit();
        try testing.expectEqualSlices(u8, case.wtns, generated.value);
    }
}

test "a constant index past a signal of a component created later fails when the witness reaches it" {
    // The reference's witness reads adjacent memory there (COMPATIBILITY.md section 8, deliberate deviations).
    const case = embed("arm_later_out_of_bounds_o1");
    const sources = [_]api.Source{.{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source }};
    var compiled = try circom.compileSources(testing.allocator, &sources, .{ .optimization = .O1 }, null, null);
    defer compiled.deinit();
    var elaborated = try circom.elaborateSourcesWith(testing.allocator, &sources, null, &circom.registered_features);
    defer elaborated.deinit();
    var failed: witness_io.Failed = undefined;
    try testing.expectError(error.InvalidCircuit, witness_io.generate(testing.allocator, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, "{\"a\": 2}", .{}, &failed));
    try testing.expectEqual(.assert_failed, failed.runtime.reason);
}

test "a shorter signal in the second arm of a nested switch fails when the witness reaches it" {
    // The reference's code moves the nested switch into a variable as long as its first arm and copies it
    // whole, reading the cells that arm leaves unset (COMPATIBILITY.md section 8, deliberate deviations).
    const programs = [_][]const u8{
        "pragma circom 2.1.0; template S(n) { signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; } template M() { signal input a; signal output o; component c; var v[3] = [7, 8, 9]; v = a > 1 ? (a > 4 ? [4, 5, 6] : c.q) : [1, 2, 3]; o <-- v[a % 3]; c = S(2); c.i <== a; } component main = M();",
        "pragma circom 2.1.0; template S(n) { signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; } template M() { signal input a; signal output o; component c; component d; var v[3] = [7, 8, 9]; v = a > 1 ? (a > 4 ? c.q : d.q) : [1, 2, 3]; o <-- v[a % 3]; d = S(2); d.i <== a; c = S(3); c.i <== a; } component main = M();",
        // At any depth: a second arm that is a switch as long as its own first arm, and one a known condition takes.
        "pragma circom 2.1.0; template S(n) { signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; } template M() { signal input a; signal output o; component c; var v[3] = [7, 8, 9]; v = a > 1 ? (a > 4 ? [4, 5, 6] : (a > 2 ? c.q : [1, 2, 3])) : [1, 2, 3]; o <-- v[a % 3]; c = S(2); c.i <== a; } component main = M();",
        "pragma circom 2.1.0; template S(n) { signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; } template M() { signal input a; signal output o; component c; var v[3] = [7, 8, 9]; v = a > 0 ? (a > 1 ? (a > 4 ? [4, 5, 6] : (a > 3 ? [1, 2, 3] : c.q)) : [1, 2, 3]) : [1, 2, 3]; o <-- v[a % 3]; c = S(2); c.i <== a; } component main = M();",
        "pragma circom 2.1.0; template S(n) { signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; } template M() { signal input a; signal output o; component c; var v[3] = [7, 8, 9]; v = a > 4 ? [4, 5, 6] : (1 > 2 ? [1, 2, 3] : c.q); o <-- v[a % 3]; c = S(2); c.i <== a; } component main = M();",
    };
    for (programs) |program| {
        errdefer std.debug.print("program {s}\n", .{program});
        const sources = [_]api.Source{.{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = program }};
        var compiled = try circom.compileSources(testing.allocator, &sources, .{ .optimization = .O1 }, null, null);
        defer compiled.deinit();
        var elaborated = try circom.elaborateSourcesWith(testing.allocator, &sources, null, &circom.registered_features);
        defer elaborated.deinit();
        var accepted = try witness_io.generate(testing.allocator, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, "{\"a\": 5}", .{}, null);
        accepted.deinit();
        var failed: witness_io.Failed = undefined;
        try testing.expectError(error.InvalidCircuit, witness_io.generate(testing.allocator, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, "{\"a\": 3}", .{}, &failed));
        try testing.expectEqual(.assert_failed, failed.runtime.reason);
    }
}

test "a run-time index that wraps past p/2 fails when the witness reaches it" {
    // Field comparisons read such an index as negative; the reference's witness reads adjacent memory there
    // (COMPATIBILITY.md section 8, deliberate deviations).
    const programs = [_][]const u8{
        "pragma circom 2.0.0; template T() { signal input a; signal output o; var v[3] = [7, 8, 9]; o <-- v[a]; } component main = T();",
        "pragma circom 2.0.0; template T() { signal input a; signal output o; var v[3] = [7, 8, 9]; v[a] = 5; o <-- v[0] + v[1] + v[2]; } component main = T();",
        "pragma circom 2.0.0; template T() { signal input a; signal s[2][3]; signal output o; for (var i = 0; i < 2; i++) for (var j = 0; j < 3; j++) s[i][j] <-- i * 3 + j; o <-- s[1][a]; } component main = T();",
        "pragma circom 2.0.0; template S(k) { signal output o; o <-- k; } template T() { signal input a; signal output o; component c[3]; for (var i = 0; i < 3; i++) c[i] = S(i); o <-- c[a].o; } component main = T();",
        "pragma circom 2.2.0; bus P() { signal x; signal y; } template T() { signal input a; P p[3]; signal output o; for (var i = 0; i < 3; i++) { p[i].x <-- i; p[i].y <-- i; } o <-- p[a].y; } component main = T();",
    };
    const wrapped = [_][]const u8{
        "21888242871839275222246405745257275088548364400416034343698204186575808495616",
        "21888242871839275222246405745257275088548364400416034343698204186575808495615",
        "4294967296",
        "18446744073709551617",
    };
    for (programs) |program| {
        errdefer std.debug.print("program {s}\n", .{program});
        const sources = [_]api.Source{.{ .id = @fromBackingInt(0), .path = "main.circom", .bytes = program }};
        var compiled = try circom.compileSources(testing.allocator, &sources, .{ .optimization = .O1 }, null, null);
        defer compiled.deinit();
        var elaborated = try circom.elaborateSourcesWith(testing.allocator, &sources, null, &circom.registered_features);
        defer elaborated.deinit();
        var accepted = try witness_io.generate(testing.allocator, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, "{\"a\": 2}", .{}, null);
        accepted.deinit();
        for (wrapped) |value| {
            errdefer std.debug.print("a = {s}\n", .{value});
            const input = try std.fmt.allocPrint(testing.allocator, "{{\"a\": \"{s}\"}}", .{value});
            defer testing.allocator.free(input);
            var failed: witness_io.Failed = undefined;
            try testing.expectError(error.InvalidCircuit, witness_io.generate(testing.allocator, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, input, .{}, &failed));
            try testing.expectEqual(.assert_failed, failed.runtime.reason);
        }
    }
}
