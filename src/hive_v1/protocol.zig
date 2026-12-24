//! Canonical Hive v1 protocol (`tensorfold.myelin.hive.v1`): zero-logs schema and Ed25519 verification.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Ed25519 = std.crypto.sign.Ed25519;

pub const schema_version = "tensorfold.myelin.hive.v1";
pub const default_origin = "https://tensorfold.dev";
pub const live_manifest_pubkey_hex = "e6392310476288f450e2072ae7ba9b725a62ca54e93831211264db2b204fa11e";
pub const quorum_min_confirmations: u32 = 2;
pub const min_promotion_gain_pct: f64 = 1.5;
pub const min_timing_us: f64 = 0.01;
pub const max_timing_us: f64 = 1e8;
pub const max_submit_bytes: usize = 8192;
pub const max_manifest_bytes: usize = 512 * 1024;
pub const max_summary_bytes: usize = 256 * 1024;
pub const max_policy_bytes: usize = 32 * 1024;

pub const ValidationError = error{
    OutOfMemory,
    PayloadTooLarge,
    InvalidJson,
    UnexpectedField,
    UnsupportedSchema,
    InvalidChipSku,
    InvalidQuantization,
    InvalidCodegenRev,
    UnsupportedOpKind,
    InvalidShapeKey,
    NotBitExact,
    InvalidWitnessDigest,
    InvalidTimings,
    InsufficientGain,
    InvalidScheduleDna,
    InvalidManifest,
    UnsignedManifest,
    PublicKeyMismatch,
    SignatureInvalid,
    ScheduleIdMismatch,
    RollbackRevision,
};

pub const ValidatedSubmission = struct {
    id: [64]u8,
    chip_sku: []const u8,
    quantization: []const u8,
    codegen_rev: []const u8,
    op_kind: []const u8,
    shape_key: []const u8,
    witness_digest: []const u8,
    baseline_us: f64,
    candidate_us: f64,
    gain_pct: f64,
};

pub const VerifiedManifest = struct {
    chip_sku: []const u8,
    revision: u64,
    winner_count: usize,
    candidate_count: usize,
    signed: bool,
    public_key_hex: ?[]const u8,
};

const op_kind_allowlist = [_][]const u8{
    "day0_gemm",        "day0_gemv",        "day0_gate_up",      "day0_qmm",
    "day0_qmv",         "day0_qmv_gate_up", "day0_gemm_gate_up", "day0_silu_mul",
    "day0_add_norm",    "day0_rms_norm",    "day0_rope",         "day0_attn",
    "day0_gqa_prefill", "day0_moe_decode",  "day0_moe_bf16",     "day0_deltanet",
    "day0_mla",         "day0_ssm",         "day0_lm_head",
};

const quant_exact = [_][]const u8{
    "bf16",  "f16",  "fp16",  "fp32", "fp8", "fp8_e4m3", "fp8_e5m2", "mxfp4",
    "nvfp4", "exl3", "exlr8", "fitq", "tfq", "int8",     "int4",
};

const epilogue_allowlist = [_][]const u8{
    "none", "silu", "gelu_tanh", "gelu_exact", "relu2", "add_norm", "argmax",
};

const IntBound = struct { key: []const u8, lo: i64, hi: i64 };
const dna_int_bounds = [_]IntBound{
    .{ .key = "template_id", .lo = 0, .hi = 4096 },
    .{ .key = "tile_m", .lo = 1, .hi = 512 },
    .{ .key = "tile_n", .lo = 1, .hi = 512 },
    .{ .key = "tile_k", .lo = 1, .hi = 512 },
    .{ .key = "simdgroups", .lo = 1, .hi = 64 },
    .{ .key = "warps", .lo = 1, .hi = 64 },
    .{ .key = "threads_x", .lo = 1, .hi = 1024 },
    .{ .key = "threads_y", .lo = 1, .hi = 1024 },
    .{ .key = "unroll", .lo = 1, .hi = 64 },
    .{ .key = "split_k", .lo = 1, .hi = 64 },
    .{ .key = "vec_width", .lo = 1, .hi = 16 },
    .{ .key = "pipeline_stages", .lo = 1, .hi = 8 },
    .{ .key = "swizzle", .lo = 0, .hi = 16 },
};

const dna_bool_keys = [_][]const u8{
    "use_nax", "use_mma", "use_shared_b", "fused_residual", "graph_replay",
};

const submit_allowed_keys = [_][]const u8{
    "schema",       "chip_sku",    "quantization", "codegen_rev", "op_kind",        "shape_key",
    "schedule_dna", "baseline_us", "candidate_us", "exact_0ulp",  "witness_digest",
};

