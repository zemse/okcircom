//! B17 arrays lane, witness side: stale cells (`Fold` in src/features/arrays/elaborate.zig), a main with
//! inline-array arguments whose `parallel` template uses anonymous components, and inline switches with an
//! unknown condition over arrays (call arms, nested arms, function bodies, component outputs, components created
//! later or waiting for tagged inputs, whole arrays and bus fields of components created later, also of fewer
//! cells than the variable they are stored to, constant indexes past a signal of one, call arms stored into
//! signal arrays). Each case under `witness/` was captured from the pinned reference's `--wasm` witness
//! by `tools/witness_reference/capture.sh` and must give the reference's `.wtns` bytes. Run from
//! `tests/all.zig`, which links the witness lanes the lane's own tests do not.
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
