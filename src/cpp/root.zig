//! B40: `circom --c` and `--no_asm`. The C producer of circom 2.2.3 over B39's IR (`wasm.Generator`): the
//! circuit's `<stem>.cpp` (`code.zig`) and `<stem>.dat` (`dat.zig`), plus Circom's verbatim support files.
//! See docs/design/cpp-v1.md.
const std = @import("std");
const api = @import("api");
const wasm = @import("wasm");

pub const code = @import("code.zig");
pub const dat = @import("dat.zig");
pub const template = @import("template.zig");

/// Circom's C support files (`code_producers/src/c_elements`, GPL-3.0), read from `wasm.circom_source` at
/// run time and checked against the pinned 2.2.3 digests; none is committed or embedded.
const pinned = [_]struct { []const u8, []const u8 }{
    .{ "common/main.cpp", "8e78374bbddba41c5ff0f65d6a9c8165029560b0ab0951fa7dafcfa73a3ba9cb" },
    .{ "common/circom.hpp", "4ff2567c443d96be4115418c85be7fce4bbb485f12db70c6c4c4fd35f82a891e" },
    .{ "common/calcwit.hpp", "b8f0592e05e25c17bb557d31b81a26c7082f0f7541c189e353c00b1ac1eb77f7" },
    .{ "common/calcwit.cpp", "c200aa0d6c736abaec30b8efad0f99efc79d0f27a952fab8667dbe4aa174d41f" },
    .{ "common/makefile", "0fa2557519bd5530e56d2d92680f105149640b703fc787121d04e347d77086b5" },
    .{ "generic/fr.cpp", "9cfe39e9ac892e493b02d3842a2937a2ca9256dfed6c04b9785349f219bc1bba" },
    .{ "generic/fr.hpp", "47749b40e48d2d34ed346a7a13104a952ad307f064c13089c43c454b5ef9ab30" },
    .{ "generic/makefile", "d49dca82c1f66b95e2bf38387dc7ab3efb7241a82d597091ce47aa4b8b8ec8a0" },
    .{ "bn128/fr.asm", "8d261723a9d05668dcb2b5f4e53e84498476b3cfeb17d84834bd434b246780c1" },
    .{ "bn128/fr.cpp", "4078f766e2ec8311a663ca0abfc5148319c4225074ccc85f789102fb26e39c54" },
    .{ "bn128/fr.hpp", "42339e6a440b40fba7befcb2bb8b2b1c702a30bbfb7947e131130eeb7a0eff44" },
};

const Support = struct {
    texts: [pinned.len][]const u8,

    fn get(self: Support, name: []const u8) []const u8 {
        for (pinned, self.texts) |entry, text| if (std.mem.eql(u8, entry[0], name)) return text;
        unreachable;
    }
};

pub fn loadSupport(arena: std.mem.Allocator, io: std.Io) error{ OutOfMemory, MissingSupport }!Support {
    var support: Support = undefined;
    for (pinned, &support.texts) |entry, *text| {
        const path = try std.fs.path.join(arena, &.{ wasm.circom_source, "code_producers/src/c_elements", entry[0] });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 26)) catch return error.MissingSupport;
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), entry[1])) return error.MissingSupport;
        text.* = bytes;
    }
    return support;
}

/// A file as `generate_*_file` copies it: every `lines()` entry followed by a newline.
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

pub const File = struct { name: []const u8, bytes: []const u8 };

pub const Options = struct {
    /// The output name stem (`c_run_name`).
    stem: []const u8,
    sanity_check: u2,
    no_asm: bool,
    /// A construct of the program the C producer refuses (`refusal`), if any.
    refused: ?[]const u8 = null,
};

/// The first construct of the program outside the C subset: `parallel` templates or components, and
/// nested array literals with rows of different lengths, which the arrays lane pads where circom keeps
/// the stored cells. Call while the program is alive.
pub fn refusal(program: api.Program) ?[]const u8 {
    for (program.nodes) |n| switch (n.data) {
        .parallel => return "parallel",
        .template => |t| {
            if (t.parallel) return "parallel";
            // Circom calls a user-written function for these and prints that it must be implemented.
            if (t.extern_c) return "extern_c custom templates";
            if (t.custom and assignsParameter(program, t.body, t.parameters)) return "a custom template assigning its parameter";
        },
        .array_literal => |items| {
            var length: ?usize = null;
            for (items) |item| switch (program.nodes[item.index()].data) {
                .array_literal => |row| {
                    if (length) |l| if (l != row.len) return "array literals with rows of different lengths";
                    length = row.len;
                },
                else => {},
            };
        },
        else => {},
    };
    for (program.roots) |root| switch (program.nodes[root.index()].data) {
        .function => |f| {
            var arrays: [64]api.NameId = undefined;
            var count: usize = 0;
            if (reassignedInLoop(program, f.body, false, &arrays, &count)) return "a function array variable reassigned from a call in a loop";
        },
        else => {},
    };
    return null;
}

