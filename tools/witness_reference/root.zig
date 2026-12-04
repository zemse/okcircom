//! B25 reference witness adapter. `capture.sh` runs the pinned Circom's `--wasm` output under the host's
//! node and writes each case's golden outcome; this module holds the pin record and checks committed
//! goldens against it without node: schema, hashes, the accepted/rejected invariants and repetitions.
const std = @import("std");
const api = @import("api");

const Io = std.Io;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// Compiler, runtime and flag pins (`reference.json`), and the capture script they describe.
pub const pin_json = @embedFile("reference.json");
pub const capture_sh = @embedFile("capture.sh");

/// Goldens need at least this many agreeing repetitions.
pub const min_repetitions = 3;

pub const Pin = struct {
    compiler: struct {
        binary_sha256: []const u8,
        version_output: []const u8,
        argv: []const []const u8,
        generated: struct { @"generate_witness.js": []const u8, @"witness_calculator.js": []const u8 },
    },
    runtime: struct {
        name: []const u8,
        version: []const u8,
        binary_sha256: []const u8,
        argv: []const []const u8,
        sanity_check: []const u8,
    },
};

pub const Case = struct { case_id: []const u8, mode: []const u8, flags: ?[]const u8 = null, provenance: []const u8 };

pub const Outcome = struct {
    case_id: []const u8,
    mode: []const u8,
    /// More simplification arguments after the mode flag, such as `--O2round 1`; O2 only.
    flags: ?[]const u8 = null,
    repetitions: u32,
    exit_code: u8,
    /// The first stderr line starting with an Error name; null exactly when accepted.
    @"error": ?[]const u8,
    wasm_sha256: []const u8,
    wtns_sha256: ?[]const u8,
    wtns_bytes: u64,
};

pub fn parsePin(arena: std.mem.Allocator) api.Failure!Pin {
    return std.json.parseFromSliceLeaky(Pin, arena, pin_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidManifest,
    };
}

fn isHash(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// Checks one golden directory: `case.json`, `outcome.json`, `input.json`, `sources/main.circom`, and
/// `witness.wtns` exactly when accepted, matching the outcome's hash and length.
pub fn checkGolden(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) api.Failure!Outcome {
    return checkCase(arena, io, dir, name, null);
}

/// `checkGolden` for an O2 outcome of `tests/witness/io/o2`, whose input and sources are in `golden`; it may
/// name `flags`.
pub fn checkO2(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, golden: Io.Dir) api.Failure!Outcome {
    return checkCase(arena, io, dir, name, golden);
}

fn checkCase(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, golden: ?Io.Dir) api.Failure!Outcome {
    const read = struct {
        fn read(a: std.mem.Allocator, i: Io, d: Io.Dir, path: []const u8) api.Failure![]const u8 {
            return d.readFileAlloc(i, path, a, .limited(1 << 24)) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Io,
            };
        }
    }.read;
    const case = std.json.parseFromSliceLeaky(Case, arena, try read(arena, io, dir, "case.json"), .{}) catch return error.InvalidManifest;
    const outcome = std.json.parseFromSliceLeaky(Outcome, arena, try read(arena, io, dir, "outcome.json"), .{}) catch return error.InvalidManifest;
    if (!std.mem.eql(u8, case.case_id, name) or !std.mem.eql(u8, outcome.case_id, name)) return error.InvalidManifest;
    if (!std.mem.eql(u8, case.mode, outcome.mode)) return error.InvalidManifest;
    if (golden != null) {
        if (!std.mem.eql(u8, case.mode, "O2")) return error.InvalidManifest;
    } else if (!std.mem.eql(u8, case.mode, "O0") and !std.mem.eql(u8, case.mode, "O1")) return error.InvalidManifest;
    if ((case.flags == null) != (outcome.flags == null)) return error.InvalidManifest;
    if (case.flags) |flags| if (golden == null or !std.mem.eql(u8, flags, outcome.flags.?)) return error.InvalidManifest;
    if (outcome.repetitions < min_repetitions or !isHash(outcome.wasm_sha256)) return error.InvalidManifest;
    _ = try read(arena, io, golden orelse dir, "input.json");
    _ = try read(arena, io, golden orelse dir, "sources/main.circom");
    const wtns: ?[]const u8 = dir.readFileAlloc(io, "witness.wtns", arena, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
    if (outcome.@"error") |message| {
        if (outcome.exit_code == 0 or message.len == 0 or wtns != null) return error.InvalidManifest;
        if (outcome.wtns_sha256 != null or outcome.wtns_bytes != 0) return error.InvalidManifest;
    } else {
        const bytes = wtns orelse return error.InvalidManifest;
        if (outcome.exit_code != 0 or bytes.len != outcome.wtns_bytes) return error.InvalidManifest;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), outcome.wtns_sha256 orelse "")) return error.InvalidManifest;
        if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "wtns")) return error.InvalidManifest;
    }
    return outcome;
}

const testing = std.testing;
const golden_root = "tests/witness/io/golden";

