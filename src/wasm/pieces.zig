//! Texts made of many independent pieces (the module's functions and templates, the C file's), rendered on
//! worker threads, each piece into its own buffer, and joined in order.
const std = @import("std");

/// Fewer pieces are rendered on the calling thread.
const parallel_pieces = 8;

/// Appends to `out` (in `arena`) the `count` pieces `body(context, scratch, index, text)` renders, as rendering
/// them one after another would: on up to `lanes` threads, each with its own scratch arena, the first failure in
/// piece order returned.
pub fn render(comptime E: type, arena: std.mem.Allocator, out: *std.ArrayList(u8), count: usize, lanes: usize, context: anytype, comptime body: fn (@TypeOf(context), std.mem.Allocator, usize, *std.ArrayList(u8)) E!void) (E || error{OutOfMemory})!void {
    if (lanes < 2 or count < parallel_pieces) {
        for (0..count) |index| try body(context, arena, index, out);
        return;
    }
    const Pieces = struct {
        context: @TypeOf(context),
        texts: [][]const u8,
        failures: []?E,
        next: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This(), scratch: *std.heap.ArenaAllocator) void {
            const a = scratch.allocator();
            while (true) {
                const index = self.next.fetchAdd(1, .monotonic);
                if (index >= self.texts.len) return;
                var text: std.ArrayList(u8) = .empty;
                body(self.context, a, index, &text) catch |err| {
                    self.failures[index] = err;
                };
                self.texts[index] = text.items;
            }
        }
    };
    const texts = try arena.alloc([]const u8, count);
    const failures = try arena.alloc(?E, count);
    @memset(failures, null);
    var pieces: Pieces = .{ .context = context, .texts = texts, .failures = failures };
    const workers = @min(lanes, count);
    const scratches = try arena.alloc(std.heap.ArenaAllocator, workers);
    for (scratches) |*scratch| scratch.* = .init(std.heap.page_allocator);
    defer for (scratches) |*scratch| scratch.deinit();
    const threads = try arena.alloc(?std.Thread, workers);
    @memset(threads, null);
    for (threads[1..], scratches[1..]) |*thread, *scratch| thread.* = std.Thread.spawn(.{}, Pieces.run, .{ &pieces, scratch }) catch null;
    pieces.run(&scratches[0]);
    for (threads) |thread| if (thread) |t| t.join();
    for (failures) |failure| if (failure) |err| return err;
    var total: usize = 0;
    for (texts) |text| total += text.len;
    try out.ensureUnusedCapacity(arena, total);
    for (texts) |text| out.appendSliceAssumeCapacity(text);
}
