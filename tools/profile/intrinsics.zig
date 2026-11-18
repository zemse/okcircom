//! P1 machine intrinsics for the floors in reports/bench/headroom.md: field arithmetic, copy bandwidth, page
//! faults, SHA-256, hash maps, small allocations and file writes. Prints one tab-separated line per measurement.
//! Built by `zig build profile-probes`.
const std = @import("std");
const field = @import("field");
const bn = field.bn128;

var io_g: std.Io = undefined;
fn now() u64 {
    return @intCast(std.Io.Timestamp.now(io_g, .awake).toNanoseconds());
}

const p: u256 = bn.modulus;

// Reference floor: 4x64 CIOS Montgomery multiplication.
const N = [4]u64{ @truncate(p), @truncate(p >> 64), @truncate(p >> 128), @truncate(p >> 192) };
const n0inv: u64 = blk: {
    var inv: u64 = 1;
    for (0..6) |_| inv = inv *% (2 -% N[0] *% inv);
    break :blk 0 -% inv;
};
fn montMul(a: [4]u64, b: [4]u64) [4]u64 {
    var t: [6]u64 = @splat(0);
    for (0..4) |i| {
        var c: u64 = 0;
        for (0..4) |j| {
            const s: u128 = @as(u128, t[j]) + @as(u128, a[j]) * b[i] + c;
            t[j] = @truncate(s);
            c = @truncate(s >> 64);
        }
        var s: u128 = @as(u128, t[4]) + c;
        t[4] = @truncate(s);
        t[5] = @truncate(s >> 64);
        const m = t[0] *% n0inv;
        s = @as(u128, t[0]) + @as(u128, m) * N[0];
        c = @truncate(s >> 64);
        for (1..4) |j| {
            s = @as(u128, t[j]) + @as(u128, m) * N[j] + c;
            t[j - 1] = @truncate(s);
            c = @truncate(s >> 64);
        }
        s = @as(u128, t[4]) + c;
        t[3] = @truncate(s);
        t[4] = t[5] + @as(u64, @truncate(s >> 64));
    }
    var r: [4]u64 = t[0..4].*;
    const rv: u256 = @bitCast(r);
    if (t[4] != 0 or rv >= p) r = @bitCast(rv -% p);
    return r;
}

fn report(name: []const u8, value: f64, unit: []const u8) void {
    std.debug.print("{s}\t{d:.3}\t{s}\n", .{ name, value, unit });
}