/// Whether a statement under `id` assigns one of `parameters`: circom keeps the argument values in a custom
/// template's constants where B39's tracker sees only the assigned ones.
fn assignsParameter(program: api.Program, id: api.NodeId, parameters: []const api.NameId) bool {
    switch (program.nodes[id.index()].data) {
        .block, .initialization => |list| for (list) |s| if (assignsParameter(program, s, parameters)) return true,
        .if_statement => |s| return assignsParameter(program, s.yes, parameters) or (if (s.no) |no| assignsParameter(program, no, parameters) else false),
        .while_statement => |s| return assignsParameter(program, s.body, parameters),
        .for_statement => |s| return assignsParameter(program, s.initializer, parameters) or assignsParameter(program, s.body, parameters) or assignsParameter(program, s.step, parameters),
        .assignment => |s| switch (program.nodes[s.target.index()].data) {
            .name => |name| for (parameters) |p| if (p == name) return true,
            else => {},
        },
        else => {},
    }
    return false;
}

/// B39's analysis keeps a function's array variable unknown after `v = f(...)` inside a loop where circom
/// folds its later reads (circomlib `EscalarMulW4Table`).
fn reassignedInLoop(program: api.Program, id: api.NodeId, in_loop: bool, arrays: *[64]api.NameId, count: *usize) bool {
    switch (program.nodes[id.index()].data) {
        .block, .initialization => |list| for (list) |s| if (reassignedInLoop(program, s, in_loop, arrays, count)) return true,
        .declaration => |d| if (d.dimensions.len > 0 and count.* < arrays.len) {
            arrays[count.*] = d.name;
            count.* += 1;
        },
        .if_statement => |s| {
            if (reassignedInLoop(program, s.yes, in_loop, arrays, count)) return true;
            if (s.no) |no| if (reassignedInLoop(program, no, in_loop, arrays, count)) return true;
        },
        .while_statement => |s| return reassignedInLoop(program, s.body, true, arrays, count),
        .for_statement => |s| {
            if (reassignedInLoop(program, s.initializer, in_loop, arrays, count)) return true;
            return reassignedInLoop(program, s.body, true, arrays, count);
        },
        .assignment => |s| if (in_loop and program.nodes[s.value.index()].data == .call) switch (program.nodes[s.target.index()].data) {
            .name => |name| for (arrays[0..count.*]) |array| if (array == name) return true,
            else => {},
        },
        else => {},
    }
    return false;
}

pub const Output = struct {
    /// `<stem>.cpp` and `<stem>.dat`.
    circuit: []const u8,
    data: []const u8,
    /// The support files in the order `produce_c` writes them.
    support: []const File,
};

