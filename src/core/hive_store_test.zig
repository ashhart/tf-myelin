//! Adversarial admission, ML-DSA-65 FIPS 204 vectors, quorum and persistence tests.
const std = @import("std");
const builtin = @import("builtin");
const crypto = @import("hive_crypto.zig");
const store = @import("hive_store.zig");
const Store = store.Store;
const t = std.testing;
const a = t.allocator;
const Value = std.json.Value;
const seed_hex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
const gid = "abc123def456789012345678";
const sha = "6923dd1bc0460082c5d55a831908c24a282860b7f1cd6c2b79cf1bc8857c639c";

fn pair(byte: u8) !crypto.MLDSA65.KeyPair {
    return crypto.generateDeterministic(@splat(byte));
}

fn signDocument(doc: *std.json.Parsed(Value), kp: crypto.MLDSA65.KeyPair, vote: bool) ![]u8 {
    const arena = doc.arena.allocator();
    const pub_b64 = crypto.publicKeyB64(kp.public_key);
    try doc.value.object.put(arena, "sig_alg", .{ .string = crypto.sig_alg });
    try doc.value.object.put(arena, if (vote) "voter_pubkey" else "publisher_pubkey", .{ .string = try arena.dupe(u8, &pub_b64) });
    const message = try if (vote) crypto.voteMessage(a, doc.value) else crypto.signingMessage(a, doc.value);
    defer a.free(message);
    const signature = try crypto.sign(kp, message);
    try doc.value.object.put(arena, "signature", .{ .string = try arena.dupe(u8, &signature) });
    return std.json.Stringify.valueAlloc(a, doc.value, .{});
}

fn makeFixture(kp: crypto.MLDSA65.KeyPair) ![]u8 {
    const raw =
        \\{"schema":"myelin.pckg.v2","genome_id":"abc123def456789012345678","payload":{"source":"kernel","code_sha256":"6923dd1bc0460082c5d55a831908c24a282860b7f1cd6c2b79cf1bc8857c639c"},"proof":{"bit_exact":true,"gain_pct":12.5},"hardware":{"chip_norm":"apple-m5-max","backend":"metal"}}
    ;
    var doc = try crypto.parse(a, raw, crypto.max_genome_bytes);
    defer doc.deinit();
    return signDocument(&doc, kp, false);
}

fn changed(bytes: []const u8, parent: ?[]const u8, key: []const u8, value: Value, kp: ?crypto.MLDSA65.KeyPair, vote: bool) ![]u8 {
    var doc = try crypto.parse(a, bytes, crypto.max_genome_bytes);
    defer doc.deinit();
    const target = if (parent) |p| doc.value.object.getPtr(p).? else &doc.value;
    try target.object.put(doc.arena.allocator(), key, value);
    return if (kp) |signer| signDocument(&doc, signer, vote) else std.json.Stringify.valueAlloc(a, doc.value, .{});
}

fn voteBytes(kp: crypto.MLDSA65.KeyPair, gain: f64) ![]u8 {
    const raw = try std.fmt.allocPrint(a, "{{\"genome_id\":\"{s}\",\"code_sha256\":\"{s}\",\"chip_norm\":\"apple-m5-max\",\"gain_pct\":{d}}}", .{ gid, sha, gain });
    defer a.free(raw);
    var doc = try crypto.parse(a, raw, crypto.max_vote_bytes);
    defer doc.deinit();
    return signDocument(&doc, kp, true);
}

fn trust(s: *Store, kps: []const crypto.MLDSA65.KeyPair) !void {
    const hexes = try a.alloc([64]u8, kps.len);
    defer a.free(hexes);
    const slices = try a.alloc([]const u8, kps.len);
    defer a.free(slices);
    for (kps, 0..) |kp, i| {
        hexes[i] = crypto.keyIdHexFromPublicKey(kp.public_key);
        slices[i] = &hexes[i];
    }
    try s.setPinned(slices);
}

