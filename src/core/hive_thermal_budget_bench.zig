//! Manual host-only timing; no GPU, registry, kernel source or network involved.
const std = @import("std");
const thermal = @import("hive_thermal_budget.zig");
const Reference = @import("hive_thermal_budget_test.zig").Reference;
const Mode = enum { stable, mixed, expiring };
const passes = 8;
const steps = 8192;
const Reading = struct { ns: f64, checksum: u64 };

noinline fn read(comptime T: type, budget: *T, at: i64) f64 {
    return budget.used(at);
}
noinline fn charge(comptime T: type, budget: *T, at: i64, amount: f64) void {
    budget.charge(at, amount);
}

fn timed(comptime T: type, mode: Mode, count: usize) Reading {
    var budget: T = .{};
    for (0..count) |i| charge(T, &budget, @intCast(i), @as(f64, @floatFromInt(i % 31 + 1)) / 17);
    var sum: u64 = 0;
    const start = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
    for (0..steps) |i| {
        const now: i64 = @intCast(count + i);
        if (mode == .mixed and i % 8 == 0) charge(T, &budget, now, 0.25);
        if (mode == .expiring) {
            const at: i64 = @intCast((i / count + 1) * @as(usize, @intCast(thermal.window_ms)) + i % count);
            charge(T, &budget, at, 0.25);
            sum = (sum *% 1_000_003 +% @as(u64, @bitCast(read(T, &budget, at)))) ^ @as(u64, @bitCast(at));
        } else {
            sum = (sum *% 1_000_003 +% @as(u64, @bitCast(read(T, &budget, now)))) ^ @as(u64, @bitCast(now));
        }
    }
    const ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds() - start;
    std.mem.doNotOptimizeAway(sum);
    return .{ .ns = @as(f64, @floatFromInt(ns)) / steps, .checksum = sum };
}

test "manual ABBA thermal scheduler benchmark" {
    for ([_]Mode{ .stable, .mixed, .expiring }) |mode| {
        for ([_]usize{ 1, 128, 1024 }) |count| {
            var base: [passes]f64 = undefined;
            var fast: [passes]f64 = undefined;
            // Equal warmups. ABBA alternating initial arm each pair.
            _ = timed(Reference, mode, count);
            _ = timed(thermal.Budget, mode, count);
            var checksum: u64 = 0;
            for (0..passes) |i| {
                const a = if (i % 4 == 0 or i % 4 == 3) timed(Reference, mode, count) else timed(thermal.Budget, mode, count);
                const b = if (i % 4 == 0 or i % 4 == 3) timed(thermal.Budget, mode, count) else timed(Reference, mode, count);
                try std.testing.expectEqual(a.checksum, b.checksum);
                checksum = a.checksum;
                base[i] = if (i % 4 == 0 or i % 4 == 3) a.ns else b.ns;
                fast[i] = if (i % 4 == 0 or i % 4 == 3) b.ns else a.ns;
            }
            std.mem.sort(f64, &base, {}, std.sort.asc(f64));
            std.mem.sort(f64, &fast, {}, std.sort.asc(f64));
            std.debug.print("{s} count={d} base={d:.3} ns candidate={d:.3} ns checksum={x}\n", .{
                @tagName(mode), count, (base[3] + base[4]) / 2, (fast[3] + fast[4]) / 2, checksum,
            });
        }
    }
}
