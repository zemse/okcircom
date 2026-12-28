//! `okcircom` arguments: the command line of Circom v2.2.3 as clap 2.34 parses it (circom/src/input_user.rs,
//! clap's app/parser.rs, validator.rs, usage.rs and errors.rs), with the same flags, options, defaults, value
//! forms, `--` handling, help, version and error texts, plus the okcircom extensions `--wtns`,
//! `--strict-witness`, `--zig`, `--rust`, `--json-bin`, `--okcircomsub`, `--threads` and `--no-progress`, and
//! the aliases `--witness-cpp` (`--c`) and `--witness-rust` (`--rust`). `settle` then applies circom's own input
//! checks in its order. `okcircom o2-substitution` is a command of okcircom's own (`parseSubstitution`).
const std = @import("std");
const api = @import("api");
const version_options = @import("version_options");

pub const Optimization = @FieldType(api.CompileOptions, "optimization");

/// One clap argument. `name` is clap's internal name, which orders the arguments in error usage lines.
const Arg = struct {
    name: []const u8,
    long: ?[]const u8 = null,
    short: ?u8 = null,
    /// The value name of an option; null for a flag.
    value: ?[]const u8 = null,
    multiple: bool = false,
    default: ?[]const u8 = null,
    /// okcircom extensions take no part in Circom's spelling suggestions.
    extension: bool = false,
};

/// Circom's flags then options, in its definition order (the order clap suggests from), then the extensions.
const args = [_]Arg{
    .{ .name = "no_simplification", .long = "O0" },
    .{ .name = "reduced_simplification", .long = "O1" },
    .{ .name = "full_simplification", .long = "O2" },
    .{ .name = "print_json_c", .long = "json" },
    .{ .name = "print_ir", .long = "irout" },
    .{ .name = "inspect_constraints", .long = "inspect" },
    .{ .name = "print_json_sub", .long = "simplification_substitution" },
    .{ .name = "print_sym", .long = "sym" },
    .{ .name = "print_r1cs", .long = "r1cs" },
    .{ .name = "print_wasm", .long = "wasm" },
    .{ .name = "print_wat", .long = "wat" },
    .{ .name = "no_asm", .long = "no_asm" },
    .{ .name = "print_c", .long = "c", .short = 'c' },
    .{ .name = "parallel_simplification", .long = "parallel" },
    .{ .name = "main_inputs_log", .long = "inputs" },
    .{ .name = "flag_verbose", .long = "verbose" },
    .{ .name = "flag_no_init", .long = "no_init" },
    .{ .name = "flag_old_heuristics", .long = "use_old_simplification_heuristics" },
    .{ .name = "hclap_help", .long = "help", .short = 'h' },
    .{ .name = "vclap_version", .long = "version", .short = 'V' },
    .{ .name = "simplification_rounds", .long = "O2round", .value = "simplification_rounds" },
    .{ .name = "output", .long = "output", .short = 'o', .value = "output", .default = "." },
    .{ .name = "sanity_check", .long = "sanity_check", .value = "sanity_check", .default = "2" },
    .{ .name = "link_libraries", .short = 'l', .value = "link_libraries", .multiple = true },
    .{ .name = "prime", .long = "prime", .short = 'p', .value = "prime", .default = "bn128" },
    .{ .name = "okcircom_wtns", .long = "wtns", .value = "input.json", .extension = true },
    .{ .name = "okcircom_strict_witness", .long = "strict-witness", .extension = true },
    .{ .name = "okcircom_zig", .long = "zig", .extension = true },
    .{ .name = "okcircom_rust", .long = "rust", .extension = true },
    .{ .name = "okcircom_json_bin", .long = "json-bin", .extension = true },
    .{ .name = "okcircom_okcircomsub", .long = "okcircomsub", .extension = true },
    .{ .name = "okcircom_threads", .long = "threads", .value = "count", .extension = true },
    .{ .name = "okcircom_no_progress", .long = "no-progress", .extension = true },
};

/// okcircom's other long names for an argument: an alias counts as an occurrence of its argument, so giving
/// both is giving the argument twice, and clap's texts name the argument.
const aliases = [_]struct { long: []const u8, id: Id }{
    .{ .long = "witness-cpp", .id = .c },
    .{ .long = "witness-rust", .id = .rust },
};

/// `args` positions, in the same order.
const Id = enum { O0, O1, O2, json, irout, inspect, simplification_substitution, sym, r1cs, wasm, wat, no_asm, c, parallel, inputs, verbose, no_init, old_heuristics, help, version, O2round, output, sanity_check, link, prime, wtns, strict_witness, zig, rust, json_bin, okcircomsub, threads, no_progress };

comptime {
    std.debug.assert(std.enums.values(Id).len == args.len);
}

fn index(comptime id: Id) usize {
    return @backingInt(id);
}

/// The positional `input` and its default.
const input_default = "./circuit.circom";

/// What clap matched: occurrences and values per argument, and the positional input.
pub const Matches = struct {
    occurs: [args.len]u32 = @splat(0),
    values: [args.len]std.ArrayList([]const u8) = @splat(.empty),
    input: ?[]const u8 = null,
    /// Set by a spelling suggestion so the error usage names it, as clap inserts it into its matcher.
    suggested: ?usize = null,

    fn present(self: *const Matches, i: usize) bool {
        return self.occurs[i] > 0 or self.values[i].items.len > 0 or self.suggested == i;
    }

    fn value(self: *const Matches, comptime id: Id) []const u8 {
        return self.values[index(id)].items[0];
    }

    fn flag(self: *const Matches, comptime id: Id) bool {
        return self.occurs[index(id)] > 0;
    }
};

/// A clap error, rendered by `writeError`.
pub const UsageError = struct {
    kind: Kind,
    /// The offending argument as clap names it: the raw word, or the argument's display form.
    argument: []const u8,
    /// The suggested long name, without dashes.
    suggestion: ?[]const u8 = null,
    /// The arguments matched when the error was raised, for the usage line.
    matches: *const Matches,
};

pub const Kind = enum { unknown_argument, empty_value, unexpected_multiple_usage };

pub const Parsed = union(enum) { help, version, usage_error: UsageError, matches: Matches };

/// Parses arguments after the program name like clap. Allocates in `allocator`, an arena, and borrows the
/// argument strings.
pub fn parse(allocator: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}!Parsed {
    var parser: Parser = .{ .allocator = allocator, .matches = try allocator.create(Matches) };
    parser.matches.* = .{};
    return parser.run(argv);
}

const Pending = union(enum) { none, flag, done, option: usize };

