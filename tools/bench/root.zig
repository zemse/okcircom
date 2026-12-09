//! B28 benchmark harness library: the frozen corpus (`corpus.json`), the generated workloads, sample
//! validation, statistics and the preregistered aggregation of docs/bench-protocol.md. `main.zig` runs the
//! processes; everything here is pure so the self-tests in tests/bench need no binary and no timing.
const std = @import("std");
const api = @import("api");

pub const bootstrap_stub = false;

pub fn checkSupport() api.Failure!void {}

pub const schema = "okcircom-bench/1";

/// The frozen corpus. Its SHA-256 is recorded in every batch; summaries refuse batches of different corpora.
pub const corpus_json = @embedFile("corpus.json");

pub const Tool = enum { reference, okcircom };

/// `both`, `r1cs` and `sym` compile with those artifacts. `witness` is end to end: the reference compiles with
/// `--wasm` and runs node, okcircom compiles with `--wtns`. `generated_zig` and `generated_rust` time a prebuilt
/// generated witness binary against node on the reference's prebuilt wasm. `startup` runs `--version`. `json`
/// compiles with `--json` alone (the constraints JSON).
pub const Mode = enum { both, r1cs, sym, witness, generated_zig, generated_rust, startup, json };

pub const Optimization = enum { O0, O1, O2 };

pub const GeneratorKind = enum { parser, arith, alias, output, trivial, linear };

pub const Generator = struct {
    kind: GeneratorKind,
    n: u32,
    /// SHA-256 of the generated `main.circom` followed by every generated library file, in order.
    sha256: []const u8,
};

pub const CorpusCase = struct {
    id: []const u8,
    group: []const u8,
    /// Counted in the headline aggregate (O1, `both`, cold process).
    headline: bool = false,
    optimization: Optimization = .O1,
    modes: []const Mode,
    /// A corpus fixture directory (manifest.json and sources/), relative to the build root.
    fixture: ?[]const u8 = null,
    /// Its capture directory; the reference's artifacts must match the capture's digests.
    golden: ?[]const u8 = null,
    /// Non-entry sources are read from the pinned circomlib clone (paths `circomlib/...`).
    circomlib: bool = false,
    generator: ?Generator = null,
    /// Witness input (`witness` and `generated_*` modes), relative to the build root.
    witness: ?[]const u8 = null,
};

pub const Corpus = struct {
    corpus_version: u32,
    frozen: []const u8,
    warmups: u32,
    rounds: u32,
    timeout_ms: u64,
    cases: []const CorpusCase,
};

pub fn parseCorpus(arena: std.mem.Allocator, bytes: []const u8) !Corpus {
    const corpus = try std.json.parseFromSliceLeaky(Corpus, arena, bytes, .{});
    try checkCorpus(corpus);
    return corpus;
}

pub const CorpusError = error{ InvalidCorpus, DuplicateCase };

/// Ids are unique, every case has exactly one source and the modes it needs inputs for have them.
pub fn checkCorpus(corpus: Corpus) CorpusError!void {
    if (corpus.rounds == 0 or corpus.cases.len == 0) return error.InvalidCorpus;
    for (corpus.cases, 0..) |case, index| {
        if (case.id.len == 0 or case.modes.len == 0) return error.InvalidCorpus;
        if ((case.fixture != null) == (case.generator != null)) return error.InvalidCorpus;
        if (case.circomlib and case.fixture == null) return error.InvalidCorpus;
        if (case.generator) |generator| if (generator.sha256.len != 64) return error.InvalidCorpus;
        for (case.modes) |mode| switch (mode) {
            .witness, .generated_zig, .generated_rust => if (case.witness == null) return error.InvalidCorpus,
            else => {},
        };
        if (case.headline and (case.optimization != .O1 or std.mem.indexOfScalar(Mode, case.modes, .both) == null)) return error.InvalidCorpus;
        for (corpus.cases[0..index]) |other| if (std.mem.eql(u8, other.id, case.id)) return error.DuplicateCase;
    }
}

pub fn hexDigest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

// Generated workloads. Each is deterministic in `n`; the corpus freezes its digest.

pub const Generated = struct {
    /// `main.circom` first, then library files (`lib/...`).
    files: []const struct { path: []const u8, bytes: []const u8 },

    pub fn digest(generated: Generated) [64]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for (generated.files) |file| hash.update(file.bytes);
        var sum: [32]u8 = undefined;
        hash.final(&sum);
        return std.fmt.bytesToHex(sum, .lower);
    }
};

/// Templates per generated parser library file.
const parser_file_templates = 50;

