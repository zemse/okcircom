const std = @import("std");

pub const File = struct { path: []const u8, sha256: []const u8, byte_length: u64 };
pub const Source = struct { file: File, provenance: []const u8, license: []const u8 };
pub const Environment = struct { name: []const u8, value: []const u8 };
pub const Toolchain = struct { name: []const u8, version: []const u8 };
pub const Oracle = struct {
    release: []const u8,
    revision: []const u8,
    binary_sha256: []const u8,
    source_sha256: []const u8,
    source_url: []const u8,
    toolchains: []const Toolchain,
    os: []const u8,
    architecture: []const u8,
};
pub const Artifact = struct { kind: enum { r1cs, sym, wtns }, file: File };
pub const Classification = enum { accepted, rejected, reference_crash, reference_timeout, unsupported };
pub const Counts = struct { wires: u64, labels: u64, constraints: u64, nonzero_terms: u64 };
pub const Capture = struct {
    sample_id: []const u8,
    repetition: u32,
    classification: Classification,
    exit_code: ?i32,
    signal: ?u32,
    stdout: File,
    stderr: File,
    artifacts: []const Artifact,
    counts: ?Counts,
    /// Wall-clock limit the runner applied, in milliseconds. Absent or null only in captures that predate the limit.
    timeout_ms: ?u64 = null,
};
pub const Manifest = struct {
    schema_version: u32,
    case_id: []const u8,
    mode: enum { O0, O1 },
    /// The `--prime` the reference ran with, as `api.Prime` names it.
    field: enum { bn128, bls12377, bls12381, goldilocks, grumpkin, pallas, secq256r1, vesta },
    expected: Classification,
    entry: []const u8,
    include_dirs: []const []const u8,
    sources: []const Source,
    oracle: Oracle,
    argv: []const []const u8,
    environment: []const Environment,
    capture: ?Capture,
};

pub const ValidationError = error{InvalidManifest};

pub fn relativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |byte| if (byte < 32 or byte == 127 or byte == '\\' or byte == ':') return false;
    }
    return true;
}

fn hex(text: []const u8, length: usize) bool {
    if (text.len != length) return false;
    for (text) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return false;
    return true;
}

fn identifier(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return false;
    return true;
}

fn file(record: File) ValidationError!void {
    if (!relativePath(record.path) or !hex(record.sha256, 64)) return error.InvalidManifest;
}

