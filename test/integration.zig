//! Runs the real grynz binary against temporary projects.
test {
    _ = @import("files.zig");
    _ = @import("projects.zig");
    _ = @import("watch.zig");
    _ = @import("toolchains.zig");
}
