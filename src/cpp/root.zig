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
    .{ "bls12377/fr.asm", "9d31ff330dd0c41d7475c94a3b1b9d7234fc9b08064ecd7f645497ad44106d3c" },
    .{ "bls12377/fr.cpp", "4078f766e2ec8311a663ca0abfc5148319c4225074ccc85f789102fb26e39c54" },
    .{ "bls12377/fr.hpp", "118799b823d542d52fc07858a10a7f94df63309daca6c3cd0cec3147424eb2ad" },
    .{ "bls12381/fr.asm", "3d56e79a6a46439377c8bf6f5c3b7028513fdd5c3045783e9069da7c156d5f96" },
    .{ "bls12381/fr.cpp", "4078f766e2ec8311a663ca0abfc5148319c4225074ccc85f789102fb26e39c54" },
    .{ "bls12381/fr.hpp", "212af5df8a3bb6e7944036607e7e28c1d1aaccb5af81ba398ca8208d1f0bed0d" },
    .{ "grumpkin/fr.asm", "4c78f05c086e61853d2c19b998c20f046dafd49cc3d8820d2b7dbe00e8fb068e" },
    .{ "grumpkin/fr.cpp", "4078f766e2ec8311a663ca0abfc5148319c4225074ccc85f789102fb26e39c54" },
    .{ "grumpkin/fr.hpp", "2a0b8a6e9dbdd23c92dfb26e5f658bbffb62113b7ab434acd3cc039b6ec94d04" },
    .{ "pallas/fr.asm", "b51eb33ef237080dfda704e709e44979996826a5ba82b1499f6f267e20cdbccd" },
    .{ "pallas/fr.cpp", "4078f766e2ec8311a663ca0abfc5148319c4225074ccc85f789102fb26e39c54" },
    .{ "pallas/fr.hpp", "2b07d849102aec6e919128bb5d147ceff0a65a636d0b550fcfa112849babf0f4" },
    .{ "secq256r1/fr.asm", "9b7845e1ca6d652d026d57e878bae073fdaa1c8d4e33bb1163b48d3993cb4575" },
    .{ "secq256r1/fr.cpp", "0a6d4f84e580bb1cbabef8ec285bf14c788a741c2996fc4787df1162f7013c49" },
    .{ "secq256r1/fr.hpp", "347bf8d305c9050e77c88a1cf1ba8ec266a05db82bdca8b8a6fe1412b002a278" },
    .{ "vesta/fr.asm", "984f4260242dc9f523acbeef96c9bf07f7d3b0684dcf3b1a9563b1e66ae52909" },
    .{ "vesta/fr.cpp", "4078f766e2ec8311a663ca0abfc5148319c4225074ccc85f789102fb26e39c54" },
    .{ "vesta/fr.hpp", "2b07d849102aec6e919128bb5d147ceff0a65a636d0b550fcfa112849babf0f4" },
    .{ "goldilocks/fr.hpp", "16dbec7a683f401c1f5ac580fa8369bcff6574266a3b65ceb60ba11cd8d4f1c8" },
    .{ "common64/main.cpp", "11e5cd7f0e437719bbe0dbe600545ec88a95d9ff07ef9c7c3c97e326934fa4cd" },
    .{ "common64/circom.hpp", "c5b70da1a289f92bee04afc0632a686688450b3c8f50d97cc38ee6de4fd6ecd1" },
    .{ "common64/calcwit.hpp", "a4dd198c7a4a7a29061970ca852f903e8b90566631ce31c1548dede21c10b6ce" },
    .{ "common64/calcwit.cpp", "524fd9f25b3c0efebd9dad5d644c996ab52b4c5a5e7ec59f5789872c1355c91e" },
    .{ "common64/makefile", "bc1341532734bbc99fb30f36738def642935f8fcf7cb5ead1b376f5f7e124045" },
    .{ "common64/json2bin64.cpp", "824bd649ab4b4500dc783cac8f44c7c8238fc00ccfbf3a2bb967bf67efecdf2f" },
};