pub fn main(init: std.process.Init) !void {
    io_g = init.io;
    const gpa = init.gpa;
    // Field multiplication, the project's path.
    {
        var x: u256 = 123456789;
        const y: u256 = 987654321987654321;
        const n: u64 = 2_000_000;
        const t = now();
        for (0..n) |_| x = try bn.mul(x, y);
        report("bn128.mul (src)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        std.mem.doNotOptimizeAway(x);
    }
    {
        var x: u256 = 123456789;
        const y = try bn.prepare(987654321987654321);
        const n: u64 = 20_000_000;
        const t = now();
        for (0..n) |_| x = try bn.mulPrepared(x, y);
        report("bn128.mulPrepared (src)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        std.mem.doNotOptimizeAway(x);
    }
    {
        var x: [4]u64 = .{ 123456789, 0, 0, 0 };
        const y: [4]u64 = .{ 987654321987654321, 1, 2, 3 };
        const n: u64 = 20_000_000;
        const t = now();
        for (0..n) |_| x = montMul(x, y);
        report("montgomery CIOS mul (floor)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        std.mem.doNotOptimizeAway(x);
    }
    {
        var x: u256 = 5;
        const n: u64 = 200_000;
        const t = now();
        for (0..n) |_| x = bn.add(try bn.inverse(x), 3);
        report("bn128.inverse binary EEA (src)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        std.mem.doNotOptimizeAway(x);
    }
    {
        var x: u256 = 5;
        const n: u64 = 20_000;
        const t = now();
        for (0..n) |_| x = bn.add(try bn.pow(x, p - 2), 3);
        report("bn128.pow a^(p-2) Fermat (src)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        std.mem.doNotOptimizeAway(x);
    }
    {
        var x: u256 = 5;
        const n: u64 = 2_000_000;
        const t = now();
        for (0..n) |_| x = bn.add(x, 0x1234567890abcdef1234567890abcdef);
        report("bn128.add (src)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        std.mem.doNotOptimizeAway(x);
    }
    // Memory copy bandwidth at working-set sizes.
    for ([_]usize{ 32 << 10, 1 << 20, 8 << 20, 64 << 20, 512 << 20 }) |size| {
        const a = try gpa.alloc(u8, size);
        defer gpa.free(a);
        const b = try gpa.alloc(u8, size);
        defer gpa.free(b);
        @memset(a, 1);
        @memset(b, 2);
        const reps: usize = @max(4, (2 << 30) / size);
        const t = now();
        for (0..reps) |r| {
            a[r % size] +%= 1;
            @memcpy(b, a);
        }
        const ns = now() - t;
        std.mem.doNotOptimizeAway(b[size / 2]);
        var buf: [64]u8 = undefined;
        report(try std.fmt.bufPrint(&buf, "memcpy {d} KiB", .{size >> 10}), @as(f64, @floatFromInt(size * reps)) / @as(f64, @floatFromInt(ns)), "GB/s (bytes copied)");
    }
    // First touch of fresh pages (page faults + zero fill).
    {
        const size: usize = 512 << 20;
        const a = try std.heap.page_allocator.alloc(u8, size);
        defer std.heap.page_allocator.free(a);
        const t = now();
        var i: usize = 0;
        while (i < size) : (i += 16384) a[i] = 1;
        const ns = now() - t;
        report("first touch per 16 KiB page", @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(size / 16384)), "ns/page");
        report("first touch bandwidth", @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(ns)), "GB/s");
    }
    // SHA-256 throughput.
    {
        const size: usize = 64 << 20;
        const a = try gpa.alloc(u8, size);
        defer gpa.free(a);
        @memset(a, 3);
        var d: [32]u8 = undefined;
        const t = now();
        std.crypto.hash.sha2.Sha256.hash(a, &d, .{});
        const ns = now() - t;
        std.mem.doNotOptimizeAway(d);
        report("sha256", @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(ns)), "GB/s");
    }
    // Hash map insert and lookup, 1M u64 keys.
    {
        var map: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer map.deinit(gpa);
        const n: u32 = 1_000_000;
        var rng = std.Random.DefaultPrng.init(1);
        const keys = try gpa.alloc(u64, n);
        defer gpa.free(keys);
        for (keys) |*k| k.* = rng.random().int(u64);
        var t = now();
        for (keys, 0..) |k, i| try map.put(gpa, k, @intCast(i));
        report("hashmap put (1M, growing)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        var sum: u64 = 0;
        t = now();
        for (keys) |k| sum += map.get(k).?;
        report("hashmap get (1M)", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        std.mem.doNotOptimizeAway(sum);
    }
    // Small allocations.
    {
        const n: usize = 1_000_000;
        const ptrs = try gpa.alloc([]u8, n);
        defer gpa.free(ptrs);
        var t = now();
        for (ptrs) |*q| q.* = try gpa.alloc(u8, 48);
        report("malloc 48 B", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
        t = now();
        for (ptrs) |q| gpa.free(q);
        report("free 48 B", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)), "ns/op");
    }
    // File create + write 4 KiB + fsync + close, and without fsync; then rename.
    {
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io_g, "intr-tmp") catch {};
        var dir = try cwd.openDir(io_g, "intr-tmp", .{});
        defer dir.close(io_g);
        var data: [4096]u8 = @splat(5);
        for ([_]bool{ true, false }) |sync| {
            const n: usize = 40;
            const t = now();
            for (0..n) |i| {
                var name: [32]u8 = undefined;
                const s = try std.fmt.bufPrint(&name, "f{d}{s}", .{ i, if (sync) "s" else "n" });
                const f = try dir.createFile(io_g, s, .{});
                try f.writeStreamingAll(io_g, &data);
                if (sync) try f.sync(io_g);
                f.close(io_g);
            }
            report(if (sync) "create+write 4K+fsync+close" else "create+write 4K+close", @as(f64, @floatFromInt(now() - t)) / @as(f64, @floatFromInt(n)) / 1000.0, "us/file");
        }
        // Large file write with and without fsync.
        const big = try gpa.alloc(u8, 64 << 20);
        defer gpa.free(big);
        @memset(big, 9);
        for ([_]bool{ false, true }) |sync| {
            const t = now();
            const f = try dir.createFile(io_g, if (sync) "bigs" else "bign", .{});
            try f.writeStreamingAll(io_g, big);
            if (sync) try f.sync(io_g);
            f.close(io_g);
            report(if (sync) "write 64 MiB + fsync" else "write 64 MiB", @as(f64, @floatFromInt(now() - t)) / 1e6, "ms");
        }
    }
}
