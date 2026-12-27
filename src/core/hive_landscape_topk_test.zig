//! Original recommendation scan/sort oracle, including stable tie semantics.
const std = @import("std");
const ls = @import("hive_landscape.zig");
const Allocator = std.mem.Allocator;
const Landscape = ls.Landscape;
const LandscapeError = ls.LandscapeError;
const Recommendation = ls.Recommendation;
const AlleleEntry = ls.AlleleEntry;
const max_recommendations = ls.max_recommendations;
const validEnvKey = ls.validEnvKey;
const t = std.testing;

fn canonicalPair(a: []const u8, b: []const u8) error{DuplicatePairAllele}!struct { []const u8, []const u8 } {
    return switch (std.mem.order(u8, a, b)) {
        .eq => error.DuplicatePairAllele,
        .lt => .{ a, b },
        .gt => .{ b, a },
    };
}
fn recBefore(_: void, x: Recommendation, y: Recommendation) bool {
    if (@backingInt(x.kind) != @backingInt(y.kind)) return @backingInt(x.kind) < @backingInt(y.kind);
    if (x.score_bps != y.score_bps) return x.score_bps > y.score_bps;
    const ord_a = std.mem.order(u8, x.allele_a, y.allele_a);
    if (ord_a != .eq) return ord_a == .lt;
    return std.mem.order(u8, x.allele_b orelse "", y.allele_b orelse "") == .lt;
}

pub fn reference(self: *const Landscape, a: Allocator, env_key: []const u8, limit: usize) LandscapeError![]Recommendation {
    if (!validEnvKey(env_key)) return error.InvalidEnvKey;
    const cap = @min(limit, max_recommendations);
    if (cap == 0) return a.alloc(Recommendation, 0);

    var recs: std.ArrayList(Recommendation) = .empty;
    errdefer recs.deinit(a);

    // 1. Untested pairs formed from individually promising alleles in `env_key`.
    var local_promising: std.ArrayList(AlleleEntry) = .empty;
    defer local_promising.deinit(a);
    for (self.alleles.items) |e| {
        if (std.mem.eql(u8, e.env_key, env_key) and e.stats.classify() == .promising) {
            try local_promising.append(a, e);
        }
    }
    for (local_promising.items, 0..) |ea, i| {
        for (local_promising.items[i + 1 ..]) |eb| {
            const pair = canonicalPair(ea.allele_id, eb.allele_id) catch continue;
            if (self.pairStatus(env_key, pair[0], pair[1]) != .unknown) continue;
            try recs.append(a, .{
                .kind = .untested_promising_pair,
                .allele_a = pair[0],
                .allele_b = pair[1],
                .score_bps = ea.stats.mean_delta_bps +| eb.stats.mean_delta_bps,
            });
        }
    }

    // 2. Cross-environment HGT/transfer candidates promising elsewhere and unknown/non-poor in `env_key`.
    for (self.pairs.items) |p| {
        if (std.mem.eql(u8, p.env_key, env_key) or p.stats.classify() != .promising) continue;
        if (self.pairStatus(env_key, p.allele_a, p.allele_b) != .unknown) continue;
        if (self.alleleStatus(env_key, p.allele_a) == .toxic or self.alleleStatus(env_key, p.allele_b) == .toxic) continue;
        try recs.append(a, .{
            .kind = .cross_env_transfer,
            .allele_a = p.allele_a,
            .allele_b = p.allele_b,
            .source_env = p.env_key,
            .score_bps = p.stats.mean_delta_bps,
        });
    }
    for (self.alleles.items) |e| {
        if (std.mem.eql(u8, e.env_key, env_key) or e.stats.classify() != .promising) continue;
        if (self.alleleStatus(env_key, e.allele_id) != .unknown) continue;
        try recs.append(a, .{
            .kind = .cross_env_transfer,
            .allele_a = e.allele_id,
            .source_env = e.env_key,
            .score_bps = e.stats.mean_delta_bps,
        });
    }

    // 3. Promising mutation bases in `env_key`.
    for (local_promising.items) |e| {
        try recs.append(a, .{
            .kind = .mutation_base,
            .allele_a = e.allele_id,
            .score_bps = e.stats.mean_delta_bps,
        });
    }

    std.mem.sort(Recommendation, recs.items, {}, recBefore);
    const keep = @min(recs.items.len, cap);
    const out = try a.alloc(Recommendation, keep);
    @memcpy(out, recs.items[0..keep]);
    recs.deinit(a);
    return out;
}

const env_a = "m4-max|metal4|zig-0.17|model-a|decode";
const env_b = "m5-max|metal4|zig-0.17|model-a|decode";
const env_c = "rtx-5090|cuda|zig-0.17|model-a|decode";

pub fn fill(land: *Landscape, count: usize, pairs: usize) !void {
    var a_buf: [16]u8 = undefined;
    var b_buf: [16]u8 = undefined;
    for (0..count) |i| {
        const id = try std.fmt.bufPrint(&a_buf, "a_{d:0>4}", .{i});
        try land.recordAllele(env_a, id, .{ .delta_bps = @intCast(100 + i % 31) });
    }
    var n: usize = 0;
    outer: for (0..count) |i| {
        for (i + 1..count) |j| {
            if (n == pairs) break :outer;
            const a_id = try std.fmt.bufPrint(&a_buf, "a_{d:0>4}", .{i});
            const b_id = try std.fmt.bufPrint(&b_buf, "a_{d:0>4}", .{j});
            const outcome: ls.Outcome = switch (n % 4) {
                0 => .{ .security_rejected = true },
                1 => .{ .apply_conflict = true },
                2 => .{ .delta_bps = -500 },
                else => .{ .delta_bps = 600 },
            };
            try land.recordPair(env_a, a_id, b_id, outcome);
            n += 1;
        }
    }
}

