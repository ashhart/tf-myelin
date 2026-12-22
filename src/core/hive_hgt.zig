//! Horizontal Gene Transfer (HGT) recombination, lineage validation, and mandatory PQ + security gates.
const std = @import("std");
const crypto = @import("hive_crypto.zig");
const diff_mod = @import("hive_allele_diff.zig");
const screen = @import("hive_pckg_screen.zig");
const landscape_mod = @import("hive_landscape.zig");
const Allocator = std.mem.Allocator;

pub const min_parents: usize = 2;
pub const max_parents: usize = 4;
pub const max_lineage_depth: usize = 32;

pub const SubmissionKind = enum { mutation, horizontal_transfer };
pub const AlleleStatus = enum { pending, approved, promoted, quarantined, rejected };

pub const HgtError = Allocator.Error || diff_mod.DiffError || error{
    UnsupportedSigAlg,
    InvalidPublicKey,
    InvalidBase64Url,
    InvalidSignature,
    Unpinned,
    BitExactRequired,
    InvalidAlleleId,
    InvalidEnvKey,
    UnexpectedParents,
    InvalidParentCount,
    SelfReference,
    DuplicateParent,
    UnknownParent,
    UnapprovedParent,
    QuarantinedParent,
    AncestorMismatch,
    LineageCycle,
    UnknownAncestor,
    ConflictingParentHunks,
    ToxicCombinationForEnv,
    PoorCombinationForEnv,
    ExactnessVerificationFailed,
};

/// Mandatory post-composition 0-ULP exactness verifier callback; cannot be null or skipped.
pub const ExactnessVerifier = struct {
    ctx: ?*anyopaque = null,
    verify_fn: *const fn (?*anyopaque, []const u8, []const u8) anyerror!bool,

    pub fn verifyComposed(self: ExactnessVerifier, composed_source: []const u8, entry: []const u8) HgtError!void {
        const ok = self.verify_fn(self.ctx, composed_source, entry) catch return error.ExactnessVerificationFailed;
        if (!ok) return error.ExactnessVerificationFailed;
    }
};

pub const StoredAllele = struct {
    id: []const u8,
    ancestor_id: []const u8,
    git_diff: []const u8,
    status: AlleleStatus,
    parent_alleles: []const []const u8 = &.{},
};

pub const AncestorSource = struct {
    id: []const u8,
    source: []const u8,
};

pub const Registry = struct {
    ancestors: []const AncestorSource = &.{},
    alleles: []const StoredAllele = &.{},

    pub fn findAncestor(self: Registry, id: []const u8) ?[]const u8 {
        for (self.ancestors) |anc| if (std.mem.eql(u8, anc.id, id)) return anc.source;
        return null;
    }

    pub fn findAllele(self: Registry, id: []const u8) ?StoredAllele {
        for (self.alleles) |al| if (std.mem.eql(u8, al.id, id)) return al;
        return null;
    }
};

pub const Submission = struct {
    allele_id: []const u8,
    kind: SubmissionKind,
    ancestor_id: []const u8,
    parent_alleles: []const []const u8 = &.{},
    git_diff: []const u8 = "",
    entry: []const u8,
    code_sha256: []const u8,
    bit_exact: bool,
    env_key: []const u8,
    sig_alg: []const u8 = crypto.sig_alg,
    publisher_pubkey: []const u8,
    signature: []const u8,
};

pub const ComposedResult = struct {
    source: []u8,
    code_sha256: [64]u8,
    publisher_key_id: [32]u8,

    pub fn deinit(self: *ComposedResult, a: Allocator) void {
        a.free(self.source);
        self.* = undefined;
    }
};

