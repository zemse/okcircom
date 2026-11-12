//! Host-side check over copied capture runs: `reference-sanity RUN_DIR...`.
//! Rehashes each run, decodes accepted artifacts with artifact_diff and compares
//! every run against the first run of the same case. Exits 1 on any finding.
const std = @import("std");
const api = @import("api");
const manifest = @import("manifest");
const artifact_diff = @import("artifact_diff");
const reference = @import("root.zig");

const First = struct { case_id: []const u8, path: []const u8, r1cs: []const u8, sym: []const u8 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    var firsts: std.ArrayList(First) = .empty;
    var findings: usize = 0;
    for (args[1..]) |path| {
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
        defer dir.close(io);
        const bytes = try dir.readFileAlloc(io, reference.manifest_name, arena, .limited(1 << 20));
        const value = (try manifest.parse(arena, bytes)).value;
        try reference.verify(arena, io, dir, value);
        const capture = value.capture.?;
        try out.print("{s} {s} {t}", .{ path, capture.sample_id, capture.classification });
        if (capture.classification != value.expected) {
            findings += 1;
            try out.print(" EXPECTED {t}", .{value.expected});
        }
        if (capture.classification != .accepted) {
            try out.writeAll("\n");
            continue;
        }
        const r1cs = try dir.readFileAlloc(io, capture.artifacts[0].file.path, arena, .limited(1 << 30));
        const sym = try dir.readFileAlloc(io, capture.artifacts[1].file.path, arena, .limited(1 << 30));
        if (artifact_diff.decode(arena, r1cs)) |decoded| {
            const header = decoded.value.header;
            try out.print(" wires={d} outputs={d} inputs={d} private={d} labels={d} constraints={d} sections={d}", .{ header.wires, header.public_outputs, header.public_inputs, header.private_inputs, header.labels, header.constraints, decoded.value.sections.len });
            if (artifact_diff.orderViolation(decoded.value)) |violation| {
                findings += 1;
                try out.print(" ORDER row={d} factor={t} term={d}", .{ violation.row, violation.factor, violation.term });
            }
        } else |err| {
            findings += 1;
            try out.print(" DECODE {t}", .{err});
        }
        if (artifact_diff.symbols(arena, sym)) |symbols| {
            var eliminated: usize = 0;
            for (symbols.value) |symbol| eliminated += @intFromBool(symbol.wire == null);
            try out.print(" symbols={d} eliminated={d}", .{ symbols.value.len, eliminated });
        } else |err| {
            findings += 1;
            try out.print(" SYMBOLS {t}", .{err});
        }
        for (firsts.items) |first| {
            if (!std.mem.eql(u8, first.case_id, value.case_id)) continue;
            inline for (.{ .{ api.ArtifactKind.r1cs, "r1cs" }, .{ api.ArtifactKind.sym, "sym" } }) |pair| {
                const expected = @field(first, pair[1]);
                const actual = if (pair[0] == .r1cs) r1cs else sym;
                if (try artifact_diff.locate(pair[0], expected, actual)) |location| {
                    findings += 1;
                    try out.print("\n  DIFFERS from {s}: ", .{first.path});
                    try artifact_diff.explain(out, location, expected, actual);
                }
            }
            break;
        } else try firsts.append(arena, .{ .case_id = value.case_id, .path = path, .r1cs = r1cs, .sym = sym });
        try out.writeAll("\n");
    }
    try out.print("runs={d} cases={d} findings={d}\n", .{ args.len - 1, firsts.items.len, findings });
    try out.flush();
    if (findings != 0) std.process.exit(1);
}