fn repeated(comptime byte: u8, comptime n: usize) *const [n]u8 {
    return &@as([n]u8, @splat(byte));
}

test "hive: ML-DSA-65 PCKG sign, verify, FIPS 204 context separation, and tamper rejection" {
    const kp = try crypto.keyPair(seed_hex);
    const fixture = try makeFixture(kp);
    defer a.free(fixture);
    var doc = try crypto.parse(a, fixture, crypto.max_genome_bytes);
    defer doc.deinit();
    const message = try crypto.signingMessage(a, doc.value);
    defer a.free(message);
    const sig = try crypto.sign(kp, message);
    const pub_b64 = crypto.publicKeyB64(kp.public_key);
    try t.expectEqualStrings(try crypto.string(crypto.field(doc.value, "signature")), &sig);
    try crypto.verify(&pub_b64, message, &sig);
    // Direct signature without FIPS 204 domain context must fail verify.
    const raw_wrong_ctx = (try kp.signWithContext(message, null, "wrong.context")).toBytes();
    const wrong_ctx_b64 = crypto.encodeBase64Url(crypto.sig_bytes, &raw_wrong_ctx);
    try t.expectError(error.InvalidSignature, crypto.verify(&pub_b64, message, &wrong_ctx_b64));
    // Random production keygen + hedged signing verify cleanly.
    const rnd_kp = crypto.generateKeyPair(t.io);
    const rnd_pub = crypto.publicKeyB64(rnd_kp.public_key);
    const rnd_sig = try crypto.signHedged(rnd_kp, t.io, "hedged-message");
    try crypto.verify(&rnd_pub, "hedged-message", &rnd_sig);
    try t.expectError(error.InvalidSignature, crypto.verify(&rnd_pub, "hedged-tampered", &rnd_sig));
    _ = try crypto.verifyPckg(a, doc.value, &.{crypto.keyIdFromPublicKey(kp.public_key)});
}

test "hive: ML-DSA-65 strict canonical base64url, key_id pin matching, and secret key round-trip" {
    const kp = try crypto.keyPair(seed_hex);
    const sk_b64 = crypto.secretKeyB64(kp.secret_key);
    const loaded = try crypto.keyPair(&sk_b64);
    try t.expectEqualSlices(u8, &kp.public_key.toBytes(), &loaded.public_key.toBytes());
    const pub_b64 = crypto.publicKeyB64(kp.public_key);
    const kid_hex = crypto.keyIdHexFromPublicKey(kp.public_key);
    // parsePin accepts both compact 64-hex key_id and full 2603-char canonical base64url public key.
    try t.expectEqual(crypto.keyIdFromPublicKey(kp.public_key), try crypto.parsePin(&kid_hex));
    try t.expectEqual(crypto.keyIdFromPublicKey(kp.public_key), try crypto.parsePin(&pub_b64));
    try t.expectError(error.InvalidPin, crypto.parsePin("bad"));
    // Non-canonical trailing bits in last base64url char (1952 % 3 == 2 -> low 2 bits must be 0).
    var bad_tail = pub_b64;
    bad_tail[bad_tail.len - 1] = if (bad_tail[bad_tail.len - 1] == 'A') 'B' else 'B';
    if (std.mem.eql(u8, &bad_tail, &pub_b64)) bad_tail[bad_tail.len - 1] = 'D';
    try t.expectError(error.InvalidBase64Url, crypto.decodeBase64Url(crypto.pk_bytes, &bad_tail));
    // Padding, whitespace, wrong length rejected.
    const with_pad = pub_b64 ++ "=";
    try t.expectError(error.InvalidBase64Url, crypto.decodeBase64Url(crypto.pk_bytes, with_pad));
    var with_space = pub_b64;
    with_space[0] = ' ';
    try t.expectError(error.InvalidBase64Url, crypto.decodeBase64Url(crypto.pk_bytes, &with_space));
    try t.expectError(error.InvalidBase64Url, crypto.decodeBase64Url(crypto.pk_bytes, pub_b64[0 .. pub_b64.len - 1]));
    try t.expect(crypto.pinned(crypto.keyIdFromPublicKey(kp.public_key), &.{crypto.keyIdFromPublicKey(kp.public_key)}));
    try t.expect(!crypto.pinned(crypto.keyIdFromPublicKey(kp.public_key), &.{crypto.keyIdFromPublicKey((try pair(2)).public_key)}));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |n|
        try t.expectError(error.InvalidNumber, crypto.gainPct(.{ .float = n }));
    for ([_]f64{ -0.01, 500.01 }) |n| try t.expectError(error.InvalidGain, crypto.gainPct(.{ .float = n }));
    for ([_]f64{ 0, 500 }) |n| try t.expectEqual(n, try crypto.gainPct(.{ .float = n }));
    for ([_][]const u8{ "", "../x", "a b", repeated('a', 65) }) |id| try t.expectError(error.InvalidGenomeId, crypto.genomeId(id));
    for ([_][]const u8{ repeated('a', 63), repeated('A', 64), repeated('z', 64) }) |hash| try t.expectError(error.InvalidCodeSha, crypto.codeSha(hash));
}