pub fn validate(manifest: Manifest) ValidationError!void {
    if (manifest.schema_version != 1 or !identifier(manifest.case_id) or !relativePath(manifest.entry)) return error.InvalidManifest;
    if (!std.mem.eql(u8, manifest.oracle.release, "v2.2.3") or !std.mem.eql(u8, manifest.oracle.revision, "ad44e915a12bb047b05745c2884aad9cc8326bc6")) return error.InvalidManifest;
    if (!hex(manifest.oracle.binary_sha256, 64) or !hex(manifest.oracle.source_sha256, 64) or manifest.oracle.source_url.len == 0 or manifest.oracle.os.len == 0 or manifest.oracle.architecture.len == 0 or manifest.oracle.toolchains.len == 0) return error.InvalidManifest;
    for (manifest.oracle.toolchains) |toolchain| if (toolchain.name.len == 0 or toolchain.version.len == 0) return error.InvalidManifest;
    for (manifest.include_dirs) |path| if (!relativePath(path)) return error.InvalidManifest;
    var has_entry = false;
    for (manifest.sources, 0..) |source, index| {
        try file(source.file);
        if (source.provenance.len == 0 or source.license.len == 0) return error.InvalidManifest;
        if (std.mem.eql(u8, source.file.path, manifest.entry)) has_entry = true;
        for (manifest.sources[0..index]) |prior| if (std.mem.eql(u8, prior.file.path, source.file.path)) return error.InvalidManifest;
    }
    if (!has_entry or manifest.argv.len == 0) return error.InvalidManifest;
    var has_mode = false;
    for (manifest.argv) |arg| {
        if (std.mem.eql(u8, arg, "--O0") or std.mem.eql(u8, arg, "--O1") or std.mem.startsWith(u8, arg, "--O2")) {
            const expected = if (manifest.mode == .O0) "--O0" else "--O1";
            if (has_mode or !std.mem.eql(u8, arg, expected)) return error.InvalidManifest;
            has_mode = true;
        }
        if (arg.len == 0 or arg[0] == '/' or std.mem.indexOf(u8, arg, "../") != null or std.mem.indexOf(u8, arg, "=/") != null or std.mem.indexOf(u8, arg, "\\") != null) return error.InvalidManifest;
    }
    if (!has_mode) return error.InvalidManifest;
    for (manifest.environment, 0..) |entry, index| {
        if (!identifier(entry.name)) return error.InvalidManifest;
        for (manifest.environment[0..index]) |prior| if (std.mem.eql(u8, prior.name, entry.name)) return error.InvalidManifest;
    }
    if (manifest.capture) |capture| {
        if (!identifier(capture.sample_id) or (capture.exit_code == null) == (capture.signal == null)) return error.InvalidManifest;
        if (capture.exit_code) |code| if (code < 0) return error.InvalidManifest;
        if (capture.signal) |signal| if (signal == 0) return error.InvalidManifest;
        if (capture.timeout_ms) |limit| if (limit == 0) return error.InvalidManifest;
        const timeout = capture.classification == .reference_timeout;
        if (timeout and capture.timeout_ms == null) return error.InvalidManifest;
        try file(capture.stdout);
        try file(capture.stderr);
        if (std.mem.eql(u8, capture.stdout.path, capture.stderr.path)) return error.InvalidManifest;
        for (manifest.sources) |source| {
            if (std.mem.eql(u8, source.file.path, capture.stdout.path) or std.mem.eql(u8, source.file.path, capture.stderr.path)) return error.InvalidManifest;
        }
        const success = capture.exit_code != null and capture.exit_code.? == 0;
        if (!timeout and (capture.classification == .accepted) != success) return error.InvalidManifest;
        if (capture.signal != null and capture.classification != .reference_crash and !timeout) return error.InvalidManifest;
        if (capture.classification != .accepted and (capture.artifacts.len != 0 or capture.counts != null)) return error.InvalidManifest;
        var r1cs = false;
        var sym = false;
        for (capture.artifacts, 0..) |artifact, index| {
            try file(artifact.file);
            for (manifest.sources) |source| if (std.mem.eql(u8, source.file.path, artifact.file.path)) return error.InvalidManifest;
            if (std.mem.eql(u8, artifact.file.path, capture.stdout.path) or std.mem.eql(u8, artifact.file.path, capture.stderr.path)) return error.InvalidManifest;
            for (capture.artifacts[0..index]) |prior| if (prior.kind == artifact.kind or std.mem.eql(u8, prior.file.path, artifact.file.path)) return error.InvalidManifest;
            r1cs = r1cs or artifact.kind == .r1cs;
            sym = sym or artifact.kind == .sym;
        }
        if (capture.classification == .accepted and (!r1cs or !sym)) return error.InvalidManifest;
    }
}

fn keyIn(key: []const u8, keys: []const []const u8) bool {
    for (keys) |candidate| if (std.mem.eql(u8, key, candidate)) return true;
    return false;
}

fn validateShape(value: std.json.Value, key: []const u8) ValidationError!void {
    if (value == .null and keyIn(key, &.{ "capture", "counts", "exit_code", "signal", "timeout_ms" })) return;
    if (keyIn(key, &.{ "schema_version", "byte_length", "repetition", "exit_code", "signal", "wires", "labels", "constraints", "nonzero_terms", "timeout_ms" })) {
        if (value != .number_string) return error.InvalidManifest;
    } else if (keyIn(key, &.{ "argv", "include_dirs" })) {
        if (value != .array) return error.InvalidManifest;
        for (value.array.items) |item| if (item != .string) return error.InvalidManifest;
    } else if (keyIn(key, &.{ "sources", "toolchains", "environment", "artifacts" })) {
        if (value != .array) return error.InvalidManifest;
        for (value.array.items) |item| try validateShape(item, "object");
    } else if (keyIn(key, &.{ "object", "oracle", "file", "capture", "counts", "stdout", "stderr" })) {
        if (value != .object) return error.InvalidManifest;
        var fields = value.object.iterator();
        while (fields.next()) |field| try validateShape(field.value_ptr.*, field.key_ptr.*);
    } else if (value != .string) return error.InvalidManifest;
}

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Manifest) {
    const parsed = try std.json.parseFromSlice(Manifest, allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const raw = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .parse_numbers = false });
    defer raw.deinit();
    try validateShape(raw.value, "object");
    try validate(parsed.value);
    return parsed;
}

