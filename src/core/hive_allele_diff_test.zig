//! Unit and security tests for canonical unified-diff parsing, validation, and materialization.
const std = @import("std");
const diff_mod = @import("hive_allele_diff.zig");
const t = std.testing;
const a = t.allocator;

const base_kernel =
    \\// baseline kernel
    \\kernel void tf_lane_reg(device float* x) {
    \\    float acc = x[0];
    \\    acc = acc + 1.0f;
    \\    x[0] = acc;
    \\}
    \\
;

const valid_diff =
    \\diff --git a/kernels/lane.metal b/kernels/lane.metal
    \\index 1111111..2222222 100644
    \\--- a/kernels/lane.metal
    \\+++ b/kernels/lane.metal
    \\@@ -3,3 +3,4 @@ kernel void tf_lane_reg(device float* x) {
    \\     float acc = x[0];
    \\-    acc = acc + 1.0f;
    \\+    acc = acc + 2.0f;
    \\+    acc = acc * 1.0f;
    \\     x[0] = acc;
    \\
;

fn shaHex(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

test "allele diff: deterministic apply, sha256 check, and static kernel screen pass" {
    const out = try diff_mod.applyUnifiedDiff(a, base_kernel, valid_diff);
    defer a.free(out);
    const want =
        \\// baseline kernel
        \\kernel void tf_lane_reg(device float* x) {
        \\    float acc = x[0];
        \\    acc = acc + 2.0f;
        \\    acc = acc * 1.0f;
        \\    x[0] = acc;
        \\}
        \\
    ;
    try t.expectEqualStrings(want, out);
    const digest = shaHex(out);
    const verified = try diff_mod.materializeAndVerify(a, base_kernel, .{
        .ancestor_id = "base_commit_01",
        .entry = "tf_lane_reg",
        .code_sha256 = &digest,
        .git_diff = valid_diff,
    });
    defer a.free(verified);
    try t.expectEqualStrings(want, verified);
    var wrong = digest;
    wrong[0] = if (wrong[0] == 'a') 'b' else 'a';
    try t.expectError(error.CodeHashMismatch, diff_mod.materializeAndVerify(a, base_kernel, .{
        .ancestor_id = "base_commit_01",
        .entry = "tf_lane_reg",
        .code_sha256 = &wrong,
        .git_diff = valid_diff,
    }));
}

test "allele diff: rejects path traversal, drive letters, backslashes, symlinks, and binary patches" {
    const bad_paths = [_][]const u8{
        "../escape.metal",
        "dir/../escape.metal",
        "/abs/path.metal",
        "dir\\win.metal",
        "C:drive.metal",
        "dir//double.metal",
        "./dot.metal",
    };
    for (bad_paths) |p| {
        try t.expect(!diff_mod.validRelPath(p));
        const d = try std.fmt.allocPrint(a, "--- a/{s}\n+++ b/{s}\n@@ -1,1 +1,1 @@\n-// baseline kernel\n+// ok\n", .{ p, p });
        defer a.free(d);
        try t.expectError(error.InvalidPath, diff_mod.applyUnifiedDiff(a, base_kernel, d));
    }
    const mismatch =
        \\--- a/kernels/one.metal
        \\+++ b/kernels/two.metal
        \\@@ -1,1 +1,1 @@
        \\-// baseline kernel
        \\+// ok
        \\
    ;
    try t.expectError(error.PathMismatch, diff_mod.applyUnifiedDiff(a, base_kernel, mismatch));

    const symlink_diff =
        \\diff --git a/kernels/a.metal b/kernels/a.metal
        \\new file mode 120000
        \\--- a/kernels/a.metal
        \\+++ b/kernels/a.metal
        \\@@ -1,1 +1,1 @@
        \\-// baseline kernel
        \\+// ok
        \\
    ;
    try t.expectError(error.SymlinkForbidden, diff_mod.applyUnifiedDiff(a, base_kernel, symlink_diff));

    const binary_diff =
        \\diff --git a/kernels/a.metal b/kernels/a.metal
        \\GIT binary patch
        \\literal 4
        \\
    ;
    try t.expectError(error.BinaryPatchForbidden, diff_mod.applyUnifiedDiff(a, base_kernel, binary_diff));

    const multi_file =
        \\--- a/kernels/a.metal
        \\+++ b/kernels/a.metal
        \\@@ -1,1 +1,1 @@
        \\-// baseline kernel
        \\+// ok
        \\--- a/kernels/b.metal
        \\+++ b/kernels/b.metal
        \\@@ -1,1 +1,1 @@
        \\-// baseline kernel
        \\+// ok
        \\
    ;
    try t.expectError(error.InvalidHeader, diff_mod.applyUnifiedDiff(a, base_kernel, multi_file));
}

test "allele diff: rejects overlapping hunks, overflow, wrong counts, context mismatch, and forbidden code" {
    const overlap =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -1,2 +1,2 @@
        \\-// baseline kernel
        \\+// one
        \\ kernel void tf_lane_reg(device float* x) {
        \\@@ -2,1 +2,1 @@
        \\-kernel void tf_lane_reg(device float* x) {
        \\+kernel void tf_lane_reg(device float* y) {
        \\
    ;
    try t.expectError(error.UnsortedOrOverlappingHunks, diff_mod.applyUnifiedDiff(a, base_kernel, overlap));

    const overflow =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -999999999999999999999,1 +1,1 @@
        \\-// baseline kernel
        \\+// x
        \\
    ;
    try t.expectError(error.InvalidHunkHeader, diff_mod.applyUnifiedDiff(a, base_kernel, overflow));

    const wrong_ctx =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -1,1 +1,1 @@
        \\-// NOT THE BASELINE
        \\+// x
        \\
    ;
    try t.expectError(error.ContextMismatch, diff_mod.applyUnifiedDiff(a, base_kernel, wrong_ctx));

    const bad_count =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -1,2 +1,2 @@
        \\-// baseline kernel
        \\+// x
        \\
    ;
    try t.expectError(error.HunkLineCountMismatch, diff_mod.applyUnifiedDiff(a, base_kernel, bad_count));

    const evil_diff =
        \\--- a/k.metal
        \\+++ b/k.metal
        \\@@ -1,1 +1,2 @@
        \\ // baseline kernel
        \\+#include "/etc/passwd"
        \\
    ;
    const evil_out = try diff_mod.applyUnifiedDiff(a, base_kernel, evil_diff);
    defer a.free(evil_out);
    const evil_sha = shaHex(evil_out);
    try t.expectError(error.ForbiddenDirective, diff_mod.materializeAndVerify(a, base_kernel, .{
        .ancestor_id = "base_01",
        .entry = "tf_lane_reg",
        .code_sha256 = &evil_sha,
        .git_diff = evil_diff,
    }));
}

test "allele diff: enforces size caps, hunk caps, ASCII, and control-byte rejection" {
    try t.expectError(error.EmptyDiff, diff_mod.applyUnifiedDiff(a, base_kernel, ""));
    const huge = try a.alloc(u8, diff_mod.max_diff_bytes + 1);
    defer a.free(huge);
    @memset(huge, ' ');
    try t.expectError(error.DiffTooLarge, diff_mod.applyUnifiedDiff(a, base_kernel, huge));
    try t.expectError(error.NulByte, diff_mod.applyUnifiedDiff(a, base_kernel, "--- a/k\x00\n"));
    try t.expectError(error.NonAscii, diff_mod.applyUnifiedDiff(a, base_kernel, "--- a/caf\xc3\xa9\n"));
    try t.expectError(error.ControlByte, diff_mod.applyUnifiedDiff(a, base_kernel, "--- a/k.metal\r\n+++ b/k.metal\r\n"));
}
