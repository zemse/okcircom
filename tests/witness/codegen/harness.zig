//! Shared by the lane tests and the `codegen-zig` and `codegen-rust` gates: compiles a case in-process,
//! generates its Zig or cargo project, computes the interpreter's outcome for an input JSON (B23 with
//! B25 io) in the same textual form the generated binary reports, builds the project and runs its binary.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const lane = @import("lane");
const witness_io = @import("witness_io");
const witness_runtime = @import("witness_runtime");

const Io = std.Io;
const Dir = Io.Dir;

pub const Mode = @FieldType(api.CompileOptions, "optimization");

/// The generated project's language.
pub const Backend = enum { zig, rust };

/// What a run produced: `.wtns` bytes, or the exit status and stderr line the generated binary prints.
pub const Outcome = union(enum) {
    wtns: []const u8,
    failed: struct { status: u8, line: []const u8 },

    pub fn eql(a: Outcome, b: Outcome) bool {
        return switch (a) {
            .wtns => |bytes| b == .wtns and std.mem.eql(u8, bytes, b.wtns),
            .failed => |x| b == .failed and x.status == b.failed.status and std.mem.eql(u8, x.line, b.failed.line),
        };
    }

    pub fn describe(self: Outcome, arena: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .wtns => |bytes| std.fmt.allocPrint(arena, "{d} wtns bytes", .{bytes.len}),
            .failed => |x| std.fmt.allocPrint(arena, "exit {d}: {s}", .{ x.status, x.line }),
        };
    }
};

/// A compiled case: the generator's request pieces and the project, generated twice.
pub const Prepared = struct {
    plan: api.witness.Plan,
    signals: []const api.Signal,
    wire_signals: []const api.SignalId,
    project: lane.Project,
    /// The second generation differs from the first.
    nondeterministic: bool,
};

/// Compiles and elaborates `sources` and generates the project named `name` twice. Everything lives
/// in `arena`.
pub fn prepare(arena: std.mem.Allocator, sources: []const api.Source, mode: Mode, name: []const u8, backend: Backend) !Prepared {
    return prepareAt(arena, sources, mode, .bn128, name, backend);
}

/// `prepare` at `prime`, which stays the active prime for `expected`.
pub fn prepareAt(arena: std.mem.Allocator, sources: []const api.Source, mode: Mode, prime: api.Prime, name: []const u8, backend: Backend) !Prepared {
    return prepareWith(arena, sources, .{ .optimization = mode, .field = prime }, name, backend);
}

/// `prepare` with every compile option, such as `--O2round N` (`rounds`) or the old heuristics.
pub fn prepareWith(arena: std.mem.Allocator, sources: []const api.Source, options: api.CompileOptions, name: []const u8, backend: Backend) !Prepared {
    const compiled = try circom.compileSources(arena, sources, options, null, null);
    const elaborated = try circom.elaborateSourcesWith(arena, sources, null, &circom.registered_features);
    const request: lane.Request = .{ .plan = elaborated.value.witness, .signals = elaborated.value.circuit.signals, .wire_signals = compiled.value.wire_signals };
    const generate = switch (backend) {
        .zig => &lane.generateZig,
        .rust => &lane.generateRust,
    };
    const first = try generate(arena, request, name, null);
    const second = try generate(arena, request, name, null);
    var same = first.value.files.len == second.value.files.len and std.mem.eql(u8, first.value.directory, second.value.directory);
    if (same) for (first.value.files, second.value.files) |a, b| {
        same = same and std.mem.eql(u8, a.path, b.path) and std.mem.eql(u8, a.bytes, b.bytes);
    };
    return .{ .plan = request.plan, .signals = request.signals, .wire_signals = request.wire_signals, .project = first.value, .nondeterministic = !same };
}

