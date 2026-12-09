//! B28 harness self-tests: no binary, no timing. They check that the harness refuses what the protocol
//! says it must: changed artifacts, failed or bad samples, missing pins and pooled runs of different builds.
const std = @import("std");
const bench = @import("lane");

const testing = std.testing;

const digest_a: []const u8 = &@as([64]u8, @splat('a'));
const digest_b: []const u8 = &@as([64]u8, @splat('b'));

fn ok(tool: bench.Tool, round: i32, wall_ms: u64) bench.Sample {
    return .{ .tool = tool, .round = round, .first = tool == .reference, .wall_ns = wall_ms * std.time.ns_per_ms, .user_ns = wall_ms * std.time.ns_per_ms, .sys_ns = 0, .maxrss = 8 << 20, .status = .ok };
}

/// `rounds` measured pairs after one warmup pair, reference at `ref_ms`, okcircom at `ok_ms`.
fn pairs(arena: std.mem.Allocator, rounds: i32, ref_ms: u64, ok_ms: u64) ![]bench.Sample {
    var samples: std.ArrayList(bench.Sample) = .empty;
    var round: i32 = -1;
    while (round < rounds) : (round += 1) try samples.appendSlice(arena, &.{ ok(.reference, round, ref_ms), ok(.okcircom, round, ok_ms) });
    return samples.items;
}

fn record(id: []const u8, samples: []const bench.Sample) bench.CaseRecord {
    return .{ .id = id, .group = "test", .mode = .both, .headline = true, .samples = samples };
}

test "harness lane is registered" {
    try bench.checkSupport();
    try testing.expect(!bench.bootstrap_stub);
}

test "the frozen corpus parses and its generated workloads still match their digests" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const corpus = try bench.parseCorpus(arena.allocator(), bench.corpus_json);
    var headline: u32 = 0;
    for (corpus.cases) |case| {
        if (case.headline) headline += 1;
        const generator = case.generator orelse continue;
        const generated = try bench.generate(arena.allocator(), generator.kind, generator.n);
        errdefer std.debug.print("{s}: generated {s}\n", .{ case.id, generated.digest() });
        try testing.expectEqualStrings(generator.sha256, &generated.digest());
    }
    try testing.expect(headline > 0);
}

test "corpus checks reject duplicate ids, missing sources and headline cases outside O1 both" {
    const modes = [_]bench.Mode{.both};
    const generator: bench.Generator = .{ .kind = .trivial, .n = 1, .sha256 = digest_a };
    const good: bench.CorpusCase = .{ .id = "x", .group = "g", .modes = &modes, .generator = generator };
    var corpus: bench.Corpus = .{ .corpus_version = 1, .frozen = "", .warmups = 1, .rounds = 3, .timeout_ms = 1, .cases = &.{ good, good } };
    try testing.expectError(error.DuplicateCase, bench.checkCorpus(corpus));
    corpus.cases = &.{.{ .id = "x", .group = "g", .modes = &modes }};
    try testing.expectError(error.InvalidCorpus, bench.checkCorpus(corpus));
    corpus.cases = &.{.{ .id = "x", .group = "g", .modes = &modes, .generator = generator, .headline = true, .optimization = .O0 }};
    try testing.expectError(error.InvalidCorpus, bench.checkCorpus(corpus));
    corpus.cases = &.{.{ .id = "x", .group = "g", .modes = &.{.witness}, .generator = generator }};
    try testing.expectError(error.InvalidCorpus, bench.checkCorpus(corpus));
    corpus.cases = &.{good};
    try bench.checkCorpus(corpus);
}

test "a changed or missing artifact fails validation" {
    const oracle = [_]bench.Artifact{ .{ .kind = "r1cs", .sha256 = digest_a, .bytes = 10 }, .{ .kind = "sym", .sha256 = digest_a, .bytes = 4 } };
    try testing.expectEqual(bench.Status.ok, bench.compareArtifacts(&oracle, &.{ oracle[0], oracle[1] }));
    try testing.expectEqual(bench.Status.changed_artifact, bench.compareArtifacts(&oracle, &.{ oracle[0], .{ .kind = "sym", .sha256 = digest_b, .bytes = 4 } }));
    try testing.expectEqual(bench.Status.changed_artifact, bench.compareArtifacts(&oracle, &.{ .{ .kind = "r1cs", .sha256 = digest_a, .bytes = 11 }, oracle[1] }));
    try testing.expectEqual(bench.Status.missing_artifact, bench.compareArtifacts(&oracle, &.{ oracle[0], null }));
}

