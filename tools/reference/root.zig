const std = @import("std");
const builtin = @import("builtin");
const api = @import("api");
const manifest = @import("manifest");
const cli_capture = @import("cli_capture.zig");
const Io = std.Io;
const Dir = std.Io.Dir;
const posix = std.posix;

pub const bootstrap_stub = false;

/// Order-insensitive comparison of `--simplification_substitution` logs.
pub const json_log = @import("json_log.zig");

/// Active pinned oracle identity and its full provisioning record. Planned fixtures name it.
pub const oracle_json = @embedFile("oracle.json");
pub const provenance_json = @embedFile("provenance.json");
/// The B01 Linux oracle that recorded the committed goldens, and the record showing the
/// active oracle reproduces every one of them byte for byte.
pub const equivalent_oracle_json = @embedFile("oracle-linux.json");
pub const equivalent_provenance_json = @embedFile("provenance-linux.json");
pub const equivalence_json = @embedFile("equivalence.json");

fn sameOracle(allocator: std.mem.Allocator, json: []const u8, oracle: manifest.Oracle) !bool {
    const known = try std.json.parseFromSlice(manifest.Oracle, allocator, json, .{});
    defer known.deinit();
    const expected = try std.json.Stringify.valueAlloc(allocator, known.value, .{});
    defer allocator.free(expected);
    const actual = try std.json.Stringify.valueAlloc(allocator, oracle, .{});
    defer allocator.free(actual);
    return std.mem.eql(u8, expected, actual);
}

fn jsonField(object: std.json.ObjectMap, name: []const u8) error{InvalidManifest}!std.json.Value {
    return object.get(name) orelse error.InvalidManifest;
}

fn jsonString(object: std.json.ObjectMap, name: []const u8) error{InvalidManifest}![]const u8 {
    return switch (try jsonField(object, name)) {
        .string => |value| value,
        else => error.InvalidManifest,
    };
}

/// Null when the record holds JSON null.
fn jsonOptionalString(object: std.json.ObjectMap, name: []const u8) error{InvalidManifest}!?[]const u8 {
    return switch (try jsonField(object, name)) {
        .string => |value| value,
        .null => null,
        else => error.InvalidManifest,
    };
}

fn jsonOptionalInteger(object: std.json.ObjectMap, name: []const u8) error{InvalidManifest}!?i64 {
    return switch (try jsonField(object, name)) {
        .integer => |value| value,
        .null => null,
        else => error.InvalidManifest,
    };
}

fn widen(value: anytype) ?i64 {
    return if (value) |known| known else null;
}

fn eqlOptional(expected: ?[]const u8, actual: ?[]const u8) bool {
    if (expected == null or actual == null) return expected == null and actual == null;
    return std.mem.eql(u8, expected.?, actual.?);
}