test "fixture v1 roundtrip and fail-closed version, pin, paths and status" {
    const bytes = @embedFile("example-v1.json");
    const parsed = try parse(std.testing.allocator, bytes);
    defer parsed.deinit();
    var value = parsed.value;
    value.schema_version = 2;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    value.oracle.revision = "development";
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    value.entry = "../secret";
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    value.capture.?.exit_code = 1;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    value.capture.?.classification = .rejected;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    value.capture.?.artifacts = &.{};
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    value.oracle.binary_sha256 = "not-a-digest";
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    value.capture.?.stdout.path = value.entry;
    try std.testing.expectError(error.InvalidManifest, validate(value));
}

test "manifest rejects unknown fields and malformed JSON" {
    try std.testing.expectError(error.UnknownField, parse(std.testing.allocator, "{\"unknown\":true}"));
    try std.testing.expectError(error.UnexpectedEndOfInput, parse(std.testing.allocator, "{"));
}

test "JSON schema types cannot be coerced from strings or byte arrays" {
    const replacements = .{
        .{ "\"schema_version\": 1", "\"schema_version\": \"1\"" },
        .{ "\"byte_length\": 0", "\"byte_length\": \"0\"" },
        .{ "\"exit_code\": 0", "\"exit_code\": \"0\"" },
        .{ "\"repetition\": 0", "\"repetition\": \"0\"" },
        .{ "\"case_id\": \"synthetic-schema-only\"", "\"case_id\": [115]" },
    };
    inline for (replacements) |replacement| {
        const bytes = try std.mem.replaceOwned(u8, std.testing.allocator, @embedFile("example-v1.json"), replacement[0], replacement[1]);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(error.InvalidManifest, parse(std.testing.allocator, bytes));
    }
}

test "valid crash status rejects a quoted signal number" {
    const parsed = try parse(std.testing.allocator, @embedFile("example-v1.json"));
    defer parsed.deinit();
    var crash = parsed.value;
    crash.capture.?.classification = .reference_crash;
    crash.capture.?.exit_code = null;
    crash.capture.?.signal = 6;
    crash.capture.?.artifacts = &.{};
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, crash, .{});
    defer std.testing.allocator.free(bytes);
    const valid = try parse(std.testing.allocator, bytes);
    defer valid.deinit();
    const quoted = try std.mem.replaceOwned(u8, std.testing.allocator, bytes, "\"signal\":6", "\"signal\":\"6\"");
    defer std.testing.allocator.free(quoted);
    try std.testing.expect(!std.mem.eql(u8, bytes, quoted));
    try std.testing.expectError(error.InvalidManifest, parse(std.testing.allocator, quoted));
}

test "capture paths cannot escape root" {
    for ([_][]const u8{ "", "/tmp/x", "../x", "a/../x", "./x", "a//x", "a/", "C:x", "a\\x", "a\n" }) |path| try std.testing.expect(!relativePath(path));
    try std.testing.expect(relativePath("sources/main.circom"));
}