/// Canonical signing message covering every security-relevant submission field under ML-DSA-65.
pub fn submissionSigningMessage(a: Allocator, sub: Submission) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll("myelin.allele.v1\n") catch return error.OutOfMemory;
    std.json.Stringify.value(.{
        .allele_id = sub.allele_id,
        .ancestor_id = sub.ancestor_id,
        .bit_exact = sub.bit_exact,
        .code_sha256 = sub.code_sha256,
        .entry = sub.entry,
        .env_key = sub.env_key,
        .git_diff = sub.git_diff,
        .kind = @tagName(sub.kind),
        .parent_alleles = sub.parent_alleles,
        .publisher_pubkey = sub.publisher_pubkey,
        .sig_alg = sub.sig_alg,
    }, .{}, w) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn validateTransitiveLineage(
    reg: Registry,
    start_id: []const u8,
    target_id: []const u8,
    expected_ancestor: []const u8,
    depth: usize,
    stack: *std.ArrayList([]const u8),
    a: Allocator,
) HgtError!void {
    if (depth > max_lineage_depth) return error.LineageCycle;
    if (std.mem.eql(u8, start_id, target_id)) return error.LineageCycle;
    for (stack.items) |seen| if (std.mem.eql(u8, seen, start_id)) return error.LineageCycle;
    const node = reg.findAllele(start_id) orelse return error.UnknownParent;
    switch (node.status) {
        .approved, .promoted => {},
        .quarantined => return error.QuarantinedParent,
        .pending, .rejected => return error.UnapprovedParent,
    }
    if (!std.mem.eql(u8, node.ancestor_id, expected_ancestor)) return error.AncestorMismatch;
    try stack.append(a, start_id);
    defer _ = stack.pop();
    for (node.parent_alleles) |p| {
        try validateTransitiveLineage(reg, p, target_id, expected_ancestor, depth + 1, stack, a);
    }
}

fn hunkLess(_: void, x: diff_mod.OwnedHunk, y: diff_mod.OwnedHunk) bool {
    if (x.old_start0 != y.old_start0) return x.old_start0 < y.old_start0;
    return x.old_count < y.old_count;
}