/// Accepts a committed golden recorded by the active oracle, or by the equivalent oracle when
/// `equivalence.json` shows the active one reproduced its classification, status, stdout and
/// artifacts in at least three runs, and its stderr unless a listed difference covers the case.
pub fn checkGoldenOracle(allocator: std.mem.Allocator, golden: manifest.Manifest) !void {
    const capture = golden.capture orelse return error.InvalidManifest;
    if (try sameOracle(allocator, oracle_json, golden.oracle)) return;
    if (!try sameOracle(allocator, equivalent_oracle_json, golden.oracle)) return error.InvalidManifest;
    const evidence = try std.json.parseFromSlice(std.json.Value, allocator, equivalence_json, .{});
    defer evidence.deinit();
    if (evidence.value != .object) return error.InvalidManifest;
    const root = evidence.value.object;
    const active = try std.json.parseFromSlice(manifest.Oracle, allocator, oracle_json, .{});
    defer active.deinit();
    if (!std.mem.eql(u8, try jsonString(root, "active_binary_sha256"), active.value.binary_sha256)) return error.InvalidManifest;
    if (!std.mem.eql(u8, try jsonString(root, "equivalent_binary_sha256"), golden.oracle.binary_sha256)) return error.InvalidManifest;
    const cases = switch (try jsonField(root, "cases")) {
        .array => |array| array.items,
        else => return error.InvalidManifest,
    };
    const entry = for (cases) |item| {
        if (item != .object) return error.InvalidManifest;
        if (std.mem.eql(u8, try jsonString(item.object, "case_id"), golden.case_id)) break item.object;
    } else return error.InvalidManifest;
    const runs = try jsonOptionalInteger(entry, "host_runs") orelse return error.InvalidManifest;
    if (runs < 3) return error.InvalidManifest;
    if (!std.mem.eql(u8, try jsonString(entry, "classification"), @tagName(capture.classification))) return error.InvalidManifest;
    if (try jsonOptionalInteger(entry, "exit_code") != widen(capture.exit_code)) return error.InvalidManifest;
    if (try jsonOptionalInteger(entry, "signal") != widen(capture.signal)) return error.InvalidManifest;
    if (!std.mem.eql(u8, try jsonString(entry, "stdout_sha256"), capture.stdout.sha256)) return error.InvalidManifest;
    if (!std.mem.eql(u8, try jsonString(entry, "stderr_sha256"), capture.stderr.sha256)) return error.InvalidManifest;
    var r1cs: ?[]const u8 = null;
    var sym: ?[]const u8 = null;
    for (capture.artifacts) |artifact| switch (artifact.kind) {
        .r1cs => r1cs = artifact.file.sha256,
        .sym => sym = artifact.file.sha256,
        .wtns => return error.InvalidManifest,
    };
    if (!eqlOptional(try jsonOptionalString(entry, "r1cs_sha256"), r1cs) or !eqlOptional(try jsonOptionalString(entry, "sym_sha256"), sym)) return error.InvalidManifest;
    if (std.mem.eql(u8, try jsonString(entry, "stderr"), "identical")) return;
    const differences = switch (try jsonField(root, "stderr_differences")) {
        .array => |array| array.items,
        else => return error.InvalidManifest,
    };
    for (differences) |difference| {
        if (difference != .object) return error.InvalidManifest;
        const listed = switch (try jsonField(difference.object, "cases")) {
            .array => |array| array.items,
            else => return error.InvalidManifest,
        };
        for (listed) |name| if (name == .string and std.mem.eql(u8, name.string, golden.case_id)) return;
    }
    return error.InvalidManifest;
}

pub const runs_dir = "runs";
pub const staging_dir = "staging";
pub const pointer_name = "current";
pub const manifest_name = "manifest.json";
pub const stdout_path = "capture/stdout";
pub const stderr_path = "capture/stderr";
/// Exit status of a Rust `panic!` under the default unwinding runtime.
pub const panic_exit_code: u8 = 101;
/// Wall-clock limit for one reference process when the caller does not choose one.
pub const default_timeout_ms: u64 = 60_000;
/// Time between SIGTERM and SIGKILL to the process group once the limit expires.
pub const default_grace_ms: u64 = 1_000;
const poll_ms: u64 = 10;
const stream_dir = "capture";
const max_file_bytes: usize = 1 << 32;
const max_repetitions: u32 = 1 << 20;

pub fn checkSupport() api.Failure!void {}

pub const Invocation = struct { output_dir: []const u8, stem: []const u8 };

/// Explicit per-run limits. `timeout_ms` is recorded in the capture.
pub const Limits = struct { timeout_ms: u64, grace_ms: u64 = default_grace_ms };
pub const default_limits: Limits = .{ .timeout_ms = default_timeout_ms };

pub const Outcome = struct { classification: manifest.Classification, exit_code: ?i32, signal: ?u32 };

/// True when `path` is `parent` or lies beneath it.
fn within(path: []const u8, parent: []const u8) bool {
    return std.mem.startsWith(u8, path, parent) and (path.len == parent.len or path[parent.len] == '/');
}

