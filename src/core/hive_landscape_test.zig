//! Unit tests for per-environment epistasis, fitness landscape gating, recommendations, and atomic snapshots.
const std = @import("std");
const ls = @import("hive_landscape.zig");
const t = std.testing;
const a = t.allocator;

test "landscape: canonical EnvKey formatting, validation, and integer bps classification" {
    var buf: [ls.max_env_key_bytes]u8 = undefined;
    const env = try ls.formatEnvKey(&buf, .{
        .chip_norm = "Apple-M5-Max",
        .backend = "Metal4",
        .runtime = "zig-0.17",
        .model_family = "qwen3_5",
        .target_role = "decode_gemv",
    });
    try t.expectEqualStrings("apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv", env);
    try t.expect(ls.validEnvKey(env));
    try t.expect(!ls.validEnvKey("unknown-chip|metal4|zig-0.17|qwen3_5|decode_gemv"));
    try t.expect(!ls.validEnvKey("a|b|c|d"));
    try t.expectError(error.InvalidEnvKey, ls.formatEnvKey(&buf, .{
        .chip_norm = "bad|pipe",
        .backend = "cuda",
        .runtime = "zig",
        .model_family = "llama",
        .target_role = "gemv",
    }));

    var st: ls.Stats = .{};
    try t.expectEqual(ls.FitnessStatus.unknown, st.classify());
    st.record(.{ .delta_bps = -150 });
    try t.expectEqual(ls.FitnessStatus.neutral, st.classify()); // needs min_poor_samples == 2
    st.record(.{ .delta_bps = -150 });
    try t.expectEqual(ls.FitnessStatus.poor, st.classify());
    st.record(.{ .exactness_failed = true });
    try t.expectEqual(ls.FitnessStatus.toxic, st.classify());
}

test "landscape: per-environment epistasis rejects poor/toxic pairs in env_a while allowing them in env_b" {
    const env_a = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";
    const env_b = "nvidia-rtx-5090|cuda|nvrtc-13|qwen3_5|decode_gemv";
    var land = ls.Landscape.init(a, t.io);
    defer land.deinit();

    // Unordered canonicalization: (b, a) and (a, b) accumulate into the same pair record.
    try land.recordPair(env_a, "allele_b", "allele_a", .{ .delta_bps = -120 });
    try land.recordPair(env_a, "allele_a", "allele_b", .{ .delta_bps = -140 });
    try t.expectEqual(ls.FitnessStatus.poor, land.pairStatus(env_a, "allele_a", "allele_b"));
    try t.expectEqual(ls.FitnessStatus.unknown, land.pairStatus(env_b, "allele_a", "allele_b"));

    try t.expectError(error.PoorCombinationForEnv, land.checkCombinationAllowed(env_a, &.{ "allele_a", "allele_b" }));
    // Exact same pair is allowed in a different environment!
    try land.checkCombinationAllowed(env_b, &.{ "allele_a", "allele_b" });

    // Toxic pair in env_b (security rejection) rejects in env_b only.
    try land.recordPair(env_b, "allele_c", "allele_d", .{ .security_rejected = true });
    try t.expectEqual(ls.FitnessStatus.toxic, land.pairStatus(env_b, "allele_d", "allele_c"));
    try t.expectError(error.ToxicCombinationForEnv, land.checkCombinationAllowed(env_b, &.{ "allele_c", "allele_d" }));
    try land.checkCombinationAllowed(env_a, &.{ "allele_c", "allele_d" });
}