pub fn generate(arena: std.mem.Allocator, kind: GeneratorKind, n: u32) !Generated {
    const File = @typeInfo(@FieldType(Generated, "files")).pointer.child;
    var files: std.ArrayList(File) = .empty;
    var main: std.Io.Writer.Allocating = .init(arena);
    const w = &main.writer;
    try w.writeAll("pragma circom 2.0.0;\n\n");
    switch (kind) {
        // Many templates and functions across many include files; main instantiates a few of them, so
        // parsing and checking dominate.
        .parser => {
            const file_count = (n + parser_file_templates - 1) / parser_file_templates;
            for (0..file_count) |file| try w.print("include \"lib/p{d}.circom\";\n", .{file});
            for (0..file_count) |file| {
                var lib: std.Io.Writer.Allocating = .init(arena);
                const l = &lib.writer;
                try l.writeAll("pragma circom 2.0.0;\n\n");
                const first = file * parser_file_templates;
                for (first..@min(n, first + parser_file_templates)) |t| {
                    try l.print(
                        \\function pf{d}(x, y) {{
                        \\    var r = x;
                        \\    for (var k = 0; k < 3; k++) {{
                        \\        if (k % 2 == 0) {{ r = r * {d} + y; }} else {{ r = (r + k) * (y + {d}); }}
                        \\    }}
                        \\    return r + (x << 2) - (y >> 1);
                        \\}}
                        \\
                        \\template P{d}(m) {{
                        \\    signal input a[m];
                        \\    signal input b;
                        \\    signal output c;
                        \\    signal t[m];
                        \\    var acc = pf{d}(m, {d});
                        \\    for (var i = 0; i < m; i++) {{
                        \\        t[i] <== a[i] * b;
                        \\        acc = acc + i * {d};
                        \\    }}
                        \\    var s = 0;
                        \\    for (var i = 0; i < m; i++) {{ s += t[i]; }}
                        \\    c <== s + acc;
                        \\}}
                        \\
                        \\
                    , .{ t, t % 97 + 1, t % 13 + 2, t, t, t % 31, t % 7 + 1 });
                }
                try files.append(arena, .{ .path = try std.fmt.allocPrint(arena, "lib/p{d}.circom", .{file}), .bytes = lib.written() });
            }
            const used = @min(n, 8);
            try w.writeAll("\ntemplate Main() {\n    signal input x[4];\n    signal input y;\n    signal output z;\n");
            for (0..used) |index| {
                const t = index * n / used;
                try w.print("    component c{d} = P{d}(4);\n    c{d}.a <== x;\n    c{d}.b <== y;\n", .{ index, t, index, index });
            }
            try w.writeAll("    z <== c0.c");
            for (1..used) |index| try w.print(" + c{d}.c", .{index});
            try w.writeAll(";\n}\n\ncomponent main = Main();\n");
        },
        // Known-value field division in a compile-time loop (the B24a P01 shape): inversion dominates.
        .arith => try w.print(
            \\template T(n) {{
            \\    signal input in;
            \\    signal output out;
            \\    var a = 5;
            \\    for (var i = 0; i < n; i++) {{
            \\        a = (a * a + 1) / (a + 3);
            \\    }}
            \\    out <== in * a;
            \\}}
            \\
            \\component main = T({d});
            \\
        , .{n}),
        // Signal equalities and linear combinations O1 substitutes away, across component boundaries.
        .alias => try w.print(
            \\template Link() {{
            \\    signal input a;
            \\    signal output b;
            \\    b <== a;
            \\}}
            \\
            \\template Chain(n) {{
            \\    signal input in;
            \\    signal output out;
            \\    signal s[n];
            \\    signal l[n];
            \\    component k[n];
            \\    s[0] <== in;
            \\    for (var i = 1; i < n; i++) {{
            \\        k[i] = Link();
            \\        k[i].a <== s[i - 1];
            \\        s[i] <== k[i].b + i;
            \\    }}
            \\    l[0] <== s[n - 1] * s[n - 1];
            \\    for (var i = 1; i < n; i++) {{
            \\        l[i] <== l[i - 1] + 2 * s[i];
            \\    }}
            \\    out <== l[n - 1] * in;
            \\}}
            \\
            \\component main = Chain({d});
            \\
        , .{n}),
        // Many quadratic constraints with 32-term linear combinations: large R1CS and symbol output.
        .output => try w.print(
            \\template Wide(n, w) {{
            \\    signal input x[w];
            \\    signal output y[n];
            \\    for (var i = 0; i < n; i++) {{
            \\        var lc = 0;
            \\        for (var j = 0; j < w; j++) {{
            \\            lc += x[j] * (i * w + j + 1);
            \\        }}
            \\        y[i] <== lc * x[(i * 7) % w];
            \\    }}
            \\}}
            \\
            \\component main {{public [x]}} = Wide({d}, 32);
            \\
        , .{n}),
        // A chain of 16-term linear constraints that O2 eliminates one by one into the last quadratic row.
        .linear => try w.print(
            \\template Lin(n, w) {{
            \\    signal input x[w];
            \\    signal output y;
            \\    signal s[n];
            \\    for (var i = 0; i < n; i++) {{
            \\        var lc = 0;
            \\        for (var j = 0; j < w; j++) {{
            \\            lc += x[(i + j) % w] * (i + j + 1);
            \\        }}
            \\        if (i > 0) {{
            \\            lc += 2 * s[i - 1];
            \\        }}
            \\        s[i] <== lc;
            \\    }}
            \\    y <== s[n - 1] * x[0];
            \\}}
            \\
            \\component main = Lin({d}, 16);
            \\
        , .{n}),
        // Startup and I/O floor: one constraint.
        .trivial => try w.writeAll(
            \\template T() {
            \\    signal input a;
            \\    signal output b;
            \\    b <== a * a;
            \\}
            \\
            \\component main = T();
            \\
        ),
    }
    try files.insert(arena, 0, .{ .path = "main.circom", .bytes = main.written() });
    return .{ .files = files.items };
}