test "hive: canonical types sorting UTF8 ASCII keys and positive zero" {
    const cases = [_]struct { json: []const u8, expected: []const u8 }{
        .{ .json = "{\"z\":[null,true,false,1,0.0,\"é\"],\"a\":{},\"hive\":99,\"signature\":\"x\"}", .expected = "myelin.pckg.v2\n{s61:{},s7a:[n,t,f,d3ff0000000000000,d0000000000000000,sc3a9]}" },
        .{ .json = "{\"n\":9007199254740993}", .expected = "myelin.pckg.v2\n{s6e:d4340000000000000}" },
        .{ .json = "{\"n\":5e-324}", .expected = "myelin.pckg.v2\n{s6e:d0000000000000001}" },
    };
    for (cases) |case| {
        var doc = try crypto.parse(a, case.json, 1024);
        defer doc.deinit();
        const message = try crypto.signingMessage(a, doc.value);
        defer a.free(message);
        try t.expectEqualStrings(case.expected, message);
    }
    var bad = try crypto.parse(a, "{\"é\":1}", 1024);
    defer bad.deinit();
    try t.expectError(error.NonAsciiKey, crypto.signingMessage(a, bad.value));
    var empty = try crypto.parse(a, "{}", 16);
    defer empty.deinit();
    const message = try crypto.voteMessage(a, empty.value);
    defer a.free(message);
    try t.expectEqualStrings("myelin.vote.v2\n{s636869705f6e6f726d:n,s636f64655f736861323536:n,s6761696e5f706374:n,s67656e6f6d655f6964:n,s7369675f616c67:n}", message);
}

test "hive: signed votes replace a unique voter and publisher never counts twice" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const pub_kp = try crypto.keyPair(seed_hex);
    const voter = try pair(2);
    const fixture = try makeFixture(pub_kp);
    defer a.free(fixture);
    try trust(&s, &.{ pub_kp, voter });
    try s.publish(fixture);
    try s.publish(fixture);
    try t.expectEqual(@as(usize, 1), try s.verifications(gid));
    for ([_]f64{ 5.5, 7.2 }) |gain| {
        const vote = try voteBytes(voter, gain);
        defer a.free(vote);
        try s.vote(vote);
        try t.expectEqual(@as(usize, 2), try s.verifications(gid));
    }
    const own = try voteBytes(pub_kp, 6);
    defer a.free(own);
    try s.vote(own);
    try t.expectEqual(@as(usize, 2), try s.verifications(gid));
    try t.expectEqual(@as(usize, 2), s.votes.items.len);
    try t.expectEqual(@as(f64, 7.2), try crypto.gainPct(crypto.field(s.votes.items[0].document.value, "gain_pct")));
}