const Parser = struct {
    allocator: std.mem.Allocator,
    matches: *Matches,

    fn fail(self: *Parser, kind: Kind, argument: []const u8, suggestion: ?[]const u8) Parsed {
        return .{ .usage_error = .{ .kind = kind, .argument = argument, .suggestion = suggestion, .matches = self.matches } };
    }

    fn run(self: *Parser, argv: []const []const u8) error{OutOfMemory}!Parsed {
        var pending: Pending = .none;
        var trailing = false;
        var positionals: usize = 0;
        for (argv) |arg| {
            const starts_new = switch (pending) {
                .done => true,
                else => if (std.mem.startsWith(u8, arg, "--")) true else if (std.mem.startsWith(u8, arg, "-")) arg.len != 1 else false,
            };
            if (!trailing and std.mem.eql(u8, arg, "--") and starts_new) {
                trailing = true;
                continue;
            }
            if (!trailing) {
                if (starts_new) {
                    if (std.mem.startsWith(u8, arg, "--")) {
                        switch (try self.long(arg)) {
                            .pending => |next| {
                                pending = next;
                                continue;
                            },
                            .parsed => |parsed| return parsed,
                        }
                    } else if (std.mem.startsWith(u8, arg, "-") and arg.len != 1) {
                        switch (try self.short(arg)) {
                            .pending => |next| {
                                pending = next;
                                continue;
                            },
                            .parsed => |parsed| return parsed,
                        }
                    }
                } else if (pending == .option) {
                    try self.matches.values[pending.option].append(self.allocator, arg);
                    pending = .done;
                    continue;
                }
            }
            if (positionals > 0) return self.fail(.unknown_argument, arg, null);
            self.matches.input = arg;
            positionals += 1;
        }
        return self.validate(pending);
    }

    const Step = union(enum) { pending: Pending, parsed: Parsed };

    /// `parse_long_arg`: every leading dash goes, a value follows the first `=`.
    fn long(self: *Parser, full: []const u8) error{OutOfMemory}!Step {
        const trimmed = std.mem.trimStart(u8, full, "-");
        const split = std.mem.indexOfScalar(u8, full, '=') != null;
        const at = if (split) std.mem.indexOfScalar(u8, trimmed, '=').? else trimmed.len;
        const given = trimmed[0..at];
        const name = inline for (aliases) |alias| {
            if (std.mem.eql(u8, alias.long, given)) break args[index(alias.id)].long.?;
        } else given;
        const attached: ?[]const u8 = if (split) trimmed[at..] else null;
        for (args, 0..) |arg, i| {
            if (arg.value == null or arg.long == null or !std.mem.eql(u8, arg.long.?, name)) continue;
            return .{ .pending = try self.option(i, attached) };
        }
        for (args, 0..) |arg, i| {
            if (arg.value != null or arg.long == null or !std.mem.eql(u8, arg.long.?, name)) continue;
            if (i == index(.help)) return .{ .parsed = .help };
            if (i == index(.version)) return .{ .parsed = .version };
            self.matches.occurs[i] += 1;
            return .{ .pending = .flag };
        }
        const suggestion = try suggest(self.allocator, name);
        if (suggestion) |found| self.matches.suggested = found;
        const used = try std.mem.concat(self.allocator, u8, &.{ "--", name });
        return .{ .parsed = self.fail(.unknown_argument, used, if (suggestion) |found| args[found].long.? else null) };
    }

    /// `parse_short_arg`: flags cluster; an option takes the rest of the word as its value, or the next word.
    fn short(self: *Parser, full: []const u8) error{OutOfMemory}!Step {
        const chars = full[1..];
        var position: usize = 0;
        var pending: Pending = .none;
        while (position < chars.len) {
            const width = std.unicode.utf8ByteSequenceLength(chars[position]) catch 1;
            const end = @min(chars.len, position + width);
            const char = chars[position..end];
            position = end;
            const found = for (args, 0..) |arg, i| {
                if (arg.short != null and char.len == 1 and arg.short.? == char[0]) break i;
            } else null;
            const i = found orelse {
                const used = try std.mem.concat(self.allocator, u8, &.{ "-", char });
                return .{ .parsed = self.fail(.unknown_argument, used, null) };
            };
            if (args[i].value != null) {
                const rest = chars[position..];
                return .{ .pending = try self.option(i, if (rest.len > 0) rest else null) };
            }
            if (i == index(.help)) return .{ .parsed = .help };
            if (i == index(.version)) return .{ .parsed = .version };
            self.matches.occurs[i] += 1;
            pending = .flag;
        }
        return .{ .pending = pending };
    }

    /// `parse_opt`: an attached value loses its leading `=`s; empty values are allowed.
    fn option(self: *Parser, i: usize, attached: ?[]const u8) error{OutOfMemory}!Pending {
        self.matches.occurs[i] += 1;
        const text = attached orelse return .{ .option = i };
        try self.matches.values[i].append(self.allocator, std.mem.trimStart(u8, text, "="));
        return .done;
    }

    /// `Validator::validate`: defaults fill options given without a value, then a trailing option still
    /// waiting for one fails, then each matched argument is checked for missing values and repetition.
    fn validate(self: *Parser, pending: Pending) error{OutOfMemory}!Parsed {
        const m = self.matches;
        for (args, 0..) |arg, i| {
            if (arg.default) |default| {
                if (m.values[i].items.len == 0) try m.values[i].append(self.allocator, default);
            }
        }
        if (m.input == null) m.input = input_default;
        if (pending == .option and m.values[pending.option].items.len == 0) return self.fail(.empty_value, try display(self.allocator, pending.option), null);
        // Clap walks a hash map here, so with several faults the reference picks one at random; this takes
        // definition order.
        for (args, 0..) |arg, i| {
            if (m.occurs[i] == 0 and m.values[i].items.len == 0) continue;
            if (arg.value != null and m.values[i].items.len == 0) return self.fail(.empty_value, try display(self.allocator, i), null);
            if (m.occurs[i] > 1 and !arg.multiple) return self.fail(.unexpected_multiple_usage, try display(self.allocator, i), null);
        }
        return .{ .matches = m.* };
    }
};

/// How clap prints an argument: `--long`, or `-s`, with ` <value>` and `...` for a repeatable option.
fn display(allocator: std.mem.Allocator, i: usize) error{OutOfMemory}![]const u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    writeDisplay(&text.writer, i) catch return error.OutOfMemory;
    return text.written();
}

fn writeDisplay(writer: *std.Io.Writer, i: usize) std.Io.Writer.Error!void {
    const arg = args[i];
    if (arg.long) |name| try writer.print("--{s}", .{name}) else try writer.print("-{c}", .{arg.short.?});
    if (arg.value) |name| try writer.print(" <{s}>", .{name});
    if (arg.multiple) try writer.writeAll("...");
}

