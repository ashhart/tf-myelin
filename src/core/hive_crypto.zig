//! Post-quantum FIPS 204 ML-DSA-65 canonical messages and envelope admission for Myelin Hive.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const MLDSA65 = std.crypto.sign.mldsa.MLDSA65;
pub const pq_context = "tensorfold.myelin.hive.v1";
pub const sig_alg = "ml-dsa-65";
pub const pk_bytes: usize = MLDSA65.PublicKey.encoded_length;
pub const sk_bytes: usize = MLDSA65.SecretKey.encoded_length;
pub const sig_bytes: usize = MLDSA65.Signature.encoded_length;
pub const pk_b64_len: usize = std.base64.url_safe_no_pad.Encoder.calcSize(pk_bytes);
pub const sk_b64_len: usize = std.base64.url_safe_no_pad.Encoder.calcSize(sk_bytes);
pub const sig_b64_len: usize = std.base64.url_safe_no_pad.Encoder.calcSize(sig_bytes);
pub const key_id_hex_len: usize = 64;
pub const max_genome_bytes = 256 * 1024;
pub const max_vote_bytes = 32 * 1024;
pub const max_depth = 32;
const max_message_bytes = 1024 * 1024;

comptime {
    std.debug.assert(pk_bytes == 1952);
    std.debug.assert(sk_bytes == 4032);
    std.debug.assert(sig_bytes == 3309);
    std.debug.assert(pk_b64_len == 2603);
    std.debug.assert(sig_b64_len == 4412);
}

pub fn hexBytes(comptime n: usize, text: []const u8) ![n]u8 {
    if (text.len != n * 2) return error.InvalidHex;
    for (text) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return error.InvalidHex;
    var bytes: [n]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch return error.InvalidHex;
    return bytes;
}

pub fn encodeBase64Url(comptime n: usize, bytes: *const [n]u8) [std.base64.url_safe_no_pad.Encoder.calcSize(n)]u8 {
    var out: [std.base64.url_safe_no_pad.Encoder.calcSize(n)]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&out, bytes);
    return out;
}

/// Strict canonical unpadded base64url decoder: rejects whitespace, `=`, wrong length, and non-canonical trailing bits.
pub fn decodeBase64Url(comptime n: usize, text: []const u8) error{InvalidBase64Url}![n]u8 {
    const expected_len = comptime std.base64.url_safe_no_pad.Encoder.calcSize(n);
    if (text.len != expected_len) return error.InvalidBase64Url;
    for (text) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return error.InvalidBase64Url;
    }
    var out: [n]u8 = undefined;
    std.base64.url_safe_no_pad.Decoder.decode(&out, text) catch return error.InvalidBase64Url;
    const canonical_text = encodeBase64Url(n, &out);
    if (!std.mem.eql(u8, &canonical_text, text)) return error.InvalidBase64Url;
    return out;
}

pub fn generateKeyPair(io: std.Io) MLDSA65.KeyPair {
    return MLDSA65.KeyPair.generate(io);
}

pub fn generateDeterministic(seed: [32]u8) !MLDSA65.KeyPair {
    return MLDSA65.KeyPair.generateDeterministic(seed);
}

pub fn keyPair(text: []const u8) !MLDSA65.KeyPair {
    if (text.len == 64) return MLDSA65.KeyPair.generateDeterministic(try hexBytes(32, text));
    if (text.len == sk_b64_len) {
        const raw = try decodeBase64Url(sk_bytes, text);
        const sk = MLDSA65.SecretKey.fromBytes(raw) catch return error.InvalidKey;
        return MLDSA65.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
    }
    return error.InvalidKey;
}

pub fn publicKeyB64(pk: MLDSA65.PublicKey) [pk_b64_len]u8 {
    const raw = pk.toBytes();
    return encodeBase64Url(pk_bytes, &raw);
}

pub fn secretKeyB64(sk: MLDSA65.SecretKey) [sk_b64_len]u8 {
    const raw = sk.toBytes();
    return encodeBase64Url(sk_bytes, &raw);
}

