//! The console goldens (`integration/console.zig`) as their own test binary, so `zig build integration` runs
//! them beside `all.zig` rather than after it.
test {
    _ = @import("integration/console.zig");
}
