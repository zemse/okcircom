//! Times the B23 interpreter with B25 io on one circuit and input, for comparison with its generated
//! Zig witness calculator (reports/witness-codegen). Compilation is untimed; each run is
//! `witness_io.generate` from input JSON to `.wtns` bytes, as the generated binary does.
//!
//!   zig build codegen-bench -Doptimize=ReleaseFast -- ENTRY INPUT RUNS OUT [-l DIR]... [--O0]
//!
//! Prints the median and minimum run time and the peak bytes the run held allocated, and writes the
//! last `.wtns` to OUT.
const std = @import("std");
const api = @import("api");
const circom = @import("circom");
const source = @import("source");
const witness_io = @import("witness_io");

const Io = std.Io;

/// Tracks the peak of bytes held through it.
const Counting = struct {
    child: std.mem.Allocator,
    held: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *Counting, by: usize) void {
        self.held += by;
        self.peak = @max(self.peak, self.held);
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(raw));
        const out = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.grow(len);
        return out;
    }

    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(raw));
        if (!self.child.rawResize(memory, alignment, new_len, ret)) return false;
        self.held -= memory.len;
        self.grow(new_len);
        return true;
    }

    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(raw));
        const out = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        self.held -= memory.len;
        self.grow(new_len);
        return out;
    }

    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Counting = @ptrCast(@alignCast(raw));
        self.child.rawFree(memory, alignment, ret);
        self.held -= memory.len;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 5) {
        std.debug.print("usage: codegen-bench ENTRY INPUT RUNS OUT [-l DIR]... [--O0]\n", .{});
        std.process.exit(2);
    }
    var includes: std.ArrayList([]const u8) = .empty;
    var mode: @FieldType(api.CompileOptions, "optimization") = .O1;
    var index: usize = 5;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--O0")) {
            mode = .O0;
        } else if (std.mem.eql(u8, args[index], "-l") and index + 1 < args.len) {
            index += 1;
            try includes.append(arena, args[index]);
        } else return error.InvalidArgument;
    }
    const runs = try std.fmt.parseUnsigned(usize, args[3], 10);
    const gpa = std.heap.smp_allocator;
    const sources = try source.resolve(arena, io, .{ .entry = args[1], .include_dirs = includes.items, .max_bytes = 1 << 30, .max_files = 1 << 16 });
    const compiled = try circom.compileSources(arena, sources.value, .{ .optimization = mode }, null, null);
    const elaborated = try circom.elaborateSourcesWith(arena, sources.value, null, &circom.registered_features);
    const json = try Io.Dir.cwd().readFileAlloc(io, args[2], arena, .unlimited);

    const times = try arena.alloc(u64, runs);
    var peak: usize = 0;
    var last: []const u8 = "";
    for (times) |*time| {
        var counting: Counting = .{ .child = gpa };
        const start = Io.Timestamp.now(io, .awake);
        var failed: witness_io.Failed = undefined;
        var bytes = try witness_io.generate(counting.allocator(), elaborated.value.witness, elaborated.value.circuit.signals, compiled.value.wire_signals, json, .{}, &failed);
        time.* = @intCast(start.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds());
        peak = @max(peak, counting.peak);
        last = try arena.dupe(u8, bytes.value);
        bytes.deinit();
    }
    std.mem.sortUnstable(u64, times, {}, std.sort.asc(u64));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = last });
    std.debug.print("interpreter runs={d} median_ms={d:.3} min_ms={d:.3} peak_heap_bytes={d} wtns_bytes={d}\n", .{
        runs,
        @as(f64, @floatFromInt(times[runs / 2])) / 1e6,
        @as(f64, @floatFromInt(times[0])) / 1e6,
        peak,
        last.len,
    });
}
