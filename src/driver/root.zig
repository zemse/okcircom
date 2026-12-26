const std = @import("std");
const api = @import("api");
pub const cli = @import("cli.zig");
pub const files = @import("files.zig");
pub const console = @import("console.zig");
pub const report = @import("report.zig");
pub const progress = @import("progress.zig");

pub const Publication = struct {
    context: *anyopaque,
    stageFn: *const fn (*anyopaque) api.Failure!void,
    writeFn: *const fn (*anyopaque, api.ArtifactMetadata, []const u8) api.Failure!void,
    /// Publishes the written artifacts in order; on failure those published before it may stay.
    commitFn: *const fn (*anyopaque) api.Failure!void,
    abortFn: *const fn (*anyopaque) void,
};

pub const Artifact = struct { metadata: api.ArtifactMetadata, bytes: []const u8 };

pub const Clock = struct { context: *anyopaque, nowFn: *const fn (*anyopaque) u64 };

pub fn observe(observer: ?api.Observer, clock: Clock, stage: api.Stage, event: api.StageEvent) void {
    if (observer) |enabled| enabled.eventFn(enabled.context, stage, event, clock.nowFn(clock.context));
}

pub fn publish(publication: Publication, artifacts: []const Artifact) api.Failure!void {
    try begin(publication, &.{});
    try complete(publication, &.{}, artifacts);
}

/// `publish` in two steps, so the first files can be written while the rest are produced: `begin` starts the
/// publication and writes `artifacts`, `complete` writes the rest after the `staged` ones and commits. Each
/// aborts the publication on failure.
pub fn begin(publication: Publication, artifacts: []const Artifact) api.Failure!void {
    errdefer publication.abortFn(publication.context);
    try publication.stageFn(publication.context);
    try write(publication, &.{}, artifacts);
}

/// Writes more `artifacts` after the `staged` ones into a begun publication; aborts it on failure.
pub fn extend(publication: Publication, staged: []const Artifact, artifacts: []const Artifact) api.Failure!void {
    errdefer publication.abortFn(publication.context);
    try write(publication, staged, artifacts);
}

pub fn complete(publication: Publication, staged: []const Artifact, artifacts: []const Artifact) api.Failure!void {
    errdefer publication.abortFn(publication.context);
    if (staged.len + artifacts.len == 0) return error.InvalidCircuit;
    try write(publication, staged, artifacts);
    try publication.commitFn(publication.context);
}

/// An artifact is one entry of the output directory, named as Circom names it from the input's file stem, so
/// any single path component: `.circom` gives `.circom.r1cs`, `a:b.circom` gives `a:b.r1cs`.
pub fn artifactName(name: []const u8) bool {
    return name.len > 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and std.mem.indexOfAny(u8, name, "/\x00") == null;
}

fn write(publication: Publication, staged: []const Artifact, artifacts: []const Artifact) api.Failure!void {
    for (artifacts, 0..) |artifact, index| {
        if (!artifactName(artifact.metadata.path)) return error.InvalidCircuit;
        for ([_][]const Artifact{ staged, artifacts[0..index] }) |priors| for (priors) |prior| {
            if (prior.metadata.kind == artifact.metadata.kind or std.mem.eql(u8, prior.metadata.path, artifact.metadata.path)) return error.InvalidCircuit;
        };
        if (artifact.metadata.byte_length != artifact.bytes.len) return error.InvalidCircuit;
        try publication.writeFn(publication.context, artifact.metadata, artifact.bytes);
    }
}

test {
    _ = cli;
    _ = files;
    _ = console;
    _ = report;
    _ = progress;
}

test "publication aborts on stage, write and commit failures" {
    const Fake = struct {
        step: usize = 0,
        fail_at: usize,
        aborted: bool = false,
        fn advance(raw: *anyopaque) api.Failure!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.step += 1;
            if (self.step == self.fail_at) return error.Io;
        }
        fn write(raw: *anyopaque, _: api.ArtifactMetadata, _: []const u8) api.Failure!void {
            try advance(raw);
        }
        fn abort(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.aborted = true;
        }
    };
    const artifacts = [_]Artifact{.{ .metadata = .{ .kind = .r1cs, .path = "case.r1cs", .byte_length = 4 }, .bytes = "data" }};
    for (1..5) |fail_at| {
        var fake: Fake = .{ .fail_at = fail_at };
        const result = publish(.{ .context = &fake, .stageFn = Fake.advance, .writeFn = Fake.write, .commitFn = Fake.advance, .abortFn = Fake.abort }, &artifacts);
        if (fail_at <= 3) {
            try std.testing.expectError(error.Io, result);
            try std.testing.expect(fake.aborted);
            try std.testing.expectEqual(fail_at, fake.step);
        } else {
            try result;
            try std.testing.expect(!fake.aborted);
            try std.testing.expectEqual(@as(usize, 3), fake.step);
        }
    }
}

test "invalid publication metadata aborts without committing" {
    const Fake = struct {
        writes: u32 = 0,
        aborted: bool = false,
        committed: bool = false,
        fn stage(_: *anyopaque) api.Failure!void {}
        fn write(raw: *anyopaque, _: api.ArtifactMetadata, _: []const u8) api.Failure!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.writes += 1;
        }
        fn commit(raw: *anyopaque) api.Failure!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.committed = true;
        }
        fn abort(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.aborted = true;
        }
    };
    const valid: Artifact = .{ .metadata = .{ .kind = .r1cs, .path = "case.r1cs", .byte_length = 4 }, .bytes = "data" };
    for (0..4) |variant| {
        var fake: Fake = .{};
        var artifacts = [_]Artifact{ valid, valid };
        switch (variant) {
            0 => artifacts[0].metadata.byte_length = 3,
            1 => artifacts[0].metadata.path = "../outside.r1cs",
            else => {},
        }
        const selected: []const Artifact = switch (variant) {
            2 => &artifacts,
            3 => &.{},
            else => artifacts[0..1],
        };
        try std.testing.expectError(error.InvalidCircuit, publish(.{ .context = &fake, .stageFn = Fake.stage, .writeFn = Fake.write, .commitFn = Fake.commit, .abortFn = Fake.abort }, selected));
        try std.testing.expect(fake.aborted and !fake.committed);
        try std.testing.expectEqual(@as(u32, if (variant == 2) 1 else 0), fake.writes);
    }
}

test "disabled instrumentation never reads the clock" {
    const Fake = struct {
        ticks: u64 = 0,
        events: u64 = 0,
        fn now(raw: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ticks += 1;
            return self.ticks;
        }
        fn event(raw: *anyopaque, stage: api.Stage, kind: api.StageEvent, timestamp: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(stage == .parse and kind == .failed and timestamp == self.ticks);
            self.events += 1;
        }
    };
    var fake: Fake = .{};
    const clock: Clock = .{ .context = &fake, .nowFn = Fake.now };
    observe(null, clock, .parse, .begin);
    try std.testing.expectEqual(@as(u64, 0), fake.ticks);
    observe(.{ .context = &fake, .eventFn = Fake.event }, clock, .parse, .failed);
    try std.testing.expectEqual(@as(u64, 1), fake.ticks);
    try std.testing.expectEqual(@as(u64, 1), fake.events);
}
