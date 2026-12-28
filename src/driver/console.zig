//! Circom v2.2.3's console lines for a compilation, byte for byte: the `ansi_term` colours it prints whether or
//! not the stream is a terminal (circom/src/main.rs, execution_user.rs, constraint_generation/src/lib.rs,
//! constraint_writers/src/log_writer.rs) and the `codespan` P1004 warning (parser/src/lib.rs).
const std = @import("std");
const api = @import("api");

const Writer = std.Io.Writer;

const green = "\x1b[32m";
const red = "\x1b[31m";
const yellow = "\x1b[33m";
const reset = "\x1b[0m";

/// `constraint_writers::log_writer::Log`, the summary `--r1cs` prints after writing the file.
pub const Summary = struct {
    non_linear: u64 = 0,
    linear: u64 = 0,
    public_inputs: u64,
    private_inputs: u64,
    /// Private inputs left in the witness: all of them at O0; at O1 those simplification kept (the
    /// reference counts the deleted labels between the first input and the last private input).
    private_witness: u64,
    public_outputs: u64,
    wires: u64,
    labels: u64,

    pub fn of(circuit: api.ArtifactCircuit) Summary {
        var summary: Summary = .{
            .public_inputs = circuit.public_inputs,
            .private_inputs = circuit.private_inputs,
            .private_witness = 0,
            .public_outputs = circuit.public_outputs,
            .wires = circuit.wire_to_label.len,
            .labels = circuit.label_count,
        };
        for (circuit.constraints) |row| {
            if (row.a.terms.len == 0 and row.b.terms.len == 0) summary.linear += 1 else summary.non_linear += 1;
        }
        const first: u64 = @as(u64, circuit.public_outputs) + 1;
        const last: u64 = @as(u64, circuit.public_outputs) + circuit.public_inputs + circuit.private_inputs;
        var kept: u64 = 0;
        for (circuit.wire_to_label) |label| {
            if (label >= first and label <= last) kept += 1;
        }
        const inputs: u64 = @as(u64, circuit.public_inputs) + circuit.private_inputs;
        summary.private_witness = circuit.private_inputs - @min(circuit.private_inputs, inputs - @min(inputs, kept));
        return summary;
    }

    pub fn write(self: Summary, writer: *Writer) Writer.Error!void {
        try writer.print("non-linear constraints: {d}\nlinear constraints: {d}\npublic inputs: {d}\n", .{ self.non_linear, self.linear, self.public_inputs });
        if (self.private_inputs == self.private_witness) {
            try writer.print("private inputs: {d}\n", .{self.private_inputs});
        } else if (self.private_witness == 0) {
            try writer.print("private inputs: {d} (none belong to witness)\n", .{self.private_inputs});
        } else {
            try writer.print("private inputs: {d} ({d} belong to witness)\n", .{ self.private_inputs, self.private_witness });
        }
        try writer.print("public outputs: {d}\nwires: {d}\nlabels: {d}\n", .{ self.public_outputs, self.wires, self.labels });
    }
};

/// `instantiation`: the number of template instances (DAG nodes) constraint generation created.
pub fn templateInstances(writer: *Writer, count: usize) Writer.Error!void {
    try writer.print(green ++ "template instances" ++ reset ++ ": {d}\n", .{count});
}

/// One output written, as `generate_output_r1cs` and `generate_output_sym` print it.
pub fn written(writer: *Writer, path: []const u8) Writer.Error!void {
    try writer.print(green ++ "Written successfully:" ++ reset ++ " {s}\n", .{path});
}

/// The `--json` constraints file written, as `generate_json_constraints` prints it.
pub fn constraintsWritten(writer: *Writer, path: []const u8) Writer.Error!void {
    try writer.print(green ++ "Constraints written in:" ++ reset ++ " {s}\n", .{path});
}

/// `main`'s last line on success.
pub fn okay(writer: *Writer) Writer.Error!void {
    try writer.writeAll(green ++ "Everything went okay" ++ reset ++ "\n");
}