// Samples and their validation.

pub const Status = enum {
    ok,
    /// Exited nonzero.
    exit_failure,
    signaled,
    timeout,
    spawn_failed,
    /// An expected artifact was not written.
    missing_artifact,
    /// An artifact differs from the case's oracle (the reference's own first run) or the reference from its golden.
    changed_artifact,
    /// Zero wall time or zero peak RSS: the measurement itself is not credible.
    bad_sample,
};

pub const Sample = struct {
    tool: Tool,
    /// Negative rounds are warmups: validated, never counted in statistics.
    round: i32,
    /// This tool ran first in its pair.
    first: bool,
    wall_ns: u64,
    user_ns: u64,
    sys_ns: u64,
    /// Peak RSS in bytes; the maximum over the processes of a multi-process sample.
    maxrss: u64,
    status: Status,
    exit_code: ?i32 = null,
    /// Per-process wall times of a multi-process sample (reference witness: compile, then node).
    parts_ns: []const u64 = &.{},
    /// Threads okcircom compiled with in this run (`Threads.effective`); null for the reference, whose threads
    /// are not controlled.
    threads: ?u32 = null,
};

/// okcircom's thread setting for a batch. A batch is one series: summaries never pool batches of different
/// settings, so the default-thread and 1-thread series get separate geometric means.
pub const Threads = struct {
    /// `--threads N` asked of the harness; null runs okcircom at its own default (the headline series).
    requested: ?u32 = null,
    /// This okcircom lists `--threads` in its `--help`; only then is the flag passed.
    flag_supported: bool = false,
    /// Threads okcircom compiles with: the request when the flag is supported, else its default
    /// (1 for an okcircom without `--threads`).
    effective: u32 = 1,

    pub fn same(a: Threads, b: Threads) bool {
        return a.requested == b.requested and a.effective == b.effective and a.flag_supported == b.flag_supported;
    }
};

/// The most threads one okcircom stage runs on whatever `--threads` asks (`max_lanes` in its stages).
pub const stage_lanes = 12;

/// Thread setting of an okcircom whose `--help` text is `help`, for a `--threads` request (null: default).
/// An okcircom without the flag compiles on one thread whatever is requested; one with it runs each stage on
/// the request or the CPU count, at most `stage_lanes`.
pub fn threadSetting(help: []const u8, requested: ?u32, logical_cpus: u32) Threads {
    const supported = std.mem.indexOf(u8, help, "--threads") != null;
    const effective: u32 = if (!supported) 1 else @min(requested orelse @max(logical_cpus, 1), stage_lanes);
    return .{ .requested = requested, .flag_supported = supported, .effective = effective };
}

/// Series label: `default (N threads)` or `--threads N (M effective)`.
pub fn seriesLabel(buffer: []u8, threads: Threads) []const u8 {
    return (if (threads.requested) |n|
        std.fmt.bufPrint(buffer, "--threads {d} ({d} effective)", .{ n, threads.effective })
    else
        std.fmt.bufPrint(buffer, "default ({d} threads)", .{threads.effective})) catch "?";
}

pub const Artifact = struct { kind: []const u8, sha256: []const u8, bytes: u64 };

/// `observed[i]` is the artifact of kind `expected[i].kind`, or null if it was not written.
pub fn compareArtifacts(expected: []const Artifact, observed: []const ?Artifact) Status {
    std.debug.assert(expected.len == observed.len);
    for (expected, observed) |want, got| {
        const artifact = got orelse return .missing_artifact;
        if (artifact.bytes != want.bytes or !std.mem.eql(u8, artifact.sha256, want.sha256)) return .changed_artifact;
    }
    return .ok;
}

/// Downgrades an otherwise valid sample whose measurement is not credible.
pub fn checkSample(sample: Sample) Status {
    if (sample.status != .ok) return sample.status;
    if (sample.wall_ns == 0 or sample.maxrss == 0) return .bad_sample;
    return .ok;
}

// Pins and build identity.

pub const PinError = error{ MissingPin, PinMismatch };

/// `binary` is the SHA-256 of the binary found, or null if there is none.
pub fn checkPin(expected: ?[]const u8, binary: ?[]const u8) PinError!void {
    const want = expected orelse return error.MissingPin;
    if (want.len != 64) return error.MissingPin;
    const got = binary orelse return error.MissingPin;
    if (!std.mem.eql(u8, want, got)) return error.PinMismatch;
}

