//! P2 pipeline probe: runs what `okcircom --O2 --simplification_substitution --r1cs --sym --wasm --c` runs, in
//! process and in `compileCommand`'s order, and prints one JSON line per segment: wall time, bytes requested from
//! the allocator, peak live allocator bytes, and the process's peak and final physical footprint (polled every
//! 1 ms). Then, with `counts`, one line of circuit counts from a separate elaboration.
//! Built by `zig build profile-probes`.
//!   pipeline-probe ENTRY OUT_DIR O1|O2 counts|nocounts [-l DIR]...
const std = @import("std");
const circom = @import("circom");
const output = @import("output");
const source = @import("source");
const api = circom.api;

extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *RusageInfoV0) c_int;
extern "c" fn getpid() c_int;
extern "c" fn usleep(usec: c_uint) c_int;

/// `struct rusage_info_v0` from <sys/resource.h>.
const RusageInfoV0 = extern struct {
    uuid: [16]u8,
    user_time: u64,
    system_time: u64,
    pkg_idle_wkups: u64,
    interrupt_wkups: u64,
    pageins: u64,
    wired_size: u64,
    resident_size: u64,
    phys_footprint: u64,
    proc_start_abstime: u64,
    proc_exit_abstime: u64,
};

fn footprint() u64 {
    var info: RusageInfoV0 = undefined;
    if (proc_pid_rusage(getpid(), 0, &info) != 0) return 0;
    return info.phys_footprint;
}

/// Polls the physical footprint every millisecond and keeps the maximum since the last `reset`.
const Poller = struct {
    peak: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *Poller) void {
        while (!self.stop.load(.monotonic)) {
            self.note(footprint());
            _ = usleep(1000);
        }
    }
    fn note(self: *Poller, value: u64) void {
        var seen = self.peak.load(.monotonic);
        while (value > seen) seen = self.peak.cmpxchgWeak(seen, value, .monotonic, .monotonic) orelse return;
    }
    fn reset(self: *Poller) void {
        self.peak.store(footprint(), .monotonic);
    }
};

/// Counts what passes through to `child`: bytes requested (growth included), live bytes and their maximum.
const Counting = struct {
    child: std.mem.Allocator,
    requested: std.atomic.Value(u64) = .init(0),
    live: std.atomic.Value(u64) = .init(0),
    peak_live: std.atomic.Value(u64) = .init(0),

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grew(self: *Counting, bytes: usize) void {
        _ = self.requested.fetchAdd(bytes, .monotonic);
        const live = self.live.fetchAdd(bytes, .monotonic) + bytes;
        var seen = self.peak_live.load(.monotonic);
        while (live > seen) seen = self.peak_live.cmpxchgWeak(seen, live, .monotonic, .monotonic) orelse return;
    }
    fn changed(self: *Counting, old: usize, new: usize) void {
        if (new > old) self.grew(new - old) else _ = self.live.fetchSub(old - new, .monotonic);
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(raw));
        const result = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.grew(len);
        return result;
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(raw));
        if (!self.child.rawResize(memory, alignment, new_len, ret)) return false;
        self.changed(memory.len, new_len);
        return true;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(raw));
        const result = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        self.changed(memory.len, new_len);
        return result;
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Counting = @ptrCast(@alignCast(raw));
        self.child.rawFree(memory, alignment, ret);
        _ = self.live.fetchSub(memory.len, .monotonic);
    }
};

const Segment = struct { name: []const u8, ns: u64, requested: u64, peak_live: u64, live_end: u64, peak_footprint: u64, footprint_end: u64 };

const Rec = struct {
    io: std.Io,
    counting: *Counting,
    poller: *Poller,
    out: *std.Io.Writer,
    begin_ns: u64 = 0,
    begin_requested: u64 = 0,
    open: ?[]const u8 = null,

    fn now(raw: *anyopaque) u64 {
        const self: *Rec = @ptrCast(@alignCast(raw));
        return @intCast(std.Io.Timestamp.now(self.io, .awake).toNanoseconds());
    }
    fn start(self: *Rec, name: []const u8) void {
        self.open = name;
        self.poller.reset();
        self.counting.peak_live.store(self.counting.live.load(.monotonic), .monotonic);
        self.begin_requested = self.counting.requested.load(.monotonic);
        self.begin_ns = now(self);
    }
    fn stop(self: *Rec) void {
        const ns = now(self) - self.begin_ns;
        const end = footprint();
        self.poller.note(end);
        const segment: Segment = .{
            .name = self.open orelse "?",
            .ns = ns,
            .requested = self.counting.requested.load(.monotonic) - self.begin_requested,
            .peak_live = self.counting.peak_live.load(.monotonic),
            .live_end = self.counting.live.load(.monotonic),
            .peak_footprint = self.poller.peak.load(.monotonic),
            .footprint_end = end,
        };
        self.open = null;
        self.out.print("{{\"segment\":\"{s}\",\"ns\":{d},\"requested\":{d},\"peak_live\":{d},\"live_end\":{d},\"peak_footprint\":{d},\"footprint_end\":{d}}}\n", .{
            segment.name, segment.ns, segment.requested, segment.peak_live, segment.live_end, segment.peak_footprint, segment.footprint_end,
        }) catch {};
        self.out.flush() catch {};
    }
    fn event(raw: *anyopaque, stage: api.Stage, kind: api.StageEvent, _: u64) void {
        const self: *Rec = @ptrCast(@alignCast(raw));
        switch (kind) {
            .begin => self.start(@tagName(stage)),
            .end, .failed => self.stop(),
        }
    }
};