fn composeParents(a: Allocator, ancestor_src: []const u8, parents: []const StoredAllele, glue_diff: []const u8) HgtError![]u8 {
    var parsed_list = try a.alloc(diff_mod.ParsedDiff, parents.len);
    var parsed_count: usize = 0;
    defer {
        for (parsed_list[0..parsed_count]) |*pd| pd.deinit(a);
        a.free(parsed_list);
    }

    var all_hunks: std.ArrayList(diff_mod.OwnedHunk) = .empty;
    defer all_hunks.deinit(a);

    for (parents) |parent| {
        const pd = try diff_mod.parseUnifiedDiff(a, parent.git_diff);
        parsed_list[parsed_count] = pd;
        parsed_count += 1;
        for (pd.hunks) |h| {
            try all_hunks.append(a, .{
                .old_start0 = h.oldStart0(),
                .old_count = h.old_count,
                .body_lines = pd.lines[h.body_start..][0..h.body_len],
            });
        }
    }

    std.mem.sort(diff_mod.OwnedHunk, all_hunks.items, {}, hunkLess);
    var has_overlap = false;
    var prev_end: usize = 0;
    for (all_hunks.items, 0..) |h, i| {
        if (i > 0 and h.old_start0 < prev_end) {
            has_overlap = true;
            break;
        }
        prev_end = std.math.add(usize, h.old_start0, h.old_count) catch return error.HunkOverflow;
    }

    if (has_overlap) {
        if (glue_diff.len == 0) return error.ConflictingParentHunks;
        // Explicit conflict-resolution glue diff replaces direct hunk merge against ancestor.
        return diff_mod.applyUnifiedDiff(a, ancestor_src, glue_diff);
    }

    const merged = try diff_mod.applySortedHunks(a, ancestor_src, all_hunks.items);
    if (glue_diff.len == 0) return merged;
    defer a.free(merged);
    return diff_mod.applyUnifiedDiff(a, merged, glue_diff);
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn validLowerHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

/// Full fail-closed gate for mutation and HGT submissions: ML-DSA-65, transitive lineage, per-env epistasis, diff compose, SHA-256, static screen, and mandatory composed 0-ULP exactness verification.
pub fn verifyAndCompose(
    a: Allocator,
    sub: Submission,
    reg: Registry,
    pins: []const [32]u8,
    landscape: ?*const landscape_mod.Landscape,
    exactness: ExactnessVerifier,
) HgtError!ComposedResult {
    // 1. Post-quantum ML-DSA-65 signature + publisher pin gate (mandatory for both mutation and HGT).
    if (!std.mem.eql(u8, sub.sig_alg, crypto.sig_alg)) return error.UnsupportedSigAlg;
    const pub_id = crypto.keyIdFromB64(sub.publisher_pubkey) catch return error.InvalidPublicKey;
    if (!crypto.pinned(pub_id, pins)) return error.Unpinned;
    const msg = try submissionSigningMessage(a, sub);
    defer a.free(msg);
    crypto.verify(sub.publisher_pubkey, msg, sub.signature) catch return error.InvalidSignature;

    // 2. Bit-exactness, identity, and environment key validation.
    if (!sub.bit_exact) return error.BitExactRequired;
    if (!landscape_mod.validAlleleId(sub.allele_id)) return error.InvalidAlleleId;
    if (!diff_mod.validAncestorId(sub.ancestor_id)) return error.InvalidAncestorId;
    if (!landscape_mod.validEnvKey(sub.env_key)) return error.InvalidEnvKey;
    if (!validLowerHex64(sub.code_sha256)) return error.InvalidCodeSha;

    const ancestor_src = reg.findAncestor(sub.ancestor_id) orelse return error.UnknownAncestor;

    // 3. Kind-specific lineage + per-environment epistasis admission + deterministic composition.
    const composed: []u8 = switch (sub.kind) {
        .mutation => blk: {
            if (sub.parent_alleles.len != 0) return error.UnexpectedParents;
            if (sub.git_diff.len == 0) return error.EmptyDiff;
            break :blk try diff_mod.applyUnifiedDiff(a, ancestor_src, sub.git_diff);
        },
        .horizontal_transfer => blk: {
            if (sub.parent_alleles.len < min_parents or sub.parent_alleles.len > max_parents)
                return error.InvalidParentCount;
            var parents: [max_parents]StoredAllele = undefined;
            var stack: std.ArrayList([]const u8) = .empty;
            defer stack.deinit(a);
            for (sub.parent_alleles, 0..) |pid, i| {
                if (std.mem.eql(u8, pid, sub.allele_id)) return error.SelfReference;
                for (sub.parent_alleles[0..i]) |prev| {
                    if (std.mem.eql(u8, prev, pid)) return error.DuplicateParent;
                }
                const stored = reg.findAllele(pid) orelse return error.UnknownParent;
                switch (stored.status) {
                    .approved, .promoted => {},
                    .quarantined => return error.QuarantinedParent,
                    .pending, .rejected => return error.UnapprovedParent,
                }
                if (!std.mem.eql(u8, stored.ancestor_id, sub.ancestor_id)) return error.AncestorMismatch;
                try validateTransitiveLineage(reg, pid, sub.allele_id, sub.ancestor_id, 0, &stack, a);
                parents[i] = stored;
            }
            if (landscape) |land| {
                try land.checkCombinationAllowed(sub.env_key, sub.parent_alleles);
            }
            break :blk try composeParents(a, ancestor_src, parents[0..sub.parent_alleles.len], sub.git_diff);
        },
    };
    errdefer a.free(composed);

    // 4. Mandatory digest, full Phase-2 splice-aware static security pre-screen, and mandatory composed 0-ULP exactness gate.
    const digest = sha256Hex(composed);
    if (!std.crypto.timing_safe.eql([64]u8, digest, sub.code_sha256[0..64].*)) return error.CodeHashMismatch;
    try screen.screenKernelSource(composed, sub.entry);
    try exactness.verifyComposed(composed, sub.entry);

    return .{ .source = composed, .code_sha256 = digest, .publisher_key_id = pub_id };
}