pub const Build = struct {
    path: []const u8,
    sha256: []const u8,
    /// `std.builtin.OptimizeMode` tag the binary was built with (`fast` for `-Doptimize=ReleaseFast`).
    optimize: []const u8,
    git_head: []const u8,
    git_dirty: bool,
    /// Any build other than plain ReleaseFast (`fast`). Instrumented timings never enter acceptance statistics.
    instrumented: bool,
};

pub fn instrumented(optimize: []const u8) bool {
    return !std.mem.eql(u8, optimize, "fast");
}

pub const Host = struct {
    cpu: []const u8,
    logical_cpus: u32,
    memory_bytes: u64,
    os: []const u8,
    vm: []const u8 = "none",
    /// okcircom's effective threads (see `Batch.threads`); the reference's threads are not controlled.
    okcircom_threads: u32 = 1,
    work_dir: []const u8,
    zig: []const u8,
    node: []const u8,
};

pub const Reference = struct { path: []const u8, sha256: []const u8, pinned_sha256: []const u8 };

pub const CaseRecord = struct {
    id: []const u8,
    group: []const u8,
    mode: Mode,
    headline: bool,
    /// Failures found before or outside sampling (staging, oracle, golden); any makes the case failed.
    reasons: []const []const u8 = &.{},
    samples: []const Sample,
};

pub const Batch = struct {
    schema: []const u8 = schema,
    batch_id: []const u8,
    seed: u64,
    started_unix: i64,
    finished_unix: i64,
    uptime_before: []const u8,
    uptime_after: []const u8,
    /// Warmups and rounds are the corpus's; an override makes the batch informational only.
    conforming: bool,
    warmups: u32,
    rounds: u32,
    host: Host,
    reference: Reference,
    okcircom: Build,
    /// Batches recorded before this field existed ran a single-threaded okcircom at its default.
    threads: Threads = .{},
    corpus_sha256: []const u8,
    protocol_sha256: []const u8,
    cases: []const CaseRecord,
};

pub const CompareError = error{ NoBatches, MixedBuilds, MixedReference, MixedCorpus, MixedProtocol, MixedThreads, InstrumentedRun, NonconformingBatch, DuplicateCase };

pub const CompareOptions = struct { informational: bool = false };

/// Batches pooled into one summary must time the same binaries over the same frozen corpus and protocol.
/// Acceptance summaries also refuse instrumented builds and batches that overrode the frozen rounds.
pub fn checkComparable(batches: []const Batch, options: CompareOptions) CompareError!void {
    if (batches.len == 0) return error.NoBatches;
    const first = batches[0];
    for (batches, 0..) |batch, index| {
        if (!std.mem.eql(u8, batch.okcircom.sha256, first.okcircom.sha256) or batch.okcircom.instrumented != first.okcircom.instrumented or
            !std.mem.eql(u8, batch.okcircom.optimize, first.okcircom.optimize)) return error.MixedBuilds;
        if (!std.mem.eql(u8, batch.reference.sha256, first.reference.sha256)) return error.MixedReference;
        if (!std.mem.eql(u8, batch.corpus_sha256, first.corpus_sha256)) return error.MixedCorpus;
        if (!std.mem.eql(u8, batch.protocol_sha256, first.protocol_sha256)) return error.MixedProtocol;
        if (!batch.threads.same(first.threads)) return error.MixedThreads;
        if (!options.informational) {
            if (batch.okcircom.instrumented) return error.InstrumentedRun;
            if (!batch.conforming) return error.NonconformingBatch;
        }
        for (batch.cases, 0..) |case, case_index| for (batches[0 .. index + 1], 0..) |other, other_index| {
            const seen = if (other_index == index) other.cases[0..case_index] else other.cases;
            for (seen) |earlier| if (std.mem.eql(u8, earlier.id, case.id) and earlier.mode == case.mode) return error.DuplicateCase;
        };
    }
}

// Statistics.

/// Median, inclusive quartiles (linear interpolation between order statistics), range, and the count of
/// samples beyond `outlier_fence` interquartile ranges outside the quartiles.
pub const Spread = struct { n: u32, median: f64, q1: f64, q3: f64, min: f64, max: f64, outliers: u32 };

pub const outlier_fence = 3.0;

fn quantile(sorted: []const f64, p: f64) f64 {
    const position = p * @as(f64, @floatFromInt(sorted.len - 1));
    const low: usize = @intFromFloat(@floor(position));
    const high = @min(low + 1, sorted.len - 1);
    const fraction = position - @as(f64, @floatFromInt(low));
    return sorted[low] + (sorted[high] - sorted[low]) * fraction;
}

pub fn spread(allocator: std.mem.Allocator, values: []const f64) !?Spread {
    if (values.len == 0) return null;
    const sorted = try allocator.dupe(f64, values);
    defer allocator.free(sorted);
    std.mem.sortUnstable(f64, sorted, {}, std.sort.asc(f64));
    const q1 = quantile(sorted, 0.25);
    const q3 = quantile(sorted, 0.75);
    const iqr = q3 - q1;
    var outliers: u32 = 0;
    for (sorted) |value| {
        if (value < q1 - outlier_fence * iqr or value > q3 + outlier_fence * iqr) outliers += 1;
    }
    return .{ .n = @intCast(sorted.len), .median = quantile(sorted, 0.5), .q1 = q1, .q3 = q3, .min = sorted[0], .max = sorted[sorted.len - 1], .outliers = outliers };
}

