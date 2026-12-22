//! Landscape epistasis pre-check and outcome recording helper for HiveDaemon.
const std = @import("std");
const landscape_mod = @import("hive_landscape.zig");

pub fn isAllowed(land: ?*landscape_mod.Landscape, env_key: []const u8, parents: []const []const u8) bool {
    const l = land orelse return true;
    if (env_key.len == 0 or parents.len == 0) return true;
    l.checkCombinationAllowed(env_key, parents) catch return false;
    return true;
}

pub fn recordOutcome(
    land: ?*landscape_mod.Landscape,
    env_key: []const u8,
    genome_id: []const u8,
    parents: []const []const u8,
    outcome: landscape_mod.Outcome,
) void {
    const l = land orelse return;
    if (env_key.len == 0) return;
    l.recordAllele(env_key, genome_id, outcome) catch {};
    for (parents, 0..) |a_id, i| {
        for (parents[i + 1 ..]) |b_id| {
            l.recordPair(env_key, a_id, b_id, outcome) catch {};
        }
    }
}

pub fn gainPctToBps(gain_pct: f64) i32 {
    if (!std.math.isFinite(gain_pct)) return 0;
    const clamped = std.math.clamp(gain_pct * 100.0, -50_000.0, 50_000.0);
    return @intFromFloat(@round(clamped));
}