/// Checks argv against the structured fields. Unmodelled flags fail closed.
pub fn checkInvocation(value: manifest.Manifest) error{InvalidManifest}!Invocation {
    const argv = value.argv;
    if (argv.len == 0 or !std.mem.eql(u8, argv[0], "circom")) return error.InvalidManifest;
    var entry = false;
    var r1cs = false;
    var sym = false;
    var mode = false;
    var prime = false;
    var includes: usize = 0;
    var output: ?[]const u8 = null;
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--r1cs")) {
            if (r1cs) return error.InvalidManifest;
            r1cs = true;
        } else if (std.mem.eql(u8, arg, "--sym")) {
            if (sym) return error.InvalidManifest;
            sym = true;
        } else if (std.mem.eql(u8, arg, "--O0") or std.mem.eql(u8, arg, "--O1")) {
            if (mode) return error.InvalidManifest;
            mode = true;
        } else if (std.mem.eql(u8, arg, "--prime")) {
            index += 1;
            if (prime or index == argv.len or !std.mem.eql(u8, argv[index], @tagName(value.field))) return error.InvalidManifest;
            prime = true;
        } else if (std.mem.eql(u8, arg, "-l")) {
            index += 1;
            if (index == argv.len or includes == value.include_dirs.len or !std.mem.eql(u8, argv[index], value.include_dirs[includes])) return error.InvalidManifest;
            includes += 1;
        } else if (std.mem.eql(u8, arg, "-o")) {
            index += 1;
            if (output != null or index == argv.len) return error.InvalidManifest;
            output = argv[index];
        } else if (!entry and std.mem.eql(u8, arg, value.entry)) {
            entry = true;
        } else return error.InvalidManifest;
    }
    const out = output orelse return error.InvalidManifest;
    if (!entry or !r1cs or !sym or !mode or !prime or includes != value.include_dirs.len or !manifest.relativePath(out)) return error.InvalidManifest;
    if (within(out, stream_dir) or within(stream_dir, out) or within(out, manifest_name)) return error.InvalidManifest;
    for (value.sources) |source| {
        if (within(source.file.path, out) or within(out, source.file.path) or within(source.file.path, stream_dir) or std.mem.eql(u8, source.file.path, manifest_name)) return error.InvalidManifest;
    }
    for (value.include_dirs) |dir| if (within(out, dir) or within(dir, out)) return error.InvalidManifest;
    const base = std.fs.path.basename(value.entry);
    if (!std.mem.endsWith(u8, base, ".circom") or base.len == ".circom".len) return error.InvalidManifest;
    return .{ .output_dir = out, .stem = base[0 .. base.len - ".circom".len] };
}

/// A crash needs runner evidence: a signal, or the Rust panic status with its panic message.
pub fn classify(term: std.process.Child.Term, stderr: []const u8) error{Io}!Outcome {
    return switch (term) {
        .exited => |code| .{
            .classification = if (code == 0) .accepted else if (code == panic_exit_code and std.mem.indexOf(u8, stderr, "panicked at") != null) .reference_crash else .rejected,
            .exit_code = code,
            .signal = null,
        },
        .signal => |signal| .{ .classification = .reference_crash, .exit_code = null, .signal = std.math.cast(u32, @backingInt(signal)) orelse return error.Io },
        .stopped, .unknown => error.Io,
    };
}

pub const Waited = struct { term: std.process.Child.Term, timed_out: bool };

/// Reaps `child` within `limits.timeout_ms`. On expiry signals the child's process group
/// with SIGTERM, then SIGKILL after `limits.grace_ms`. The leader stays unreaped until
/// SIGKILL, so its group ID cannot be reused while it is signalled.
pub fn waitBounded(io: Io, child: *std.process.Child, limits: Limits) error{Io}!Waited {
    const pid = child.id.?;
    errdefer if (child.id != null) {
        signalGroup(pid, .KILL);
        _ = reap(child, 0) catch {};
    };
    const start = Io.Timestamp.now(io, .awake);
    const limit = milliseconds(limits.timeout_ms);
    while (true) {
        if (try reap(child, posix.W.NOHANG)) |term| return .{ .term = term, .timed_out = false };
        const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        if (elapsed >= limit) break;
        io.sleep(.fromMilliseconds(@min(limit - elapsed, poll_ms)), .awake) catch return error.Io;
    }
    signalGroup(pid, .TERM);
    io.sleep(.fromMilliseconds(milliseconds(limits.grace_ms)), .awake) catch return error.Io;
    signalGroup(pid, .KILL);
    return .{ .term = (try reap(child, 0)).?, .timed_out = true };
}

fn milliseconds(value: u64) i64 {
    return std.math.cast(i64, value) orelse std.math.maxInt(i64);
}

/// A vanished group is not an error: every member has already exited.
fn signalGroup(pid: posix.pid_t, signal: posix.SIG) void {
    posix.kill(-pid, signal) catch {};
}

/// One `wait4` on the child. Null when `NOHANG` finds it still running.
fn reap(child: *std.process.Child, comptime flags: comptime_int) error{Io}!?std.process.Child.Term {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    while (true) {
        const result = posix.system.wait4(child.id.?, &status, flags, null);
        switch (posix.errno(result)) {
            .SUCCESS => {
                if (result == 0) return null;
                child.id = null;
                return Io.Threaded.statusToTerm(@bitCast(status));
            },
            .INTR => continue,
            else => return error.Io,
        }
    }
}