/// `did_you_mean`: the Circom long name with the highest Jaro-Winkler similarity above 0.8, the first on ties.
fn suggest(allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?usize {
    var best: ?usize = null;
    var confidence: f64 = 0;
    for (args, 0..) |arg, i| {
        if (arg.extension) continue;
        const long = arg.long orelse continue;
        const score = try jaroWinkler(allocator, name, long);
        if (score > 0.8 and (best == null or confidence < score)) {
            best = i;
            confidence = score;
        }
    }
    return best;
}

fn codepoints(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u21 {
    var list: std.ArrayList(u21) = .empty;
    var view = std.unicode.Utf8View.init(text) catch {
        for (text) |byte| try list.append(allocator, byte);
        return list.items;
    };
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |point| try list.append(allocator, point);
    return list.items;
}

/// strsim 0.8.0 `jaro_winkler`, including its search range and transposition count.
fn jaroWinkler(allocator: std.mem.Allocator, left: []const u8, right: []const u8) error{OutOfMemory}!f64 {
    const a = try codepoints(allocator, left);
    const b = try codepoints(allocator, right);
    const distance = jaro: {
        if (std.mem.eql(u21, a, b)) break :jaro 1.0;
        if (a.len == 0 or b.len == 0 or (a.len == 1 and b.len == 1)) break :jaro 0.0;
        const range = @max(a.len, b.len) / 2 - 1;
        const consumed = try allocator.alloc(bool, b.len);
        @memset(consumed, false);
        var matches: f64 = 0;
        var transpositions: f64 = 0;
        var last: usize = 0;
        for (a, 0..) |char, i| {
            const low = if (i > range) i - range else 0;
            const high = @min(b.len - 1, i + range);
            if (low > high) continue;
            for (b, 0..) |other, j| {
                if (low <= j and j <= high and char == other and !consumed[j]) {
                    consumed[j] = true;
                    matches += 1;
                    if (j < last) transpositions += 1;
                    last = j;
                    break;
                }
            }
        }
        if (matches == 0) break :jaro 0.0;
        const a_len: f64 = @floatFromInt(a.len);
        const b_len: f64 = @floatFromInt(b.len);
        break :jaro (1.0 / 3.0) * (matches / a_len + matches / b_len + (matches - transpositions) / matches);
    };
    var prefix: usize = 0;
    while (prefix < @min(a.len, b.len) and a[prefix] == b[prefix]) prefix += 1;
    const boosted = distance + 0.1 * @as(f64, @floatFromInt(prefix)) * (1.0 - distance);
    return if (boosted <= 1.0) boosted else 1.0;
}

const Paint = enum {
    red_bold,
    red,
    yellow,
    green,

    fn prefix(self: Paint) []const u8 {
        return switch (self) {
            .red_bold => "\x1b[1;31m",
            .red => "\x1b[31m",
            .yellow => "\x1b[33m",
            .green => "\x1b[32m",
        };
    }
};

/// `ansi_term` painting: the colour prefix, the text, the reset.
pub fn paint(writer: *std.Io.Writer, comptime color: Paint, text: []const u8) std.Io.Writer.Error!void {
    try writer.print("{s}{s}\x1b[0m", .{ color.prefix(), text });
}

fn paintIf(writer: *std.Io.Writer, enabled: bool, comptime color: Paint, text: []const u8) std.Io.Writer.Error!void {
    if (enabled) try paint(writer, color, text) else try writer.writeAll(text);
}

/// The usage line of an error: the arguments matched so far, sorted by clap name, or the help usage.
fn writeUsage(writer: *std.Io.Writer, program: []const u8, matches: *const Matches) std.Io.Writer.Error!void {
    try writer.print("USAGE:\n    {s}", .{program});
    var order: [args.len]usize = undefined;
    var count: usize = 0;
    for (0..args.len) |i| {
        if (!matches.present(i)) continue;
        order[count] = i;
        count += 1;
    }
    if (count == 0) return writer.writeAll(" [FLAGS] [OPTIONS] [--] [input]");
    std.mem.sort(usize, order[0..count], {}, struct {
        fn less(_: void, left: usize, right: usize) bool {
            return std.mem.lessThan(u8, args[left].name, args[right].name);
        }
    }.less);
    for (order[0..count]) |i| {
        try writer.writeByte(' ');
        try writeDisplay(writer, i);
    }
}

/// Writes a clap error as `Error::exit` prints it to stderr. `color` is clap's choice: stderr is a terminal
/// and `TERM` is not `dumb`. The spelling suggestion is coloured either way, as clap does.
pub fn writeError(writer: *std.Io.Writer, program: []const u8, color: bool, failure: UsageError) std.Io.Writer.Error!void {
    try paintIf(writer, color, .red_bold, "error:");
    switch (failure.kind) {
        .unknown_argument => try writer.writeAll(" Found argument '"),
        .empty_value, .unexpected_multiple_usage => try writer.writeAll(" The argument '"),
    }
    try paintIf(writer, color, .yellow, failure.argument);
    switch (failure.kind) {
        .unknown_argument => {
            try writer.writeAll("' which wasn't expected, or isn't valid in this context");
            if (failure.suggestion) |name| {
                try writer.writeAll("\n\tDid you mean ");
                try paint(writer, .green, "--");
                try paint(writer, .green, name);
                try writer.writeAll("?");
            }
            try writer.writeAll("\n\n");
        },
        .empty_value => try writer.writeAll("' requires a value but none was supplied\n\n"),
        .unexpected_multiple_usage => try writer.writeAll("' was provided more than once, but cannot be used multiple times\n\n"),
    }
    try writeUsage(writer, program, failure.matches);
    try writer.writeAll("\n\nFor more information try ");
    try paintIf(writer, color, .green, "--help");
    try writer.writeAll("\n");
}

/// okcircom's own version, build.zig.zon's `.version`.
pub const okcircom_version = version_options.version;

/// Circom's version line with okcircom's after it, so probes for `circom compiler X.Y.Z` still match.
pub const version = "circom compiler 2.2.3 (okcircom " ++ okcircom_version ++ ")\n";

/// Circom's help with `program` in the usage line, then the okcircom extensions.
pub fn writeHelp(writer: *std.Io.Writer, program: []const u8) std.Io.Writer.Error!void {
    try writer.print(help_head ++ "    {s}" ++ help_tail, .{program});
}

const help_head =
    \\circom compiler 2.2.3
    \\IDEN3
    \\Compiler for the circom programming language
    \\
    \\USAGE:
    \\
;

const help_tail =
    \\ [FLAGS] [OPTIONS] [--] [input]
    \\
    \\FLAGS:
    \\        --r1cs                                 Outputs the constraints in r1cs format
    \\        --sym                                  Outputs witness in sym format
    \\        --wasm                                 Compiles the circuit to wasm
    \\        --json                                 Outputs the constraints in json format
    \\        --wat                                  Compiles the circuit to wat
    \\    -c, --c                                    Compiles the circuit to C++
    \\        --O0                                   No simplification is applied
    \\        --O1                                   Only applies signal to signal and signal to constant simplification. This
    \\                                               is the default option
    \\        --O2                                   Full constraint simplification
    \\        --verbose                              Shows logs during compilation
    \\        --inspect                              Does an additional check over the constraints produced
    \\        --use_old_simplification_heuristics    Applies the old version of the heuristics when performing linear
    \\                                               simplification
    \\        --simplification_substitution          Outputs the substitution applied in the simplification phase in json
    \\                                               format
    \\        --no_asm                               Does not use asm files in witness generation code in C++
    \\        --no_init                              Removes initializations to 0 of variables ("var") in the witness
    \\                                               generation code
    \\    -h, --help                                 Prints help information
    \\    -V, --version                              Prints version information
    \\
    \\OPTIONS:
    \\    -o, --output <output>                    Path to the directory where the output will be written [default: .]
    \\    -p, --prime <prime>                      To choose the prime number to use to generate the circuit. Receives the
    \\                                             name of the curve (bn128, bls12377, bls12381, goldilocks, grumpkin, pallas,
    \\                                             secq256r1, vesta) [default: bn128]
    \\    -l <link_libraries>...                   Adds directory to library search path
    \\        --O2round <simplification_rounds>    Maximum number of rounds of the simplification process
    \\        --sanity_check <sanity_check>        Selects the level of sanity checks to be included in the witness generation
    \\                                             code generated. It receives the value 0, 1, 2, or 3. [default: 2]
    \\
    \\ARGS:
    \\    <input>    Path to a circuit with a main component [default: ./circuit.circom]
    \\
++ extensions_help;

/// Not part of Circom's help: everything above this section is its text unchanged.
pub const extensions_help = "\nOKCIRCOM EXTENSIONS (okcircom " ++ okcircom_version ++ ", targets circom 2.2.3):\n" ++
    \\        --wtns <input.json>    Computes the witness for the input JSON and writes <stem>.wtns; an existing
    \\                               <stem>.wtns is removed first, so a failed run leaves none
    \\        --strict-witness       With --wtns, fails on a signal read before it is assigned, assigned twice or
    \\                               never assigned, which Circom reads as 0, overwrites or leaves 0
    \\        --zig                  Writes the Zig witness generator project <stem>_zig/
    \\        --rust                 Writes the Rust (cargo) witness generator project <stem>_rust/
    \\        --witness-rust         Alias of --rust
    \\        --witness-cpp          Alias of -c, --c: Circom's C++ witness generator <stem>_cpp/
    \\        --json-bin             Writes the --json constraints in compact binary form, <stem>_constraints.bin
    \\                               (docs/design/constraints-bin-v1.md)
    \\        --okcircomsub          Writes the substitution log in compact binary form, <stem>.okcircomsub
    \\                               (docs/design/okcircomsub-v1.md), with or without --simplification_substitution
    \\        --threads <count>      Runs each parallel stage on at most <count> threads, 1 keeping the run on one;
    \\                               by default the CPU count, at most 12. Outputs are the same for every count
    \\        --no-progress          Draws no progress display; without it one is drawn on stderr while stderr is a
    \\                               terminal whose TERM is not dumb, and erased before each line and at exit,
    \\                               where a successful run prints its peak RAM
    \\
    \\OKCIRCOM COMMANDS:
    \\    o2-substitution    Converts a --simplification_substitution log (--O2 or --O1) to and from .okcircomsub,
    \\                       a compact binary form; o2-substitution --help says how
    \\
;

/// The first argument that runs `okcircom o2-substitution` instead of a compilation.
pub const substitution_command = "o2-substitution";

/// `okcircom o2-substitution --help`, after the program name.
pub const substitution_help =
    \\ o2-substitution (--from-circom <IN.json> <OUT.okcircomsub> | --to-circom <IN.okcircomsub> <OUT.json>)
    \\
    \\Converts the substitution log --simplification_substitution writes, <stem>_substitutions.json (at --O2 or
    \\--O1, from Circom or okcircom), to and from .okcircomsub, a compact binary form fit to commit in its place
    \\(docs/design/okcircomsub-v1.md). Circom writes the log's entries in no fixed order; --to-circom writes the
    \\same lines sorted by signal, and logs with the same lines pack to the same bytes.
    \\
    \\FLAGS:
    \\        --from-circom    Packs the JSON log <IN.json> into <OUT.okcircomsub>
    \\        --to-circom      Unpacks <IN.okcircomsub> into the JSON log <OUT.json>
    \\    -h, --help           Prints help information
    \\
;

pub const Direction = enum { from_circom, to_circom };

pub const Substitution = struct { direction: Direction, input: []const u8, output: []const u8 };

pub const SubstitutionParsed = union(enum) {
    help,
    /// What is wrong with the arguments.
    usage_error: []const u8,
    command: Substitution,
};

/// The arguments after `o2-substitution`: one of `--from-circom` and `--to-circom`, and the input then the output
/// path; after `--` every argument is a path.
pub fn parseSubstitution(argv: []const []const u8) SubstitutionParsed {
    const one_direction = "give exactly one of --from-circom and --to-circom";
    const two_paths = "give two paths, the input then the output";
    var direction: ?Direction = null;
    var paths: [2][]const u8 = undefined;
    var count: usize = 0;
    var trailing = false;
    for (argv) |arg| {
        if (!trailing and arg.len > 1 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--")) {
                trailing = true;
            } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                return .help;
            } else if (std.mem.eql(u8, arg, "--from-circom") or std.mem.eql(u8, arg, "--to-circom")) {
                if (direction != null) return .{ .usage_error = one_direction };
                direction = if (arg[2] == 'f') .from_circom else .to_circom;
            } else return .{ .usage_error = "unknown argument" };
            continue;
        }
        if (count == paths.len) return .{ .usage_error = two_paths };
        paths[count] = arg;
        count += 1;
    }
    if (direction == null) return .{ .usage_error = one_direction };
    if (count != paths.len) return .{ .usage_error = two_paths };
    return .{ .command = .{ .direction = direction.?, .input = paths[0], .output = paths[1] } };
}