/// Frozen acceptance policy (docs/bench-protocol.md). Changing any value after results needs a user decision.
pub const Policy = struct {
    /// Measured pairs a case needs, every one valid on both sides.
    min_pairs: u32 = 5,
    /// A case is noisy when more than this fraction of either tool's wall samples are outliers. Noisy cases
    /// stay in the aggregate and are listed.
    noisy_fraction: f64 = 0.2,
    /// Per-case okcircom peak RSS budget: median at most `rss_factor` times the reference median plus `rss_slack_mib`.
    rss_factor: f64 = 2.0,
    rss_slack_mib: f64 = 8.0,
    /// Headline threshold on the geometric mean of reference/okcircom median wall ratios.
    threshold: f64 = 10.0,
};

pub const ToolSummary = struct { wall_ms: Spread, cpu_ms: Spread, rss_mib: Spread };

pub const CaseSummary = struct {
    id: []const u8,
    group: []const u8,
    mode: Mode,
    headline: bool,
    ok: bool,
    reasons: []const []const u8,
    pairs: u32,
    reference: ?ToolSummary,
    okcircom: ?ToolSummary,
    /// Reference median wall over okcircom median wall; above 1 means okcircom is faster.
    ratio: ?f64,
    /// Per-pair reference/okcircom wall ratios.
    pair_ratio: ?Spread,
    /// okcircom median peak RSS over the reference's; below 1 means okcircom uses less.
    rss_ratio: ?f64,
    within_memory_budget: ?bool,
    noisy: bool,
};

fn toolSummary(allocator: std.mem.Allocator, samples: []const Sample) !?ToolSummary {
    var wall: std.ArrayList(f64) = .empty;
    defer wall.deinit(allocator);
    var cpu: std.ArrayList(f64) = .empty;
    defer cpu.deinit(allocator);
    var rss: std.ArrayList(f64) = .empty;
    defer rss.deinit(allocator);
    for (samples) |sample| {
        try wall.append(allocator, @as(f64, @floatFromInt(sample.wall_ns)) / 1e6);
        try cpu.append(allocator, @as(f64, @floatFromInt(sample.user_ns + sample.sys_ns)) / 1e6);
        try rss.append(allocator, @as(f64, @floatFromInt(sample.maxrss)) / (1024 * 1024));
    }
    return .{
        .wall_ms = try spread(allocator, wall.items) orelse return null,
        .cpu_ms = (try spread(allocator, cpu.items)).?,
        .rss_mib = (try spread(allocator, rss.items)).?,
    };
}

/// Any invalid sample, warmup included, fails the whole case: a failed run is never dropped silently.
pub fn summarizeCase(arena: std.mem.Allocator, record: CaseRecord, policy: Policy) !CaseSummary {
    var reasons: std.ArrayList([]const u8) = .empty;
    try reasons.appendSlice(arena, record.reasons);
    var reference: std.ArrayList(Sample) = .empty;
    var okcircom: std.ArrayList(Sample) = .empty;
    var ratios: std.ArrayList(f64) = .empty;
    for (record.samples) |sample| {
        const status = checkSample(sample);
        if (status != .ok) {
            try reasons.append(arena, try std.fmt.allocPrint(arena, "{t} round {d}: {t}", .{ sample.tool, sample.round, status }));
            continue;
        }
        if (sample.round < 0) continue;
        switch (sample.tool) {
            .reference => try reference.append(arena, sample),
            .okcircom => try okcircom.append(arena, sample),
        }
    }
    // Pairs are matched by round, so a lost sample on either side drops the pair from the ratio.
    for (reference.items) |ref| for (okcircom.items) |ok| {
        if (ok.round == ref.round) try ratios.append(arena, @as(f64, @floatFromInt(ref.wall_ns)) / @as(f64, @floatFromInt(ok.wall_ns)));
    };
    const pairs: u32 = @intCast(ratios.items.len);
    if (pairs < policy.min_pairs) try reasons.append(arena, try std.fmt.allocPrint(arena, "{d} valid measured pairs, protocol needs {d}", .{ pairs, policy.min_pairs }));
    const ref_summary = try toolSummary(arena, reference.items);
    const ok_summary = try toolSummary(arena, okcircom.items);
    var noisy = false;
    for ([_]?ToolSummary{ ref_summary, ok_summary }) |summary| if (summary) |s| {
        if (@as(f64, @floatFromInt(s.wall_ms.outliers)) > policy.noisy_fraction * @as(f64, @floatFromInt(s.wall_ms.n))) noisy = true;
    };
    const ok = reasons.items.len == 0;
    var ratio: ?f64 = null;
    var rss_ratio: ?f64 = null;
    var budget: ?bool = null;
    if (ok) {
        const r = ref_summary.?;
        const o = ok_summary.?;
        ratio = r.wall_ms.median / o.wall_ms.median;
        rss_ratio = o.rss_mib.median / r.rss_mib.median;
        budget = o.rss_mib.median <= policy.rss_factor * r.rss_mib.median + policy.rss_slack_mib;
    }
    return .{
        .id = record.id,
        .group = record.group,
        .mode = record.mode,
        .headline = record.headline,
        .ok = ok,
        .reasons = reasons.items,
        .pairs = pairs,
        .reference = ref_summary,
        .okcircom = ok_summary,
        .ratio = ratio,
        .pair_ratio = try spread(arena, ratios.items),
        .rss_ratio = rss_ratio,
        .within_memory_budget = budget,
        .noisy = noisy,
    };
}