/// An expired run keeps the status the runner reaped after signalling it.
pub fn classifyTimeout(term: std.process.Child.Term) error{Io}!Outcome {
    return switch (term) {
        .exited => |code| .{ .classification = .reference_timeout, .exit_code = code, .signal = null },
        .signal => |signal| .{ .classification = .reference_timeout, .exit_code = null, .signal = std.math.cast(u32, @backingInt(signal)) orelse return error.Io },
        .stopped, .unknown => error.Io,
    };
}

pub fn hex(digest: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

/// Opens a relative path without following any symlink component.
fn openBeneath(io: Io, root: Dir, path: []const u8) !Io.File {
    var dir = root;
    var owned = false;
    defer if (owned) dir.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var part = parts.first();
    while (parts.next()) |next| : (part = next) {
        const child = try dir.openDir(io, part, .{ .follow_symlinks = false });
        if (owned) dir.close(io);
        dir = child;
        owned = true;
    }
    const file = try dir.openFile(io, part, .{ .follow_symlinks = false, .allow_directory = false });
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotFile;
    return file;
}

/// Hashes a regular file beneath `root`, refusing symlinks.
pub fn record(allocator: std.mem.Allocator, io: Io, root: Dir, path: []const u8) !manifest.File {
    const file = try openBeneath(io, root, path);
    defer file.close(io);
    return hashFile(allocator, io, file, path);
}

fn hashFile(allocator: std.mem.Allocator, io: Io, file: Io.File, path: []const u8) !manifest.File {
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &.{});
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var length: u64 = 0;
    while (true) {
        const count = try reader.interface.readSliceShort(&buffer);
        if (count == 0) break;
        hasher.update(buffer[0..count]);
        length += count;
    }
    return .{ .path = try allocator.dupe(u8, path), .sha256 = try allocator.dupe(u8, &hex(hasher.finalResult())), .byte_length = length };
}

/// Rehashes every source, stream and artifact a capture manifest declares beneath its run directory.
pub fn verify(allocator: std.mem.Allocator, io: Io, run_dir: Dir, value: manifest.Manifest) api.Failure!void {
    manifest.validate(value) catch return error.InvalidManifest;
    const capture = value.capture orelse return error.InvalidManifest;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    for (value.sources) |source| try same(scratch.allocator(), io, run_dir, source.file);
    try same(scratch.allocator(), io, run_dir, capture.stdout);
    try same(scratch.allocator(), io, run_dir, capture.stderr);
    for (capture.artifacts) |artifact| try same(scratch.allocator(), io, run_dir, artifact.file);
}