fn inList(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn isLowerAlnum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
}

pub fn isValidChipSku(s: []const u8) bool {
    if (s.len < 3 or s.len > 64 or !isLowerAlnum(s[0])) return false;
    for (s[1..]) |c| if (!(isLowerAlnum(c) or c == '_' or c == '-')) return false;
    return true;
}

pub fn isValidCodegenRev(s: []const u8) bool {
    if (s.len < 2 or s.len > 32 or !isLowerAlnum(s[0])) return false;
    for (s[1..]) |c| if (!(isLowerAlnum(c) or c == '.' or c == '_' or c == '-')) return false;
    return true;
}

pub fn isValidShapeKey(s: []const u8) bool {
    if (s.len < 3 or s.len > 96) return false;
    for (s) |c| {
        if (isLowerAlnum(c) or c == '_' or c == '=' or c == ',' or c == ':' or c == '.' or c == '-') continue;
        return false;
    }
    return true;
}

pub fn isValidSha256Hex(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

pub fn isValidSigHex(s: []const u8) bool {
    if (s.len != 128) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

pub fn isValidOpKind(s: []const u8) bool {
    return inList(&op_kind_allowlist, s);
}

pub fn isValidQuantization(s: []const u8) bool {
    if (inList(&quant_exact, s)) return true;
    if (std.mem.startsWith(u8, s, "mlx_q")) {
        if (s.len < 9 or s[6] != '_' or s[7] != 'g') return false;
        const b = s[5];
        if (b != '2' and b != '3' and b != '4' and b != '6' and b != '8') return false;
        const grp = s[8..];
        return std.mem.eql(u8, grp, "32") or std.mem.eql(u8, grp, "64") or std.mem.eql(u8, grp, "128");
    }
    if (std.mem.startsWith(u8, s, "exl3_") and std.mem.endsWith(u8, s, "bpw")) {
        const mid = s[5 .. s.len - 3];
        if (mid.len == 1) return mid[0] >= '1' and mid[0] <= '8';
        if (mid.len < 3 or mid.len > 4 or mid[0] < '1' or mid[0] > '8' or mid[1] != '_') return false;
        for (mid[2..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    if (std.mem.startsWith(u8, s, "fitq_")) {
        const tail = s[5..];
        if (tail.len < 1 or tail.len > 12) return false;
        for (tail) |c| if (!(isLowerAlnum(c) or c == '_')) return false;
        return true;
    }
    if (std.mem.startsWith(u8, s, "tfq")) {
        const rest = s[3..];
        var d: usize = 0;
        while (d < rest.len and d < 2 and std.ascii.isDigit(rest[d])) : (d += 1) {}
        if (d == 0) return false;
        const tail = rest[d..];
        if (tail.len > 12) return false;
        for (tail) |c| if (!(isLowerAlnum(c) or c == '_')) return false;
        return true;
    }
    return false;
}

pub fn round2(v: f64) f64 {
    return @round(v * 100.0) / 100.0;
}

pub fn normalizeChipSku(buf: *[64]u8, raw: []const u8) ?[]const u8 {
    var n: usize = 0;
    var dash = false;
    for (raw) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            dash = n > 0;
            continue;
        }
        if (n + @as(usize, @intFromBool(dash)) >= buf.len) break;
        if (dash) {
            buf[n] = '-';
            n += 1;
            dash = false;
        }
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    const slug = buf[0..n];
    if (!isValidChipSku(slug) or std.mem.startsWith(u8, slug, "unknown")) return null;
    return slug;
}

fn parseIntValue(v: Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn parseFloatValue(v: Value) ?f64 {
    const out: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(out)) out else null;
}

pub fn validateScheduleDna(v: Value) ValidationError!void {
    const obj = switch (v) {
        .object => |o| o,
        else => return error.InvalidScheduleDna,
    };
    if (obj.count() == 0 or obj.count() > 20) return error.InvalidScheduleDna;
    var has_template = false;
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const val = kv.value_ptr.*;
        var matched_int = false;
        for (dna_int_bounds) |b| {
            if (std.mem.eql(u8, key, b.key)) {
                const n = parseIntValue(val) orelse return error.InvalidScheduleDna;
                if (n < b.lo or n > b.hi) return error.InvalidScheduleDna;
                if (std.mem.eql(u8, key, "template_id")) has_template = true;
                matched_int = true;
                break;
            }
        }
        if (matched_int) continue;
        if (inList(&dna_bool_keys, key)) {
            if (val != .bool) return error.InvalidScheduleDna;
            continue;
        }
        if (std.mem.eql(u8, key, "epilogue")) {
            const ep = switch (val) {
                .string => |s| s,
                else => return error.InvalidScheduleDna,
            };
            if (!inList(&epilogue_allowlist, ep)) return error.InvalidScheduleDna;
            continue;
        }
        return error.InvalidScheduleDna;
    }
    if (!has_template) return error.InvalidScheduleDna;
}

fn writeCanonicalValue(a: Allocator, w: *std.Io.Writer, v: Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try std.json.Stringify.value(f, .{}, w),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try std.json.Stringify.encodeJsonString(s, .{}, w),
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, idx| {
                if (idx > 0) try w.writeByte(',');
                try writeCanonicalValue(a, w, item);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            const keys = try a.alloc([]const u8, obj.count());
            defer a.free(keys);
            var idx: usize = 0;
            var it = obj.iterator();
            while (it.next()) |kv| : (idx += 1) keys[idx] = kv.key_ptr.*;
            std.mem.sort([]const u8, keys, {}, struct {
                fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
                    return std.mem.order(u8, lhs, rhs) == .lt;
                }
            }.less);
            try w.writeByte('{');
            for (keys, 0..) |k, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(k, .{}, w);
                try w.writeByte(':');
                try writeCanonicalValue(a, w, obj.get(k).?);
            }
            try w.writeByte('}');
        },
    }
}