/// The interpreter's outcome for `json` under the default policy or `strict`, rendered as the generated
/// binary reports it; `log` receives its `log` output.
pub fn expected(arena: std.mem.Allocator, prepared: Prepared, json: []const u8, strict: bool, log: ?*[]const u8) !Outcome {
    var failed: witness_io.Failed = undefined;
    var logged: Io.Writer.Allocating = .init(arena);
    defer if (log) |out| {
        out.* = logged.written();
    };
    const generated = witness_io.generate(arena, prepared.plan, prepared.signals, prepared.wire_signals, json, .{ .strict = strict, .log = &logged.writer }, &failed) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return switch (failed) {
            .input => |rejection| .{ .failed = .{ .status = 1, .line = try std.fmt.allocPrint(arena, "{f}", .{rejection}) } },
            .runtime => |fault| .{ .failed = .{ .status = 2, .line = try faultLine(arena, fault) } },
        },
    };
    return .{ .wtns = generated.value };
}

/// `fault: reason=R instance=I function=F block=B instruction=N signal=S span=SRC:START-END`, as the
/// generated runtime prints it. `missing_return` carries no position there.
pub fn faultLine(arena: std.mem.Allocator, fault: witness_runtime.Fault) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("fault: reason={t}", .{fault.reason});
    const positioned = fault.reason != .missing_return;
    const fields = [_]?usize{
        if (fault.instance) |x| x.index() else null,
        if (fault.function) |x| x.index() else null,
        if (positioned) (if (fault.block) |x| x.index() else null) else null,
        if (positioned) (if (fault.instruction) |x| @as(usize, x) else null) else null,
        if (fault.signal) |x| x.index() else null,
    };
    for ([_][]const u8{ "instance", "function", "block", "instruction", "signal" }, fields) |field_name, value| {
        if (value) |x| try w.print(" {s}={d}", .{ field_name, x }) else try w.print(" {s}=-", .{field_name});
    }
    if (fault.span) |span| try w.print(" span={d}:{d}-{d}", .{ span.source.index(), span.start, span.end }) else try w.writeAll(" span=-");
    return out.written();
}

/// Writes the project under `parent/<directory>` and returns that path.
pub fn write(io: Io, arena: std.mem.Allocator, parent: []const u8, project: lane.Project) ![]const u8 {
    const root_path = try std.fs.path.join(arena, &.{ parent, project.directory });
    try Dir.cwd().createDirPath(io, root_path);
    var root = try Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);
    for (project.files) |file| {
        if (std.fs.path.dirname(file.path)) |dir| try root.createDirPath(io, dir);
        try root.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
    }
    return root_path;
}

/// Starts the build in `project`, its output in `project/build.log`: `zig build -Doptimize=<optimize>`
/// with `tool` the zig executable, or with `tool` cargo, `cargo build` and then
/// `cargo clippy -- -D warnings`, both with `--release` unless `optimize` is `debug`.
pub fn startBuild(io: Io, arena: std.mem.Allocator, backend: Backend, tool: []const u8, project: []const u8, optimize: []const u8) !std.process.Child {
    var dir = try Dir.cwd().openDir(io, project, .{});
    defer dir.close(io);
    const log = try dir.createFile(io, "build.log", .{});
    defer log.close(io);
    const profile = if (std.mem.eql(u8, optimize, "debug")) "" else " --release";
    const argv: []const []const u8 = switch (backend) {
        .zig => &.{ tool, "build", try std.fmt.allocPrint(arena, "-Doptimize={s}", .{optimize}) },
        .rust => &.{ "/bin/sh", "-c", try std.fmt.allocPrint(arena, "\"$0\" build --target-dir target{s} && \"$0\" clippy --target-dir target{s} -- -D warnings", .{ profile, profile }), tool },
    };
    return std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = project },
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
    });
}