/// `--prime` names Circom accepts (input_user.rs `get_prime`), each compiled in its own field (B36).
pub const Prime = api.Prime;

/// Circom's `--prime` check: one of its curve names, spelled exactly.
pub fn primeOf(name: []const u8) ?Prime {
    return std.meta.stringToEnum(Prime, name);
}

pub const Command = struct {
    entry: []const u8,
    include_dirs: []const []const u8,
    /// `--O2` (unbounded rounds) and `--O2round N` (N > 0).
    simplification: union(enum) { O0, O1, O2: usize },
    prime: Prime,
    sanity_check: u2,
    output_dir: []const u8,
    /// The output name stem: the entry's file stem, with `_c` added where `--c` reserves it.
    stem: []const u8,
    r1cs: bool,
    sym: bool,
    json: bool,
    simplification_substitution: bool,
    wasm: bool,
    wat: bool,
    c: bool,
    no_asm: bool,
    no_init: bool,
    verbose: bool,
    inspect: bool,
    old_heuristics: bool,
    irout: bool,
    inputs: bool,
    parallel: bool,
    /// The `--wtns` input JSON path.
    wtns: ?[]const u8,
    /// `--strict-witness`: the witness run faults where Circom reads zero, overwrites or leaves zero.
    strict_witness: bool,
    zig: bool,
    rust: bool,
    /// `--json-bin`: the `--json` rows as `<stem>_constraints.bin`.
    json_bin: bool,
    /// `--okcircomsub`: the substitution log as `<stem>.okcircomsub`.
    okcircomsub: bool,
    /// The `--threads` count as given.
    threads: ?[]const u8 = null,
    /// `--no-progress`: no progress display on a terminal.
    no_progress: bool = false,

    /// The `--threads` count, 0 without the flag, or null when it is not a whole number from 1.
    pub fn threadCount(self: Command) ?usize {
        const text = self.threads orelse return 0;
        if (text.len == 0 or std.mem.indexOfNone(u8, text, "0123456789") != null) return null;
        const count = std.fmt.parseUnsigned(usize, text, 10) catch return null;
        return if (count == 0) null else count;
    }

    /// The compile options the simplification flags and `--threads` select; a `--threads` count `threadCount`
    /// rejects takes the default.
    pub fn options(self: Command) api.CompileOptions {
        const threads = self.threadCount() orelse 0;
        return switch (self.simplification) {
            .O0 => .{ .optimization = .O0, .field = self.prime, .no_init = self.no_init, .threads = threads },
            .O1 => .{ .optimization = .O1, .field = self.prime, .no_init = self.no_init, .threads = threads },
            .O2 => |rounds| .{ .optimization = .O2, .field = self.prime, .rounds = rounds, .old_heuristics = self.old_heuristics, .no_init = self.no_init, .threads = threads },
        };
    }
};

