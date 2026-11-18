//! P1 stage probe (reports/bench/headroom.md): compiles one circuit in process with the stage observer, then
//! writes its artifacts as `emit` in src/root.zig does, and prints one JSON line of per-segment nanoseconds.
//! Not wired into build.zig yet; headroom.md has the build step it ran with (imports `circom` and `output`).
//!   stage-probe ENTRY O0|O1|O2 json|nojson [-l DIR]...
const std = @import("std");
const circom = @import("circom");
const output = @import("output");
const api = circom.api;

const Rec = struct {
    io: std.Io,
    begin: [8]u64 = @splat(0),
    total: [8]u64 = @splat(0),
    fn now(raw: *anyopaque) u64 {
        const self: *Rec = @ptrCast(@alignCast(raw));
        return @intCast(std.Io.Timestamp.now(self.io, .awake).toNanoseconds());
    }
    fn event(raw: *anyopaque, stage: api.Stage, kind: api.StageEvent, t: u64) void {
        const self: *Rec = @ptrCast(@alignCast(raw));
        const i = @backingInt(stage);
        switch (kind) {
            .begin => self.begin[i] = t,
            .end, .failed => self.total[i] += t - self.begin[i],
        }
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const all = try init.minimal.args.toSlice(arena);
    var includes: std.ArrayList([]const u8) = .empty;
    var i: usize = 4;
    while (i + 1 < all.len) : (i += 2) try includes.append(arena, all[i + 1]);
    var rec: Rec = .{ .io = io };
    const t_start = Rec.now(&rec);
    const opt: @FieldType(api.CompileOptions, "optimization") = if (std.mem.eql(u8, all[2], "O2")) .O2 else if (std.mem.eql(u8, all[2], "O0")) .O0 else .O1;
    const want_json = std.mem.eql(u8, all[3], "json");
    var report: circom.Report = .{ .arena = arena };
    const request: circom.Request = .{
        .entry = all[1],
        .include_dirs = includes.items,
        .options = .{ .optimization = opt, .observer = .{ .context = &rec, .eventFn = Rec.event } },
        .clock = .{ .context = &rec, .nowFn = Rec.now },
    };
    var compiled = try circom.compileFiles(init.gpa, io, request, &report);
    const t_compiled = Rec.now(&rec);
    var json_len: usize = 0;
    var json_bytes: []const u8 = "";
    if (want_json) {
        json_bytes = (try output.json.constraints(arena, compiled.value.circuit)).value;
        json_len = json_bytes.len;
    }
    const t_json = Rec.now(&rec);
    // emit: hash each artifact, then publish (hash again, write, fsync, rename), as src/root.zig `emit`.
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, "probe-out") catch {};
    var dir = try cwd.openDir(io, "probe-out", .{});
    defer dir.close(io);
    var artifacts: [3]circom.driver.Artifact = undefined;
    var count: usize = 0;
    const entries = [_]struct { bool, api.ArtifactKind, []const u8, []const u8 }{
        .{ !want_json, .r1cs, "main.r1cs", compiled.value.r1cs },
        .{ !want_json, .sym, "main.sym", compiled.value.sym },
        .{ want_json, .json_constraints, "main_constraints.json", json_bytes },
    };
    for (entries) |entry| {
        if (!entry[0]) continue;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(entry[3], &digest, .{});
        artifacts[count] = .{ .metadata = .{ .kind = entry[1], .path = entry[2], .sha256 = digest, .byte_length = entry[3].len }, .bytes = entry[3] };
        count += 1;
    }
    const t_hash = Rec.now(&rec);
    var directory: circom.driver.files.Directory = .init(io, dir);
    try circom.driver.publish(directory.publication(), artifacts[0..count]);
    const t_write = Rec.now(&rec);
    const r1cs_len = compiled.value.r1cs.len;
    const sym_len = compiled.value.sym.len;
    const rows = compiled.value.circuit.constraints.len;
    compiled.deinit();
    const t_free = Rec.now(&rec);
    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.print("{{\"source\":{d},\"parse\":{d},\"semantic\":{d},\"elaborate\":{d},\"o1\":{d},\"numbering\":{d},\"output\":{d},\"compile_total\":{d},\"json\":{d},\"hash2x\":{d},\"write\":{d},\"free\":{d},\"r1cs_bytes\":{d},\"sym_bytes\":{d},\"json_bytes\":{d},\"rows\":{d}}}\n", .{
        rec.total[@backingInt(api.Stage.source)],   rec.total[@backingInt(api.Stage.parse)],
        rec.total[@backingInt(api.Stage.semantic)], rec.total[@backingInt(api.Stage.elaborate)],
        rec.total[@backingInt(api.Stage.o1)],       rec.total[@backingInt(api.Stage.numbering)],
        rec.total[@backingInt(api.Stage.output)],   t_compiled - t_start,
        t_json - t_compiled,                        t_hash - t_json,
        t_write - t_hash,                           t_free - t_write,
        r1cs_len,                                   sym_len,
        json_len,                                   rows,
    });
    try w.interface.flush();
    return 0;
}
