const std = @import("std");

pub fn main() void {
    std.debug.print("okcircom: UnsupportedFeature: compiler bootstrap only; no artifacts emitted\n", .{});
    std.process.exit(1);
}
