//! B39: `circom --wasm` and `--wat`. `Generator` observes elaboration as circom's execution analysis does and
//! translates each new template instance; `wat` renders the module text, `assemble` is the reference's
//! `wat_to_wasm` (the `wast` 39 encoder). See docs/design/wasm-v1.md.
const std = @import("std");
const api = @import("api");
const options = @import("wasm_options");

pub const assembler = @import("assemble.zig");
pub const ir = @import("ir.zig");
pub const translate = @import("translate.zig");
pub const emit = @import("emit.zig");
pub const generate = @import("generate.zig");

pub const Generator = generate.Generator;
pub const Support = emit.Support;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// The binary module `wast` 39 encodes from the text `wat`; `error.Unsupported` outside the generator's subset.
pub fn assemble(allocator: std.mem.Allocator, wat: []const u8) assembler.Error![]u8 {
    return assembler.assemble(allocator, wat);
}

/// The circom checkout whose `code_producers/src/wasm_elements` files the output includes verbatim.
pub const circom_source: []const u8 = options.circom_source;

/// Circom's support files, read from `circom_source` and checked against the pinned 2.2.3 digests.
pub const Files = struct { support: Support, witness_calculator: []const u8, generate_witness: []const u8 };

const pinned = [_]struct { []const u8, []const u8 }{
    .{ "bn128/fr-types.wat", "c476d7c34b7bba2ffe1a176ca637340ddc7a09eae623c06f6ebf3632dc384c52" },
    .{ "bn128/fr-code.wat", "b107feb14be570950a0f0056a531af44c0de0427462ca877e4ebdf8d7321598b" },
    .{ "bn128/fr-data.wat", "34e01d06889a6601e54af35b2c8992d4f9ccd0c610c6b937cfb69f7b4c9c565b" },
    .{ "common/witness_calculator.js", "cc2d37b2cff2a589dd86f8636f1a1dc9fe4a854550b021aa0cea2e235d14e942" },
    .{ "common/generate_witness.js", "4995a2e6b01432f76182abec6a831fdaf7f840384035072002ccaa43101b14d4" },
};

pub fn loadFiles(arena: std.mem.Allocator, io: std.Io) error{ OutOfMemory, MissingSupport }!Files {
    var texts: [pinned.len][]const u8 = undefined;
    for (pinned, &texts) |entry, *text| {
        const path = try std.fs.path.join(arena, &.{ circom_source, "code_producers/src/wasm_elements", entry[0] });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 26)) catch return error.MissingSupport;
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), entry[1])) return error.MissingSupport;
        text.* = bytes;
    }
    return .{
        .support = .{ .types = texts[0], .code = texts[1], .data = texts[2] },
        .witness_calculator = try lines(arena, texts[3]),
        .generate_witness = try lines(arena, texts[4]),
    };
}

/// A JS file as `generate_*_js_file` writes it: every `lines()` entry followed by a newline.
fn lines(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (it.index == null and line.len == 0) break;
        try out.appendSlice(arena, std.mem.trimEnd(u8, line, "\r"));
        try out.append(arena, '\n');
    }
    return out.items;
}

test {
    std.testing.refAllDecls(@This());
}