test "hive: unsigned metadata cannot inflate consensus" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const pub_kp = try crypto.keyPair(seed_hex);
    const voter = try pair(2);
    const fixture = try makeFixture(pub_kp);
    defer a.free(fixture);
    const kid = crypto.keyIdHexFromPublicKey(pub_kp.public_key);
    try trust(&s, &.{ pub_kp, voter });
    const meta = try std.fmt.allocPrint(a, "{{\"voters\":[\"{s}\"],\"verifications\":999999}}", .{&kid});
    defer a.free(meta);
    var unsigned = try crypto.parse(a, meta, 1024);
    defer unsigned.deinit();
    const forged = try changed(fixture, null, "hive", unsigned.value, null, false);
    defer a.free(forged);
    try s.publish(forged);
    try t.expectEqual(@as(usize, 1), try s.verifications(gid));
    const safe = (try s.genome(a, gid)).?;
    defer a.free(safe);
    try t.expect(std.mem.indexOf(u8, safe, "verifications") == null);
    const injected = try std.fmt.allocPrint(a, "{{\"schema\":\"myelin.hive.store.v1\",\"genomes\":[{s}],\"votes\":[],\"voters\":[\"{s}\"],\"verifications\":999}}", .{ fixture, &kid });
    defer a.free(injected);
    try t.expect(try s.loadJson(injected));
    try t.expectEqual(@as(usize, 1), try s.verifications(gid));
}

test "hive: invalid vote envelopes and legacy sig_alg never enter the store" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const pub_kp = try crypto.keyPair(seed_hex);
    const voter = try pair(2);
    const fixture = try makeFixture(pub_kp);
    defer a.free(fixture);
    try trust(&s, &.{ pub_kp, voter });
    try s.publish(fixture);
    const good = try voteBytes(voter, 6);
    defer a.free(good);
    const pub_b64 = crypto.publicKeyB64(pub_kp.public_key);
    const cases = [_]struct { key: []const u8, value: Value, signer: ?crypto.MLDSA65.KeyPair, err: anyerror }{
        .{ .key = "sig_alg", .value = .{ .string = "legacy-curve" }, .signer = null, .err = error.UnsupportedSigAlg },
        .{ .key = "signature", .value = .{ .string = repeated('A', crypto.sig_b64_len) }, .signer = null, .err = error.InvalidSignature },
        .{ .key = "signature", .value = .null, .signer = null, .err = error.ExpectedString },
        .{ .key = "genome_id", .value = .{ .string = "other_01" }, .signer = voter, .err = error.UnknownGenome },
        .{ .key = "code_sha256", .value = .{ .string = repeated('b', 64) }, .signer = voter, .err = error.CodeMismatch },
        .{ .key = "code_sha256", .value = .{ .string = repeated('g', 64) }, .signer = voter, .err = error.InvalidCodeSha },
        .{ .key = "gain_pct", .value = .{ .float = 501 }, .signer = voter, .err = error.InvalidGain },
        .{ .key = "gain_pct", .value = .{ .float = -1 }, .signer = voter, .err = error.InvalidGain },
        .{ .key = "gain_pct", .value = .{ .string = "NaN" }, .signer = null, .err = error.InvalidNumber },
        .{ .key = "gain_pct", .value = .{ .number_string = "-0.0" }, .signer = null, .err = error.InvalidNumber },
        .{ .key = "gain_pct", .value = .{ .float = 7 }, .signer = null, .err = error.InvalidSignature },
        .{ .key = "voter_pubkey", .value = .{ .string = &pub_b64 }, .signer = null, .err = error.InvalidSignature },
    };
    for (cases) |case| {
        const bad = try changed(good, null, case.key, case.value, case.signer, true);
        defer a.free(bad);
        try t.expectError(case.err, s.vote(bad));
    }
    const outsider = try voteBytes(try pair(3), 6);
    defer a.free(outsider);
    try t.expectError(error.Unpinned, s.vote(outsider));
    try t.expectEqual(@as(usize, 1), try s.verifications(gid));
}