fn same(allocator: std.mem.Allocator, io: Io, run_dir: Dir, expected: manifest.File) api.Failure!void {
    const actual = record(allocator, io, run_dir, expected.path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Io;
    if (actual.byte_length != expected.byte_length or !std.mem.eql(u8, actual.sha256, expected.sha256)) return error.InvalidManifest;
}

/// Reads the published pointer and its manifest. Callers still `verify` file contents.
pub fn current(allocator: std.mem.Allocator, io: Io, capture_root: Dir) api.Failure!api.Owned(manifest.Manifest) {
    var buffer: [256]u8 = undefined;
    const text = capture_root.readFile(io, pointer_name, &buffer) catch return error.Io;
    const path = std.mem.trimEnd(u8, text, "\n");
    if (!manifest.relativePath(path) or !std.mem.startsWith(u8, path, runs_dir ++ "/") or !std.mem.endsWith(u8, path, "/" ++ manifest_name)) return error.InvalidManifest;
    const file = openBeneath(io, capture_root, path) catch return error.Io;
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const bytes = reader.interface.allocRemaining(allocator, .limited(max_file_bytes)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Io;
    defer allocator.free(bytes);
    return own(allocator, bytes);
}

fn own(allocator: std.mem.Allocator, bytes: []const u8) api.Failure!api.Owned(manifest.Manifest) {
    const checked = manifest.parse(allocator, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidManifest;
    checked.deinit();
    var owner = try api.Owned(manifest.Manifest).init(allocator);
    errdefer owner.deinit();
    owner.value = std.json.parseFromSliceLeaky(manifest.Manifest, owner.arena.allocator(), bytes, .{ .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidManifest;
    return owner;
}

/// The registered entry point. It applies `default_limits`.
pub fn run(allocator: std.mem.Allocator, request: api.ReferenceRequest) api.Failure!api.Owned(manifest.Manifest) {
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    return runIo(allocator, threaded.io(), request, default_limits);
}

fn ioError(err: anyerror) api.Failure {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Io;
}

/// Captures one reference process into a fresh run directory and publishes it by replacing `current` last.
/// The thread id of a Rust panic message, new on every run, is written `{thread}` (`cli_capture.threadless`).
pub fn runIo(allocator: std.mem.Allocator, io: Io, request: api.ReferenceRequest, limits: Limits) api.Failure!api.Owned(manifest.Manifest) {
    if (limits.timeout_ms == 0) return error.InvalidManifest;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const planned = (manifest.parse(arena, request.manifest_json) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidManifest).value;
    if (planned.capture != null) return error.InvalidManifest;
    const invocation = try checkInvocation(planned);

    const executable = Dir.cwd().realPathFileAlloc(io, request.executable, arena) catch |err| return ioError(err);
    const binary = binary: {
        const file = Dir.cwd().openFile(io, executable, .{ .allow_directory = false }) catch return error.Io;
        defer file.close(io);
        break :binary hashFile(arena, io, file, executable) catch |err| return ioError(err);
    };
    if (!std.mem.eql(u8, binary.sha256, planned.oracle.binary_sha256)) return error.InvalidManifest;

    var fixture = Dir.cwd().openDir(io, request.fixture_root, .{}) catch return error.Io;
    defer fixture.close(io);
    const sources = try arena.alloc([]u8, planned.sources.len);
    for (planned.sources, sources) |source, *bytes| {
        const file = openBeneath(io, fixture, source.file.path) catch return error.InvalidSource;
        defer file.close(io);
        var reader = file.reader(io, &.{});
        bytes.* = reader.interface.allocRemaining(arena, .limited(max_file_bytes)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidSource;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes.*, &digest, .{});
        if (bytes.len != source.file.byte_length or !std.mem.eql(u8, &hex(digest), source.file.sha256)) return error.InvalidSource;
    }

    Dir.cwd().createDirPath(io, request.capture_root) catch return error.Io;
    var root = Dir.cwd().openDir(io, request.capture_root, .{}) catch return error.Io;
    defer root.close(io);
    root.createDirPath(io, runs_dir) catch return error.Io;
    root.createDirPath(io, staging_dir) catch return error.Io;
    var runs = root.openDir(io, runs_dir, .{ .follow_symlinks = false }) catch return error.Io;
    defer runs.close(io);
    var staging = root.openDir(io, staging_dir, .{ .follow_symlinks = false }) catch return error.Io;
    defer staging.close(io);

    var repetition: u32 = 0;
    const sample = while (repetition < max_repetitions) : (repetition += 1) {
        const name = try std.fmt.allocPrint(arena, "{s}.{d}", .{ planned.case_id, repetition });
        _ = runs.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => break name,
            else => return error.Io,
        };
    } else return error.CapacityExceeded;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const stage_name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ sample, &std.fmt.bytesToHex(nonce, .lower) });
    staging.createDir(io, stage_name, .default_dir) catch return error.Io;
    var promoted = false;
    errdefer if (!promoted) discard(io, staging, stage_name);
    var stage = staging.openDir(io, stage_name, .{ .follow_symlinks = false, .iterate = true }) catch return error.Io;
    defer stage.close(io);

    for (planned.sources, sources) |source, bytes| {
        if (std.fs.path.dirname(source.file.path)) |parent| stage.createDirPath(io, parent) catch return error.Io;
        stage.writeFile(io, .{ .sub_path = source.file.path, .data = bytes, .flags = .{ .exclusive = true } }) catch return error.Io;
    }
    for (planned.include_dirs) |dir| stage.createDirPath(io, dir) catch return error.Io;
    stage.createDirPath(io, invocation.output_dir) catch return error.Io;
    stage.createDir(io, stream_dir, .default_dir) catch return error.Io;

    const outcome = outcome: {
        const stdout = stage.createFile(io, stdout_path, .{ .exclusive = true }) catch return error.Io;
        defer stdout.close(io);
        const stderr = stage.createFile(io, stderr_path, .{ .exclusive = true }) catch return error.Io;
        defer stderr.close(io);
        var environment: std.process.Environ.Map = .init(arena);
        for (planned.environment) |entry| try environment.put(entry.name, entry.value);
        const argv = try arena.dupe([]const u8, planned.argv);
        argv[0] = executable;
        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .dir = stage },
            .environ_map = &environment,
            .stdin = .ignore,
            .stdout = .{ .file = stdout },
            .stderr = .{ .file = stderr },
            .pgid = 0,
        }) catch return error.Io;
        const waited = try waitBounded(io, &child, limits);
        if (waited.timed_out) break :outcome try classifyTimeout(waited.term);
        const term = waited.term;
        const diagnostics = stage.readFileAlloc(io, stderr_path, arena, .limited(max_file_bytes)) catch |err| return ioError(err);
        break :outcome try classify(term, diagnostics);
    };
    {
        const diagnostics = stage.readFileAlloc(io, stderr_path, arena, .limited(max_file_bytes)) catch |err| return ioError(err);
        const threadless = cli_capture.threadless(arena, diagnostics) catch return error.OutOfMemory;
        if (!std.mem.eql(u8, diagnostics, threadless)) stage.writeFile(io, .{ .sub_path = stderr_path, .data = threadless }) catch return error.Io;
    }

    var artifacts: []manifest.Artifact = &.{};
    if (outcome.classification == .accepted) {
        artifacts = try arena.alloc(manifest.Artifact, 2);
        const names = [_][]const u8{
            try std.fmt.allocPrint(arena, "{s}.r1cs", .{invocation.stem}),
            try std.fmt.allocPrint(arena, "{s}.sym", .{invocation.stem}),
        };
        var output = stage.openDir(io, invocation.output_dir, .{ .follow_symlinks = false, .iterate = true }) catch return error.Io;
        defer output.close(io);
        var entries = output.iterate();
        var seen: usize = 0;
        while (entries.next(io) catch return error.Io) |entry| {
            if (entry.kind != .file or !(std.mem.eql(u8, entry.name, names[0]) or std.mem.eql(u8, entry.name, names[1]))) return error.InvalidCircuit;
            seen += 1;
        }
        if (seen != names.len) return error.InvalidCircuit;
        for (artifacts, names, [_]@FieldType(manifest.Artifact, "kind"){ .r1cs, .sym }) |*artifact, name, kind| {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ invocation.output_dir, name });
            artifact.* = .{ .kind = kind, .file = record(arena, io, stage, path) catch |err| return ioError(err) };
        }
    } else {
        stage.deleteTree(io, invocation.output_dir) catch return error.Io;
    }

    var captured = planned;
    captured.capture = .{
        .sample_id = sample,
        .repetition = repetition,
        .classification = outcome.classification,
        .exit_code = outcome.exit_code,
        .signal = outcome.signal,
        .stdout = record(arena, io, stage, stdout_path) catch |err| return ioError(err),
        .stderr = record(arena, io, stage, stderr_path) catch |err| return ioError(err),
        .artifacts = artifacts,
        .counts = null,
        .timeout_ms = limits.timeout_ms,
    };
    const json = try std.json.Stringify.valueAlloc(arena, captured, .{ .whitespace = .indent_2 });
    var owner = try own(allocator, json);
    errdefer owner.deinit();
    try writeSynced(io, stage, manifest_name, json);

    staging.renamePreserve(stage_name, runs, sample, io) catch return error.Io;
    promoted = true;
    errdefer discard(io, runs, sample);
    const pointer = try std.fmt.allocPrint(arena, runs_dir ++ "/{s}/" ++ manifest_name ++ "\n", .{sample});
    const pending = try std.fmt.allocPrint(arena, pointer_name ++ ".{s}", .{&std.fmt.bytesToHex(nonce, .lower)});
    errdefer root.deleteFile(io, pending) catch |err| if (err != error.FileNotFound) std.log.warn("reference: orphan pointer {s}: {t}", .{ pending, err });
    try writeSynced(io, root, pending, pointer);
    root.rename(pending, root, pointer_name, io) catch return error.Io;
    return owner;
}

fn writeSynced(io: Io, dir: Dir, path: []const u8, bytes: []const u8) api.Failure!void {
    const file = dir.createFile(io, path, .{ .exclusive = true }) catch return error.Io;
    defer file.close(io);
    file.writeStreamingAll(io, bytes) catch return error.Io;
    file.sync(io) catch return error.Io;
}

/// Abort cleanup. It never masks the primary error; a failure leaves an unreferenced orphan.
fn discard(io: Io, dir: Dir, name: []const u8) void {
    dir.deleteTree(io, name) catch |err| std.log.warn("reference: orphan {s}: {t}", .{ name, err });
}

test "lane root compiles its command-line driver" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(@import("cli.zig"));
    _ = json_log;
}
