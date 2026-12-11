//! B36 corpus at every other prime: `tests/corpus/primes/<prime>.json` records, by digest, what the pinned
//! reference did with each fixture of the foundation, mixed and feature corpora at `--prime <prime>`
//! (captured by `PRIME=<prime> tools/reference/capture.sh`, digested by `tools/reference/primes.py`).
//! Each case compiles from its BN128 fixture at that prime: a reference acceptance must give the
//! recorded `.r1cs` and `.sym` SHA-256, a rejection or crash must fail. Reference timeouts are not run.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const manifest = @import("manifest");
const parallel = @import("parallel");

const testing = std.testing;
const Io = std.Io;
const record_root = "tests/corpus/primes";

const Entry = struct {
    case: []const u8,
    classification: []const u8,
    exit_code: ?i32,
    signal: ?u32,
    r1cs_sha256: ?[]const u8,
    sym_sha256: ?[]const u8,
    stdout_sha256: []const u8,
    stderr_sha256: ?[]const u8,
};

const Record = struct {
    record_version: u32,
    prime: []const u8,
    oracle_binary_sha256: []const u8,
    timeout_ms: u64,
    repetitions: u32,
    capture: []const u8,
    suites: std.json.ArrayHashMap([]const Entry),
};

/// The repository root: the nearest ancestor of the working directory holding `build.zig` and the records.
fn repositoryRoot(arena: std.mem.Allocator) !Io.Dir {
    var path: []const u8 = try Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    while (true) {
        const probe = try std.fs.path.join(arena, &.{ path, record_root });
        const build = try std.fs.path.join(arena, &.{ path, "build.zig" });
        if (Io.Dir.cwd().access(testing.io, probe, .{})) |_| {
            if (Io.Dir.cwd().access(testing.io, build, .{})) |_| return Io.Dir.cwd().openDir(testing.io, path, .{}) else |_| {}
        } else |_| {}
        path = std.fs.path.dirname(path) orelse return error.FileNotFound;
    }
}

fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

const Counts = struct { exact: usize = 0, rejected: usize = 0, skipped: usize = 0 };

/// Compiles one fixture at `prime` and compares it with its record; returns a problem or null.
fn check(gpa: std.mem.Allocator, arena: std.mem.Allocator, root: Io.Dir, prime: api.Prime, suite: []const u8, entry: Entry, counts: *Counts) !?[]const u8 {
    if (std.mem.eql(u8, entry.classification, "reference_timeout")) {
        counts.skipped += 1;
        return null;
    }
    const fixture = try std.fs.path.join(arena, &.{ suite, "fixtures", entry.case });
    const plan = (try manifest.parse(arena, try root.readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ fixture, "manifest.json" }), arena, .limited(1 << 22)))).value;
    if (plan.field != .bn128) return "the fixture is not a BN128 plan";
    for (plan.sources) |planned| {
        const bytes = try root.readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ fixture, planned.file.path }), arena, .limited(1 << 24));
        if (bytes.len != planned.file.byte_length or !std.mem.eql(u8, &hexDigest(bytes), planned.file.sha256)) return "a source differs from its fixture plan";
    }
    // Includes resolve on the filesystem, as the reference saw the fixture.
    const base = try root.realPathFileAlloc(testing.io, fixture, arena);
    const includes = try arena.alloc([]const u8, plan.include_dirs.len);
    for (includes, plan.include_dirs) |*include, dir| include.* = try std.fs.path.join(arena, &.{ base, dir });
    var report: circom.Report = .{};
    const result = circom.compileFiles(gpa, testing.io, .{
        .entry = try std.fs.path.join(arena, &.{ base, plan.entry }),
        .include_dirs = includes,
        .options = .{ .optimization = if (plan.mode == .O0) .O0 else .O1, .field = prime },
    }, &report);
    if (!std.mem.eql(u8, entry.classification, "accepted")) {
        var compiled = result catch {
            counts.rejected += 1;
            return null;
        };
        compiled.deinit();
        return try std.fmt.allocPrint(arena, "the reference {s}; okcircom accepts", .{entry.classification});
    }
    var compiled = result catch |err| return try std.fmt.allocPrint(arena, "the reference accepts; okcircom fails with {t} at {t}/{s}: {s}", .{ err, report.stage, report.code, report.message });
    defer compiled.deinit();
    const r1cs = hexDigest(compiled.value.r1cs);
    const sym = hexDigest(compiled.value.sym);
    if (!std.mem.eql(u8, &r1cs, entry.r1cs_sha256 orelse "")) return ".r1cs differs";
    if (!std.mem.eql(u8, &sym, entry.sym_sha256 orelse "")) return ".sym differs";
    counts.exact += 1;
    return null;
}

test "every other prime reproduces the reference corpus records" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try repositoryRoot(arena);
    defer root.close(testing.io);
    const previous = api.prime;
    defer api.prime = previous;
    var untraced: parallel.Untraced = .init();
    var problems: usize = 0;
    var total: Counts = .{};
    for (std.enums.values(api.Prime)) |prime| {
        if (prime == .bn128) continue;
        const path = try std.fmt.allocPrint(arena, "{s}/{t}.json", .{ record_root, prime });
        const bytes = try root.readFileAlloc(testing.io, path, arena, .limited(1 << 24));
        const record = try std.json.parseFromSliceLeaky(Record, arena, bytes, .{});
        try testing.expectEqualStrings(@tagName(prime), record.prime);
        var counts: Counts = .{};
        var suites = record.suites.map.iterator();
        while (suites.next()) |suite| for (suite.value_ptr.*) |entry| {
            if (try check(untraced.allocator(), arena, root, prime, suite.key_ptr.*, entry, &counts)) |problem| {
                std.debug.print("{t} {s}/{s}: {s}\n", .{ prime, suite.key_ptr.*, entry.case, problem });
                problems += 1;
            }
        };
        total.exact += counts.exact;
        total.rejected += counts.rejected;
        total.skipped += counts.skipped;
    }
    try untraced.deinit();
    try testing.expectEqual(0, problems);
    try testing.expect(total.exact > 0);
}