test "hive: signed PCKG admission validates sig_alg, source, proof, and publisher" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const kp = try crypto.keyPair(seed_hex);
    const fixture = try makeFixture(kp);
    defer a.free(fixture);
    try trust(&s, &.{kp});
    const cases = [_]struct { parent: ?[]const u8, key: []const u8, value: Value, err: anyerror }{
        .{ .parent = "payload", .key = "source", .value = .{ .string = "tampered" }, .err = error.CodeMismatch },
        .{ .parent = "payload", .key = "code_sha256", .value = .{ .string = repeated('A', 64) }, .err = error.InvalidCodeSha },
        .{ .parent = "proof", .key = "bit_exact", .value = .{ .bool = false }, .err = error.NotExact },
        .{ .parent = "proof", .key = "gain_pct", .value = .{ .float = 501 }, .err = error.InvalidGain },
        .{ .parent = "hardware", .key = "chip_norm", .value = .{ .string = "unknown-chip" }, .err = error.InvalidHardware },
        .{ .parent = "hardware", .key = "backend", .value = .{ .string = " " }, .err = error.InvalidHardware },
        .{ .parent = null, .key = "genome_id", .value = .{ .string = "../bad" }, .err = error.InvalidGenomeId },
        .{ .parent = null, .key = "schema", .value = .{ .string = "legacy" }, .err = error.InvalidSchema },
    };
    for (cases) |case| {
        const bad = try changed(fixture, case.parent, case.key, case.value, kp, false);
        defer a.free(bad);
        try t.expectError(case.err, s.publish(bad));
    }
    const bad_alg = try changed(fixture, null, "sig_alg", .{ .string = "rsa" }, null, false);
    defer a.free(bad_alg);
    try t.expectError(error.UnsupportedSigAlg, s.publish(bad_alg));
    const tampered = try changed(fixture, "proof", "gain_pct", .{ .float = 20 }, null, false);
    defer a.free(tampered);
    try t.expectError(error.InvalidSignature, s.publish(tampered));
    const outsider = try changed(fixture, null, "genome_id", .{ .string = gid }, try pair(3), false);
    defer a.free(outsider);
    try t.expectError(error.Unpinned, s.publish(outsider));
}

test "hive: current pins revoke voter publisher and genome access immediately" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const pub_kp = try crypto.keyPair(seed_hex);
    const voter = try pair(2);
    const fixture = try makeFixture(pub_kp);
    defer a.free(fixture);
    try trust(&s, &.{ pub_kp, voter });
    try s.publish(fixture);
    const vote = try voteBytes(voter, 6);
    defer a.free(vote);
    try s.vote(vote);
    try trust(&s, &.{pub_kp});
    try t.expectEqual(@as(usize, 1), try s.verifications(gid));
    try trust(&s, &.{voter});
    try t.expectEqual(@as(usize, 0), try s.verifications(gid));
    try t.expectEqual(@as(?[]u8, null), try s.genome(a, gid));
    try t.expectError(error.Unpinned, s.vote(vote));
    try trust(&s, &.{ pub_kp, voter });
    try t.expectEqual(@as(usize, 2), try s.verifications(gid));
}

test "hive: stored signatures and bindings are reverified at every quorum read" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const pub_kp = try crypto.keyPair(seed_hex);
    const voter = try pair(2);
    const fixture = try makeFixture(pub_kp);
    defer a.free(fixture);
    try trust(&s, &.{ pub_kp, voter });
    try s.publish(fixture);
    const vote = try voteBytes(voter, 6);
    defer a.free(vote);
    try s.vote(vote);
    var doc = &s.votes.items[0].document;
    try doc.value.object.put(doc.arena.allocator(), "gain_pct", .{ .float = 20 });
    try t.expectEqual(@as(usize, 1), try s.verifications(gid));
    try s.vote(vote);
    doc = &s.genomes.items[0].document;
    try doc.value.object.getPtr("proof").?.object.put(doc.arena.allocator(), "gain_pct", .{ .float = 20 });
    try t.expectEqual(@as(usize, 0), try s.verifications(gid));
    try t.expectEqual(@as(?[]u8, null), try s.genome(a, gid));
    try t.expectError(error.InvalidSignature, s.vote(vote));
}

