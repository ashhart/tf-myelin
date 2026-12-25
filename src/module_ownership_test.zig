//! Verifies core_root, server_routes (hive_engine), hive_v1, and day0_admit own disjoint files in one binary.
const std = @import("std");
const core = @import("tf_myelin_core");
const server = @import("tf_myelin_server");
const hive_v1 = @import("tf_myelin_hive_v1");
const admit = @import("tf_myelin_day0_admit");

test "module ownership: core_root, server_routes, hive_v1, and day0_admit compile together with zero overlap" {
    try std.testing.expectEqual(admit.max_head_dim, core.day0_admit.max_head_dim);
    try std.testing.expectEqual(admit.attention_threads, core.day0_admit.attention_threads);
    try std.testing.expect(core.day0_kernels.all_source.len > 0);
    try std.testing.expect(@sizeOf(core.block_graph.BlockGraph) > 0);
    var chip_buf: [64]u8 = undefined;
    try std.testing.expect(core.hive.normalizeChip(&chip_buf, "Apple M5 Max").len > 0);
    try std.testing.expect(@sizeOf(server.HiveRuntime) > 0);
    try std.testing.expectEqualStrings("tensorfold.myelin.hive.v1", hive_v1.protocol.schema_version);
}