/// A Circom input check failure: the red line it prints before `previous errors were found`.
pub const Invalid = enum {
    input,
    output,
    rounds,
    sanity_check,
    prime,

    pub fn message(self: Invalid) []const u8 {
        return switch (self) {
            .input => "Input file does not exist",
            .output => "invalid output path",
            .rounds => "invalid number of rounds",
            .sanity_check => "invalid sanity check level",
            .prime => "invalid prime number",
        };
    }
};

pub const Settled = union(enum) {
    command: Command,
    invalid: Invalid,
};

/// `Input::new` after clap: the input must be a file and the output a directory, as `probe.isFile` and
/// `probe.isDir` find them, then the simplification level, the sanity check level and the prime, in that
/// order. With `--c`, the stems `main`, `fr` and `calcwit` get `_c`; `reserved` receives the original stem
/// then, for Circom's notice, which it prints even when a later check fails.
pub fn settle(allocator: std.mem.Allocator, matches: *const Matches, probe: anytype, reserved: *?[]const u8) error{OutOfMemory}!Settled {
    reserved.* = null;
    const entry = matches.input.?;
    if (!probe.isFile(entry)) return .{ .invalid = .input };
    if (!probe.isDir(matches.value(.output))) return .{ .invalid = .output };
    var stem = std.fs.path.stem(entry);
    if (matches.flag(.c) and (std.mem.eql(u8, stem, "main") or std.mem.eql(u8, stem, "fr") or std.mem.eql(u8, stem, "calcwit"))) {
        reserved.* = stem;
        stem = try std.mem.concat(allocator, u8, &.{ stem, "_c" });
    }
    const simplification: @FieldType(Command, "simplification") = if (matches.flag(.O0))
        .O0
    else if (matches.flag(.O1))
        .O1
    else if (matches.values[index(.O2round)].items.len > 0) rounds: {
        // `usize::from_str_radix(_, 10)`: an optional `+`, then decimal digits; zero rounds is O1.
        const text = matches.value(.O2round);
        const digits = if (std.mem.startsWith(u8, text, "+")) text[1..] else text;
        if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) return .{ .invalid = .rounds };
        const count = std.fmt.parseUnsigned(usize, digits, 10) catch return .{ .invalid = .rounds };
        break :rounds if (count == 0) .O1 else .{ .O2 = count };
    } else if (matches.flag(.O2)) .{ .O2 = std.math.maxInt(usize) } else .O1;
    const sanity = matches.value(.sanity_check);
    const sanity_check: u2 = if (sanity.len == 1 and sanity[0] >= '0' and sanity[0] <= '3') @intCast(sanity[0] - '0') else return .{ .invalid = .sanity_check };
    const prime = primeOf(matches.value(.prime)) orelse return .{ .invalid = .prime };
    const wtns = matches.values[index(.wtns)].items;
    const threads = matches.values[index(.threads)].items;
    return .{ .command = .{
        .entry = entry,
        .include_dirs = matches.values[index(.link)].items,
        .simplification = simplification,
        .prime = prime,
        .sanity_check = sanity_check,
        .output_dir = matches.value(.output),
        .stem = stem,
        .r1cs = matches.flag(.r1cs),
        .sym = matches.flag(.sym),
        .json = matches.flag(.json),
        .simplification_substitution = matches.flag(.simplification_substitution),
        .wasm = matches.flag(.wasm),
        .wat = matches.flag(.wat),
        .c = matches.flag(.c),
        .no_asm = matches.flag(.no_asm),
        .no_init = matches.flag(.no_init),
        .verbose = matches.flag(.verbose),
        .inspect = matches.flag(.inspect),
        .old_heuristics = matches.flag(.old_heuristics),
        .irout = matches.flag(.irout),
        .inputs = matches.flag(.inputs),
        .parallel = matches.flag(.parallel),
        .wtns = if (wtns.len > 0) wtns[0] else null,
        .strict_witness = matches.flag(.strict_witness),
        .zig = matches.flag(.zig),
        .rust = matches.flag(.rust),
        .json_bin = matches.flag(.json_bin),
        .okcircomsub = matches.flag(.okcircomsub),
        .threads = if (threads.len > 0) threads[0] else null,
        .no_progress = matches.flag(.no_progress),
    } };
}