test "hive: atomic private replacement reload and corrupt snapshot fail-closed" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var s = Store.init(a, t.io);
    defer s.deinit();
    const pub_kp = try crypto.keyPair(seed_hex);
    const voter = try pair(2);
    const fixture = try makeFixture(pub_kp);
    defer a.free(fixture);
    try trust(&s, &.{ pub_kp, voter });
    try s.publish(fixture);
    const vote = try voteBytes(voter, 6);
    defer a.free(vote);
    try s.vote(vote);
    try s.save(tmp.dir, "store.json");
    if (builtin.os.tag != .windows) {
        const stat = try tmp.dir.statFile(t.io, "store.json", .{});
        try t.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    var loaded = Store.init(a, t.io);
    defer loaded.deinit();
    try trust(&loaded, &.{ pub_kp, voter });
    try t.expect(try loaded.load(tmp.dir, "store.json"));
    try t.expectEqual(@as(usize, 2), try loaded.verifications(gid));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "corrupt.json", .data = "{" });
    try t.expect(!try loaded.load(tmp.dir, "corrupt.json"));
    try t.expectEqual(@as(usize, 2), try loaded.verifications(gid));
}

test "hive: explicit JSON byte nesting and trust-list bounds" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const kp = try crypto.keyPair(seed_hex);
    const kid = crypto.keyIdHexFromPublicKey(kp.public_key);
    try s.setPinned(&.{&kid});
    const big = try a.alloc(u8, store.max_file_bytes + 1);
    defer a.free(big);
    @memset(big, ' ');
    try t.expect(!try s.loadJson(big));
    try t.expectError(error.TooLarge, s.publish(big[0 .. crypto.max_genome_bytes + 1]));
    try t.expectError(error.TooLarge, s.vote(big[0 .. crypto.max_vote_bytes + 1]));
    const deep = repeated('[', 33) ++ "0" ++ repeated(']', 33);
    try t.expectError(error.TooDeep, crypto.parse(a, deep, 1024));
    const many_keys: [store.max_keys + 1][]const u8 = @splat(&kid);
    try t.expectError(error.TooManyKeys, s.setPinned(&many_keys));
    try t.expectError(error.InvalidPin, s.setPinned(&.{"bad"}));
}

fn concurrentVote(s: *Store, vote: []const u8, failed: *std.atomic.Value(bool)) void {
    for (0..4) |_| {
        s.vote(vote) catch {
            failed.store(true, .monotonic);
            return;
        };
        const count = s.verifications(gid) catch {
            failed.store(true, .monotonic);
            return;
        };
        if (count != 2) failed.store(true, .monotonic);
    }
}

test "hive: concurrent duplicate votes serialize to one full envelope" {
    var s = Store.init(a, t.io);
    defer s.deinit();
    const pub_kp = try crypto.keyPair(seed_hex);
    const voter = try pair(2);
    const fixture = try makeFixture(pub_kp);
    defer a.free(fixture);
    try trust(&s, &.{ pub_kp, voter });
    try s.publish(fixture);
    const vote = try voteBytes(voter, 6);
    defer a.free(vote);
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [2]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, concurrentVote, .{ &s, vote, &failed });
        started += 1;
    }
    for (threads) |thread| thread.join();
    started = 0;
    try t.expect(!failed.load(.monotonic));
    try t.expectEqual(@as(usize, 1), s.votes.items.len);
    try t.expectEqual(@as(usize, 2), try s.verifications(gid));
}

test {
    _ = @import("hive_canonical_test.zig");
}