test "a failing run fails its case, which the aggregate lists and excludes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try bench.summarizeCase(a, record("good", try pairs(a, 7, 40, 4)), .{});
    try testing.expect(good.ok);
    try testing.expectApproxEqRel(@as(f64, 10), good.ratio.?, 1e-9);

    const failing = try pairs(a, 7, 40, 2);
    failing[9].status = .exit_failure;
    const bad = try bench.summarizeCase(a, record("bad", failing), .{});
    try testing.expect(!bad.ok);
    try testing.expectEqual(@as(?f64, null), bad.ratio);

    // A warmup failure counts too: no failed run is dropped silently.
    const warm = try pairs(a, 7, 40, 2);
    warm[1].status = .changed_artifact;
    try testing.expect(!(try bench.summarizeCase(a, record("warm", warm), .{})).ok);

    const result = try bench.aggregate(a, &.{ good, bad }, &.{ .O1, .O1 }, .{ .label = "t", .headline_only = true }, .{});
    try testing.expectEqual(@as(u32, 2), result.cases);
    try testing.expectEqual(@as(u32, 1), result.successful);
    try testing.expectEqualStrings("bad", result.failed[0]);
    try testing.expectApproxEqRel(@as(f64, 10), result.geomean.?, 1e-9);
    // 10x on the successful case does not pass while a case failed.
    try testing.expect(!result.meets_threshold);
    const clean = try bench.aggregate(a, &.{good}, &.{.O1}, .{ .label = "t" }, .{});
    try testing.expect(clean.meets_threshold);
}

test "bad samples fail the case and outliers are counted and flagged" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zero = try pairs(a, 7, 40, 4);
    zero[5].wall_ns = 0;
    try testing.expectEqual(bench.Status.bad_sample, bench.checkSample(zero[5]));
    try testing.expect(!(try bench.summarizeCase(a, record("zero", zero), .{})).ok);
    const no_rss = try pairs(a, 7, 40, 4);
    no_rss[4].maxrss = 0;
    try testing.expect(!(try bench.summarizeCase(a, record("rss", no_rss), .{})).ok);

    const s = (try bench.spread(a, &.{ 10, 10.1, 9.9, 10, 10.2, 9.8, 10, 50 })).?;
    try testing.expectEqual(@as(u32, 1), s.outliers);
    try testing.expectEqual(@as(f64, 10), s.median);
    try testing.expectEqual(@as(f64, 50), s.max);

    const noisy = try pairs(a, 9, 40, 4);
    for ([_]usize{ 3, 5 }) |index| noisy[index].wall_ns *= 20;
    const summary = try bench.summarizeCase(a, record("noisy", noisy), .{});
    try testing.expect(summary.ok and summary.noisy);
}

test "too few valid pairs fail the case" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const summary = try bench.summarizeCase(a, record("short", try pairs(a, 3, 40, 4)), .{});
    try testing.expect(!summary.ok);
    try testing.expectEqual(@as(u32, 3), summary.pairs);
}

test "inclusive quartiles interpolate between order statistics" {
    const s = (try bench.spread(testing.allocator, &.{ 4, 1, 3, 2 })).?;
    try testing.expectEqual(@as(f64, 1.75), s.q1);
    try testing.expectEqual(@as(f64, 2.5), s.median);
    try testing.expectEqual(@as(f64, 3.25), s.q3);
    try testing.expectEqual(@as(?bench.Spread, null), try bench.spread(testing.allocator, &.{}));
}