/// A requested Circom feature okcircom does not implement yet, with the backlog bucket that owns it.
pub const Missing = struct { flag: []const u8, bucket: []const u8 };

/// The first requested feature outside the implemented subset. Every Circom 2.2.3 flag and option is
/// implemented; `--parallel` is read by nothing in the reference, and `--irout`, `--inputs`, `--no_asm` and
/// `--sanity_check` change only the `--c`/`--wasm`/`--wat` output, as there. What remains are circuits the
/// wasm and C producers refuse, which fail naming B39 or B40 once compiled.
pub fn missing(command: Command) ?Missing {
    if (command.strict_witness and command.wtns == null) return .{ .flag = "--strict-witness without --wtns", .bucket = "okcircom extensions" };
    return null;
}

/// Artifact file name: the output stem plus `extension`, as Circom names its outputs.
pub fn artifactName(allocator: std.mem.Allocator, entry: []const u8, extension: []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(allocator, u8, &.{ std.fs.path.stem(entry), extension });
}

/// Artifact file name: the output stem `Command.stem` plus `extension`.
pub fn stemName(allocator: std.mem.Allocator, stem: []const u8, extension: []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(allocator, u8, &.{ stem, extension });
}

/// The path Circom prints for an output: `PathBuf::push` of `name` onto the output directory.
pub fn outputPath(allocator: std.mem.Allocator, output_dir: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    if (std.mem.endsWith(u8, output_dir, "/")) return std.mem.concat(allocator, u8, &.{ output_dir, name });
    return std.mem.concat(allocator, u8, &.{ output_dir, "/", name });
}

fn parseTest(arena: std.mem.Allocator, argv: []const []const u8) !Parsed {
    return parse(arena, argv);
}

const Everything = struct {
    fn isFile(_: Everything, _: []const u8) bool {
        return true;
    }
    fn isDir(_: Everything, _: []const u8) bool {
        return true;
    }
};

fn settleTest(arena: std.mem.Allocator, argv: []const []const u8) !Settled {
    const parsed = try parse(arena, argv);
    var reserved: ?[]const u8 = null;
    return settle(arena, &parsed.matches, Everything{}, &reserved);
}

fn errorText(arena: std.mem.Allocator, argv: []const []const u8, color: bool) ![]const u8 {
    const parsed = try parse(arena, argv);
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeError(&out.writer, "okcircom", color, parsed.usage_error);
    return out.written();
}

test "a full Circom invocation parses with ordered includes and defaults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = (try settleTest(arena, &.{ "sources/main.circom", "--r1cs", "--sym", "--O0", "--prime", "bn128", "-l", "lib", "-lmore", "-o", "out" })).command;
    try std.testing.expectEqualStrings("sources/main.circom", command.entry);
    try std.testing.expectEqual(@as(usize, 2), command.include_dirs.len);
    try std.testing.expectEqualStrings("lib", command.include_dirs[0]);
    try std.testing.expectEqualStrings("more", command.include_dirs[1]);
    try std.testing.expectEqual(Optimization.O0, command.options().optimization);
    try std.testing.expect(command.r1cs and command.sym and !command.zig);
    try std.testing.expectEqualStrings("out", command.output_dir);
    const defaults = (try settleTest(arena, &.{})).command;
    try std.testing.expectEqualStrings("./circuit.circom", defaults.entry);
    try std.testing.expectEqualStrings(".", defaults.output_dir);
    try std.testing.expectEqual(Optimization.O1, defaults.options().optimization);
    try std.testing.expectEqual(Prime.bn128, defaults.prime);
    try std.testing.expectEqual(@as(u2, 2), defaults.sanity_check);
    try std.testing.expect(missing(defaults) == null);
}

test "extensions parse beside Circom's flags" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const witness = (try settleTest(arena, &.{ "c.circom", "--wtns", "in.json", "--r1cs", "--strict-witness", "--zig", "--rust", "--json-bin", "--okcircomsub" })).command;
    try std.testing.expectEqualStrings("in.json", witness.wtns.?);
    try std.testing.expect(witness.r1cs and witness.strict_witness and witness.zig and witness.rust and witness.json_bin and witness.okcircomsub and !witness.json);
    const attached = (try settleTest(arena, &.{ "--wtns=in.json", "c.circom" })).command;
    try std.testing.expectEqualStrings("in.json", attached.wtns.?);
    const strict = (try settleTest(arena, &.{ "c.circom", "--strict-witness" })).command;
    try std.testing.expectEqualStrings("okcircom extensions", missing(strict).?.bucket);
    try std.testing.expectEqual(Kind.empty_value, (try parseTest(arena, &.{ "c.circom", "--wtns" })).usage_error.kind);
    try std.testing.expectEqual(Kind.unexpected_multiple_usage, (try parseTest(arena, &.{ "c.circom", "--wtns", "a", "--wtns", "b" })).usage_error.kind);
    try std.testing.expectEqual(@as(?usize, 0), witness.threadCount());
    try std.testing.expectEqual(@as(?usize, 1), (try settleTest(arena, &.{ "c.circom", "--threads", "1" })).command.threadCount());
    try std.testing.expectEqual(@as(?usize, 12), (try settleTest(arena, &.{ "--threads=012", "c.circom" })).command.threadCount());
    for ([_][]const u8{ "0", "", "-1", "+2", "two", "99999999999999999999999" }) |text| {
        const given = try std.mem.concat(arena, u8, &.{ "--threads=", text });
        try std.testing.expectEqual(@as(?usize, null), (try settleTest(arena, &.{ "c.circom", given })).command.threadCount());
    }
    try std.testing.expectEqual(Kind.empty_value, (try parseTest(arena, &.{ "c.circom", "--threads" })).usage_error.kind);
    try std.testing.expectEqual(@as(?usize, null), try suggest(arena, "thread"));
    try std.testing.expectEqual(@as(?usize, null), try suggest(arena, "okcircomsu"));
    try std.testing.expect(!witness.no_progress and (try settleTest(arena, &.{ "c.circom", "--no-progress" })).command.no_progress);
    try std.testing.expectEqual(Kind.unexpected_multiple_usage, (try parseTest(arena, &.{ "--no-progress", "c.circom", "--no-progress" })).usage_error.kind);
}