/// Generates `<stem>_cpp/` from a generator that observed the circuit's elaboration; `error.Unsupported`
/// when the circuit is outside the subset, with `reason` set.
pub fn generate(arena: std.mem.Allocator, generator: *wasm.Generator, witness: []const api.SignalId, support: Support, options: Options, reason: *[]const u8) error{ OutOfMemory, Unsupported }!Output {
    if (generator.reason) |why| {
        reason.* = why;
        return error.Unsupported;
    }
    const instances = generator.instances.items;
    if (instances.len == 0) return error.Unsupported;
    if (options.refused) |why| {
        reason.* = why;
        return error.Unsupported;
    }
    // The arrays lane runs `main` with array arguments as a synthetic `Name$main` template.
    for (instances) |instance| if (std.mem.indexOfScalar(u8, instance.template, '$') != null) {
        reason.* = "array arguments of main";
        return error.Unsupported;
    };
    const main = instances[instances.len - 1];
    var inputs: std.ArrayList(dat.Input) = .empty;
    for (main.wires) |wire| if (wire.kind == .input) try inputs.append(arena, .{ .name = wire.name, .start = wire.local_id + 1, .size = wire.size });
    const witness_list = try arena.alloc(usize, witness.len);
    for (witness_list, witness) |*slot, signal| slot.* = signal.index();

    var io_map: std.ArrayList(dat.IoEntry) = .empty;
    for (instances, 0..) |instance, id| {
        if (!instance.in_mixed) continue;
        var defs: std.ArrayList(dat.IoDef) = .empty;
        for (instance.wires) |wire| {
            if (wire.kind == .intermediate) continue;
            var count: usize = 1;
            for (wire.dims) |d| count *= d;
            try defs.append(arena, .{ .offset = wire.local_id, .lengths = wire.dims, .size = wire.size / count });
        }
        try io_map.append(arena, .{ .template = id, .defs = defs.items });
    }

    var templates: std.ArrayList(code.Template) = .empty;
    for (instances, 0..) |instance, id| try templates.append(arena, .{
        .header = instance.header,
        .name = instance.template,
        .id = id,
        .inputs = instance.inputs,
        .number_of_components = instance.number_of_components,
        .var_stack_depth = instance.var_stack_depth,
        .expression_depth = instance.expression_depth,
        .code = instance.code,
    });
    var functions: std.ArrayList(code.Function) = .empty;
    for (generator.functions.list.items) |f| try functions.append(arena, .{
        .header = f.header,
        // `name_index`: the name itself may borrow program memory the elaboration released.
        .name = f.header[0..std.mem.lastIndexOfScalar(u8, f.header, '_').?],
        .var_stack_depth = f.var_stack_depth,
        .expression_depth = f.expression_depth,
        .code = f.code,
    });

    const prime = api.Prime.bn128.modulus();
    const constants = generator.tracker.list.items;
    const circuit: code.Circuit = .{
        .main_header = main.header,
        .main_inputs = main.inputs,
        .main_outputs = main.outputs,
        .total_signals = main.total + 1,
        .number_of_components = main.created,
        .input_hashmap_size = dat.hashMapSize(inputs.items.len),
        .witness_size = witness_list.len,
        .constants = constants.len,
        .io_map_size = io_map.items.len,
        .small_field = dat.words(prime) <= 2,
        .sanity_check = options.sanity_check,
        .strings = generator.strings.list.items,
        .templates = templates.items,
        .functions = functions.items,
    };
    const data = dat.write(arena, .{ .inputs = inputs.items, .witness = witness_list, .constants = constants, .io_map = io_map.items, .prime = prime }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConstant => {
            reason.* = "a constant outside the field";
            return error.Unsupported;
        },
    };

    var files: std.ArrayList(File) = .empty;
    try files.append(arena, .{ .name = "main.cpp", .bytes = try lines(arena, support.get("common/main.cpp")) });
    try files.append(arena, .{ .name = "circom.hpp", .bytes = try lines(arena, support.get("common/circom.hpp")) });
    if (options.no_asm) {
        try files.append(arena, .{ .name = "fr.hpp", .bytes = try template.frHpp(arena, support.get("generic/fr.hpp"), prime) });
    } else try files.append(arena, .{ .name = "fr.hpp", .bytes = try lines(arena, support.get("bn128/fr.hpp")) });
    try files.append(arena, .{ .name = "calcwit.hpp", .bytes = try lines(arena, support.get("common/calcwit.hpp")) });
    if (options.no_asm) {
        try files.append(arena, .{ .name = "fr.cpp", .bytes = try template.frCpp(arena, support.get("generic/fr.cpp"), prime) });
    } else try files.append(arena, .{ .name = "fr.cpp", .bytes = try lines(arena, support.get("bn128/fr.cpp")) });
    try files.append(arena, .{ .name = "calcwit.cpp", .bytes = try lines(arena, support.get("common/calcwit.cpp")) });
    if (!options.no_asm) try files.append(arena, .{ .name = "fr.asm", .bytes = try lines(arena, support.get("bn128/fr.asm")) });
    const makefile = support.get(if (options.no_asm) "generic/makefile" else "common/makefile");
    try files.append(arena, .{ .name = "Makefile", .bytes = try template.makefile(arena, makefile, options.stem) });
    return .{ .circuit = try code.write(arena, &circuit), .data = data, .support = files.items };
}

/// The console line after `.cpp` and `.dat`: the support files written, as `compilation_user.rs` lists them.
pub fn supportLine(no_asm: bool) []const u8 {
    return if (no_asm) "main.cpp, circom.hpp, calcwit.hpp, calcwit.cpp, fr.hpp, fr.cpp and Makefile" else "main.cpp, circom.hpp, calcwit.hpp, calcwit.cpp, fr.hpp, fr.cpp, fr.asm and Makefile";
}

test {
    std.testing.refAllDecls(@This());
}