/// Emits compact canonical JSON with recursively sorted keys matching protocol.js canonicalJson.
pub fn canonicalJsonAlloc(a: Allocator, v: Value) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    writeCanonicalValue(a, &out.writer, v) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Computes the deterministic schedule SHA-256 ID matching protocol.js validateSubmission.
pub fn computeScheduleId(
    a: Allocator,
    chip_sku: []const u8,
    codegen_rev: []const u8,
    op_kind: []const u8,
    quantization: []const u8,
    dna_val: Value,
    shape_key: []const u8,
) Allocator.Error![64]u8 {
    const dna_json = try canonicalJsonAlloc(a, dna_val);
    defer a.free(dna_json);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    const write = struct {
        fn field(wr: *std.Io.Writer, name: []const u8, val: []const u8, comma: bool) !void {
            if (comma) try wr.writeByte(',');
            try std.json.Stringify.encodeJsonString(name, .{}, wr);
            try wr.writeByte(':');
            try std.json.Stringify.encodeJsonString(val, .{}, wr);
        }
    }.field;
    w.writeByte('{') catch return error.OutOfMemory;
    write(w, "chip_sku", chip_sku, false) catch return error.OutOfMemory;
    write(w, "codegen_rev", codegen_rev, true) catch return error.OutOfMemory;
    write(w, "op_kind", op_kind, true) catch return error.OutOfMemory;
    write(w, "quantization", quantization, true) catch return error.OutOfMemory;
    w.writeAll(",\"schedule_dna\":") catch return error.OutOfMemory;
    w.writeAll(dna_json) catch return error.OutOfMemory;
    write(w, "shape_key", shape_key, true) catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    return sha256Hex(out.written());
}