fn equal(a: []const Recommendation, b: []const Recommendation) !void {
    try t.expectEqual(a.len, b.len);
    for (a, b) |x, y| {
        try t.expectEqual(x.kind, y.kind);
        try t.expectEqual(x.score_bps, y.score_bps);
        try t.expectEqualStrings(x.allele_a, y.allele_a);
        try t.expectEqual(x.allele_b != null, y.allele_b != null);
        if (x.allele_b) |id| try t.expectEqualStrings(id, y.allele_b.?);
        try t.expectEqual(x.source_env != null, y.source_env != null);
        if (x.source_env) |env| try t.expectEqualStrings(env, y.source_env.?);
    }
}

test "topK exact all caps with large local menu and unknown/toxic/neutral pairs" {
    var land = Landscape.init(t.allocator, t.io);
    defer land.deinit();
    try fill(&land, 128, 256);
    for (0..20) |cap| {
        const base = try reference(&land, t.allocator, env_a, cap);
        defer t.allocator.free(base);
        const candidate = try land.recommendForEnv(t.allocator, env_a, cap);
        defer t.allocator.free(candidate);
        try equal(base, candidate);
    }
}

// Loaded snapshots can contain duplicate pair rows; first record wins in legacy pairStatus.
test "topK preserves source environment stable ties and first duplicate status" {
    var land = Landscape.init(t.allocator, t.io);
    defer land.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |id| try land.recordAllele(env_a, id, .{ .delta_bps = 200 });
    try land.recordPair(env_a, "a", "b", .{ .apply_conflict = true });
    try land.pairs.append(t.allocator, .{
        .env_key = try t.allocator.dupe(u8, env_a),
        .allele_a = try t.allocator.dupe(u8, "a"),
        .allele_b = try t.allocator.dupe(u8, "b"),
        .stats = .{ .security_rejections = 1 },
    });
    try land.recordPair(env_a, "a", "c", .{ .security_rejected = true });
    for ([_][]const u8{ env_c, env_b }) |env| {
        try land.recordPair(env, "other-a", "other-b", .{ .delta_bps = 400 });
        try land.recordAllele(env, "other-a", .{ .delta_bps = 400 });
    }
    for (0..20) |cap| {
        const base = try reference(&land, t.allocator, env_a, cap);
        defer t.allocator.free(base);
        const candidate = try land.recommendForEnv(t.allocator, env_a, cap);
        defer t.allocator.free(candidate);
        try equal(base, candidate);
    }
    try t.expectEqual(ls.FitnessStatus.unknown, land.pairStatus(env_a, "a", "b"));
    try t.expectEqual(ls.FitnessStatus.toxic, land.pairStatus(env_a, "a", "c"));
}

test "topK returns OOM safely and performs only required output allocation" {
    var land = Landscape.init(t.allocator, t.io);
    defer land.deinit();
    try fill(&land, 64, 128);
    var base_count = t.FailingAllocator.init(t.allocator, .{});
    var head_count = t.FailingAllocator.init(t.allocator, .{});
    const base = try reference(&land, base_count.allocator(), env_a, 16);
    defer base_count.allocator().free(base);
    const candidate = try land.recommendForEnv(head_count.allocator(), env_a, 16);
    try equal(base, candidate);
    head_count.allocator().free(candidate);
    try t.expectEqual(@as(usize, 1), head_count.allocations);
    try t.expectEqual(@as(usize, 16 * @sizeOf(Recommendation)), head_count.allocated_bytes);
    try t.expectEqual(head_count.allocated_bytes, head_count.freed_bytes);
    try t.expect(base_count.allocated_bytes > head_count.allocated_bytes);
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, land.recommendForEnv(failing.allocator(), env_a, 16));
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    const replay = try land.recommendForEnv(t.allocator, env_a, 16);
    defer t.allocator.free(replay);
    try equal(base, replay);
    try t.expect(base_count.allocations > head_count.allocations);
}

test "full landscape preserves the ordered prefix of a tie across the recommendation limit" {
    var land = Landscape.init(t.allocator, t.io);
    defer land.deinit();
    try fill(&land, ls.max_allele_records, ls.max_pair_records);
    const top = try land.recommendForEnv(t.allocator, env_a, std.math.maxInt(usize));
    defer t.allocator.free(top);
    try t.expectEqual(@as(usize, 16), top.len);
    // The best score repeats every 31 alleles. Recorded pairs only involve the first three.
    for (top, 0..) |rec, i| {
        try t.expectEqual(ls.RecommendationKind.untested_promising_pair, rec.kind);
        try t.expectEqual(@as(i32, 260), rec.score_bps);
        try t.expectEqualStrings(if (i < 15) "a_0030" else "a_0061", rec.allele_a);
        var id: [16]u8 = undefined;
        const expected = if (i < 15) 61 + 31 * i else 92;
        try t.expectEqualStrings(try std.fmt.bufPrint(&id, "a_{d:0>4}", .{expected}), rec.allele_b.?);
    }
}