pub const Ranked = struct { id: []const u8, mode: Mode, ratio: f64 };

pub const Aggregate = struct {
    label: []const u8,
    cases: u32,
    successful: u32,
    /// Failed cases by id; they count for nothing in the geometric mean.
    failed: []const []const u8,
    geomean: ?f64,
    min_ratio: ?f64,
    max_ratio: ?f64,
    /// Successful cases where okcircom is slower than the reference (ratio below 1), slowest first.
    regressions: []const Ranked,
    /// Successful cases ranked by ratio, slowest first.
    worst: []const Ranked,
    memory_over_budget: []const []const u8,
    noisy: []const []const u8,
    /// Geometric mean at least the threshold, zero failed cases and every case within the memory budget.
    meets_threshold: bool,
};

pub const Filter = struct {
    label: []const u8,
    headline_only: bool = false,
    mode: ?Mode = null,
    optimization: ?Optimization = null,
    group: ?[]const u8 = null,
    /// Only cases whose reference median wall is at least this many milliseconds.
    min_reference_ms: f64 = 0,
};

fn selected(filter: Filter, summary: CaseSummary, optimization: ?Optimization) bool {
    if (filter.headline_only and !summary.headline) return false;
    if (filter.mode) |mode| if (summary.mode != mode) return false;
    if (filter.optimization) |want| if (optimization != want) return false;
    if (filter.group) |group| if (!std.mem.eql(u8, group, summary.group)) return false;
    if (filter.min_reference_ms > 0) {
        const reference = summary.reference orelse return false;
        if (reference.wall_ms.median < filter.min_reference_ms) return false;
    }
    return true;
}

fn slowerFirst(_: void, a: Ranked, b: Ranked) bool {
    return a.ratio < b.ratio;
}

/// `optimizations[i]` is the optimization level of `summaries[i]`.
pub fn aggregate(arena: std.mem.Allocator, summaries: []const CaseSummary, optimizations: []const ?Optimization, filter: Filter, policy: Policy) !Aggregate {
    var failed: std.ArrayList([]const u8) = .empty;
    var ranked: std.ArrayList(Ranked) = .empty;
    var over: std.ArrayList([]const u8) = .empty;
    var noisy: std.ArrayList([]const u8) = .empty;
    var cases: u32 = 0;
    var log_sum: f64 = 0;
    for (summaries, optimizations) |summary, optimization| {
        if (!selected(filter, summary, optimization)) continue;
        cases += 1;
        const ratio = summary.ratio orelse {
            try failed.append(arena, summary.id);
            continue;
        };
        if (!summary.ok) {
            try failed.append(arena, summary.id);
            continue;
        }
        log_sum += @log(ratio);
        try ranked.append(arena, .{ .id = summary.id, .mode = summary.mode, .ratio = ratio });
        if (summary.within_memory_budget == false) try over.append(arena, summary.id);
        if (summary.noisy) try noisy.append(arena, summary.id);
    }
    std.mem.sort(Ranked, ranked.items, {}, slowerFirst);
    var regressions: usize = 0;
    while (regressions < ranked.items.len and ranked.items[regressions].ratio < 1) regressions += 1;
    const successful: u32 = @intCast(ranked.items.len);
    const geomean: ?f64 = if (successful == 0) null else @exp(log_sum / @as(f64, @floatFromInt(successful)));
    return .{
        .label = filter.label,
        .cases = cases,
        .successful = successful,
        .failed = failed.items,
        .geomean = geomean,
        .min_ratio = if (successful == 0) null else ranked.items[0].ratio,
        .max_ratio = if (successful == 0) null else ranked.items[ranked.items.len - 1].ratio,
        .regressions = ranked.items[0..regressions],
        .worst = ranked.items[0..@min(ranked.items.len, 10)],
        .memory_over_budget = over.items,
        .noisy = noisy.items,
        .meets_threshold = if (geomean) |g| g >= policy.threshold and failed.items.len == 0 and over.items.len == 0 else false,
    };
}

