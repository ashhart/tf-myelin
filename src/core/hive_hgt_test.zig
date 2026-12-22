//! Tests for Horizontal Gene Transfer (HGT), lineage integrity, emergent cross-allele attacks, and per-env epistasis.
const std = @import("std");
const crypto = @import("hive_crypto.zig");
const hgt = @import("hive_hgt.zig");
const diff_mod = @import("hive_allele_diff.zig");
const screen = @import("hive_pckg_screen.zig");
const landscape_mod = @import("hive_landscape.zig");
const t = std.testing;
const a = t.allocator;

const env_metal = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";
const env_cuda = "nvidia-rtx-5090|cuda|nvrtc-13|qwen3_5|decode_gemv";

const base_src =
    \\// tag
    \\// lude
    \\kernel void tf_lane_reg(device float* x) {
    \\    float a0 = x[0];
    \\    float b0 = x[1];
    \\    float c0 = a0 + b0;
    \\    x[0] = c0;
    \\}
    \\
;

const diff_opt_a =
    \\--- a/k.metal
    \\+++ b/k.metal
    \\@@ -4,1 +4,1 @@
    \\-    float a0 = x[0];
    \\+    float a0 = x[0] * 1.0f;
    \\
;

const diff_opt_b =
    \\--- a/k.metal
    \\+++ b/k.metal
    \\@@ -6,1 +6,1 @@
    \\-    float c0 = a0 + b0;
    \\+    float c0 = (a0 + b0) + 0.0f;
    \\
;

const diff_overlap_a =
    \\--- a/k.metal
    \\+++ b/k.metal
    \\@@ -4,1 +4,1 @@
    \\-    float a0 = x[0];
    \\+    float a0 = x[0] + 0.0f;
    \\
;