pub fn publicKey(text: []const u8) !MLDSA65.PublicKey {
    const raw = try decodeBase64Url(pk_bytes, text);
    return MLDSA65.PublicKey.fromBytes(raw) catch return error.InvalidPublicKey;
}

pub fn validPublicKeyB64(text: []const u8) bool {
    _ = publicKey(text) catch return false;
    return true;
}

pub fn validSignatureB64(text: []const u8) bool {
    const raw = decodeBase64Url(sig_bytes, text) catch return false;
    _ = MLDSA65.Signature.fromBytes(raw) catch return false;
    return true;
}

/// Compact SHA-256 fingerprint of raw ML-DSA-65 public key bytes for pinning, reputation, and logs.
pub fn keyIdBytes(pk_raw: *const [pk_bytes]u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pk_raw, &digest, .{});
    return digest;
}

pub fn keyIdHex(pk_raw: *const [pk_bytes]u8) [64]u8 {
    return std.fmt.bytesToHex(keyIdBytes(pk_raw), .lower);
}

pub fn keyIdFromPublicKey(pk: MLDSA65.PublicKey) [32]u8 {
    const raw = pk.toBytes();
    return keyIdBytes(&raw);
}

pub fn keyIdHexFromPublicKey(pk: MLDSA65.PublicKey) [64]u8 {
    const raw = pk.toBytes();
    return keyIdHex(&raw);
}

pub fn keyIdFromB64(text: []const u8) ![32]u8 {
    const raw = try decodeBase64Url(pk_bytes, text);
    _ = MLDSA65.PublicKey.fromBytes(raw) catch return error.InvalidPublicKey;
    return keyIdBytes(&raw);
}

/// Accepts either a 64-char lowercase hex SHA-256 key_id or a canonical base64url ML-DSA-65 public key.
pub fn parsePin(text: []const u8) ![32]u8 {
    if (text.len == key_id_hex_len) return hexBytes(32, text);
    if (text.len == pk_b64_len) return keyIdFromB64(text);
    return error.InvalidPin;
}

pub fn pinned(key_id: [32]u8, pins: []const [32]u8) bool {
    var found: u8 = 0;
    for (pins) |candidate| found |= @intFromBool(std.crypto.timing_safe.eql([32]u8, key_id, candidate));
    return found != 0;
}

pub fn sign(pair: MLDSA65.KeyPair, message: []const u8) ![sig_b64_len]u8 {
    var signer = try pair.secret_key.signerWithContext(null, pq_context);
    signer.update(message);
    const sig = signer.finalize();
    const raw = sig.toBytes();
    return encodeBase64Url(sig_bytes, &raw);
}

pub fn signHedged(pair: MLDSA65.KeyPair, io: std.Io, message: []const u8) ![sig_b64_len]u8 {
    var noise: [MLDSA65.noise_length]u8 = undefined;
    io.random(&noise);
    var signer = try pair.secret_key.signerWithContext(noise, pq_context);
    signer.update(message);
    const sig = signer.finalize();
    const raw = sig.toBytes();
    return encodeBase64Url(sig_bytes, &raw);
}

pub fn verify(pubkey_b64: []const u8, message: []const u8, signature_b64: []const u8) !void {
    const pk = publicKey(pubkey_b64) catch return error.InvalidSignature;
    const raw_sig = decodeBase64Url(sig_bytes, signature_b64) catch return error.InvalidSignature;
    const sig = MLDSA65.Signature.fromBytes(raw_sig) catch return error.InvalidSignature;
    sig.verifyWithContext(message, pk, pq_context) catch return error.InvalidSignature;
}

pub fn parse(a: Allocator, bytes: []const u8, limit: usize) !std.json.Parsed(Value) {
    return parseDepth(a, bytes, limit, max_depth);
}

