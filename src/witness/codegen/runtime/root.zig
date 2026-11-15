//! Generated witness calculator library. `witness` computes the final-wire witness, constant one first,
//! from main input values in label order; `fromJson` and `wtnsFromJson` read input JSON with the
//! reference `--wasm` runtime's rules, as okcircom's witness io does.
const std = @import("std");
const api = @import("io/api.zig");
const input = @import("io/input.zig");
const wtns = @import("io/wtns.zig");
const field = @import("field.zig").Active;
const rt = @import("runtime.zig");
const circuit = @import("circuit.zig");

pub const FieldElement = api.FieldElement;
pub const Fault = rt.Fault;
pub const Reason = rt.Reason;
pub const Rejection = input.Rejection;
pub const name = circuit.name;
/// Main inputs, in label order.
pub const inputs = circuit.inputs;
pub const wire_count = circuit.wires.rows;

pub const Error = error{ OutOfMemory, InvalidInput, Fault };

pub const Options = struct {
    /// Off, signals behave as in the reference's `--wasm` runtime: a read before any store gives zero, a
    /// second store overwrites and a signal never assigned stays zero. On, they fail as
    /// `uninitialized_signal`, `signal_reassigned` and `signal_unassigned`.
    strict: bool = false,
    /// `===` checks; null keeps the plan's policy.
    constraint_checks: ?bool = null,
    /// Receives `log` output; null discards it.
    log: ?*std.Io.Writer = null,
};

/// Why `fromJson` failed: the input protocol rejected the JSON, or the run faulted.
pub const Failed = union(enum) {
    input: Rejection,
    runtime: Fault,
};

/// `calculate` under default options.
pub fn witness(allocator: std.mem.Allocator, values: []const FieldElement) Error![]FieldElement {
    return calculate(allocator, values, .{}, null);
}

/// Runs the circuit on one canonical value per main input, in label order, and returns the final-wire
/// witness (caller-owned). `InvalidInput` is a wrong count or a non-canonical value; `Fault` fills `fault`.
pub fn calculate(allocator: std.mem.Allocator, values: []const FieldElement, options: Options, fault: ?*Fault) Error![]FieldElement {
    if (values.len != circuit.inputs.len) return error.InvalidInput;
    for (values) |value| _ = FieldElement.fromCanonical(value.little_endian) catch return error.InvalidInput;
    const signals = try allocator.alloc(rt.Fe, circuit.cells);
    defer allocator.free(signals);
    const assigned = try allocator.alloc(bool, circuit.cells);
    defer allocator.free(assigned);
    const flags = try allocator.alloc(bool, 2 * circuit.bases.len);
    defer allocator.free(flags);
    const remaining = try allocator.alloc(u32, circuit.bases.len);
    defer allocator.free(remaining);
    const frames = try allocator.alloc(rt.Fe, circuit.frame_cells);
    defer allocator.free(frames);
    @memset(signals, field.zero);
    @memset(assigned, false);
    @memset(flags, false);
    @memset(remaining, 0);
    signals[0] = field.one;
    assigned[0] = true;
    for (circuit.inputs, values) |signal, value| {
        signals[signal.cell] = field.toMont(std.mem.readInt(u256, &value.little_endian, .little));
        assigned[signal.cell] = true;
    }
    var state: rt.State = .{
        .signals = signals,
        .assigned = assigned,
        .created = flags[0..circuit.bases.len],
        .ran = flags[circuit.bases.len..],
        .remaining = remaining,
        .frames = frames,
        .constraint_checks = options.constraint_checks orelse circuit.constraint_checks,
        .strict = options.strict,
        .log = options.log,
    };
    circuit.run(&state) catch {
        if (fault) |out| out.* = state.fault;
        return error.Fault;
    };
    if (options.strict) {
        var cells = circuit.cell_of.iterator();
        var signal: u32 = 0;
        while (cells.next()) |cell| : (signal += 1) {
            if (!assigned[cell]) {
                if (fault) |out| out.* = .{ .reason = .signal_unassigned, .signal = signal };
                return error.Fault;
            }
        }
    }
    const out = try allocator.alloc(FieldElement, circuit.wires.rows);
    var wires = circuit.wires.iterator();
    for (out) |*value| {
        const cell = wires.next().?;
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, field.fromMont(signals[cell]), .little);
        value.* = .{ .little_endian = bytes };
    }
    return out;
}

/// Parses input JSON as the reference does, then runs `calculate`. Returns the final-wire witness.
pub fn fromJson(allocator: std.mem.Allocator, json: []const u8, options: Options, failed: ?*Failed) Error![]FieldElement {
    const table = try allocator.alloc(api.Signal, circuit.inputs.len);
    defer allocator.free(table);
    for (table, circuit.inputs) |*signal, main_input| signal.* = .{
        .id = @fromBackingInt(main_input.signal),
        .label = main_input.label,
        .name = main_input.name,
        .kind = if (main_input.public) .public_input else .private_input,
    };
    var rejection: Rejection = undefined;
    var parsed = input.inputsReport(allocator, json, table, &rejection) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (failed) |out| out.* = .{ .input = rejection };
            return error.InvalidInput;
        },
    };
    defer parsed.deinit();
    const values = try allocator.alloc(FieldElement, parsed.value.len);
    defer allocator.free(values);
    for (values, parsed.value) |*value, signal_value| value.* = signal_value.value;
    var fault: Fault = undefined;
    return calculate(allocator, values, options, &fault) catch |err| {
        if (err == error.Fault) if (failed) |out| {
            out.* = .{ .runtime = fault };
        };
        return err;
    };
}

/// `fromJson`, encoded as `.wtns` bytes (caller-owned).
pub fn wtnsFromJson(allocator: std.mem.Allocator, json: []const u8, options: Options, failed: ?*Failed) Error![]u8 {
    const values = try fromJson(allocator, json, options, failed);
    defer allocator.free(values);
    var encoded = wtns.encode(allocator, values) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInput,
    };
    defer encoded.deinit();
    return allocator.dupe(u8, encoded.value);
}

test "the circuit compiles and its tables are consistent" {
    try std.testing.expectEqual(circuit.cells, circuit.cell_of.rows);
    try std.testing.expectEqual(@as(u32, 0), circuit.wires.get(0, 0));
}