const Support = struct {
    texts: [pinned.len][]const u8,

    fn get(self: Support, name: []const u8) []const u8 {
        for (pinned, self.texts) |entry, text| if (std.mem.eql(u8, entry[0], name)) return text;
        unreachable;
    }

    /// `<prime>/<file>`, one of the files `generate_fr_*_file` picks by prime.
    fn fr(self: Support, prime: api.Prime, file: []const u8) []const u8 {
        var buffer: [32]u8 = undefined;
        return self.get(std.fmt.bufPrint(&buffer, "{s}/{s}", .{ @tagName(prime), file }) catch unreachable);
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
    prime: api.Prime = .bn128,
    /// A construct of the program the C producer refuses (`refusal`), if any.
    refused: ?[]const u8 = null,
};

/// The first construct of the program outside the C subset: `parallel` templates or components. Call while
/// the program is alive.
pub fn refusal(program: api.Program) ?[]const u8 {
    for (program.nodes) |n| switch (n.data) {
        .parallel => return "parallel",
        .template => |t| {
            if (t.parallel) return "parallel";
        },
        else => {},
    };
    return null;
}

pub const Output = struct {
    /// `<stem>.cpp` and `<stem>.dat`.
    circuit: []const u8,
    data: []const u8,
    /// The support files in the order `produce_c` writes them.
    support: []const File,
    /// What the producer prints on stdout while writing: one notice per `extern_c` instance.
    notices: []const []const u8 = &.{},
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
    const main = instances[instances.len - 1];
    var inputs: std.ArrayList(dat.Input) = .empty;
    const main_inputs = generator.mainInputs(arena) catch |err| {
        if (generator.reason) |why| reason.* = why;
        return err;
    };
    for (main_inputs) |input| try inputs.append(arena, .{ .name = input.name, .start = input.start, .size = input.size });
    const bus_fields = try generator.busFields(arena);
    const buses = try arena.alloc([]const dat.FieldDef, bus_fields.len);
    for (buses, bus_fields) |*slot, fields| {
        const defs = try arena.alloc(dat.FieldDef, fields.len);
        for (defs, fields) |*def, field| def.* = .{ .offset = field.offset, .lengths = field.dims, .size = field.size, .bus = field.bus };
        slot.* = defs;
    }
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
            try defs.append(arena, .{ .offset = wire.local_id, .lengths = wire.dims, .size = wire.size / count, .bus = wire.bus });
        }
        try io_map.append(arena, .{ .template = id, .defs = defs.items });
    }

    var templates: std.ArrayList(code.Template) = .empty;
    for (instances, 0..) |instance, id| try templates.append(arena, .{
        .header = instance.header,
        .name = instance.template,
        .extern_c = if (instance.extern_c) try externC(arena, instance, generator.tracker) else null,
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

    const prime = options.prime.modulus();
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
        .bus_instances = buses.len,
        .small_field = dat.words(prime) <= 2,
        .goldilocks = options.prime == .goldilocks,
        .constant_values = constants,
        .sanity_check = options.sanity_check,
        .strings = generator.strings.list.items,
        .templates = templates.items,
        .functions = functions.items,
    };
    // Goldilocks circuits inline their constants as `ull` literals; the `.dat` has none.
    const data_constants = if (options.prime == .goldilocks) &.{} else constants;
    const data = dat.write(arena, .{ .inputs = inputs.items, .witness = witness_list, .constants = data_constants, .io_map = io_map.items, .buses = buses, .prime = prime }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConstant => {
            reason.* = "a constant outside the field";
            return error.Unsupported;
        },
    };

    var files: std.ArrayList(File) = .empty;
    const name = options.prime;
    if (name == .goldilocks) {
        try files.append(arena, .{ .name = "main.cpp", .bytes = try template.mainCpp64(arena, support.get("common64/main.cpp"), prime) });
        try files.append(arena, .{ .name = "circom.hpp", .bytes = try lines(arena, support.get("common64/circom.hpp")) });
        try files.append(arena, .{ .name = "fr.hpp", .bytes = try lines(arena, support.get("goldilocks/fr.hpp")) });
        try files.append(arena, .{ .name = "calcwit.hpp", .bytes = try lines(arena, support.get("common64/calcwit.hpp")) });
        try files.append(arena, .{ .name = "calcwit.cpp", .bytes = try lines(arena, support.get("common64/calcwit.cpp")) });
        try files.append(arena, .{ .name = "Makefile", .bytes = try template.makefile(arena, support.get("common64/makefile"), options.stem) });
        try files.append(arena, .{ .name = "json2bin64.cpp", .bytes = try lines(arena, support.get("common64/json2bin64.cpp")) });
        return .{ .circuit = try code.write(arena, &circuit), .data = data, .support = files.items, .notices = try notices(arena, &circuit) };
    }
    try files.append(arena, .{ .name = "main.cpp", .bytes = try lines(arena, support.get("common/main.cpp")) });
    try files.append(arena, .{ .name = "circom.hpp", .bytes = try lines(arena, support.get("common/circom.hpp")) });
    if (options.no_asm) {
        try files.append(arena, .{ .name = "fr.hpp", .bytes = try template.frHpp(arena, support.get("generic/fr.hpp"), prime) });
    } else try files.append(arena, .{ .name = "fr.hpp", .bytes = try lines(arena, support.fr(name, "fr.hpp")) });
    try files.append(arena, .{ .name = "calcwit.hpp", .bytes = try lines(arena, support.get("common/calcwit.hpp")) });
    if (options.no_asm) {
        try files.append(arena, .{ .name = "fr.cpp", .bytes = try template.frCpp(arena, support.get("generic/fr.cpp"), prime) });
    } else try files.append(arena, .{ .name = "fr.cpp", .bytes = try lines(arena, support.fr(name, "fr.cpp")) });
    try files.append(arena, .{ .name = "calcwit.cpp", .bytes = try lines(arena, support.get("common/calcwit.cpp")) });
    if (!options.no_asm) try files.append(arena, .{ .name = "fr.asm", .bytes = try lines(arena, support.fr(name, "fr.asm")) });
    const makefile = support.get(if (options.no_asm) "generic/makefile" else "common/makefile");
    try files.append(arena, .{ .name = "Makefile", .bytes = try template.makefile(arena, makefile, options.stem) });
    return .{ .circuit = try code.write(arena, &circuit), .data = data, .support = files.items, .notices = try notices(arena, &circuit) };
}