const Terms = struct { rows: u64 = 0, linear: u64 = 0, terms: u64 = 0, max_terms: u64 = 0 };

fn countRows(constraints: []const api.Constraint) Terms {
    var t: Terms = .{};
    for (constraints) |row| {
        const n = row.a.terms.len + row.b.terms.len + row.c.terms.len;
        t.rows += 1;
        t.terms += n;
        t.max_terms = @max(t.max_terms, n);
        if (row.a.terms.len == 0 or row.b.terms.len == 0) t.linear += 1;
    }
    return t;
}

fn writeAll(io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const all = try init.minimal.args.toSlice(arena);
    if (all.len < 5) return error.Usage;
    var includes: std.ArrayList([]const u8) = .empty;
    var i: usize = 5;
    while (i + 1 < all.len) : (i += 2) try includes.append(arena, all[i + 1]);
    const entry = all[1];
    const out_dir = all[2];
    const optimization: @FieldType(api.CompileOptions, "optimization") = if (std.mem.eql(u8, all[3], "O1")) .O1 else .O2;
    const want_counts = std.mem.eql(u8, all[4], "counts");
    const stem = std.fs.path.stem(entry);

    var counting: Counting = .{ .child = init.gpa };
    const gpa = counting.allocator();
    var poller: Poller = .{};
    const thread = try std.Thread.spawn(.{}, Poller.run, .{&poller});
    defer {
        poller.stop.store(true, .monotonic);
        thread.join();
    }
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    var rec: Rec = .{ .io = io, .counting = &counting, .poller = &poller, .out = &w.interface };
    const t_start = Rec.now(&rec);

    // `compileCommand` keeps its generated files in the command arena until the process exits.
    var command_state = std.heap.ArenaAllocator.init(gpa);
    const command = command_state.allocator();
    // The wasm and C producers' generator, which observes the compilation's elaboration.
    var generator_state = std.heap.ArenaAllocator.init(gpa);
    var generator: @typeInfo(@FieldType(circom.Observed, "generator")).pointer.child = .{ .arena = generator_state.allocator() };
    var observed: circom.Observed = .{ .generator = &generator, .parallel = true };
    var report: circom.Report = .{ .arena = arena };
    var request: circom.Request = .{
        .entry = entry,
        .include_dirs = includes.items,
        .options = .{ .optimization = optimization, .observer = .{ .context = &rec, .eventFn = Rec.event } },
        .clock = .{ .context = &rec, .nowFn = Rec.now },
        .substitution_log = true,
    };
    request.observed = &observed;
    var compiled = try circom.compileFiles(gpa, io, request, &report);
    var plain = request;
    plain.options.observer = null;
    plain.clock = null;
    plain.observed = null;
    var reason: []const u8 = "";

    rec.start("wasm");
    const wasm_files = try circom.wasmFiles(command, gpa, io, &generator, compiled.value.wire_signals, .{ .wat = false, .wasm = true }, &reason);
    rec.stop();
    rec.start("c");
    const cpp_files = try circom.cppFiles(command, gpa, io, &generator, compiled.value.wire_signals, .{ .stem = stem, .sanity_check = 2, .no_asm = false }, null, null, &reason);
    observed.deinit();
    generator_state.deinit();
    rec.stop();
    rec.start("substitutions_json");
    const subs = (try output.json.substitutions(command, compiled.value.substitutions)).value;
    rec.stop();

    rec.start("hash");
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, out_dir) catch {};
    var dir = try cwd.openDir(io, out_dir, .{});
    defer dir.close(io);
    const names = [3][]const u8{
        try std.mem.concat(arena, u8, &.{ stem, "_substitutions.json" }),
        try std.mem.concat(arena, u8, &.{ stem, ".r1cs" }),
        try std.mem.concat(arena, u8, &.{ stem, ".sym" }),
    };
    const entries = [3]struct { api.ArtifactKind, []const u8 }{ .{ .json_substitutions, subs }, .{ .r1cs, compiled.value.r1cs }, .{ .sym, compiled.value.sym } };
    var artifacts: [3]circom.driver.Artifact = undefined;
    for (entries, names, &artifacts) |item, name, *slot| {
        slot.* = .{ .metadata = .{ .kind = item[0], .path = name, .byte_length = item[1].len }, .bytes = item[1] };
    }
    rec.stop();
    rec.start("publish");
    var directory: circom.driver.files.Directory = .init(io, dir);
    // A failed publish (one write over 2 GiB fails on macOS) is reported and the remaining segments still run.
    const published = circom.driver.publish(directory.publication(), &artifacts);
    rec.stop();
    if (published) |_| {} else |err| try w.interface.print("{{\"publish_error\":\"{s}\"}}\n", .{@errorName(err)});

    rec.start("write_c");
    const c_folder = try std.mem.concat(arena, u8, &.{ stem, "_cpp" });
    dir.deleteTree(io, c_folder) catch {};
    try dir.createDir(io, c_folder, .default_dir);
    var c_dir = try dir.openDir(io, c_folder, .{});
    for (cpp_files.support) |file| try writeAll(io, c_dir, file.name, file.bytes);
    try writeAll(io, c_dir, try std.mem.concat(arena, u8, &.{ stem, ".dat" }), cpp_files.data);
    try writeAll(io, c_dir, try std.mem.concat(arena, u8, &.{ stem, ".cpp" }), cpp_files.circuit);
    c_dir.close(io);
    rec.stop();
    rec.start("write_wasm");
    const js_folder = try std.mem.concat(arena, u8, &.{ stem, "_js" });
    dir.deleteTree(io, js_folder) catch {};
    try dir.createDir(io, js_folder, .default_dir);
    var js_dir = try dir.openDir(io, js_folder, .{});
    try writeAll(io, js_dir, "generate_witness.js", wasm_files.generate_witness);
    try writeAll(io, js_dir, "witness_calculator.js", wasm_files.witness_calculator);
    try writeAll(io, js_dir, try std.mem.concat(arena, u8, &.{ stem, ".wasm" }), wasm_files.wasm.?);
    js_dir.close(io);
    rec.stop();

    const final = countRows(compiled.value.circuit.constraints);
    var sub_terms: u64 = 0;
    for (compiled.value.substitutions) |s| sub_terms += s.value.terms.len;
    const sizes = .{ compiled.value.r1cs.len, compiled.value.sym.len, subs.len, wasm_files.wasm.?.len, cpp_files.circuit.len, cpp_files.data.len };
    const wires = compiled.value.circuit.wire_to_label.len;
    const labels = compiled.value.circuit.label_count;
    const instances = compiled.value.template_instances;
    const substitutions = compiled.value.substitutions.len;
    rec.start("free");
    command_state.deinit();
    compiled.deinit();
    rec.stop();
    const t_main = Rec.now(&rec);

    // Calibration: the sources, parse and observed elaboration that `generateWasm` repeats, without the module.
    rec.start("calib_wasm_reelaborate");
    var calib_state = std.heap.ArenaAllocator.init(gpa);
    _ = try circom.generateWasm(calib_state.allocator(), gpa, io, plain, &.{}, .{ .wat = false, .wasm = false }, &reason);
    calib_state.deinit();
    rec.stop();

    try w.interface.print("{{\"totals\":{{\"main_ns\":{d},\"requested\":{d},\"peak_live\":{d}}},\"artifacts\":{{\"r1cs\":{d},\"sym\":{d},\"substitutions_json\":{d},\"wasm\":{d},\"cpp\":{d},\"dat\":{d}}},", .{
        t_main - t_start, counting.requested.load(.monotonic), counting.peak_live.load(.monotonic),
        sizes[0],         sizes[1],                            sizes[2],
        sizes[3],         sizes[4],                            sizes[5],
    });
    try w.interface.print("\"final\":{{\"rows\":{d},\"linear\":{d},\"terms\":{d},\"max_terms\":{d},\"wires\":{d},\"labels\":{d},\"template_instances\":{d},\"substitutions\":{d},\"substitution_terms\":{d}}}", .{
        final.rows, final.linear, final.terms, final.max_terms, wires, labels, instances, substitutions, sub_terms,
    });
    if (want_counts) {
        var sources = try source.resolve(gpa, io, .{ .entry = entry, .include_dirs = includes.items, .max_bytes = circom.default_max_bytes, .max_files = circom.default_max_files });
        defer sources.deinit();
        var source_bytes: u64 = 0;
        for (sources.value) |s| source_bytes += s.bytes.len;
        var elaborated = try circom.elaborateSourcesWith(gpa, sources.value, null, &circom.registered_features);
        defer elaborated.deinit();
        const raw = countRows(elaborated.value.circuit.constraints);
        var max_instance: u64 = 0;
        for (elaborated.value.circuit.signals) |s| max_instance = @max(max_instance, @backingInt(s.instance));
        try w.interface.print(",\"raw\":{{\"files\":{d},\"source_bytes\":{d},\"signals\":{d},\"components\":{d},\"bodies\":{d},\"rows\":{d},\"linear\":{d},\"terms\":{d},\"max_terms\":{d}}}", .{
            sources.value.len, source_bytes, elaborated.value.circuit.signals.len, max_instance + 1, elaborated.value.witness.bodies.len, raw.rows, raw.linear, raw.terms, raw.max_terms,
        });
    }
    try w.interface.writeAll("}\n");
    try w.interface.flush();
    return 0;
}