test "clap value forms, defaults for bare options and the -- separator" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("o", (try settleTest(arena, &.{ "c.circom", "-o=o" })).command.output_dir);
    try std.testing.expectEqualStrings("o", (try settleTest(arena, &.{ "c.circom", "-oo" })).command.output_dir);
    try std.testing.expectEqualStrings("o", (try settleTest(arena, &.{ "c.circom", "--output==o" })).command.output_dir);
    try std.testing.expectEqualStrings("", (try settleTest(arena, &.{ "c.circom", "--output=" })).command.output_dir);
    // A trailing option without a value takes its default.
    try std.testing.expectEqualStrings(".", (try settleTest(arena, &.{ "c.circom", "-o" })).command.output_dir);
    try std.testing.expectEqualStrings(".", (try settleTest(arena, &.{ "c.circom", "-o", "--sym" })).command.output_dir);
    // Flags ignore an attached value and any number of leading dashes.
    try std.testing.expect((try settleTest(arena, &.{ "c.circom", "--r1cs=1", "---sym" })).command.sym);
    try std.testing.expectEqualStrings("-o", (try settleTest(arena, &.{ "--", "-o" })).command.entry);
    try std.testing.expectEqualStrings("-", (try settleTest(arena, &.{"-"})).command.entry);
    try std.testing.expectEqual(Parsed.help, try parseTest(arena, &.{ "c.circom", "-ch" }));
    try std.testing.expectEqual(Parsed.version, try parseTest(arena, &.{ "-V", "--foo" }));
    try std.testing.expectEqual(Parsed.help, try parseTest(arena, &.{ "-o", "o", "--help=x" }));
}

test "simplification, sanity and prime follow Circom's precedence and checks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { []const []const u8, ?Optimization, usize, ?Invalid };
    const unbounded = std.math.maxInt(usize);
    const cases = [_]Case{
        .{ &.{ "--O2", "--O1" }, .O1, unbounded, null },
        .{ &.{ "--O0", "--O1" }, .O0, unbounded, null },
        .{ &.{ "--O0", "--O2round", "abc" }, .O0, unbounded, null },
        .{ &.{ "--O2round", "abc" }, null, 0, .rounds },
        .{ &.{ "--O2round", "" }, null, 0, .rounds },
        .{ &.{ "--O2round", "0", "--O2" }, .O1, unbounded, null },
        .{ &.{"--O2round=+0"}, .O1, unbounded, null },
        .{ &.{"--O2"}, .O2, unbounded, null },
        .{ &.{ "--O2round", "3", "--O2" }, .O2, 3, null },
        .{ &.{ "--O2round", "+07" }, .O2, 7, null },
        .{ &.{ "--sanity_check", "4" }, null, 0, .sanity_check },
        .{ &.{ "--sanity_check", "" }, null, 0, .sanity_check },
        .{ &.{ "--prime", "BN128" }, null, 0, .prime },
        .{ &.{ "--prime", "foo", "--sanity_check", "9" }, null, 0, .sanity_check },
        .{ &.{ "--sanity_check", "9", "--O2round", "x" }, null, 0, .rounds },
    };
    for (cases) |case| {
        const argv, const level, const rounds, const invalid = case;
        const settled = try settleTest(arena, argv);
        if (invalid) |expected| {
            try std.testing.expectEqual(expected, settled.invalid);
        } else {
            const options = settled.command.options();
            try std.testing.expectEqual(level.?, options.optimization);
            try std.testing.expectEqual(rounds, options.rounds);
        }
    }
    try std.testing.expect((try settleTest(arena, &.{ "--O2", "--use_old_simplification_heuristics" })).command.options().old_heuristics);
    try std.testing.expect(!(try settleTest(arena, &.{ "--O1", "--use_old_simplification_heuristics" })).command.options().old_heuristics);
    for (std.enums.values(Prime)) |prime| {
        const other = (try settleTest(arena, &.{ "--prime", @tagName(prime) })).command;
        try std.testing.expectEqual(prime, other.prime);
        try std.testing.expectEqual(@as(?Missing, null), missing(other));
    }
}

test "unimplemented flags name their buckets and inert flags are accepted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { []const []const u8, ?[]const u8 };
    const cases = [_]Case{
        .{ &.{"--O2"}, null },                                               .{ &.{ "--O2round", "3" }, null },                                  .{ &.{"--json"}, null },
        .{ &.{"--simplification_substitution"}, null },                      .{ &.{"--wasm"}, null },                                            .{ &.{ "--wat", "--irout" }, null },
        .{ &.{ "--no_init", "--wasm" }, null },                              .{ &.{ "-c", "-p", "vesta" }, null },                               .{ &.{"--inspect"}, null },
        .{ &.{ "-p", "goldilocks" }, null },                                 .{ &.{ "--sanity_check", "0", "--no_asm" }, null },                 .{ &.{ "--irout", "--inputs", "--parallel" }, null },
        .{ &.{ "--use_old_simplification_heuristics", "--verbose" }, null }, .{ &.{ "--O2", "--json", "--simplification_substitution" }, null }, .{ &.{ "--wasm", "-p", "vesta" }, null },
    };
    for (cases) |case| {
        const argv, const bucket = case;
        const found = missing((try settleTest(arena, argv)).command);
        if (bucket) |name| try std.testing.expectEqualStrings(name, found.?.bucket) else try std.testing.expect(found == null);
    }
    // Every Circom argument alone, by its long or short name, and all of them at once.
    var all: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (arg.extension) continue;
        const help = std.mem.eql(u8, arg.name, "hclap_help") or std.mem.eql(u8, arg.name, "vclap_version");
        const name = if (arg.long) |long| try std.mem.concat(arena, u8, &.{ "--", long }) else try std.fmt.allocPrint(arena, "-{c}", .{arg.short.?});
        const value: ?[]const u8 = if (arg.value == null) null else if (std.mem.eql(u8, arg.name, "simplification_rounds")) "3" else arg.default orelse "lib";
        const one: []const []const u8 = if (value) |text| &.{ "c.circom", name, text } else &.{ "c.circom", name };
        const parsed = try parseTest(arena, one);
        if (help) {
            try std.testing.expect(parsed == .help or parsed == .version);
            continue;
        }
        var reserved: ?[]const u8 = null;
        try std.testing.expectEqual(@as(?Missing, null), missing((try settle(arena, &parsed.matches, Everything{}, &reserved)).command));
        if (std.mem.eql(u8, arg.name, "no_simplification") or std.mem.eql(u8, arg.name, "reduced_simplification")) continue;
        try all.appendSlice(arena, one[1..]);
    }
    const everything = (try settleTest(arena, try std.mem.concat(arena, []const u8, &.{ &.{"c.circom"}, all.items }))).command;
    try std.testing.expect(everything.c and everything.wasm and everything.wat and everything.irout and everything.inputs and everything.parallel and everything.no_init);
    try std.testing.expectEqual(@as(?Missing, null), missing(everything));
}