test "the memory budget and regressions are reported per case" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const heavy = try pairs(a, 7, 4, 8);
    for (heavy) |*sample| if (sample.tool == .okcircom) {
        sample.maxrss = 40 << 20;
    };
    const summary = try bench.summarizeCase(a, record("heavy", heavy), .{});
    try testing.expect(summary.ok);
    try testing.expectEqual(@as(?bool, false), summary.within_memory_budget);
    const result = try bench.aggregate(a, &.{summary}, &.{.O1}, .{ .label = "t" }, .{});
    try testing.expectEqualStrings("heavy", result.memory_over_budget[0]);
    try testing.expectEqualStrings("heavy", result.regressions[0].id);
    try testing.expectApproxEqRel(@as(f64, 0.5), result.regressions[0].ratio, 1e-9);
}

test "a missing or different reference binary is refused" {
    try testing.expectError(error.MissingPin, bench.checkPin(null, digest_a));
    try testing.expectError(error.MissingPin, bench.checkPin("", digest_a));
    try testing.expectError(error.MissingPin, bench.checkPin(digest_a, null));
    try testing.expectError(error.PinMismatch, bench.checkPin(digest_a, digest_b));
    try bench.checkPin(digest_a, digest_a);
}

fn batch(id: []const u8, optimize: []const u8, cases: []const bench.CaseRecord) bench.Batch {
    return .{
        .batch_id = id,
        .seed = 1,
        .started_unix = 0,
        .finished_unix = 0,
        .uptime_before = "",
        .uptime_after = "",
        .conforming = true,
        .warmups = 1,
        .rounds = 7,
        .host = .{ .cpu = "", .logical_cpus = 1, .memory_bytes = 1 << 30, .os = "", .work_dir = "", .zig = "", .node = "" },
        .reference = .{ .path = "", .sha256 = digest_a, .pinned_sha256 = digest_a },
        .okcircom = .{ .path = "", .sha256 = digest_b, .optimize = optimize, .git_head = "", .git_dirty = false, .instrumented = bench.instrumented(optimize) },
        .corpus_sha256 = digest_a,
        .protocol_sha256 = digest_a,
        .cases = cases,
    };
}

test "instrumented, mixed, nonconforming and overlapping batches are not pooled" {
    const one = [_]bench.CaseRecord{record("x", &.{})};
    const other = [_]bench.CaseRecord{record("y", &.{})};
    try bench.checkComparable(&.{ batch("a", "fast", &one), batch("b", "fast", &other) }, .{});
    try testing.expectError(error.MixedBuilds, bench.checkComparable(&.{ batch("a", "fast", &one), batch("b", "safe", &other) }, .{ .informational = true }));
    try testing.expectError(error.InstrumentedRun, bench.checkComparable(&.{batch("a", "debug", &one)}, .{}));
    try bench.checkComparable(&.{batch("a", "debug", &one)}, .{ .informational = true });
    var rebuilt = batch("b", "fast", &other);
    rebuilt.okcircom.sha256 = digest_a;
    try testing.expectError(error.MixedBuilds, bench.checkComparable(&.{ batch("a", "fast", &one), rebuilt }, .{}));
    var pin = batch("b", "fast", &other);
    pin.reference.sha256 = digest_b;
    try testing.expectError(error.MixedReference, bench.checkComparable(&.{ batch("a", "fast", &one), pin }, .{}));
    var corpus = batch("b", "fast", &other);
    corpus.corpus_sha256 = digest_b;
    try testing.expectError(error.MixedCorpus, bench.checkComparable(&.{ batch("a", "fast", &one), corpus }, .{}));
    var overridden = batch("a", "fast", &one);
    overridden.conforming = false;
    try testing.expectError(error.NonconformingBatch, bench.checkComparable(&.{overridden}, .{}));
    try testing.expectError(error.DuplicateCase, bench.checkComparable(&.{ batch("a", "fast", &one), batch("b", "fast", &one) }, .{}));
    try testing.expectError(error.DuplicateCase, bench.checkComparable(&.{batch("a", "fast", &.{ one[0], one[0] })}, .{}));
    try testing.expectError(error.NoBatches, bench.checkComparable(&.{}, .{}));
}

