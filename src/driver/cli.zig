//! `okcircom` arguments: the Circom v2.2.3 flags this compiler implements. Every other flag fails closed.
const std = @import("std");
const api = @import("api");

pub const usage =
    \\usage: okcircom <entry.circom> [-l <dir>]... [--r1cs] [--sym] [--zig] [--rust] [--wtns <input.json> [--strict-witness]] [--O0 | --O1] [--prime bn128] [-o <dir>]
    \\
    \\  -l <dir>             add an include search directory, searched in order
    \\  --r1cs               write <stem>.r1cs
    \\  --sym                write <stem>.sym
    \\  --zig                write the Zig witness generator project <stem>_zig/
    \\  --rust               write the Rust (cargo) witness generator project <stem>_rust/
    \\  --wtns <input.json>  compute the witness for the input JSON and write <stem>.wtns; an existing
    \\                       <stem>.wtns is removed first, so a failed run leaves none
    \\  --strict-witness     with --wtns, fail on a signal read before it is assigned, assigned twice
    \\                       or never assigned, which Circom reads as 0, overwrites or leaves 0
    \\  --O0 | --O1          simplification level (default --O1)
    \\  -p, --prime bn128    field (only bn128)
    \\  -o, --output <dir>   existing output directory (default .)
    \\  -h, --help           print this help
    \\
;

pub const Optimization = @FieldType(api.CompileOptions, "optimization");

pub const Command = struct {
    entry: []const u8,
    include_dirs: []const []const u8,
    optimization: Optimization,
    r1cs: bool,
    sym: bool,
    zig: bool,
    rust: bool,
    /// The `--wtns` input JSON path.
    wtns: ?[]const u8,
    /// `--strict-witness`: the witness run faults where Circom reads zero, overwrites or leaves zero.
    strict_witness: bool,
    output_dir: []const u8,
};

pub const Parsed = union(enum) { help, compile: Command };

/// `Usage` is malformed arguments; `UnsupportedFeature` is a recognized Circom flag or value outside this subset.
pub const Error = error{ Usage, UnsupportedFeature, OutOfMemory };

/// Why parsing failed: a static message and the offending argument, if any.
pub const Failure = struct { message: []const u8 = "", argument: []const u8 = "" };

/// Parses arguments after the program name. Includes keep their order; `include_dirs` is allocated.
pub fn parse(allocator: std.mem.Allocator, args: []const []const u8, failure: *Failure) Error!Parsed {
    var includes: std.ArrayList([]const u8) = .empty;
    errdefer includes.deinit(allocator);
    var entry: ?[]const u8 = null;
    var optimization: ?Optimization = null;
    var output_dir: ?[]const u8 = null;
    var wtns: ?[]const u8 = null;
    var r1cs = false;
    var sym = false;
    var zig = false;
    var rust = false;
    var strict_witness = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        failure.argument = arg;
        if (eql(arg, "-h") or eql(arg, "--help")) {
            includes.deinit(allocator);
            return .help;
        } else if (eql(arg, "--r1cs")) {
            r1cs = true;
        } else if (eql(arg, "--sym")) {
            sym = true;
        } else if (eql(arg, "--zig")) {
            zig = true;
        } else if (eql(arg, "--rust")) {
            rust = true;
        } else if (eql(arg, "--wtns")) {
            if (wtns != null) return fail(failure, error.Usage, "more than one witness input");
            wtns = try value(args, &index, failure);
        } else if (eql(arg, "--strict-witness")) {
            strict_witness = true;
        } else if (eql(arg, "--O0") or eql(arg, "--O1")) {
            if (optimization != null) return fail(failure, error.Usage, "more than one simplification level");
            optimization = if (eql(arg, "--O0")) .O0 else .O1;
        } else if (eql(arg, "--O2") or eql(arg, "--O2round")) {
            return fail(failure, error.UnsupportedFeature, "only --O0 and --O1 are supported");
        } else if (eql(arg, "-l")) {
            try includes.append(allocator, try value(args, &index, failure));
        } else if (eql(arg, "-o") or eql(arg, "--output")) {
            if (output_dir != null) return fail(failure, error.Usage, "more than one output directory");
            output_dir = try value(args, &index, failure);
        } else if (eql(arg, "-p") or eql(arg, "--prime")) {
            const prime = try value(args, &index, failure);
            if (!eql(prime, "bn128")) {
                failure.argument = prime;
                return fail(failure, error.UnsupportedFeature, "only the bn128 prime is supported");
            }
        } else if (arg.len > 1 and arg[0] == '-') {
            return fail(failure, error.UnsupportedFeature, "unsupported flag");
        } else {
            if (entry != null) return fail(failure, error.Usage, "more than one input file");
            entry = arg;
        }
    }
    failure.argument = "";
    if (entry == null) return fail(failure, error.Usage, "missing input file");
    if (!r1cs and !sym and !zig and !rust and wtns == null) return fail(failure, error.Usage, "no artifact requested; pass --r1cs, --sym, --zig, --rust and/or --wtns");
    if (strict_witness and wtns == null) return fail(failure, error.Usage, "--strict-witness needs --wtns");
    return .{ .compile = .{
        .entry = entry.?,
        .include_dirs = try includes.toOwnedSlice(allocator),
        .optimization = optimization orelse .O1,
        .r1cs = r1cs,
        .sym = sym,
        .zig = zig,
        .rust = rust,
        .wtns = wtns,
        .strict_witness = strict_witness,
        .output_dir = output_dir orelse ".",
    } };
}