/// The lines `collect_template_headers` prints for each `extern_c` instance.
fn notices(arena: std.mem.Allocator, circuit: *const code.Circuit) error{OutOfMemory}![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (circuit.templates) |t| if (t.extern_c != null) {
        try list.append(arena, try std.fmt.allocPrint(arena, "*** The method {s} generated by the custom gate {s} needs to be implemented ***\n\n", .{ try code.externHeader(arena, circuit, t), t.name }));
    };
    return list.items;
}

fn externC(arena: std.mem.Allocator, instance: wasm.generate.Instance, tracker: wasm.translate.Tracker) error{ OutOfMemory, Unsupported }!code.ExternC {
    const Argument = @typeInfo(@FieldType(code.ExternC, "arguments")).pointer.child;
    const Signal = @typeInfo(@FieldType(code.ExternC, "signals")).pointer.child;
    var arguments: std.ArrayList(Argument) = .empty;
    for (instance.parameters) |parameter| {
        const constants = try arena.alloc(usize, parameter.values.len);
        for (constants, parameter.values) |*slot, value| {
            const text = try std.fmt.allocPrint(arena, "{d}", .{value});
            slot.* = tracker.lookup.get(text) orelse return error.Unsupported;
        }
        try arguments.append(arena, .{ .name = parameter.name, .dims = parameter.dims, .constants = constants });
    }
    var signals: std.ArrayList(Signal) = .empty;
    for ([_]wasm.translate.Kind{ .output, .input }) |kind| {
        var position: usize = 0;
        for (instance.wires) |wire| {
            if (wire.kind == kind) try signals.append(arena, .{ .name = wire.name, .position = position, .dims = wire.dims });
            position += wire.size;
        }
    }
    return .{ .arguments = arguments.items, .signals = signals.items };
}

/// The console line after `.cpp` and `.dat`: the support files written, as `compilation_user.rs` lists them
/// (for goldilocks with `--no_asm` too, though no `fr.cpp` is written then).
pub fn supportLine(no_asm: bool, prime: api.Prime) []const u8 {
    if (no_asm) return "main.cpp, circom.hpp, calcwit.hpp, calcwit.cpp, fr.hpp, fr.cpp and Makefile";
    if (prime == .goldilocks) return "main.cpp, circom.hpp, calcwit.hpp, calcwit.cpp, fr.hpp, Makefile and json2bin64.cpp";
    return "main.cpp, circom.hpp, calcwit.hpp, calcwit.cpp, fr.hpp, fr.cpp, fr.asm and Makefile";
}

test {
    std.testing.refAllDecls(@This());
}
