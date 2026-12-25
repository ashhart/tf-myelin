//! Manual exact host-only benchmark of bounded landscape recommendations.
const std = @import("std");
const ls = @import("hive_landscape.zig");
const oracle = @import("hive_landscape_topk_test.zig");
const env_a = "m4-max|metal4|zig-0.17|model-a|decode";
const passes = 8;
const Reading = struct { ns: f64, checksum: u64 };
fn digest(recs: []const ls.Recommendation) u64 {
    var hash: u64 = 1;
    for (recs) |r| {
        hash = hash *% 1_000_003 +% @as(u64, @backingInt(r.kind));
        hash = hash *% 1_000_003 +% @as(u32, @bitCast(r.score_bps));
        for (r.allele_a) |c| hash = hash *% 1_000_003 +% c;
        for (r.allele_b orelse "") |c| hash = hash *% 1_000_003 +% c;
        for (r.source_env orelse "") |c| hash = hash *% 1_000_003 +% c;
    }
    return hash;
}
noinline fn timed(land: *const ls.Landscape, base: bool, reps: usize) !Reading {
    const start = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
    var hash: u64 = 0;
    for (0..reps) |i| {
        const cap = 1 + (i * 7 + 15) % 16;
        const recs = if (base) try oracle.reference(land, std.testing.allocator, env_a, cap) else try land.recommendForEnv(std.testing.allocator, env_a, cap);
        hash = hash *% 1_000_003 +% digest(recs);
        std.testing.allocator.free(recs);
    }
    const ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds() - start;
    std.mem.doNotOptimizeAway(hash);
    return .{ .ns = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(reps)), .checksum = hash };
}
test "manual ABBA landscape topK benchmark" {
    for ([_]struct { count: usize, pairs: usize, reps: usize }{
        .{ .count = 2, .pairs = 0, .reps = 64 },
        .{ .count = 8, .pairs = 4, .reps = 32 },
        .{ .count = 64, .pairs = 128, .reps = 4 },
        .{ .count = 128, .pairs = 256, .reps = 1 },
        .{ .count = 512, .pairs = 1024, .reps = 1 },
    }) |case| {
        var land = ls.Landscape.init(std.testing.allocator, std.testing.io);
        defer land.deinit();
        try oracle.fill(&land, case.count, case.pairs);
        _ = try timed(&land, true, case.reps);
        _ = try timed(&land, false, case.reps);
        var base: [passes]f64 = undefined;
        var head: [passes]f64 = undefined;
        var checksum: u64 = 0;
        for (0..passes) |i| {
            const first_base = i % 4 == 0 or i % 4 == 3;
            const a = try timed(&land, first_base, case.reps);
            const b = try timed(&land, !first_base, case.reps);
            try std.testing.expectEqual(a.checksum, b.checksum);
            checksum = a.checksum;
            base[i] = if (first_base) a.ns else b.ns;
            head[i] = if (first_base) b.ns else a.ns;
        }
        std.mem.sort(f64, &base, {}, std.sort.asc(f64));
        std.mem.sort(f64, &head, {}, std.sort.asc(f64));
        std.debug.print("count={d} pairs={d} base={d:.3} ns candidate={d:.3} ns checksum={x}\n", .{
            case.count, case.pairs, (base[3] + base[4]) / 2, (head[3] + head[4]) / 2, checksum,
        });
    }
}