test "planned, rejected and crash captures remain distinguishable" {
    const parsed = try parse(std.testing.allocator, @embedFile("example-v1.json"));
    defer parsed.deinit();
    var value = parsed.value;
    value.capture = null;
    try validate(value);
    value = parsed.value;
    value.capture.?.exit_code = 1;
    value.capture.?.classification = .rejected;
    value.capture.?.artifacts = &.{};
    try validate(value);
    value.capture.?.exit_code = 101;
    value.capture.?.classification = .reference_crash;
    try validate(value);
    value.capture.?.exit_code = null;
    value.capture.?.signal = 6;
    try validate(value);
    value.capture.?.classification = .rejected;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    const duplicates = [_]Source{ value.sources[0], value.sources[0] };
    value.sources = &duplicates;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = parsed.value;
    const artifacts = [_]Artifact{ value.capture.?.artifacts[0], value.capture.?.artifacts[0] };
    value.capture.?.artifacts = &artifacts;
    try std.testing.expectError(error.InvalidManifest, validate(value));
}

test "capture timeout limit is optional, positive and an unquoted integer" {
    const parsed = try parse(std.testing.allocator, @embedFile("example-v1.json"));
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?u64, null), parsed.value.capture.?.timeout_ms);
    var value = parsed.value;
    value.capture.?.timeout_ms = 60_000;
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, value, .{});
    defer std.testing.allocator.free(bytes);
    const reparsed = try parse(std.testing.allocator, bytes);
    defer reparsed.deinit();
    try std.testing.expectEqual(@as(?u64, 60_000), reparsed.value.capture.?.timeout_ms);
    const quoted = try std.mem.replaceOwned(u8, std.testing.allocator, bytes, "\"timeout_ms\":60000", "\"timeout_ms\":\"60000\"");
    defer std.testing.allocator.free(quoted);
    try std.testing.expect(!std.mem.eql(u8, bytes, quoted));
    try std.testing.expectError(error.InvalidManifest, parse(std.testing.allocator, quoted));
    value.capture.?.timeout_ms = 0;
    try std.testing.expectError(error.InvalidManifest, validate(value));
}

test "timeout captures need their limit and stay distinct from crashes and rejections" {
    const parsed = try parse(std.testing.allocator, @embedFile("example-v1.json"));
    defer parsed.deinit();
    var timeout = parsed.value;
    timeout.expected = .reference_timeout;
    timeout.capture.?.classification = .reference_timeout;
    timeout.capture.?.exit_code = null;
    timeout.capture.?.signal = 15;
    timeout.capture.?.artifacts = &.{};
    timeout.capture.?.timeout_ms = 30_000;
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, timeout, .{});
    defer std.testing.allocator.free(bytes);
    const reparsed = try parse(std.testing.allocator, bytes);
    defer reparsed.deinit();
    try std.testing.expectEqual(Classification.reference_timeout, reparsed.value.expected);
    try std.testing.expectEqual(Classification.reference_timeout, reparsed.value.capture.?.classification);
    try std.testing.expectEqual(@as(?u64, 30_000), reparsed.value.capture.?.timeout_ms);
    try std.testing.expectEqual(@as(?u32, 15), reparsed.value.capture.?.signal);

    var value = timeout;
    value.capture.?.signal = null;
    value.capture.?.exit_code = 0;
    try validate(value);
    value.capture.?.exit_code = 1;
    try validate(value);
    value.capture.?.timeout_ms = null;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = timeout;
    value.capture.?.artifacts = parsed.value.capture.?.artifacts;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value = timeout;
    value.capture.?.classification = .rejected;
    try std.testing.expectError(error.InvalidManifest, validate(value));
    value.capture.?.classification = .reference_crash;
    try validate(value);
}

fn parseWithAllocator(allocator: std.mem.Allocator) !void {
    const parsed = try parse(allocator, @embedFile("example-v1.json"));
    defer parsed.deinit();
}

test "every manifest allocation failure is leak free" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseWithAllocator, .{});
}

test "schema is versioned JSON and allocation failure is propagated" {
    const schema = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("fixture-v1.schema.json"), .{});
    defer schema.deinit();
    try std.testing.expectEqualStrings("https://json-schema.org/draft/2020-12/schema", schema.value.object.get("$schema").?.string);
    var buffer: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&buffer);
    try std.testing.expectError(error.OutOfMemory, parse(allocator.allocator(), @embedFile("example-v1.json")));
}