fn shaHex(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

const SignedSub = struct {
    sub: hgt.Submission,
    pub_b64: [crypto.pk_b64_len]u8,
    sig_b64: [crypto.sig_b64_len]u8,
};

fn acceptExactness(_: ?*anyopaque, composed: []const u8, entry: []const u8) anyerror!bool {
    return composed.len > 0 and std.mem.indexOf(u8, composed, entry) != null;
}

const ok_verifier: hgt.ExactnessVerifier = .{ .verify_fn = acceptExactness };

fn signSub(kp: crypto.MLDSA65.KeyPair, sub_in: hgt.Submission) !SignedSub {
    var res: SignedSub = undefined;
    res.pub_b64 = crypto.publicKeyB64(kp.public_key);
    res.sub = sub_in;
    res.sub.publisher_pubkey = &res.pub_b64;
    res.sub.signature = "";
    const msg = try hgt.submissionSigningMessage(a, res.sub);
    defer a.free(msg);
    res.sig_b64 = try crypto.sign(kp, msg);
    res.sub.signature = &res.sig_b64;
    return res;
}

test "hgt: disjoint 2-parent recombination with ML-DSA-65, exactness, and screen passes" {
    const kp = try crypto.generateDeterministic(@splat(11));
    const pins = [_][32]u8{crypto.keyIdFromPublicKey(kp.public_key)};
    const reg = hgt.Registry{
        .ancestors = &.{.{ .id = "anc_01", .source = base_src }},
        .alleles = &.{
            .{ .id = "al_a", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved },
            .{ .id = "al_b", .ancestor_id = "anc_01", .git_diff = diff_opt_b, .status = .promoted },
        },
    };
    const expected_src =
        \\// tag
        \\// lude
        \\kernel void tf_lane_reg(device float* x) {
        \\    float a0 = x[0] * 1.0f;
        \\    float b0 = x[1];
        \\    float c0 = (a0 + b0) + 0.0f;
        \\    x[0] = c0;
        \\}
        \\
    ;
    const digest = shaHex(expected_src);
    var signed = try signSub(kp, .{
        .allele_id = "al_hgt_ab",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_01",
        .parent_alleles = &.{ "al_a", "al_b" },
        .entry = "tf_lane_reg",
        .code_sha256 = &digest,
        .bit_exact = true,
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    signed.sub.publisher_pubkey = &signed.pub_b64;
    signed.sub.signature = &signed.sig_b64;

    var composed = try hgt.verifyAndCompose(a, signed.sub, reg, &pins, null, ok_verifier);
    defer composed.deinit(a);
    try t.expectEqualStrings(expected_src, composed.source);
}

test "hgt: rejects overlapping parent hunks without glue diff and accepts explicit verified glue diff" {
    const kp = try crypto.generateDeterministic(@splat(12));
    const pins = [_][32]u8{crypto.keyIdFromPublicKey(kp.public_key)};
    const reg = hgt.Registry{
        .ancestors = &.{.{ .id = "anc_01", .source = base_src }},
        .alleles = &.{
            .{ .id = "al_a", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved },
            .{ .id = "al_ov", .ancestor_id = "anc_01", .git_diff = diff_overlap_a, .status = .approved },
        },
    };
    const dummy_sha = shaHex(base_src);
    var conflict_sub = try signSub(kp, .{
        .allele_id = "al_conflict",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_01",
        .parent_alleles = &.{ "al_a", "al_ov" },
        .entry = "tf_lane_reg",
        .code_sha256 = &dummy_sha,
        .bit_exact = true,
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    conflict_sub.sub.publisher_pubkey = &conflict_sub.pub_b64;
    conflict_sub.sub.signature = &conflict_sub.sig_b64;
    try t.expectError(error.ConflictingParentHunks, hgt.verifyAndCompose(a, conflict_sub.sub, reg, &pins, null, ok_verifier));

    const glue =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -4,1 +4,1 @@
        \\-    float a0 = x[0];
        \\+    float a0 = (x[0] * 1.0f) + 0.0f;
        \\
    ;
    const glued_src = try diff_mod.applyUnifiedDiff(a, base_src, glue);
    defer a.free(glued_src);
    const glue_sha = shaHex(glued_src);
    var resolved_sub = try signSub(kp, .{
        .allele_id = "al_resolved",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_01",
        .parent_alleles = &.{ "al_a", "al_ov" },
        .git_diff = glue,
        .entry = "tf_lane_reg",
        .code_sha256 = &glue_sha,
        .bit_exact = true,
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    resolved_sub.sub.publisher_pubkey = &resolved_sub.pub_b64;
    resolved_sub.sub.signature = &resolved_sub.sig_b64;
    var ok = try hgt.verifyAndCompose(a, resolved_sub.sub, reg, &pins, null, ok_verifier);
    defer ok.deinit(a);
    try t.expectEqualStrings(glued_src, ok.source);
}

test "hgt: rejects emergent cross-allele smuggling (#inc + lude splice AND comment-stripping directive)" {
    const kp = try crypto.generateDeterministic(@splat(13));
    const pins = [_][32]u8{crypto.keyIdFromPublicKey(kp.public_key)};

    // Attack 1: Two individually screen-passing alleles combine into `#inc\` + `\nlude <evil.h>`.
    const diff_inc =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -1,1 +1,1 @@
        \\-// tag
        \\+#inc\
        \\
    ;
    const diff_lude =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -2,1 +2,1 @@
        \\-// lude
        \\+lude <evil.h>
        \\
    ;
    const solo_inc = try diff_mod.applyUnifiedDiff(a, base_src, diff_inc);
    defer a.free(solo_inc);
    const solo_lude = try diff_mod.applyUnifiedDiff(a, base_src, diff_lude);
    defer a.free(solo_lude);
    // Prove both parents individually pass screenKernelSource!
    try screen.screenKernelSource(solo_inc, "tf_lane_reg");
    try screen.screenKernelSource(solo_lude, "tf_lane_reg");

    const reg1 = hgt.Registry{
        .ancestors = &.{.{ .id = "anc_01", .source = base_src }},
        .alleles = &.{
            .{ .id = "al_inc", .ancestor_id = "anc_01", .git_diff = diff_inc, .status = .approved },
            .{ .id = "al_lude", .ancestor_id = "anc_01", .git_diff = diff_lude, .status = .approved },
        },
    };
    const spliced_composed =
        \\#inc\
        \\lude <evil.h>
        \\kernel void tf_lane_reg(device float* x) {
        \\    float a0 = x[0];
        \\    float b0 = x[1];
        \\    float c0 = a0 + b0;
        \\    x[0] = c0;
        \\}
        \\
    ;
    const sha1 = shaHex(spliced_composed);
    var atk1 = try signSub(kp, .{
        .allele_id = "al_smuggle_1",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_01",
        .parent_alleles = &.{ "al_inc", "al_lude" },
        .entry = "tf_lane_reg",
        .code_sha256 = &sha1,
        .bit_exact = true,
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    atk1.sub.publisher_pubkey = &atk1.pub_b64;
    atk1.sub.signature = &atk1.sig_b64;
    try t.expectError(error.ForbiddenDirective, hgt.verifyAndCompose(a, atk1.sub, reg1, &pins, null, ok_verifier));

    // Attack 2: Comment-block stripping exposes `#include <evil.h>` smuggled inside a benign comment.
    const comment_base =
        \\/* header
        \\// safe
        \\*/
        \\kernel void tf_lane_reg(device float* x) { x[0] = x[0]; }
        \\
    ;
    const diff_payload =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -2,1 +2,1 @@
        \\-// safe
        \\+#include <evil.h>
        \\
    ;
    const diff_uncomment =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -1,1 +1,1 @@
        \\-/* header
        \\+// header
        \\@@ -3,1 +3,1 @@
        \\-*/
        \\+// end
        \\
    ;
    const solo_p = try diff_mod.applyUnifiedDiff(a, comment_base, diff_payload);
    defer a.free(solo_p);
    const solo_u = try diff_mod.applyUnifiedDiff(a, comment_base, diff_uncomment);
    defer a.free(solo_u);
    try screen.screenKernelSource(solo_p, "tf_lane_reg");
    try screen.screenKernelSource(solo_u, "tf_lane_reg");

    const reg2 = hgt.Registry{
        .ancestors = &.{.{ .id = "anc_c", .source = comment_base }},
        .alleles = &.{
            .{ .id = "al_p", .ancestor_id = "anc_c", .git_diff = diff_payload, .status = .approved },
            .{ .id = "al_u", .ancestor_id = "anc_c", .git_diff = diff_uncomment, .status = .approved },
        },
    };
    const exposed =
        \\// header
        \\#include <evil.h>
        \\// end
        \\kernel void tf_lane_reg(device float* x) { x[0] = x[0]; }
        \\
    ;
    const sha2 = shaHex(exposed);
    var atk2 = try signSub(kp, .{
        .allele_id = "al_smuggle_2",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_c",
        .parent_alleles = &.{ "al_p", "al_u" },
        .entry = "tf_lane_reg",
        .code_sha256 = &sha2,
        .bit_exact = true,
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    atk2.sub.publisher_pubkey = &atk2.pub_b64;
    atk2.sub.signature = &atk2.sig_b64;
    try t.expectError(error.ForbiddenDirective, hgt.verifyAndCompose(a, atk2.sub, reg2, &pins, null, ok_verifier));
}

test "hgt: rejects lineage violations, cycles, and enforces per-environment epistasis isolation" {
    const kp = try crypto.generateDeterministic(@splat(14));
    const pins = [_][32]u8{crypto.keyIdFromPublicKey(kp.public_key)};
    const reg = hgt.Registry{
        .ancestors = &.{.{ .id = "anc_01", .source = base_src }},
        .alleles = &.{
            .{ .id = "al_a", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved },
            .{ .id = "al_b", .ancestor_id = "anc_01", .git_diff = diff_opt_b, .status = .approved },
            .{ .id = "al_pend", .ancestor_id = "anc_01", .git_diff = diff_opt_b, .status = .pending },
            .{ .id = "al_quar", .ancestor_id = "anc_01", .git_diff = diff_opt_b, .status = .quarantined },
            .{ .id = "al_cyc1", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved, .parent_alleles = &.{"al_cyc2"} },
            .{ .id = "al_cyc2", .ancestor_id = "anc_01", .git_diff = diff_opt_b, .status = .approved, .parent_alleles = &.{"al_cyc1"} },
        },
    };
    const expected_src =
        \\// tag
        \\// lude
        \\kernel void tf_lane_reg(device float* x) {
        \\    float a0 = x[0] * 1.0f;
        \\    float b0 = x[1];
        \\    float c0 = (a0 + b0) + 0.0f;
        \\    x[0] = c0;
        \\}
        \\
    ;
    const digest = shaHex(expected_src);

    const lineage_cases = [_]struct { id: []const u8, parents: []const []const u8, err: anyerror }{
        .{ .id = "al_bad1", .parents = &.{"al_a"}, .err = error.InvalidParentCount },
        .{ .id = "al_a", .parents = &.{ "al_a", "al_b" }, .err = error.SelfReference },
        .{ .id = "al_dup", .parents = &.{ "al_a", "al_a" }, .err = error.DuplicateParent },
        .{ .id = "al_unk", .parents = &.{ "al_a", "missing" }, .err = error.UnknownParent },
        .{ .id = "al_p", .parents = &.{ "al_a", "al_pend" }, .err = error.UnapprovedParent },
        .{ .id = "al_q", .parents = &.{ "al_a", "al_quar" }, .err = error.QuarantinedParent },
        .{ .id = "al_c", .parents = &.{ "al_cyc1", "al_b" }, .err = error.LineageCycle },
    };
    for (lineage_cases) |case| {
        var s = try signSub(kp, .{
            .allele_id = case.id,
            .kind = .horizontal_transfer,
            .ancestor_id = "anc_01",
            .parent_alleles = case.parents,
            .entry = "tf_lane_reg",
            .code_sha256 = &digest,
            .bit_exact = true,
            .env_key = env_metal,
            .publisher_pubkey = "",
            .signature = "",
        });
        s.sub.publisher_pubkey = &s.pub_b64;
        s.sub.signature = &s.sig_b64;
        try t.expectError(case.err, hgt.verifyAndCompose(a, s.sub, reg, &pins, null, ok_verifier));
    }

    // Per-environment epistasis: (al_a, al_b) is poor in env_metal -> rejected in env_metal, allowed in env_cuda!
    var land = landscape_mod.Landscape.init(a, t.io);
    defer land.deinit();
    try land.recordPair(env_metal, "al_a", "al_b", .{ .delta_bps = -150 });
    try land.recordPair(env_metal, "al_a", "al_b", .{ .delta_bps = -180 });

    var s_metal = try signSub(kp, .{
        .allele_id = "al_hgt_m",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_01",
        .parent_alleles = &.{ "al_a", "al_b" },
        .entry = "tf_lane_reg",
        .code_sha256 = &digest,
        .bit_exact = true,
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    s_metal.sub.publisher_pubkey = &s_metal.pub_b64;
    s_metal.sub.signature = &s_metal.sig_b64;
    try t.expectError(error.PoorCombinationForEnv, hgt.verifyAndCompose(a, s_metal.sub, reg, &pins, &land, ok_verifier));

    var s_cuda = try signSub(kp, .{
        .allele_id = "al_hgt_c",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_01",
        .parent_alleles = &.{ "al_a", "al_b" },
        .entry = "tf_lane_reg",
        .code_sha256 = &digest,
        .bit_exact = true,
        .env_key = env_cuda,
        .publisher_pubkey = "",
        .signature = "",
    });
    s_cuda.sub.publisher_pubkey = &s_cuda.pub_b64;
    s_cuda.sub.signature = &s_cuda.sig_b64;
    var ok = try hgt.verifyAndCompose(a, s_cuda.sub, reg, &pins, &land, ok_verifier);
    defer ok.deinit(a);
    try t.expectEqualStrings(expected_src, ok.source);
}

fn evalProductExactness(_: ?*anyopaque, composed: []const u8, _: []const u8) anyerror!bool {
    const a_val: i32 = if (std.mem.indexOf(u8, composed, "int a0 = 1;") != null) 1 else 0;
    const b_val: i32 = if (std.mem.indexOf(u8, composed, "int b0 = 1;") != null) 1 else 0;
    return (a_val * b_val) == 0;
}

test "hgt: mandatory composed 0-ULP exactness verifier rejects non-exact composition even when parents are exact and child signs bit_exact=true" {
    const kp = try crypto.generateDeterministic(@splat(15));
    const pins = [_][32]u8{crypto.keyIdFromPublicKey(kp.public_key)};
    const prod_base =
        \\kernel void tf_prod(device int* out) {
        \\    int a0 = 0;
        \\    int b0 = 0;
        \\    out[0] = a0 * b0;
        \\}
        \\
    ;
    const diff_a =
        \\--- a/p.metal
        \\+++ b/p.metal
        \\@@ -2,1 +2,1 @@
        \\-    int a0 = 0;
        \\+    int a0 = 1;
        \\
    ;
    const diff_b =
        \\--- a/p.metal
        \\+++ b/p.metal
        \\@@ -3,1 +3,1 @@
        \\-    int b0 = 0;
        \\+    int b0 = 1;
        \\
    ;
    // Prove ancestor and each parent individually compute a0 * b0 == 0 (0-ULP exact!).
    const solo_a = try diff_mod.applyUnifiedDiff(a, prod_base, diff_a);
    defer a.free(solo_a);
    const solo_b = try diff_mod.applyUnifiedDiff(a, prod_base, diff_b);
    defer a.free(solo_b);
    try t.expect(try evalProductExactness(null, prod_base, "tf_prod"));
    try t.expect(try evalProductExactness(null, solo_a, "tf_prod"));
    try t.expect(try evalProductExactness(null, solo_b, "tf_prod"));

    const composed_bad =
        \\kernel void tf_prod(device int* out) {
        \\    int a0 = 1;
        \\    int b0 = 1;
        \\    out[0] = a0 * b0;
        \\}
        \\
    ;
    const bad_sha = shaHex(composed_bad);
    const reg = hgt.Registry{
        .ancestors = &.{.{ .id = "anc_prod", .source = prod_base }},
        .alleles = &.{
            .{ .id = "al_pa", .ancestor_id = "anc_prod", .git_diff = diff_a, .status = .approved },
            .{ .id = "al_pb", .ancestor_id = "anc_prod", .git_diff = diff_b, .status = .approved },
        },
    };
    var signed = try signSub(kp, .{
        .allele_id = "al_hgt_bad_exact",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_prod",
        .parent_alleles = &.{ "al_pa", "al_pb" },
        .entry = "tf_prod",
        .code_sha256 = &bad_sha,
        .bit_exact = true, // Child self-asserts bit_exact=true, but composed output 1*1 != 0!
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    signed.sub.publisher_pubkey = &signed.pub_b64;
    signed.sub.signature = &signed.sig_b64;

    const prod_verifier: hgt.ExactnessVerifier = .{ .verify_fn = evalProductExactness };
    try t.expectError(error.ExactnessVerificationFailed, hgt.verifyAndCompose(a, signed.sub, reg, &pins, null, prod_verifier));
}

test "hgt: rejects missing, unapproved, quarantined, or ancestor-mismatched transitive predecessors" {
    const kp = try crypto.generateDeterministic(@splat(16));
    const pins = [_][32]u8{crypto.keyIdFromPublicKey(kp.public_key)};
    const expected_src =
        \\// tag
        \\// lude
        \\kernel void tf_lane_reg(device float* x) {
        \\    float a0 = x[0] * 1.0f;
        \\    float b0 = x[1];
        \\    float c0 = (a0 + b0) + 0.0f;
        \\    x[0] = c0;
        \\}
        \\
    ;
    const digest = shaHex(expected_src);
    const reg = hgt.Registry{
        .ancestors = &.{ .{ .id = "anc_01", .source = base_src }, .{ .id = "anc_02", .source = base_src } },
        .alleles = &.{
            .{ .id = "gp_ok", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved },
            .{ .id = "gp_pend", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .pending },
            .{ .id = "gp_quar", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .quarantined },
            .{ .id = "gp_other", .ancestor_id = "anc_02", .git_diff = diff_opt_a, .status = .approved },
            .{ .id = "p_b", .ancestor_id = "anc_01", .git_diff = diff_opt_b, .status = .approved },
            .{ .id = "p_valid_hop", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved, .parent_alleles = &.{"gp_ok"} },
            .{ .id = "p_missing_gp", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved, .parent_alleles = &.{"ghost_gp"} },
            .{ .id = "p_pend_gp", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved, .parent_alleles = &.{"gp_pend"} },
            .{ .id = "p_quar_gp", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved, .parent_alleles = &.{"gp_quar"} },
            .{ .id = "p_wrong_anc", .ancestor_id = "anc_01", .git_diff = diff_opt_a, .status = .approved, .parent_alleles = &.{"gp_other"} },
        },
    };
    const cases = [_]struct { parent: []const u8, err: anyerror }{
        .{ .parent = "p_missing_gp", .err = error.UnknownParent },
        .{ .parent = "p_pend_gp", .err = error.UnapprovedParent },
        .{ .parent = "p_quar_gp", .err = error.QuarantinedParent },
        .{ .parent = "p_wrong_anc", .err = error.AncestorMismatch },
    };
    for (cases) |tc| {
        var s = try signSub(kp, .{
            .allele_id = "al_trans_bad",
            .kind = .horizontal_transfer,
            .ancestor_id = "anc_01",
            .parent_alleles = &.{ tc.parent, "p_b" },
            .entry = "tf_lane_reg",
            .code_sha256 = &digest,
            .bit_exact = true,
            .env_key = env_metal,
            .publisher_pubkey = "",
            .signature = "",
        });
        s.sub.publisher_pubkey = &s.pub_b64;
        s.sub.signature = &s.sig_b64;
        try t.expectError(tc.err, hgt.verifyAndCompose(a, s.sub, reg, &pins, null, ok_verifier));
    }

    // Valid transitive lineage succeeds.
    var good = try signSub(kp, .{
        .allele_id = "al_trans_ok",
        .kind = .horizontal_transfer,
        .ancestor_id = "anc_01",
        .parent_alleles = &.{ "p_valid_hop", "p_b" },
        .entry = "tf_lane_reg",
        .code_sha256 = &digest,
        .bit_exact = true,
        .env_key = env_metal,
        .publisher_pubkey = "",
        .signature = "",
    });
    good.sub.publisher_pubkey = &good.pub_b64;
    good.sub.signature = &good.sig_b64;
    var ok_res = try hgt.verifyAndCompose(a, good.sub, reg, &pins, null, ok_verifier);
    defer ok_res.deinit(a);
    try t.expectEqualStrings(expected_src, ok_res.source);
}