/// Waits for a build; true when it succeeded.
pub fn finishBuild(io: Io, child: *std.process.Child) !bool {
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// The built binary `exe`, relative to its project.
pub fn binary(arena: std.mem.Allocator, backend: Backend, optimize: []const u8, exe: []const u8) ![]const u8 {
    return switch (backend) {
        .zig => std.fs.path.join(arena, &.{ "zig-out", "bin", exe }),
        .rust => std.fs.path.join(arena, &.{ "target", if (std.mem.eql(u8, optimize, "debug")) "debug" else "release", exe }),
    };
}

/// Runs the project's binary (`relative` to it) on `json`, written beside it as `input.json`, with
/// `--strict` when `strict` is set, and reads its outcome; `log` receives its stdout.
pub fn run(io: Io, arena: std.mem.Allocator, project: []const u8, relative: []const u8, json: []const u8, strict: bool, log: ?*[]const u8) !Outcome {
    var dir = try Dir.cwd().openDir(io, project, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "input.json", .data = json });
    dir.deleteFile(io, "witness.wtns") catch {};
    const stderr_file = try dir.createFile(io, "stderr", .{});
    const stdout_file = try dir.createFile(io, "stdout", .{});
    const path = try std.fs.path.join(arena, &.{ project, relative });
    var child = try std.process.spawn(io, .{
        .argv = if (strict) &.{ path, "input.json", "witness.wtns", "--strict" } else &.{ path, "input.json", "witness.wtns" },
        .cwd = .{ .path = project },
        .stdin = .ignore,
        .stdout = .{ .file = stdout_file },
        .stderr = .{ .file = stderr_file },
    });
    const term = try child.wait(io);
    stderr_file.close(io);
    stdout_file.close(io);
    if (log) |out| out.* = try dir.readFileAlloc(io, "stdout", arena, .limited(1 << 24));
    const status: u8 = switch (term) {
        .exited => |code| code,
        else => 255,
    };
    if (status == 0) return .{ .wtns = try dir.readFileAlloc(io, "witness.wtns", arena, .limited(1 << 30)) };
    const text = try dir.readFileAlloc(io, "stderr", arena, .limited(1 << 20));
    // The last line.
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    const line = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |at| trimmed[at + 1 ..] else trimmed;
    return .{ .failed = .{ .status = status, .line = line } };
}

/// Input JSON setting main input `position` (in `plan.input_signals` order) to `values[position]`:
/// one key per leaf name, values in label order, as decimal strings.
pub fn inputJson(arena: std.mem.Allocator, prepared: Prepared, values: []const u256) ![]const u8 {
    var inputs: std.ArrayList(api.Signal) = .empty;
    for (prepared.signals) |signal| switch (signal.kind) {
        .public_input, .private_input => try inputs.append(arena, signal),
        else => {},
    };
    std.mem.sort(api.Signal, inputs.items, {}, struct {
        fn less(_: void, a: api.Signal, b: api.Signal) bool {
            return a.label < b.label;
        }
    }.less);
    var keys: std.ArrayList([]const u8) = .empty;
    var groups: std.ArrayList(std.ArrayList(u256)) = .empty;
    for (inputs.items) |signal| {
        const name = signal.name["main.".len..];
        var leaf = name.len;
        while (leaf > 0 and name[leaf - 1] == ']') leaf = std.mem.lastIndexOfScalar(u8, name[0..leaf], '[') orelse 0;
        const position = std.mem.indexOfScalar(api.SignalId, prepared.plan.input_signals, signal.id) orelse return error.InvalidCircuit;
        const key = name[0..leaf];
        for (keys.items, groups.items) |existing, *group| {
            if (std.mem.eql(u8, existing, key)) {
                try group.append(arena, values[position]);
                break;
            }
        } else {
            try keys.append(arena, key);
            var group: std.ArrayList(u256) = .empty;
            try group.append(arena, values[position]);
            try groups.append(arena, group);
        }
    }
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{");
    for (keys.items, groups.items, 0..) |key, group, index| {
        try w.print("{s}\"{s}\": [", .{ if (index > 0) ", " else "", key });
        for (group.items, 0..) |value, at| try w.print("{s}\"{d}\"", .{ if (at > 0) ", " else "", value });
        try w.writeAll("]");
    }
    try w.writeAll("}\n");
    return out.written();
}
