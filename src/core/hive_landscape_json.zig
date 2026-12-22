//! JSON and human-readable landscape reporting including avoided pairs and ranked recommendations.
const std = @import("std");
const ls = @import("hive_landscape.zig");
const Allocator = std.mem.Allocator;

fn envMatches(env_filter: ?[]const u8, env_key: []const u8) bool {
    const ef = env_filter orelse return true;
    if (ef.len == 0) return true;
    return std.mem.eql(u8, ef, env_key);
}

fn writeEnvRecommendations(land: *const ls.Landscape, a: Allocator, env_key: []const u8, w: *std.Io.Writer, count: *usize) ls.LandscapeError!void {
    const recs = try land.recommendForEnv(a, env_key, ls.max_recommendations);
    defer a.free(recs);
    for (recs) |r| {
        if (count.* != 0) w.writeByte(',') catch return error.OutOfMemory;
        count.* += 1;
        std.json.Stringify.value(.{
            .env_key = env_key,
            .kind = @tagName(r.kind),
            .allele_a = r.allele_a,
            .allele_b = r.allele_b,
            .source_env = r.source_env,
            .score_bps = r.score_bps,
        }, .{}, w) catch return error.OutOfMemory;
    }
}

pub fn toJsonForEnv(land: *const ls.Landscape, a: Allocator, env_filter: ?[]const u8) ls.LandscapeError![]u8 {
    const active_filter: ?[]const u8 = if (env_filter) |ef| (if (ef.len > 0) ef else null) else null;
    if (active_filter) |ef| {
        if (!ls.validEnvKey(ef)) return error.InvalidEnvKey;
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll("{\"schema\":\"" ++ ls.schema ++ "\"") catch return error.OutOfMemory;
    if (active_filter) |ef| {
        w.writeAll(",\"env_filter\":") catch return error.OutOfMemory;
        std.json.Stringify.value(ef, .{}, w) catch return error.OutOfMemory;
    }
    w.writeAll(",\"alleles\":[") catch return error.OutOfMemory;
    var n_alleles: usize = 0;
    for (land.alleles.items) |e| {
        if (!envMatches(active_filter, e.env_key)) continue;
        if (n_alleles != 0) w.writeByte(',') catch return error.OutOfMemory;
        n_alleles += 1;
        std.json.Stringify.value(.{
            .env_key = e.env_key,
            .allele_id = e.allele_id,
            .status = @tagName(e.stats.classify()),
            .sum_delta_bps = e.stats.sum_delta_bps,
            .mean_delta_bps = e.stats.mean_delta_bps,
            .min_delta_bps = e.stats.min_delta_bps,
            .max_delta_bps = e.stats.max_delta_bps,
            .samples = e.stats.samples,
            .exactness_failures = e.stats.exactness_failures,
            .security_rejections = e.stats.security_rejections,
            .apply_conflicts = e.stats.apply_conflicts,
        }, .{}, w) catch return error.OutOfMemory;
    }
    w.writeAll("],\"pairs\":[") catch return error.OutOfMemory;
    var n_pairs: usize = 0;
    for (land.pairs.items) |p| {
        if (!envMatches(active_filter, p.env_key)) continue;
        if (n_pairs != 0) w.writeByte(',') catch return error.OutOfMemory;
        n_pairs += 1;
        std.json.Stringify.value(.{
            .env_key = p.env_key,
            .allele_a = p.allele_a,
            .allele_b = p.allele_b,
            .status = @tagName(p.stats.classify()),
            .sum_delta_bps = p.stats.sum_delta_bps,
            .mean_delta_bps = p.stats.mean_delta_bps,
            .min_delta_bps = p.stats.min_delta_bps,
            .max_delta_bps = p.stats.max_delta_bps,
            .samples = p.stats.samples,
            .exactness_failures = p.stats.exactness_failures,
            .security_rejections = p.stats.security_rejections,
            .apply_conflicts = p.stats.apply_conflicts,
        }, .{}, w) catch return error.OutOfMemory;
    }
    w.writeAll("],\"avoided_pairs\":[") catch return error.OutOfMemory;
    var n_avoided: usize = 0;
    for (land.pairs.items) |p| {
        if (!envMatches(active_filter, p.env_key)) continue;
        const st = p.stats.classify();
        if (st != .poor and st != .toxic) continue;
        if (n_avoided != 0) w.writeByte(',') catch return error.OutOfMemory;
        n_avoided += 1;
        std.json.Stringify.value(.{
            .env_key = p.env_key,
            .allele_a = p.allele_a,
            .allele_b = p.allele_b,
            .status = @tagName(st),
            .mean_delta_bps = p.stats.mean_delta_bps,
            .samples = p.stats.samples,
            .exactness_failures = p.stats.exactness_failures,
            .security_rejections = p.stats.security_rejections,
        }, .{}, w) catch return error.OutOfMemory;
    }
    w.writeAll("],\"recommendations\":[") catch return error.OutOfMemory;
    var n_recs: usize = 0;
    if (active_filter) |ef| {
        try writeEnvRecommendations(land, a, ef, w, &n_recs);
    } else {
        for (land.envs.items) |env_key| {
            try writeEnvRecommendations(land, a, env_key, w, &n_recs);
        }
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    if (out.written().len > ls.max_file_bytes) return error.TooLarge;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub fn formatHumanForEnv(land: *const ls.Landscape, a: Allocator, env_filter: ?[]const u8) ls.LandscapeError![]u8 {
    const active_filter: ?[]const u8 = if (env_filter) |ef| (if (ef.len > 0) ef else null) else null;
    if (active_filter) |ef| {
        if (!ls.validEnvKey(ef)) return error.InvalidEnvKey;
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll("Myelin Hive fitness landscape\n") catch return error.OutOfMemory;
    if (active_filter) |ef| {
        w.print("  env_filter: {s}\n", .{ef}) catch return error.OutOfMemory;
    } else {
        w.print("  environments: {d}\n", .{land.envs.items.len}) catch return error.OutOfMemory;
    }

    w.writeAll("  avoided_pairs:\n") catch return error.OutOfMemory;
    var avoided: usize = 0;
    for (land.pairs.items) |p| {
        if (!envMatches(active_filter, p.env_key)) continue;
        const st = p.stats.classify();
        if (st != .poor and st != .toxic) continue;
        avoided += 1;
        w.print("    - [{s}] {s} + {s} ({s}, mean={d}bps, samples={d})\n", .{
            p.env_key, p.allele_a, p.allele_b, @tagName(st), p.stats.mean_delta_bps, p.stats.samples,
        }) catch return error.OutOfMemory;
    }
    if (avoided == 0) w.writeAll("    (none)\n") catch return error.OutOfMemory;

    w.writeAll("  recommendations:\n") catch return error.OutOfMemory;
    var rec_count: usize = 0;
    const envs_slice: []const []const u8 = if (active_filter) |ef| &.{ef} else land.envs.items;
    for (envs_slice) |env_key| {
        const recs = try land.recommendForEnv(a, env_key, ls.max_recommendations);
        defer a.free(recs);
        for (recs) |r| {
            rec_count += 1;
            if (r.allele_b) |b_id| {
                w.print("    - [{s}] {s}: {s} + {s} (score={d}bps)\n", .{
                    env_key, @tagName(r.kind), r.allele_a, b_id, r.score_bps,
                }) catch return error.OutOfMemory;
            } else {
                w.print("    - [{s}] {s}: {s} (score={d}bps)\n", .{
                    env_key, @tagName(r.kind), r.allele_a, r.score_bps,
                }) catch return error.OutOfMemory;
            }
        }
    }
    if (rec_count == 0) w.writeAll("    (none)\n") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}