test "clap errors render as the reference prints them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "error: Found argument '--foo' which wasn't expected, or isn't valid in this context\n\nUSAGE:\n    okcircom [FLAGS] [OPTIONS] [--] [input]\n\nFor more information try --help\n",
        try errorText(arena, &.{ "c.circom", "--foo" }, false),
    );
    try std.testing.expectEqualStrings(
        "error: Found argument '--wasmm' which wasn't expected, or isn't valid in this context\n\tDid you mean \x1b[32m--\x1b[0m\x1b[32mwasm\x1b[0m?\n\nUSAGE:\n    okcircom --output <output> --wasm\n\nFor more information try --help\n",
        try errorText(arena, &.{ "c.circom", "-o", "o", "--wasmm" }, false),
    );
    try std.testing.expectEqualStrings(
        "error: The argument '-l <link_libraries>...' requires a value but none was supplied\n\nUSAGE:\n    okcircom -l <link_libraries>... --output <output> --prime <prime> --r1cs --sanity_check <sanity_check>\n\nFor more information try --help\n",
        try errorText(arena, &.{ "c.circom", "-l", "--r1cs" }, false),
    );
    // On a terminal: captured from the reference under `script`.
    try std.testing.expectEqualStrings(
        "\x1b[1;31merror:\x1b[0m The argument '\x1b[33m--r1cs\x1b[0m' was provided more than once, but cannot be used multiple times\n\nUSAGE:\n    okcircom --output <output> --prime <prime> --r1cs --sanity_check <sanity_check>\n\nFor more information try \x1b[32m--help\x1b[0m\n",
        try errorText(arena, &.{ "c.circom", "--r1cs", "--r1cs" }, true),
    );
    try std.testing.expectEqualStrings("-x", (try parseTest(arena, &.{ "c.circom", "-cx" })).usage_error.argument);
    try std.testing.expectEqualStrings("--", (try parseTest(arena, &.{"--=x"})).usage_error.argument);
    try std.testing.expectEqualStrings("c.circom", (try parseTest(arena, &.{ "c.circom", "--", "c.circom" })).usage_error.argument);
}

test "an alias parses and fails as the argument it names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Pair = struct { []const u8, []const u8 };
    for ([_]Pair{ .{ "--witness-cpp", "--c" }, .{ "--witness-rust", "--rust" } }) |pair| {
        const alias, const original = pair;
        try std.testing.expectEqualDeep(try settleTest(arena, &.{ "main.circom", original }), try settleTest(arena, &.{ "main.circom", alias }));
        try std.testing.expectEqualDeep(try settleTest(arena, &.{ "main.circom", try std.mem.concat(arena, u8, &.{ original, "=x" }) }), try settleTest(arena, &.{ "main.circom", try std.mem.concat(arena, u8, &.{ "-", alias, "=x" }) }));
        for ([_][]const []const u8{ &.{ alias, original }, &.{ original, alias }, &.{ alias, alias }, &.{ alias, "--foo" } }) |given| {
            const twice: []const []const u8 = if (std.mem.eql(u8, given[1], "--foo")) &.{ original, "--foo" } else &.{ original, original };
            try std.testing.expectEqualStrings(try errorText(arena, twice, true), try errorText(arena, given, true));
        }
    }
    const both = (try settleTest(arena, &.{ "main.circom", "--witness-cpp", "--witness-rust" })).command;
    try std.testing.expect(both.c and both.rust and std.mem.eql(u8, both.stem, "main_c"));
    try std.testing.expectEqual(Kind.unknown_argument, (try parseTest(arena, &.{ "c.circom", "-witness-cpp" })).usage_error.kind);
    try std.testing.expectEqual(@as(?[]const u8, null), (try parseTest(arena, &.{ "c.circom", "--witness-cp" })).usage_error.suggestion);
}

test "spelling suggestions match strsim's Jaro-Winkler" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(@abs(try jaroWinkler(arena, "cheeseburger", "cheese fries") - 0.911) < 0.001);
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{ .{ "O", "O0" }, .{ "O3", null }, .{ "o0", null }, .{ "outptu", "output" }, .{ "link", null }, .{ "O2rounds", "O2round" }, .{ "simplification", "simplification_substitution" }, .{ "zi", null } }) |case| {
        const found = try suggest(arena, case[0]);
        if (case[1]) |name| try std.testing.expectEqualStrings(name, args[found.?].long.?) else try std.testing.expect(found == null);
    }
}

test "o2-substitution takes one direction and two paths" {
    const from = parseSubstitution(&.{ "--from-circom", "a.json", "b.okcircomsub" }).command;
    try std.testing.expectEqual(Direction.from_circom, from.direction);
    try std.testing.expectEqualStrings("a.json", from.input);
    try std.testing.expectEqualStrings("b.okcircomsub", from.output);
    const to = parseSubstitution(&.{ "a.okcircomsub", "--to-circom", "--", "-b.json" }).command;
    try std.testing.expectEqual(Direction.to_circom, to.direction);
    try std.testing.expectEqualStrings("-b.json", to.output);
    try std.testing.expect(parseSubstitution(&.{ "--to-circom", "-h" }) == .help);
    for ([_][]const []const u8{ &.{}, &.{ "a", "b" }, &.{ "--from-circom", "a" }, &.{ "--from-circom", "a", "b", "c" }, &.{ "--from-circom", "--to-circom", "a", "b" }, &.{ "--from-circom", "--from-circom", "a", "b" }, &.{ "--from-circom", "-o", "a", "b" } }) |argv| {
        try std.testing.expect(parseSubstitution(argv) == .usage_error);
    }
}

test "output paths join like PathBuf::push" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("./c.r1cs", try outputPath(arena, ".", "c.r1cs"));
    try std.testing.expectEqualStrings("o/c.r1cs", try outputPath(arena, "o/", "c.r1cs"));
    try std.testing.expectEqualStrings("o/c.r1cs", try outputPath(arena, "o", "c.r1cs"));
    try std.testing.expectEqualStrings("a.b.sym", try artifactName(arena, "sources/a.b.circom", ".sym"));
}