pub fn parseDepth(a: Allocator, bytes: []const u8, limit: usize, depth_limit: usize) !std.json.Parsed(Value) {
    if (bytes.len > limit) return error.TooLarge;
    var scanner = std.json.Scanner.initCompleteInput(a, bytes);
    defer scanner.deinit();
    var depth: usize = 0;
    while (true) {
        switch (try scanner.next()) {
            .object_begin, .array_begin => {
                depth += 1;
                if (depth > depth_limit) return error.TooDeep;
            },
            .object_end, .array_end => {
                if (depth == 0) return error.InvalidJson;
                depth -= 1;
            },
            .end_of_document => break,
            else => {},
        }
    }
    return std.json.parseFromSlice(Value, a, bytes, .{ .allocate = .alloc_always, .parse_numbers = false });
}

pub fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

pub fn string(value: Value) ![]const u8 {
    return if (value == .string) value.string else error.ExpectedString;
}

pub fn number(value: Value) !f64 {
    const n: f64 = switch (value) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidNumber,
        else => return error.InvalidNumber,
    };
    if (!std.math.isFinite(n) or (n == 0 and std.math.signbit(n))) return error.InvalidNumber;
    return n;
}

pub fn gainPct(value: Value) !f64 {
    const n = try number(value);
    if (n < 0 or n > 500) return error.InvalidGain;
    return n;
}

pub fn genomeId(text: []const u8) !void {
    if (text.len == 0 or text.len > 64) return error.InvalidGenomeId;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidGenomeId;
}

pub fn codeSha(text: []const u8) !void {
    if (text.len != 64) return error.InvalidCodeSha;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidCodeSha;
}