fn strField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Validates a raw submission JSON payload against the strict 11-key zero-logs 0-ULP Hive v1 contract.
pub fn validateSubmissionJson(a: Allocator, raw: []const u8) ValidationError!ValidatedSubmission {
    if (raw.len == 0 or raw.len > max_submit_bytes) return error.PayloadTooLarge;
    var parsed = std.json.parseFromSlice(Value, a, raw, .{ .parse_numbers = false, .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidJson,
    };
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (!inList(&submit_allowed_keys, kv.key_ptr.*)) return error.UnexpectedField;
    }
    if (obj.get("schema")) |sv| {
        const s = switch (sv) {
            .string => |str| str,
            else => return error.UnsupportedSchema,
        };
        if (!std.mem.eql(u8, s, schema_version)) return error.UnsupportedSchema;
    } else return error.UnsupportedSchema;
    const chip_sku = strField(obj, "chip_sku") orelse return error.InvalidChipSku;
    if (!isValidChipSku(chip_sku)) return error.InvalidChipSku;
    const quant = strField(obj, "quantization") orelse return error.InvalidQuantization;
    if (!isValidQuantization(quant)) return error.InvalidQuantization;
    const codegen_rev = strField(obj, "codegen_rev") orelse return error.InvalidCodegenRev;
    if (!isValidCodegenRev(codegen_rev)) return error.InvalidCodegenRev;
    const op_kind = strField(obj, "op_kind") orelse return error.UnsupportedOpKind;
    if (!isValidOpKind(op_kind)) return error.UnsupportedOpKind;
    const shape_key = strField(obj, "shape_key") orelse return error.InvalidShapeKey;
    if (!isValidShapeKey(shape_key)) return error.InvalidShapeKey;
    const exact_v = obj.get("exact_0ulp") orelse return error.NotBitExact;
    if (exact_v != .bool or !exact_v.bool) return error.NotBitExact;
    const witness = strField(obj, "witness_digest") orelse return error.InvalidWitnessDigest;
    if (!isValidSha256Hex(witness)) return error.InvalidWitnessDigest;
    const base = parseFloatValue(obj.get("baseline_us") orelse return error.InvalidTimings) orelse return error.InvalidTimings;
    const cand = parseFloatValue(obj.get("candidate_us") orelse return error.InvalidTimings) orelse return error.InvalidTimings;
    if (base < min_timing_us or cand < min_timing_us or base > max_timing_us or cand >= base) return error.InvalidTimings;
    const rbase = round2(base);
    const rcand = round2(cand);
    if (rbase < min_timing_us or rcand < min_timing_us or rcand >= rbase) return error.InvalidTimings;
    const gain = round2(((rbase - rcand) / rbase) * 100.0);
    if (!std.math.isFinite(gain) or gain < min_promotion_gain_pct) return error.InsufficientGain;
    const dna = obj.get("schedule_dna") orelse return error.InvalidScheduleDna;
    try validateScheduleDna(dna);
    const id = try computeScheduleId(a, chip_sku, codegen_rev, op_kind, quant, dna, shape_key);
    return .{
        .id = id,
        .chip_sku = try a.dupe(u8, chip_sku),
        .quantization = try a.dupe(u8, quant),
        .codegen_rev = try a.dupe(u8, codegen_rev),
        .op_kind = try a.dupe(u8, op_kind),
        .shape_key = try a.dupe(u8, shape_key),
        .witness_digest = try a.dupe(u8, witness),
        .baseline_us = rbase,
        .candidate_us = rcand,
        .gain_pct = gain,
    };
}