test "thread series are detected, recorded and never pooled" {
    const plain = bench.threadSetting("usage: okcircom [options] circuit.circom\n  --r1cs\n", 1, 12);
    try testing.expect(!plain.flag_supported);
    try testing.expectEqual(@as(u32, 1), plain.effective);
    const multicore = bench.threadSetting("  --threads N  compile with N threads (default: all cores)\n", null, 12);
    try testing.expect(multicore.flag_supported);
    try testing.expectEqual(@as(u32, 12), multicore.effective);
    try testing.expectEqual(@as(u32, 1), bench.threadSetting("--threads N", 1, 12).effective);
    // Each okcircom stage runs on at most 12 threads, whatever the CPU count or request.
    try testing.expectEqual(@as(u32, 12), bench.threadSetting("--threads N", null, 16).effective);
    try testing.expectEqual(@as(u32, 8), bench.threadSetting("--threads N", null, 8).effective);
    try testing.expectEqual(@as(u32, 12), bench.threadSetting("--threads N", 16, 16).effective);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("default (12 threads)", bench.seriesLabel(&buffer, multicore));
    try testing.expectEqualStrings("--threads 1 (1 effective)", bench.seriesLabel(&buffer, plain));

    const one = [_]bench.CaseRecord{record("x", &.{})};
    const other = [_]bench.CaseRecord{record("y", &.{})};
    var single = batch("b", "fast", &other);
    single.threads = .{ .requested = 1, .flag_supported = true, .effective = 1 };
    var all = batch("a", "fast", &one);
    all.threads = multicore;
    try testing.expectError(error.MixedThreads, bench.checkComparable(&.{ all, single }, .{ .informational = true }));
    // A batch recorded before the field existed is the default series of a single-threaded okcircom.
    try testing.expectError(error.MixedThreads, bench.checkComparable(&.{ batch("a", "fast", &one), single }, .{}));
    var later = batch("b", "fast", &other);
    later.threads = .{};
    try bench.checkComparable(&.{ batch("a", "fast", &one), later }, .{});
}

test "pair order is reproducible from the seed and alternates which tool runs first" {
    var order_a: [16]usize = undefined;
    var order_b: [16]usize = undefined;
    var first_a: [16]bench.Tool = undefined;
    var first_b: [16]bench.Tool = undefined;
    var prng_a: std.Random.DefaultPrng = .init(42);
    var prng_b: std.Random.DefaultPrng = .init(42);
    bench.roundOrder(prng_a.random(), &order_a, &first_a);
    bench.roundOrder(prng_b.random(), &order_b, &first_b);
    try testing.expectEqualSlices(usize, &order_a, &order_b);
    try testing.expectEqualSlices(bench.Tool, &first_a, &first_b);
    try testing.expect(std.mem.indexOfScalar(bench.Tool, &first_a, .reference) != null and std.mem.indexOfScalar(bench.Tool, &first_a, .okcircom) != null);
    var seen: [16]bool = @splat(false);
    for (order_a) |index| seen[index] = true;
    for (seen) |visited| try testing.expect(visited);
}

test "a batch round-trips through JSON and summarizes to a report" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]bench.CaseRecord{ record("circomlib/x_o1", try pairs(a, 7, 30, 3)), record("circomlib/y_o1", try pairs(a, 7, 300, 600)) };
    const bytes = try std.json.Stringify.valueAlloc(a, batch("a", "fast", &cases), .{});
    const parsed = try std.json.parseFromSliceLeaky(bench.Batch, a, bytes, .{});
    const corpus: bench.Corpus = .{ .corpus_version = 1, .frozen = "", .warmups = 1, .rounds = 7, .timeout_ms = 1, .cases = &.{} };
    const summary = try bench.summarize(a, &.{parsed}, corpus, .{}, .{});
    const headline = summary.aggregates[0];
    try testing.expectEqual(@as(u32, 2), headline.successful);
    try testing.expectApproxEqRel(@sqrt(@as(f64, 10) * 0.5), headline.geomean.?, 1e-9);
    try testing.expectEqualStrings("circomlib/y_o1", headline.regressions[0].id);
    var markdown: std.Io.Writer.Allocating = .init(a);
    try bench.renderMarkdown(&markdown.writer, summary);
    try testing.expect(std.mem.indexOf(u8, markdown.written(), "`circomlib/y_o1`") != null);
    try testing.expectEqualStrings("2.56 4.69 5.57", bench.loadAverage(" 2:10  up 3 days, 24 users, load averages: 2.56 4.69 5.57\n"));
}