fn hex(out: *std.Io.Writer.Allocating, bytes: []const u8) !void {
    if (bytes.len > max_message_bytes / 2 or out.written().len + bytes.len * 2 > max_message_bytes)
        return error.TooLarge;
    const alphabet = "0123456789abcdef";
    for (bytes) |c| try out.writer.writeAll(&.{ alphabet[c >> 4], alphabet[c & 15] });
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn object(a: Allocator, out: *std.Io.Writer.Allocating, value: Value, depth: usize, pckg: bool) anyerror!void {
    const keys = try a.dupe([]const u8, value.object.keys());
    defer a.free(keys);
    std.mem.sort([]const u8, keys, {}, less);
    try out.writer.writeByte('{');
    var first = true;
    for (keys) |key| {
        if (pckg and (std.mem.eql(u8, key, "signature") or std.mem.eql(u8, key, "hive"))) continue;
        for (key) |c| if (c > 127) return error.NonAsciiKey;
        if (!first) try out.writer.writeByte(',');
        first = false;
        try out.writer.writeByte('s');
        try hex(out, key);
        try out.writer.writeByte(':');
        try canonical(a, out, value.object.get(key).?, depth + 1);
    }
    try out.writer.writeByte('}');
}

fn canonical(a: Allocator, out: *std.Io.Writer.Allocating, value: Value, depth: usize) anyerror!void {
    if (depth > max_depth) return error.TooDeep;
    if (out.written().len > max_message_bytes) return error.TooLarge;
    switch (value) {
        .null => try out.writer.writeByte('n'),
        .bool => |b| try out.writer.writeByte(if (b) 't' else 'f'),
        .integer, .float, .number_string => {
            const bits: u64 = @bitCast(try number(value));
            try out.writer.print("d{x:0>16}", .{bits});
        },
        .string => |s| {
            if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
            try out.writer.writeByte('s');
            try hex(out, s);
        },
        .array => |items| {
            try out.writer.writeByte('[');
            for (items.items, 0..) |item, i| {
                if (i != 0) try out.writer.writeByte(',');
                try canonical(a, out, item, depth + 1);
            }
            try out.writer.writeByte(']');
        },
        .object => try object(a, out, value, depth, false),
    }
}

pub fn signingMessage(a: Allocator, value: Value) ![]u8 {
    if (value != .object) return error.ExpectedObject;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeAll("myelin.pckg.v2\n");
    try object(a, &out, value, 0, true);
    return out.toOwnedSlice();
}

pub fn voteMessage(a: Allocator, value: Value) ![]u8 {
    if (value != .object) return error.ExpectedObject;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeAll("myelin.vote.v2\n{");
    for ([_][]const u8{ "chip_norm", "code_sha256", "gain_pct", "genome_id", "sig_alg" }, 0..) |key, i| {
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.writeByte('s');
        try hex(&out, key);
        try out.writer.writeByte(':');
        try canonical(a, &out, field(value, key), 1);
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

pub const Genome = struct { id: []const u8, sha: []const u8, publisher: [32]u8 };

fn namedChip(chip: []const u8) bool {
    var normalized: [12]u8 = undefined;
    var len: usize = 0;
    var separator = false;
    for (chip) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            separator = len != 0;
            continue;
        }
        if (separator) {
            if (len == normalized.len) return true;
            normalized[len] = '-';
            len += 1;
            separator = false;
        }
        if (len == normalized.len) return true;
        normalized[len] = std.ascii.toLower(c);
        len += 1;
    }
    return len != 0 and !std.mem.eql(u8, normalized[0..len], "unknown-chip");
}

fn requireSigAlg(value: Value) !void {
    const alg = string(field(value, "sig_alg")) catch return error.UnsupportedSigAlg;
    if (!std.mem.eql(u8, alg, sig_alg)) return error.UnsupportedSigAlg;
}

pub fn verifyPckg(a: Allocator, value: Value, pins: []const [32]u8) !Genome {
    if (!std.mem.eql(u8, try string(field(value, "schema")), "myelin.pckg.v2")) return error.InvalidSchema;
    try requireSigAlg(value);
    const id = try string(field(value, "genome_id"));
    try genomeId(id);
    const payload = field(value, "payload");
    const source = try string(field(payload, "source"));
    if (source.len == 0 or source.len > 128 * 1024) return error.InvalidSource;
    const sha = try string(field(payload, "code_sha256"));
    try codeSha(sha);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), sha)) return error.CodeMismatch;
    const proof = field(value, "proof");
    const exact = field(proof, "bit_exact");
    if (exact != .bool or !exact.bool) return error.NotExact;
    _ = try gainPct(field(proof, "gain_pct"));
    const hardware = field(value, "hardware");
    const chip = try string(field(hardware, "chip_norm"));
    if (!namedChip(chip)) return error.InvalidHardware;
    if (std.mem.trim(u8, try string(field(hardware, "backend")), " \t\r\n").len == 0)
        return error.InvalidHardware;
    const pub_b64 = try string(field(value, "publisher_pubkey"));
    const pub_id = try keyIdFromB64(pub_b64);
    if (!pinned(pub_id, pins)) return error.Unpinned;
    const message = try signingMessage(a, value);
    defer a.free(message);
    try verify(pub_b64, message, try string(field(value, "signature")));
    return .{ .id = id, .sha = sha, .publisher = pub_id };
}

pub fn verifyVote(a: Allocator, value: Value, pins: []const [32]u8, genome: Genome) ![32]u8 {
    try requireSigAlg(value);
    const id = try string(field(value, "genome_id"));
    const sha = try string(field(value, "code_sha256"));
    try genomeId(id);
    try codeSha(sha);
    if (!std.mem.eql(u8, genome.id, id)) return error.WrongGenome;
    if (!std.mem.eql(u8, genome.sha, sha)) return error.CodeMismatch;
    _ = try gainPct(field(value, "gain_pct"));
    const pub_b64 = try string(field(value, "voter_pubkey"));
    const pub_id = try keyIdFromB64(pub_b64);
    if (!pinned(pub_id, pins)) return error.Unpinned;
    const message = try voteMessage(a, value);
    defer a.free(message);
    try verify(pub_b64, message, try string(field(value, "signature")));
    return pub_id;
}