/// Pair order for one round: case visiting order and which tool runs first, both from the batch seed.
pub fn roundOrder(random: std.Random, order: []usize, first: []Tool) void {
    std.debug.assert(order.len == first.len);
    for (order, 0..) |*slot, index| slot.* = index;
    random.shuffle(usize, order);
    for (first) |*tool| tool.* = if (random.boolean()) .reference else .okcircom;
}

pub const Summary = struct {
    schema: []const u8 = schema,
    batches: []const struct { batch_id: []const u8, seed: u64, started_unix: i64, finished_unix: i64, uptime_before: []const u8, uptime_after: []const u8, cases: u32 },
    host: Host,
    reference: Reference,
    okcircom: Build,
    /// The one thread series of every pooled batch.
    threads: Threads,
    corpus_sha256: []const u8,
    protocol_sha256: []const u8,
    informational: bool,
    policy: Policy,
    aggregates: []const Aggregate,
    cases: []const CaseSummary,
};

/// The frozen aggregates of the protocol: the headline first, then the secondary views.
pub const frozen_filters = [_]Filter{
    .{ .label = "headline: O1 .r1cs+.sym, frozen exact corpus", .headline_only = true },
    .{ .label = "headline cases with reference median >= 100 ms (informational)", .headline_only = true, .min_reference_ms = 100 },
    .{ .label = "O0 .r1cs+.sym (informational)", .mode = .both, .optimization = .O0 },
    .{ .label = "O1 .r1cs only (informational)", .mode = .r1cs },
    .{ .label = "O1 .sym only (informational)", .mode = .sym },
    .{ .label = "witness end to end (informational)", .mode = .witness },
    .{ .label = "generated Zig witness binary vs node (informational)", .mode = .generated_zig },
    .{ .label = "generated Rust witness binary vs node (informational)", .mode = .generated_rust },
    .{ .label = "startup (informational)", .mode = .startup },
    .{ .label = "O2 .r1cs+.sym (informational)", .mode = .both, .optimization = .O2 },
    .{ .label = "O2 --json (informational)", .mode = .json, .optimization = .O2 },
};

pub fn summarize(arena: std.mem.Allocator, batches: []const Batch, corpus: Corpus, options: CompareOptions, policy: Policy) !Summary {
    try checkComparable(batches, options);
    const Info = @typeInfo(@FieldType(Summary, "batches")).pointer.child;
    var infos: std.ArrayList(Info) = .empty;
    var summaries: std.ArrayList(CaseSummary) = .empty;
    var optimizations: std.ArrayList(?Optimization) = .empty;
    for (batches) |batch| {
        try infos.append(arena, .{ .batch_id = batch.batch_id, .seed = batch.seed, .started_unix = batch.started_unix, .finished_unix = batch.finished_unix, .uptime_before = batch.uptime_before, .uptime_after = batch.uptime_after, .cases = @intCast(batch.cases.len) });
        for (batch.cases) |record| {
            try summaries.append(arena, try summarizeCase(arena, record, policy));
            const optimization: ?Optimization = for (corpus.cases) |case| {
                if (std.mem.eql(u8, case.id, record.id)) break case.optimization;
            } else null;
            try optimizations.append(arena, optimization);
        }
    }
    var aggregates: std.ArrayList(Aggregate) = .empty;
    for (frozen_filters) |filter| {
        const result = try aggregate(arena, summaries.items, optimizations.items, filter, policy);
        if (result.cases > 0) try aggregates.append(arena, result);
    }
    return .{
        .batches = infos.items,
        .host = batches[0].host,
        .reference = batches[0].reference,
        .okcircom = batches[0].okcircom,
        .threads = batches[0].threads,
        .corpus_sha256 = batches[0].corpus_sha256,
        .protocol_sha256 = batches[0].protocol_sha256,
        .informational = options.informational,
        .policy = policy,
        .aggregates = aggregates.items,
        .cases = summaries.items,
    };
}

fn ratioText(value: ?f64, buffer: []u8) []const u8 {
    const v = value orelse return "n/a";
    return std.fmt.bufPrint(buffer, "{d:.2}", .{v}) catch "n/a";
}