test "landscape: predictive recommendations rank untested promising pairs, cross-env transfers, and mutation bases" {
    const env_a = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";
    const env_b = "nvidia-rtx-5090|cuda|nvrtc-13|qwen3_5|decode_gemv";
    var land = ls.Landscape.init(a, t.io);
    defer land.deinit();

    // Three promising alleles in env_a.
    try land.recordAllele(env_a, "al_1", .{ .delta_bps = 350 });
    try land.recordAllele(env_a, "al_2", .{ .delta_bps = 250 });
    try land.recordAllele(env_a, "al_3", .{ .delta_bps = 150 });
    // Mark (al_1, al_2) as poor in env_a so it must be EXCLUDED from recommendations!
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -200 });
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -180 });
    // Add a promising cross-env allele & pair in env_b that is untested in env_a.
    try land.recordAllele(env_b, "al_remote", .{ .delta_bps = 420 });
    try land.recordPair(env_b, "al_remote", "al_other", .{ .delta_bps = 510 });

    const recs = try land.recommendForEnv(a, env_a, 16);
    defer a.free(recs);
    try t.expect(recs.len >= 5);
    // First recommendation: highest untested promising pair in env_a -> (al_1, al_3) with score 500 bps!
    try t.expectEqual(ls.RecommendationKind.untested_promising_pair, recs[0].kind);
    try t.expectEqualStrings("al_1", recs[0].allele_a);
    try t.expectEqualStrings("al_3", recs[0].allele_b.?);
    try t.expectEqual(@as(i32, 500), recs[0].score_bps);
    // Ensure poor pair (al_1, al_2) never appears in recommendations!
    for (recs) |r| {
        if (r.kind == .untested_promising_pair and std.mem.eql(u8, r.allele_a, "al_1") and std.mem.eql(u8, r.allele_b.?, "al_2")) {
            return error.PoorPairRecommended;
        }
    }
    var saw_transfer = false;
    var saw_base = false;
    for (recs) |r| {
        if (r.kind == .cross_env_transfer and std.mem.eql(u8, r.source_env.?, env_b)) saw_transfer = true;
        if (r.kind == .mutation_base and std.mem.eql(u8, r.allele_a, "al_1")) saw_base = true;
    }
    try t.expect(saw_transfer);
    try t.expect(saw_base);
}

test "landscape: atomic save/load snapshot round-trip and corrupt snapshot fail-closed" {
    const env_a = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";
    var land = ls.Landscape.init(a, t.io);
    defer land.deinit();
    try land.recordAllele(env_a, "al_1", .{ .delta_bps = 220 });
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -150 });
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -170 });

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try land.save(tmp.dir, "landscape.json");

    var loaded = ls.Landscape.init(a, t.io);
    defer loaded.deinit();
    try t.expect(try loaded.load(tmp.dir, "landscape.json"));
    try t.expectEqual(ls.FitnessStatus.promising, loaded.alleleStatus(env_a, "al_1"));
    try t.expectEqual(ls.FitnessStatus.poor, loaded.pairStatus(env_a, "al_1", "al_2"));
    try t.expect(!try loaded.loadJson("{corrupt"));
    try t.expectEqual(ls.FitnessStatus.poor, loaded.pairStatus(env_a, "al_1", "al_2"));
    try t.expect(loaded.isPairAvoidedForEnv(env_a, "al_1", "al_2"));
}

test "landscape: toJsonForEnv and formatHumanForEnv include avoided_pairs and recommendations with env filtering" {
    const env_a = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";
    const env_b = "nvidia-rtx-5090|cuda|nvrtc-13|qwen3_5|decode_gemv";
    var land = ls.Landscape.init(a, t.io);
    defer land.deinit();
    try land.recordAllele(env_a, "al_1", .{ .delta_bps = 300 });
    try land.recordAllele(env_a, "al_2", .{ .delta_bps = 240 });
    try land.recordAllele(env_a, "al_3", .{ .delta_bps = 180 });
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -150 });
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -190 });
    try land.recordAllele(env_b, "al_cuda", .{ .delta_bps = 410 });
    try t.expect(land.isPairAvoidedForEnv(env_a, "al_1", "al_2"));
    try t.expect(!land.isPairAvoidedForEnv(env_b, "al_1", "al_2"));

    const raw_a = try land.toJsonForEnv(a, env_a);
    defer a.free(raw_a);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw_a, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try t.expectEqualStrings(env_a, obj.get("env_filter").?.string);
    try t.expectEqual(@as(usize, 1), obj.get("avoided_pairs").?.array.items.len);
    try t.expect(obj.get("recommendations").?.array.items.len >= 3);
    try t.expect(std.mem.indexOf(u8, raw_a, "\"untested_promising_pair\"") != null);
    try t.expect(std.mem.indexOf(u8, raw_a, "\"cross_env_transfer\"") != null);
    try t.expect(std.mem.indexOf(u8, raw_a, "\"mutation_base\"") != null);
    try t.expectError(error.InvalidEnvKey, land.toJsonForEnv(a, "invalid"));

    const human = try land.formatHumanForEnv(a, env_a);
    defer a.free(human);
    try t.expect(std.mem.indexOf(u8, human, "avoided_pairs:") != null);
    try t.expect(std.mem.indexOf(u8, human, "recommendations:") != null);
    try t.expect(std.mem.indexOf(u8, human, "al_1 + al_2") != null);
}