fn decodeHex(comptime N: usize, hex: []const u8) ?[N]u8 {
    if (hex.len != N * 2) return null;
    var out: [N]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

fn verifyManifestEntry(a: Allocator, chip_sku: []const u8, item: Value) ValidationError!void {
    const obj = switch (item) {
        .object => |o| o,
        else => return error.InvalidManifest,
    };
    const id = strField(obj, "id") orelse return error.InvalidManifest;
    if (!isValidSha256Hex(id)) return error.InvalidManifest;
    const quant = strField(obj, "quantization") orelse return error.InvalidQuantization;
    if (!isValidQuantization(quant)) return error.InvalidQuantization;
    const rev = strField(obj, "codegen_rev") orelse return error.InvalidCodegenRev;
    if (!isValidCodegenRev(rev)) return error.InvalidCodegenRev;
    const op = strField(obj, "op_kind") orelse return error.UnsupportedOpKind;
    if (!isValidOpKind(op)) return error.UnsupportedOpKind;
    const shape = strField(obj, "shape_key") orelse return error.InvalidShapeKey;
    if (!isValidShapeKey(shape)) return error.InvalidShapeKey;
    const witness = strField(obj, "witness_digest") orelse return error.InvalidWitnessDigest;
    if (!isValidSha256Hex(witness)) return error.InvalidWitnessDigest;
    const base = parseFloatValue(obj.get("baseline_us") orelse return error.InvalidTimings) orelse return error.InvalidTimings;
    const cand = parseFloatValue(obj.get("candidate_us") orelse return error.InvalidTimings) orelse return error.InvalidTimings;
    if (base < min_timing_us or cand < min_timing_us or cand >= base) return error.InvalidTimings;
    const gain = parseFloatValue(obj.get("gain_pct") orelse return error.InsufficientGain) orelse return error.InsufficientGain;
    if (gain < min_promotion_gain_pct) return error.InsufficientGain;
    const dna = obj.get("schedule_dna") orelse return error.InvalidScheduleDna;
    try validateScheduleDna(dna);
    const expected_id = try computeScheduleId(a, chip_sku, rev, op, quant, dna, shape);
    if (!std.mem.eql(u8, id, &expected_id)) return error.ScheduleIdMismatch;
}

/// Verifies a signed chip manifest envelope, Ed25519 signature over canonicalJson(payload), and every entry.
pub fn verifyManifestEnvelope(
    a: Allocator,
    raw: []const u8,
    expected_chip_sku: []const u8,
    expected_pubkey_hex: ?[]const u8,
    min_revision: u64,
) ValidationError!VerifiedManifest {
    if (raw.len == 0 or raw.len > max_manifest_bytes) return error.PayloadTooLarge;
    var parsed = std.json.parseFromSlice(Value, a, raw, .{ .parse_numbers = false, .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer parsed.deinit();
    const env = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidManifest,
    };
    const env_keys = [_][]const u8{ "payload", "signed", "signature_ed25519", "public_key_ed25519" };
    var env_it = env.iterator();
    while (env_it.next()) |kv| if (!inList(&env_keys, kv.key_ptr.*)) return error.UnexpectedField;
    const payload = env.get("payload") orelse return error.InvalidManifest;
    const pobj = switch (payload) {
        .object => |o| o,
        else => return error.InvalidManifest,
    };
    const payload_keys = [_][]const u8{ "schema", "privacy", "chip_sku", "revision", "winners", "candidates" };
    var p_it = pobj.iterator();
    while (p_it.next()) |kv| if (!inList(&payload_keys, kv.key_ptr.*)) return error.UnexpectedField;
    const schema = strField(pobj, "schema") orelse return error.UnsupportedSchema;
    if (!std.mem.eql(u8, schema, schema_version)) return error.UnsupportedSchema;
    const chip = strField(pobj, "chip_sku") orelse return error.InvalidChipSku;
    if (!isValidChipSku(chip) or !std.mem.eql(u8, chip, expected_chip_sku)) return error.InvalidChipSku;
    const rev_i = parseIntValue(pobj.get("revision") orelse return error.InvalidManifest) orelse return error.InvalidManifest;
    if (rev_i < 0) return error.InvalidManifest;
    const rev_u: u64 = @intCast(rev_i);
    if (rev_u < min_revision) return error.RollbackRevision;
    const winners = switch (pobj.get("winners") orelse return error.InvalidManifest) {
        .array => |arr| arr.items,
        else => return error.InvalidManifest,
    };
    const candidates = switch (pobj.get("candidates") orelse return error.InvalidManifest) {
        .array => |arr| arr.items,
        else => return error.InvalidManifest,
    };
    const signed = switch (env.get("signed") orelse return error.InvalidManifest) {
        .bool => |b| b,
        else => return error.InvalidManifest,
    };
    var pub_hex_out: ?[]const u8 = null;
    if (expected_pubkey_hex != null and !signed) return error.UnsignedManifest;
    if (signed) {
        const sig_hex = strField(env, "signature_ed25519") orelse return error.SignatureInvalid;
        const pub_hex = strField(env, "public_key_ed25519") orelse return error.SignatureInvalid;
        if (!isValidSigHex(sig_hex) or !isValidSha256Hex(pub_hex)) return error.SignatureInvalid;
        const sig_bytes = decodeHex(64, sig_hex) orelse return error.SignatureInvalid;
        const pub_bytes = decodeHex(32, pub_hex) orelse return error.SignatureInvalid;
        if (std.mem.allEqual(u8, &pub_bytes, 0)) return error.SignatureInvalid;
        if (expected_pubkey_hex) |pinned| {
            const pinned_bytes = decodeHex(32, pinned) orelse return error.PublicKeyMismatch;
            if (std.mem.allEqual(u8, &pinned_bytes, 0)) return error.PublicKeyMismatch;
            if (!std.crypto.timing_safe.eql([32]u8, pub_bytes, pinned_bytes)) return error.PublicKeyMismatch;
        }
        const pk = Ed25519.PublicKey.fromBytes(pub_bytes) catch return error.SignatureInvalid;
        const sig = Ed25519.Signature.fromBytes(sig_bytes);
        const canonical = try canonicalJsonAlloc(a, payload);
        defer a.free(canonical);
        sig.verifyStrict(canonical, pk) catch return error.SignatureInvalid;
        pub_hex_out = try a.dupe(u8, pub_hex);
    }
    for (winners) |w_item| try verifyManifestEntry(a, chip, w_item);
    for (candidates) |c_item| try verifyManifestEntry(a, chip, c_item);
    return .{
        .chip_sku = try a.dupe(u8, chip),
        .revision = rev_u,
        .winner_count = winners.len,
        .candidate_count = candidates.len,
        .signed = signed,
        .public_key_hex = pub_hex_out,
    };
}