/// The process's peak memory, in GiB from 1 GiB up and in MiB below; an okcircom extension.
pub fn peakMemory(writer: *Writer, bytes: u64) Writer.Error!void {
    const mib = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
    if (bytes >= 1 << 30) {
        try writer.print(green ++ "peak RAM" ++ reset ++ ": {d:.2} GiB\n", .{mib / 1024.0});
    } else {
        try writer.print(green ++ "peak RAM" ++ reset ++ ": {d:.1} MiB\n", .{mib});
    }
}

/// `main`'s last line on failure, on stderr.
pub fn failed(writer: *Writer) Writer.Error!void {
    try writer.writeAll(red ++ "previous errors were found" ++ reset ++ "\n");
}

/// A red line on stderr, as Circom reports its input checks and write failures.
/// `detail`, when present, follows `: ` even if empty, as `Input file does not exist: ` does.
pub fn problem(writer: *Writer, message: []const u8, detail: ?[]const u8) Writer.Error!void {
    try writer.print(red ++ "{s}{s}{s}" ++ reset ++ "\n", .{ message, if (detail != null) ": " else "", detail orelse "" });
}

/// The yellow notice `Input::new` prints when `--c` renames a reserved output stem.
pub fn reserved(writer: *Writer, stem: []const u8) Writer.Error!void {
    try writer.print(yellow ++ "The name {s} is reserved in Circom when using de --c flag. The files generated for your circuit will use the name {s}_c instead of {s}." ++ reset ++ "\n", .{ stem, stem, stem });
}

const debugQuoted = @import("report.zig").debugQuoted;

/// The P1004 warning for a file without `pragma circom`, as `codespan` renders it with colours always on.
pub fn missingVersion(writer: *Writer, path: []const u8) Writer.Error!void {
    try writer.writeAll(reset ++ "\x1b[1m\x1b[38;5;11mwarning[P1004]" ++ reset ++ "\x1b[1m: File ");
    try debugQuoted(writer, path);
    try writer.writeAll(" does not include pragma version. Assuming pragma version 2.2.3" ++ reset ++ "\n " ++ reset ++ "\x1b[34m=" ++ reset ++ " At the beginning of file ");
    try debugQuoted(writer, path);
    try writer.writeAll(", you should add the directive \"pragma circom <Version>\", to indicate which compiler version you are using.\n\n");
}

test "the summary counts rows, wires and kept private inputs" {
    const coefficient: api.FieldElement = .{ .little_endian = @splat(0) };
    const one = [_]api.Term{.{ .signal = @fromBackingInt(1), .coefficient = coefficient }};
    const rows = [_]api.Constraint{
        .{ .a = .{ .terms = &one }, .b = .{ .terms = &one }, .c = .{ .terms = &.{} } },
        .{ .a = .{ .terms = &.{} }, .b = .{ .terms = &.{} }, .c = .{ .terms = &one } },
    };
    // One output, one public and two private inputs; private input label 4 was simplified away.
    const circuit: api.ArtifactCircuit = .{ .constraints = &rows, .signal_to_wire = &.{}, .wire_to_label = &.{ 0, 1, 2, 3, 5 }, .symbols = &.{}, .public_outputs = 1, .public_inputs = 1, .private_inputs = 2, .label_count = 6 };
    const summary: Summary = .of(circuit);
    try std.testing.expectEqual(@as(u64, 1), summary.non_linear);
    try std.testing.expectEqual(@as(u64, 1), summary.linear);
    try std.testing.expectEqual(@as(u64, 1), summary.private_witness);
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try summary.write(&out.writer);
    try std.testing.expectEqualStrings("non-linear constraints: 1\nlinear constraints: 1\npublic inputs: 1\nprivate inputs: 2 (1 belong to witness)\npublic outputs: 1\nwires: 5\nlabels: 6\n", out.written());
}

test "the P1004 warning quotes the path as Rust's Debug does" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try missingVersion(&out.writer, "sources/ma\"in.circom");
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "File \"sources/ma\\\"in.circom\" does not include") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "you are using.\n\n"));
}

test "the peak is in GiB from 1 GiB up and in MiB below" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try peakMemory(&out.writer, 5 << 28);
    try peakMemory(&out.writer, 3 << 19);
    try std.testing.expectEqualStrings(green ++ "peak RAM" ++ reset ++ ": 1.25 GiB\n" ++ green ++ "peak RAM" ++ reset ++ ": 1.5 MiB\n", out.written());
}
