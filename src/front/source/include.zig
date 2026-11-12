const std = @import("std");
const lexical = @import("lexical.zig");

/// Include literals in a file head (`pragma*` then `include*`), in source order. Scanning stops silently at the
/// first construct outside that head; the parser owns rejecting it.
pub const Directives = struct {
    bytes: []const u8,
    index: usize = 0,
    phase: enum { pragma, include, done } = .pragma,

    /// Byte index of the opening quote of the next include literal.
    pub fn next(self: *Directives) ?usize {
        while (self.phase != .done) {
            switch (self.step()) {
                .stop => self.phase = .done,
                .pragma => {},
                .include => |quote| return quote,
            }
        }
        return null;
    }

    fn step(self: *Directives) union(enum) { stop, pragma, include: usize } {
        const bytes = self.bytes;
        const start = lexical.trivia(bytes, self.index) catch return .stop;
        const end = lexical.identifier(bytes, start) orelse return .stop;
        switch (lexical.keyword(bytes[start..end]) orelse return .stop) {
            .pragma => {
                if (self.phase != .pragma) return .stop;
                self.index = skipStatement(bytes, end) orelse return .stop;
                return .pragma;
            },
            .include => {
                self.phase = .include;
                const quote = lexical.trivia(bytes, end) catch return .stop;
                if (quote == bytes.len or bytes[quote] != '"') return .stop;
                const close = lexical.string(bytes, quote) catch return .stop;
                const semicolon = lexical.trivia(bytes, close) catch return .stop;
                if (semicolon == bytes.len or bytes[semicolon] != ';') return .stop;
                self.index = semicolon + 1;
                return .{ .include = quote };
            },
            else => return .stop,
        }
    }
};

fn skipStatement(bytes: []const u8, index: usize) ?usize {
    var at = index;
    while (true) {
        at = lexical.trivia(bytes, at) catch return null;
        if (at == bytes.len) return null;
        switch (bytes[at]) {
            ';' => return at + 1,
            '"' => at = lexical.string(bytes, at) catch return null,
            else => at += 1,
        }
    }
}

/// `PathBuf::push`: an absolute name replaces the base; otherwise a separator is added only when needed.
pub fn join(allocator: std.mem.Allocator, base: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    if (std.fs.path.isAbsolute(name) or base.len == 0) return allocator.dupe(u8, name);
    if (base[base.len - 1] == '/') return std.mem.concat(allocator, u8, &.{ base, name });
    return std.mem.concat(allocator, u8, &.{ base, "/", name });
}

/// `PathBuf::pop`: the parent directory, empty for a bare file name.
pub fn parent(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "";
}