/// Markdown report of a summary: aggregates, then every case with its ratio and spread.
pub fn renderMarkdown(writer: *std.Io.Writer, summary: Summary) !void {
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    try writer.print("# okcircom benchmark summary\n\n", .{});
    if (summary.informational) try writer.writeAll("Informational: not an acceptance summary (instrumented build or overridden rounds).\n\n");
    try writer.print("okcircom `{s}` ({s}, git `{s}`{s}), reference `{s}`, corpus `{s}`, protocol `{s}`.\n", .{
        summary.okcircom.sha256[0..12],                    summary.okcircom.optimize,       summary.okcircom.git_head[0..@min(12, summary.okcircom.git_head.len)],
        if (summary.okcircom.git_dirty) ", dirty" else "", summary.reference.sha256[0..12], summary.corpus_sha256[0..12],
        summary.protocol_sha256[0..12],
    });
    var series: [64]u8 = undefined;
    try writer.print("Thread series: okcircom {s}, `--threads` flag {s}.\n", .{ seriesLabel(&series, summary.threads), if (summary.threads.flag_supported) "supported" else "not supported (single-threaded okcircom)" });
    try writer.print("Host: {s}, {d} logical CPUs, {d} GiB, {s}, VM {s}, okcircom threads {d}, Zig {s}, node {s}.\n\n", .{
        summary.host.cpu, summary.host.logical_cpus, summary.host.memory_bytes >> 30, summary.host.os, summary.host.vm, summary.host.okcircom_threads,
        summary.host.zig, summary.host.node,
    });
    try writer.writeAll("| Batch | Seed | Cases | Load before | Load after |\n| --- | --- | --- | --- | --- |\n");
    for (summary.batches) |batch| try writer.print("| {s} | {d} | {d} | {s} | {s} |\n", .{ batch.batch_id, batch.seed, batch.cases, loadAverage(batch.uptime_before), loadAverage(batch.uptime_after) });
    try writer.writeAll("\n## Aggregates\n\nRatio is reference median wall over okcircom median wall; above 1 means okcircom is faster.\n\n");
    try writer.writeAll("| Aggregate | Cases | Successful | Failed | Geomean | Min | Max | Regressions (<1) | Over memory budget | Meets threshold |\n| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n");
    for (summary.aggregates) |agg| {
        try writer.print("| {s} | {d} | {d} | {d} | {s} | {s} | ", .{ agg.label, agg.cases, agg.successful, agg.failed.len, ratioText(agg.geomean, &a), ratioText(agg.min_ratio, &b) });
        try writer.print("{s} | {d} | {d} | {s} |\n", .{ ratioText(agg.max_ratio, &a), agg.regressions.len, agg.memory_over_budget.len, if (agg.meets_threshold) "yes" else "no" });
    }
    for (summary.aggregates) |agg| {
        if (agg.failed.len == 0 and agg.regressions.len == 0 and agg.memory_over_budget.len == 0) continue;
        try writer.print("\n{s}:\n\n", .{agg.label});
        if (agg.failed.len > 0) {
            try writer.writeAll("- Failed, excluded from the mean:");
            for (agg.failed) |id| try writer.print(" `{s}`", .{id});
            try writer.writeAll("\n");
        }
        if (agg.regressions.len > 0) {
            try writer.writeAll("- Slower than the reference:");
            for (agg.regressions) |r| try writer.print(" `{s}` {d:.2}", .{ r.id, r.ratio });
            try writer.writeAll("\n");
        }
        if (agg.memory_over_budget.len > 0) {
            try writer.writeAll("- Over the memory budget:");
            for (agg.memory_over_budget) |id| try writer.print(" `{s}`", .{id});
            try writer.writeAll("\n");
        }
    }
    try writer.writeAll("\n## Cases\n\nWall in ms (median, IQR, range), peak RSS median in MiB. Pair IQR is over per-pair ratios.\n\n");
    try writer.writeAll("| Case | Mode | Pairs | Reference wall | okcircom wall | Ratio | Pair IQR | Reference RSS | okcircom RSS | RSS ratio | Notes |\n| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n");
    for (summary.cases) |case| {
        try writer.print("| `{s}` | {t} | {d} | ", .{ case.id, case.mode, case.pairs });
        try wallCell(writer, case.reference);
        try wallCell(writer, case.okcircom);
        try writer.print("{s} | ", .{ratioText(case.ratio, &a)});
        if (case.pair_ratio) |p| try writer.print("{d:.2} to {d:.2} | ", .{ p.q1, p.q3 }) else try writer.writeAll(" | ");
        if (case.reference) |r| try writer.print("{d:.1} | ", .{r.rss_mib.median}) else try writer.writeAll(" | ");
        if (case.okcircom) |o| try writer.print("{d:.1} | ", .{o.rss_mib.median}) else try writer.writeAll(" | ");
        try writer.print("{s} | ", .{ratioText(case.rss_ratio, &a)});
        if (!case.ok) {
            try writer.writeAll("FAILED:");
            for (case.reasons[0..@min(case.reasons.len, 3)]) |reason| try writer.print(" {s};", .{reason});
        }
        if (case.within_memory_budget == false) try writer.writeAll(" over memory budget;");
        if (case.noisy) try writer.writeAll(" noisy;");
        try writer.writeAll(" |\n");
    }
}

fn wallCell(writer: *std.Io.Writer, summary: ?ToolSummary) !void {
    const s = summary orelse return writer.writeAll(" | ");
    try writer.print("{d:.2} ({d:.2} to {d:.2}; {d:.2} to {d:.2}) | ", .{ s.wall_ms.median, s.wall_ms.q1, s.wall_ms.q3, s.wall_ms.min, s.wall_ms.max });
}

/// The `load averages: ...` tail of an `uptime` line.
pub fn loadAverage(uptime: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, uptime, "load average") orelse return std.mem.trim(u8, uptime, " \n");
    const colon = std.mem.indexOfScalarPos(u8, uptime, at, ':') orelse return uptime[at..];
    return std.mem.trim(u8, uptime[colon + 1 ..], " \n");
}
