//! B39: `circom --wasm` and `--wat`. `Generator` observes elaboration as circom's execution analysis does and
//! translates each new template instance; `wat` renders the module text, `assemble` is the reference's
//! `wat_to_wasm` (the `wast` 39 encoder). See docs/design/wasm-v1.md.
const std = @import("std");
const api = @import("api");
const options = @import("wasm_options");

pub const assembler = @import("assemble.zig");
pub const ir = @import("ir.zig");
pub const translate = @import("translate.zig");
pub const irlog = @import("irlog.zig");
pub const emit = @import("emit.zig");
pub const generate = @import("generate.zig");

pub const Generator = generate.Generator;
pub const Support = emit.Support;

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

/// The end of a refusal's reason when the pinned reference panics on the construct, so there is nothing to match.
pub const reference_panics = " (the reference panics)";

/// The construct a refusal names when the pinned reference panics on it, null when okcircom lacks it.
pub fn referencePanic(reason: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, reason, reference_panics)) return null;
    return reason[0 .. reason.len - reference_panics.len];
}

/// Whether the reference panics on `construct` (as `referencePanic` names it) in `export`, where
/// `run_preprocessing` infers function types, before it writes any output.
pub fn panicsBeforeOutputs(construct: []const u8) bool {
    return std.mem.eql(u8, construct, "'_' in a function");
}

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
    .{ "bls12377/fr-types.wat", "c0fa721459d6964f7d596611f8fdbc0490a3629e3f7d951643dfdd1d4d8b0cee" },
    .{ "bls12377/fr-code.wat", "d55bba1ce1ef1c4d4cced964c25188bcf4c419a51a950912983d582eb8991d62" },
    .{ "bls12377/fr-data.wat", "b91c8caa6bccb6fe4756feffc30a68da58b20847d8556ad1cbd72175abfe810a" },
    .{ "bls12381/fr-types.wat", "c476d7c34b7bba2ffe1a176ca637340ddc7a09eae623c06f6ebf3632dc384c52" },
    .{ "bls12381/fr-code.wat", "64419524c0b5970460ea675f1255989df9234a3b98419027b25c478a78321950" },
    .{ "bls12381/fr-data.wat", "1c782738dc26d5b51e0c498d9df1e0fe7a03dd794e0f618d476990c1d5737c50" },
    .{ "goldilocks/fr-types.wat", "c476d7c34b7bba2ffe1a176ca637340ddc7a09eae623c06f6ebf3632dc384c52" },
    .{ "goldilocks/fr-code.wat", "0af33388511e17581c83522abcd077f6bf4bd0b8371c9ac21430455d14bc525f" },
    .{ "goldilocks/fr-data.wat", "1af42ca6e35d161631500b53e3060ffd9ec9f9d47051e5b8cc282a435337a1a0" },
    .{ "grumpkin/fr-types.wat", "b0365f2c995c24d0dc9745250339c7b82a093c77799ce6d02b702093914801b1" },
    .{ "grumpkin/fr-code.wat", "35d9683d528a7935fdcc37c54dd856c1fd3b8f7fc34732a8f07b194bd907f33e" },
    .{ "grumpkin/fr-data.wat", "ffe4eda39bdeafaa78f92bf2d4ca9c3034bbd853c0648187a4625e4e470cd19b" },
    .{ "pallas/fr-types.wat", "b0365f2c995c24d0dc9745250339c7b82a093c77799ce6d02b702093914801b1" },
    .{ "pallas/fr-code.wat", "306689c48923f87189d0b6ce1e2bc74983e0d0302e2b48fa4b562eaa684b35e0" },
    .{ "pallas/fr-data.wat", "c1a5184907d59e89a0b244a45955e417b65080c855a2bfab1e161fd86e050f6d" },
    .{ "secq256r1/fr-types.wat", "c476d7c34b7bba2ffe1a176ca637340ddc7a09eae623c06f6ebf3632dc384c52" },
    .{ "secq256r1/fr-code.wat", "f334aeb72b5714da50a4d98ca3fb1b6449232855b9ad05e889a0657f85b2d21c" },
    .{ "secq256r1/fr-data.wat", "999919ca363a8330d21dcf48a1c573edfd63102525b12f98be546d4c6fd39913" },
    .{ "vesta/fr-types.wat", "b0365f2c995c24d0dc9745250339c7b82a093c77799ce6d02b702093914801b1" },
    .{ "vesta/fr-code.wat", "306689c48923f87189d0b6ce1e2bc74983e0d0302e2b48fa4b562eaa684b35e0" },
    .{ "vesta/fr-data.wat", "05902f018c7db858330824cf9117594633db14e66e573661d82172da4b0c0445" },
    .{ "common/witness_calculator.js", "cc2d37b2cff2a589dd86f8636f1a1dc9fe4a854550b021aa0cea2e235d14e942" },
    .{ "common/generate_witness.js", "4995a2e6b01432f76182abec6a831fdaf7f840384035072002ccaa43101b14d4" },
};

/// The support files for `prime`: its `fr-*.wat` and the common JS files.
pub fn loadFiles(arena: std.mem.Allocator, io: std.Io, prime: api.Prime) error{ OutOfMemory, MissingSupport }!Files {
    const name = @tagName(prime);
    return .{
        .support = .{
            .types = try load(arena, io, try std.fmt.allocPrint(arena, "{s}/fr-types.wat", .{name})),
            .code = try load(arena, io, try std.fmt.allocPrint(arena, "{s}/fr-code.wat", .{name})),
            .data = try load(arena, io, try std.fmt.allocPrint(arena, "{s}/fr-data.wat", .{name})),
        },
        .witness_calculator = try lines(arena, try load(arena, io, "common/witness_calculator.js")),
        .generate_witness = try lines(arena, try load(arena, io, "common/generate_witness.js")),
    };
}

fn load(arena: std.mem.Allocator, io: std.Io, name: []const u8) error{ OutOfMemory, MissingSupport }![]const u8 {
    const digest = for (pinned) |entry| {
        if (std.mem.eql(u8, entry[0], name)) break entry[1];
    } else unreachable;
    const path = try std.fs.path.join(arena, &.{ circom_source, "code_producers/src/wasm_elements", name });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 26)) catch return error.MissingSupport;
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), digest)) return error.MissingSupport;
    return bytes;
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
