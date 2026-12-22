//! Myelin's host checks from the core root, so myelin/ files that reach ../lane_projection.zig resolve.
test {
    _ = @import("host_test.zig");
    _ = @import("large_config_test.zig");
    _ = @import("observe_rows_test.zig");
    _ = @import("hive_store_test.zig");
}