fn repositoryRoot(arena: std.mem.Allocator) !Io.Dir {
    var path: []const u8 = try Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    while (true) {
        const probe = try std.fs.path.join(arena, &.{ path, golden_root });
        if (Io.Dir.cwd().access(testing.io, probe, .{})) |_| return Io.Dir.cwd().openDir(testing.io, path, .{}) else |_| {}
        path = std.fs.path.dirname(path) orelse return error.FileNotFound;
    }
}

test "support is enabled and declarations compile" {
    try checkSupport();
    testing.refAllDecls(@This());
}

test "the pin names the compiler oracle, node and the flags capture.sh passes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pin = try parsePin(arena);
    for ([_][]const u8{ pin.compiler.binary_sha256, pin.runtime.binary_sha256, pin.compiler.generated.@"generate_witness.js", pin.compiler.generated.@"witness_calculator.js" }) |hash| try testing.expect(isHash(hash));
    try testing.expectEqualStrings("node", pin.runtime.name);
    try testing.expectEqualStrings("v25.9.0", pin.runtime.version);

    // The compiler pin is the active reference oracle.
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    const Oracle = struct { binary_sha256: []const u8 };
    const oracle = try std.json.parseFromSliceLeaky(Oracle, arena, try root.readFileAlloc(testing.io, "tools/reference/oracle.json", arena, .limited(1 << 20)), .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(oracle.binary_sha256, pin.compiler.binary_sha256);

    // capture.sh runs exactly the pinned argv, with the mode flag and the case's flags in place of --O1 and PRIME
    // (default bn128) in place of bn128.
    const compile = try std.mem.join(arena, " ", pin.compiler.argv[1..]);
    const moded = try std.mem.replaceOwned(u8, arena, compile, "--O1", "\"--$mode\" $flags");
    const flagged = try std.mem.replaceOwned(u8, arena, moded, "--prime bn128", "--prime \"$prime\"");
    try testing.expect(std.mem.indexOf(u8, capture_sh, try std.fmt.allocPrint(arena, "\"$circom\" {s})", .{flagged})) != null);
    const run = try std.mem.join(arena, " ", pin.runtime.argv[1..]);
    try testing.expect(std.mem.indexOf(u8, capture_sh, try std.fmt.allocPrint(arena, "\"$node\" {s})", .{run})) != null);
}

test "every committed witness golden is consistent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var goldens = try root.openDir(testing.io, golden_root, .{ .iterate = true });
    defer goldens.close(testing.io);
    var iterator = goldens.iterate();
    var accepted: usize = 0;
    var rejected: usize = 0;
    while (try iterator.next(testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        var dir = try goldens.openDir(testing.io, entry.name, .{});
        defer dir.close(testing.io);
        const outcome = checkGolden(arena, testing.io, dir, entry.name) catch |err| {
            std.debug.print("witness golden {s}: {t}\n", .{ entry.name, err });
            return err;
        };
        if (outcome.@"error" == null) accepted += 1 else rejected += 1;
    }
    try testing.expectEqual(112, accepted);
    try testing.expectEqual(38, rejected);
}

test "every committed O2 witness of an O1 golden is consistent" {
    // `<golden>.o2` for every O1 golden, and `.o2r1`, `.o2r2` or `.o2old` with their flags where those keep
    // other wires (`golden_o2.sh`).
    const variants = [_]struct { []const u8, ?[]const u8 }{ .{ "o2", null }, .{ "o2r1", "--O2round 1" }, .{ "o2r2", "--O2round 2" }, .{ "o2old", "--use_old_simplification_heuristics" } };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    var cases = try root.openDir(testing.io, "tests/witness/io/o2", .{ .iterate = true });
    defer cases.close(testing.io);
    var iterator = cases.iterate();
    var count: usize = 0;
    while (try iterator.next(testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        const dot = std.mem.lastIndexOfScalar(u8, entry.name, '.') orelse return error.InvalidManifest;
        const flags = for (variants) |variant| {
            if (std.mem.eql(u8, entry.name[dot + 1 ..], variant[0])) break variant[1];
        } else return error.InvalidManifest;
        if (!std.mem.endsWith(u8, entry.name[0..dot], "_o1")) return error.InvalidManifest;
        var dir = try cases.openDir(testing.io, entry.name, .{});
        defer dir.close(testing.io);
        var golden = try root.openDir(testing.io, try std.fs.path.join(arena, &.{ golden_root, entry.name[0..dot] }), .{});
        defer golden.close(testing.io);
        const outcome = checkO2(arena, testing.io, dir, entry.name, golden) catch |err| {
            std.debug.print("O2 witness {s}: {t}\n", .{ entry.name, err });
            return err;
        };
        if (!((flags == null and outcome.flags == null) or (flags != null and outcome.flags != null and std.mem.eql(u8, flags.?, outcome.flags.?)))) return error.InvalidManifest;
        count += 1;
    }
    try testing.expectEqual(112, count);
}