/// Artifact file name: the entry's file stem plus `extension`, as Circom names its outputs.
pub fn artifactName(allocator: std.mem.Allocator, entry: []const u8, extension: []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(allocator, u8, &.{ std.fs.path.stem(entry), extension });
}

fn eql(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn value(args: []const []const u8, index: *usize, failure: *Failure) Error![]const u8 {
    if (index.* + 1 >= args.len) return fail(failure, error.Usage, "missing value");
    index.* += 1;
    return args[index.*];
}

fn fail(failure: *Failure, err: Error, message: []const u8) Error {
    failure.message = message;
    return err;
}

test "a full Circom invocation parses with ordered includes" {
    var failure: Failure = .{};
    const parsed = try parse(std.testing.allocator, &.{ "sources/main.circom", "--r1cs", "--sym", "--O0", "--prime", "bn128", "-l", "lib", "-l", "more", "-o", "out" }, &failure);
    const command = parsed.compile;
    defer std.testing.allocator.free(command.include_dirs);
    try std.testing.expectEqualStrings("sources/main.circom", command.entry);
    try std.testing.expectEqual(@as(usize, 2), command.include_dirs.len);
    try std.testing.expectEqualStrings("lib", command.include_dirs[0]);
    try std.testing.expectEqualStrings("more", command.include_dirs[1]);
    try std.testing.expectEqual(Optimization.O0, command.optimization);
    try std.testing.expect(command.r1cs and command.sym);
    try std.testing.expectEqualStrings("out", command.output_dir);
}

test "defaults are O1 into the working directory" {
    var failure: Failure = .{};
    const command = (try parse(std.testing.allocator, &.{ "--sym", "c.circom" }, &failure)).compile;
    defer std.testing.allocator.free(command.include_dirs);
    try std.testing.expectEqual(Optimization.O1, command.optimization);
    try std.testing.expect(!command.r1cs and command.sym and !command.zig);
    try std.testing.expectEqualStrings(".", command.output_dir);
    const zig = (try parse(std.testing.allocator, &.{ "c.circom", "--zig" }, &failure)).compile;
    defer std.testing.allocator.free(zig.include_dirs);
    try std.testing.expect(zig.zig and !zig.r1cs and !zig.sym);
    const rust = (try parse(std.testing.allocator, &.{ "c.circom", "--rust" }, &failure)).compile;
    defer std.testing.allocator.free(rust.include_dirs);
    try std.testing.expect(rust.rust and !rust.zig and !rust.r1cs and !rust.sym);
    const witness = (try parse(std.testing.allocator, &.{ "c.circom", "--wtns", "in.json", "--r1cs" }, &failure)).compile;
    defer std.testing.allocator.free(witness.include_dirs);
    try std.testing.expectEqualStrings("in.json", witness.wtns.?);
    try std.testing.expect(witness.r1cs and !witness.sym and rust.wtns == null);
    const only = (try parse(std.testing.allocator, &.{ "--wtns", "in.json", "c.circom" }, &failure)).compile;
    defer std.testing.allocator.free(only.include_dirs);
    try std.testing.expect(only.wtns != null and !only.r1cs and !only.sym and !only.zig and !only.rust and !only.strict_witness);
    const strict = (try parse(std.testing.allocator, &.{ "c.circom", "--strict-witness", "--wtns", "in.json" }, &failure)).compile;
    defer std.testing.allocator.free(strict.include_dirs);
    try std.testing.expect(strict.strict_witness and strict.wtns != null);
    try std.testing.expectEqual(Parsed.help, try parse(std.testing.allocator, &.{ "-l", "x", "--help" }, &failure));
}

test "unsupported flags and malformed arguments fail closed" {
    const unsupported = [_][]const []const u8{
        &.{ "a.circom", "--r1cs", "--O2" },
        &.{ "a.circom", "--r1cs", "--wasm" },
        &.{ "a.circom", "--r1cs", "--prime", "goldilocks" },
        &.{ "a.circom", "--r1cs", "--inspect" },
        &.{ "a.circom", "--r1cs", "-c" },
    };
    for (unsupported) |args| {
        var failure: Failure = .{};
        try std.testing.expectError(error.UnsupportedFeature, parse(std.testing.allocator, args, &failure));
        try std.testing.expect(failure.message.len > 0 and failure.argument.len > 0);
    }
    const malformed = [_][]const []const u8{
        &.{"--r1cs"},
        &.{ "a.circom", "b.circom", "--r1cs" },
        &.{"a.circom"},
        &.{ "a.circom", "--r1cs", "-o" },
        &.{ "a.circom", "--r1cs", "-l" },
        &.{ "a.circom", "--r1cs", "--O0", "--O1" },
        &.{ "a.circom", "--r1cs", "-o", "x", "-o", "y" },
        &.{ "a.circom", "--wtns" },
        &.{ "a.circom", "--wtns", "a.json", "--wtns", "b.json" },
        &.{ "a.circom", "--r1cs", "--strict-witness" },
    };
    for (malformed) |args| {
        var failure: Failure = .{};
        try std.testing.expectError(error.Usage, parse(std.testing.allocator, args, &failure));
        try std.testing.expect(failure.message.len > 0);
    }
}

test "artifact names use the entry file stem" {
    const name = try artifactName(std.testing.allocator, "sources/main.circom", ".r1cs");
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("main.r1cs", name);
    const dotted = try artifactName(std.testing.allocator, "a.b.circom", ".sym");
    defer std.testing.allocator.free(dotted);
    try std.testing.expectEqualStrings("a.b.sym", dotted);
}
