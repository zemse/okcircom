//! B16 functions lane, `handle_function_constants`: the reference runs every function body with the reads
//! of its constant variables replaced by their initializers (src/features/functions/constants.zig), which
//! differs from the body as written past a shadowing variable or a later redeclaration. Each case under
//! `witness/` was captured from the pinned reference by `tools/witness_reference/capture.sh`, with the
//! `.r1cs` and `.sym` of the same compilation, and must give the reference's bytes and `log` output. Run
//! from `tests/all.zig`, which links the witness lanes the lane's own tests do not.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const witness_io = @import("witness_io");
const parallel = @import("parallel");

const testing = std.testing;

const Case = struct { id: []const u8, source: []const u8, input: []const u8, wtns: []const u8, outcome: []const u8, r1cs: []const u8, sym: []const u8, stdout: []const u8 };

fn embed(comptime id: []const u8, comptime logs: bool) Case {
    return embedFrom("witness/", id, logs);
}

fn embedFrom(comptime root: []const u8, comptime id: []const u8, comptime logs: bool) Case {
    const dir = root ++ id ++ "/";
    return .{
        .id = id,
        .source = @embedFile(dir ++ "sources/main.circom"),
        .input = @embedFile(dir ++ "input.json"),
        .wtns = @embedFile(dir ++ "witness.wtns"),
        .outcome = @embedFile(dir ++ "outcome.json"),
        .r1cs = @embedFile(dir ++ "main.r1cs"),
        .sym = @embedFile(dir ++ "main.sym"),
        .stdout = if (logs) @embedFile(dir ++ "stdout.txt") else "",
    };
}

const cases = [_]Case{
    embed("array_arguments_low_o1", false),
    embed("array_arguments_o0", false),
    embed("array_arguments_o1", false),
    embed("array_results_low_o1", true),
    embed("array_results_o0", true),
    embed("array_results_o1", true),
    embed("call_initializer_log_o0", true),
    embed("condition_call_hoist_o0", true),
    embed("condition_call_hoist_o1", true),
    embed("folded_returns_low_o1", false),
    embed("folded_returns_o0", false),
    embed("folded_returns_o1", false),
    embed("index_call_o0", false),
    embed("index_call_o1", false),
    embed("late_redeclared_o0", false),
    embed("late_redeclared_o1", false),
    embed("moved_drops_low_o1", false),
    embed("moved_drops_o0", false),
    embed("moved_drops_o1", false),
    embed("moved_results_low_o1", true),
    embed("moved_results_o0", true),
    embed("moved_results_o1", true),
    embed("multi_declaration_o0", false),
    embed("param_read_after_change_o0", false),
    embed("reassigned_o0", false),
    embed("settled_loops_o0", true),
    embed("settled_loops_o1", true),
    embed("shadow_array_o0", false),
    embed("shadow_block_o0", false),
    embed("shadow_block_o1", false),
    embed("shadow_for_o0", false),
    embed("shadow_if_o0", false),
    embed("shadow_inner_read_o0", false),
    embed("shadow_nested_blocks_o0", false),
    embed("shadow_nested_calls_o0", false),
    embed("shadow_nested_calls_o1", false),
    embed("shadow_while_cond_o0", false),
    embed("shadow_while_cond_o1", false),
    embed("shadow_zero_o0", false),
    embed("signal_results_low_o1", false),
    embed("signal_results_o0", false),
    embed("signal_results_o1", false),
    embed("template_shadow_o0", false),
    embed("uneven_returns_o0", false),
    embed("uneven_returns_o1", false),
    embed("unknown_returns_o0", false),
    embed("unknown_returns_o1", false),
    embed("unreached_loops_o0", false),
    embed("unreached_loops_o1", false),
};

/// `clean_sugar` (src/features/functions/hoist.zig): calls moved before their statement, out of `if` and
/// `while` bodies that are not blocks and out of both arms of an inline switch, and a switch decided at
/// compile time folded with its calls. Captured the same way under `moved/`; okcircom's `--wasm` does not
/// move them yet, so `zig build wasm-witness` does not read them.
const moved = [_]Case{
    embedFrom("moved/", "moved_if_body_o1", true),
    embedFrom("moved/", "moved_loop_values_o1", true),
    embedFrom("moved/", "moved_switch_arms_o1", true),
    embedFrom("moved/", "moved_while_body_o1", true),
};

const Outcome = struct { case_id: []const u8, mode: []const u8, wtns_sha256: []const u8, wtns_bytes: u64 };

test "functions run as the reference expands their constants and moves their calls" {
    const all = cases ++ moved;
    var results: [all.len]anyerror!void = undefined;
    parallel.forEach(all.len, &results, struct {
        fn one(slots: *[all.len]anyerror!void, index: usize) void {
            var untraced: parallel.Untraced = .init();
            const result = check(untraced.allocator(), all[index]);
            slots[index] = if (untraced.deinit()) |_| result else |err| err;
        }
    }.one);
    for (all, results) |case, result| result catch |err| {
        std.debug.print("case {s}\n", .{case.id});
        return err;
    };
}

fn check(gpa: std.mem.Allocator, case: Case) !void {
    const outcome = try std.json.parseFromSlice(Outcome, gpa, case.outcome, .{ .ignore_unknown_fields = true });
    defer outcome.deinit();
    try testing.expectEqualStrings(case.id, outcome.value.case_id);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(case.wtns, &digest, .{});
    try testing.expectEqualStrings(outcome.value.wtns_sha256, &std.fmt.bytesToHex(digest, .lower));

    const sources = [_]api.Source{.{ .id = @fromBackingInt(0), .path = "sources/main.circom", .bytes = case.source }};
    const optimization: @FieldType(api.CompileOptions, "optimization") = if (std.mem.eql(u8, outcome.value.mode, "O0")) .O0 else .O1;
    var compiled = try circom.compileSources(gpa, &sources, .{ .optimization = optimization }, null, null);
    defer compiled.deinit();
    try testing.expectEqualSlices(u8, case.r1cs, compiled.value.r1cs);
    try testing.expectEqualSlices(u8, case.sym, compiled.value.sym);
    var elaborated = try circom.elaborateSourcesWith(gpa, &sources, null, &circom.registered_features);
    defer elaborated.deinit();
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var generated = try witness_io.generate(gpa, elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, case.input, .{ .log = &log.writer }, null);
    defer generated.deinit();
    try testing.expectEqualSlices(u8, case.wtns, generated.value);
    try testing.expectEqualStrings(case.stdout, log.written());
}
