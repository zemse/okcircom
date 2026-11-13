//! B25: witness input and output in the reference `--wasm` runtime's protocol. `inputs` reads input
//! JSON as `generate_witness.js` and `witness_calculator.js` do; `wtns` writes the `.wtns` bytes
//! `calculateWTNSBin` writes; `generate` chains them around the B23 interpreter.
const std = @import("std");
const api = @import("api");
const witness_runtime = @import("witness_runtime");
const input = @import("input.zig");
const wtns_format = @import("wtns.zig");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub const Reason = input.Reason;
pub const Rejection = input.Rejection;
pub const fnv = input.fnv;
pub const encodedLen = wtns_format.encodedLen;
pub const header_len = wtns_format.header_len;

/// `inputsReport` without the rejection record.
pub fn inputs(allocator: std.mem.Allocator, json: []const u8, signals: []const api.Signal) api.Failure!api.Owned([]const api.SignalValue) {
    return input.inputsReport(allocator, json, signals, null);
}

pub const inputsReport = input.inputsReport;

/// Final-wire-ordered values, constant one first, as `.wtns` bytes.
pub fn wtns(allocator: std.mem.Allocator, values: []const api.FieldElement) api.Failure!api.Owned([]const u8) {
    return wtns_format.encode(allocator, values);
}

pub const decodeWtns = wtns_format.decode;

/// Why `generate` failed: the input protocol rejected the JSON, or the interpreter faulted.
pub const Failed = union(enum) {
    input: Rejection,
    runtime: witness_runtime.Fault,
};

/// Input JSON to `.wtns` bytes: `inputs` over `signals`, `witness_runtime.executeWith` on `plan`,
/// `witness_runtime.wires` over `wire_signals`, then `wtns`. Bytes exist only on success, so a failed
/// run leaves nothing to publish.
pub fn generate(
    allocator: std.mem.Allocator,
    plan: api.witness.Plan,
    signals: []const api.Signal,
    wire_signals: []const api.SignalId,
    json: []const u8,
    options: witness_runtime.Options,
    failed: ?*Failed,
) api.Failure!api.Owned([]const u8) {
    var rejection: Rejection = undefined;
    var values = inputsReport(allocator, json, signals, &rejection) catch |err| {
        if (err == error.InvalidCircuit) if (failed) |out| {
            out.* = .{ .input = rejection };
        };
        return err;
    };
    defer values.deinit();
    var fault: witness_runtime.Fault = .{ .reason = .invalid_plan };
    var witness = witness_runtime.executeWith(allocator, plan, values.value, options, &fault) catch |err| {
        if (failed) |out| out.* = .{ .runtime = fault };
        return err;
    };
    defer witness.deinit();
    var wired = try witness_runtime.wires(allocator, witness.value, wire_signals);
    defer wired.deinit();
    return wtns(allocator, wired.value);
}

test {
    _ = input;
    _ = wtns_format;
}

test "support is enabled and declarations compile" {
    try checkSupport();
    std.testing.refAllDecls(@This());
}
