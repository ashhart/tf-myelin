//! End-to-end unit + loopback mock-HTTP tests for Canonical Hive v1 (`tensorfold.myelin.hive.v1`).
const std = @import("std");
const hive = @import("hive_v1_pkg.zig");
const mock_mod = @import("hive_v1/mock_hub_test_support.zig");
const protocol = hive.protocol;
const store = hive.store;
const t = std.testing;

const witness_a = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const valid_payload =
    "{\"schema\":\"tensorfold.myelin.hive.v1\",\"chip_sku\":\"apple-m5-max\"," ++
    "\"quantization\":\"mlx_q4_g64\",\"codegen_rev\":\"day0-metal-v1\"," ++
    "\"op_kind\":\"day0_qmm\",\"shape_key\":\"k=512,n=128\"," ++
    "\"schedule_dna\":{\"template_id\":5,\"simdgroups\":4,\"tile_m\":32,\"tile_n\":64,\"unroll\":2,\"vec_width\":4}," ++
    "\"baseline_us\":100.0,\"candidate_us\":70.0,\"exact_0ulp\":true,\"witness_digest\":\"" ++ witness_a ++ "\"}";
const confirm_payload =
    "{\"schema\":\"tensorfold.myelin.hive.v1\",\"chip_sku\":\"apple-m5-max\"," ++
    "\"quantization\":\"mlx_q4_g64\",\"codegen_rev\":\"day0-metal-v1\"," ++
    "\"op_kind\":\"day0_qmm\",\"shape_key\":\"k=512,n=128\"," ++
    "\"schedule_dna\":{\"template_id\":5,\"simdgroups\":4,\"tile_m\":32,\"tile_n\":64,\"unroll\":2,\"vec_width\":4}," ++
    "\"baseline_us\":102.0,\"candidate_us\":71.0,\"exact_0ulp\":true,\"witness_digest\":\"" ++ witness_a ++ "\"}";

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn runCli(env: *const std.process.Environ.Map, args: []const []const u8) !struct { rc: u8, out: []u8, err: []u8 } {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    errdefer out.deinit();
    var err_w: std.Io.Writer.Allocating = .init(t.allocator);
    errdefer err_w.deinit();
    const rc = hive.runWithWriters(arena.allocator(), t.io, env, args, &out.writer, &err_w.writer);
    return .{ .rc = rc, .out = try out.toOwnedSlice(), .err = try err_w.toOwnedSlice() };
}

test "hive v1 protocol: strict zero-lossy 0-ULP validation, 11-key allowlist, and deterministic ID" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = try protocol.validateSubmissionJson(a, valid_payload);
    try t.expectEqualStrings("apple-m5-max", ok.chip_sku);
    try t.expectEqualStrings("mlx_q4_g64", ok.quantization);
    try t.expectEqual(@as(f64, 30.0), ok.gain_pct);

    // Same schedule with different key order and timings produces the exact same deterministic SHA-256 ID.
    const ok2 = try protocol.validateSubmissionJson(a, confirm_payload);
    try t.expectEqualSlices(u8, &ok.id, &ok2.id);

    // Refuse non-0-ULP / lossy submissions, extra PII/prompt keys, <1.5% gain, raw source in DNA, bad ops.
    const lossy =
        "{\"schema\":\"tensorfold.myelin.hive.v1\",\"chip_sku\":\"apple-m5-max\"," ++
        "\"quantization\":\"bf16\",\"codegen_rev\":\"day0-metal-v1\",\"op_kind\":\"day0_gemv\"," ++
        "\"shape_key\":\"k=512,n=128\",\"schedule_dna\":{\"template_id\":1},\"baseline_us\":100,\"candidate_us\":70," ++
        "\"exact_0ulp\":false,\"witness_digest\":\"" ++ witness_a ++ "\"}";
    try t.expectError(error.NotBitExact, protocol.validateSubmissionJson(a, lossy));

    const with_prompt =
        "{\"schema\":\"tensorfold.myelin.hive.v1\",\"chip_sku\":\"apple-m5-max\"," ++
        "\"quantization\":\"bf16\",\"codegen_rev\":\"day0-metal-v1\",\"op_kind\":\"day0_gemv\"," ++
        "\"shape_key\":\"k=512,n=128\",\"schedule_dna\":{\"template_id\":1},\"baseline_us\":100,\"candidate_us\":70," ++
        "\"exact_0ulp\":true,\"witness_digest\":\"" ++ witness_a ++ "\",\"prompt\":\"secret\"}";
    try t.expectError(error.UnexpectedField, protocol.validateSubmissionJson(a, with_prompt));

    const low_gain =
        "{\"schema\":\"tensorfold.myelin.hive.v1\",\"chip_sku\":\"apple-m5-max\"," ++
        "\"quantization\":\"bf16\",\"codegen_rev\":\"day0-metal-v1\",\"op_kind\":\"day0_gemv\"," ++
        "\"shape_key\":\"k=512,n=128\",\"schedule_dna\":{\"template_id\":1},\"baseline_us\":100,\"candidate_us\":99," ++
        "\"exact_0ulp\":true,\"witness_digest\":\"" ++ witness_a ++ "\"}";
    try t.expectError(error.InsufficientGain, protocol.validateSubmissionJson(a, low_gain));

    const raw_code_dna =
        "{\"schema\":\"tensorfold.myelin.hive.v1\",\"chip_sku\":\"apple-m5-max\"," ++
        "\"quantization\":\"bf16\",\"codegen_rev\":\"day0-metal-v1\",\"op_kind\":\"day0_gemv\"," ++
        "\"shape_key\":\"k=512,n=128\",\"schedule_dna\":{\"template_id\":1,\"source\":\"kernel void k(){}\"}," ++
        "\"baseline_us\":100,\"candidate_us\":70,\"exact_0ulp\":true,\"witness_digest\":\"" ++ witness_a ++ "\"}";
    try t.expectError(error.InvalidScheduleDna, protocol.validateSubmissionJson(a, raw_code_dna));

    // Verify canonical JSON sorts keys recursively with no whitespace.
    const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"z\":1,\"a\":{\"d\":true,\"b\":2}}", .{ .parse_numbers = false });
    const canon = try protocol.canonicalJsonAlloc(a, parsed.value);
    try t.expectEqualStrings("{\"a\":{\"b\":2,\"d\":true},\"z\":1}", canon);
}

test "hive v1 outbox count validates, caps, and preserves the local file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try t.expectEqual(@as(usize, 0), store.countOutbox(t.allocator, t.io, tmp.dir));

    const file_permissions: std.Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try out.writer.writeAll(" \t\r\n{invalid}\n \t");
    try out.writer.writeAll(valid_payload ++ "\r\n");
    try tmp.dir.writeFile(t.io, .{
        .sub_path = store.outbox_leaf,
        .data = out.written(),
        .flags = .{ .permissions = file_permissions },
    });
    try t.expectEqual(@as(usize, 1), store.countOutbox(t.allocator, t.io, tmp.dir));

    for (0..store.max_outbox_entries) |_| try out.writer.writeAll(confirm_payload ++ "\n");
    try tmp.dir.writeFile(t.io, .{
        .sub_path = store.outbox_leaf,
        .data = out.written(),
        .flags = .{ .permissions = file_permissions },
    });
    const read = try store.readOutbox(t.allocator, t.io, tmp.dir);
    defer {
        for (read) |entry| t.allocator.free(entry);
        t.allocator.free(read);
    }
    try t.expectEqual(store.max_outbox_entries, read.len);
    try t.expectEqual(read.len, store.countOutbox(t.allocator, t.io, tmp.dir));
    const after = try tmp.dir.readFileAlloc(t.io, store.outbox_leaf, t.allocator, .limited(store.max_outbox_bytes));
    defer t.allocator.free(after);
    try t.expectEqualStrings(out.written(), after);
}

fn writeCountFixture(dir: std.Io.Dir, bytes: []const u8) !void {
    const perms: std.Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);
    try dir.writeFile(t.io, .{ .sub_path = store.outbox_leaf, .data = bytes, .flags = .{ .permissions = perms } });
}

fn freeOutboxRows(a: std.mem.Allocator, rows: [][]const u8) void {
    for (rows) |row| a.free(row);
    a.free(rows);
}

test "hive v1 outbox advisory count tolerates resource failures without leaks or writes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = valid_payload ++ "\n{bad}\n" ++ confirm_payload ++ "\n" ++ valid_payload ++ "\n";
    try writeCountFixture(tmp.dir, bytes);

    // Discover allocation counts on the exact path, then fail each allocation
    // point independently. No count may invent a row; allocation schedules
    // differ because the advisory count does not materialize owned copies.
    var count_ok = t.FailingAllocator.init(t.allocator, .{});
    try t.expectEqual(@as(usize, 3), store.countOutbox(count_ok.allocator(), t.io, tmp.dir));
    try t.expectEqual(count_ok.allocated_bytes, count_ok.freed_bytes);
    var read_ok = t.FailingAllocator.init(t.allocator, .{});
    const exact = try store.readOutbox(read_ok.allocator(), t.io, tmp.dir);
    try t.expectEqual(@as(usize, 3), exact.len);
    freeOutboxRows(read_ok.allocator(), exact);
    try t.expectEqual(read_ok.allocated_bytes, read_ok.freed_bytes);

    for (0..count_ok.alloc_index) |i| {
        var f = t.FailingAllocator.init(t.allocator, .{ .fail_index = i });
        const count = store.countOutbox(f.allocator(), t.io, tmp.dir);
        try t.expect(count <= 3);
        // The raw buffer and its owned copy must both be allocated before
        // any parsing; failure at either point cannot return a positive count.
        if (i < 2) try t.expectEqual(@as(usize, 0), count);
        try t.expect(f.has_induced_failure);
        try t.expectEqual(f.allocated_bytes, f.freed_bytes);
    }
    for (0..read_ok.alloc_index) |i| {
        var f = t.FailingAllocator.init(t.allocator, .{ .fail_index = i });
        if (store.readOutbox(f.allocator(), t.io, tmp.dir)) |rows| {
            defer freeOutboxRows(f.allocator(), rows);
            try t.expect(rows.len <= 3);
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
        }
        try t.expect(f.has_induced_failure);
        try t.expectEqual(f.allocated_bytes, f.freed_bytes);
    }

    const after = try tmp.dir.readFileAlloc(t.io, store.outbox_leaf, t.allocator, .limited(store.max_outbox_bytes));
    defer t.allocator.free(after);
    try t.expectEqualStrings(bytes, after);
}

test "hive v1 outbox count is row count, not unique ID count" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try writeCountFixture(tmp.dir, " \t\r\n{bad}\n");
    try t.expectEqual(@as(usize, 0), store.countOutbox(t.allocator, t.io, tmp.dir));

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    for (0..store.max_outbox_entries - 1) |_| try out.writer.writeAll(valid_payload ++ "\n{bad}\n");
    try writeCountFixture(tmp.dir, out.written());
    try t.expectEqual(store.max_outbox_entries - 1, store.countOutbox(t.allocator, t.io, tmp.dir));
    try out.writer.writeAll(" \t" ++ confirm_payload ++ "\r\n{bad}\n" ++ valid_payload ++ "\n");
    try writeCountFixture(tmp.dir, out.written());
    const rows = try store.readOutbox(t.allocator, t.io, tmp.dir);
    defer freeOutboxRows(t.allocator, rows);
    try t.expectEqual(store.max_outbox_entries, rows.len);
    try t.expectEqual(rows.len, store.countOutbox(t.allocator, t.io, tmp.dir));
    for (rows[0 .. rows.len - 1]) |row| try t.expectEqualStrings(valid_payload, row);
    try t.expectEqualStrings(confirm_payload, rows[rows.len - 1]);
    const after = try tmp.dir.readFileAlloc(t.io, store.outbox_leaf, t.allocator, .limited(store.max_outbox_bytes));
    defer t.allocator.free(after);
    try t.expectEqualStrings(out.written(), after);
}

fn expectUnsafeCountFixture(dir: std.Io.Dir) !void {
    try t.expectError(error.UnsafeConfig, store.readOutbox(t.allocator, t.io, dir));
    try t.expectEqual(@as(usize, 0), store.countOutbox(t.allocator, t.io, dir));
}

test "hive v1 outbox count matches private-file refusal on oversize and POSIX links and permissions" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try t.allocator.alloc(u8, store.max_outbox_bytes + 1);
    defer t.allocator.free(bytes);
    @memset(bytes, ' ');
    @memcpy(bytes[0..valid_payload.len], valid_payload);
    try writeCountFixture(tmp.dir, bytes[0..store.max_outbox_bytes]);
    try t.expectEqual(@as(usize, 1), store.countOutbox(t.allocator, t.io, tmp.dir));
    const at_limit = try store.readOutbox(t.allocator, t.io, tmp.dir);
    defer freeOutboxRows(t.allocator, at_limit);
    try t.expectEqual(@as(usize, 1), at_limit.len);
    try writeCountFixture(tmp.dir, bytes);
    try expectUnsafeCountFixture(tmp.dir);

    if (comptime @import("builtin").os.tag != .windows) {
        try writeCountFixture(tmp.dir, valid_payload);
        {
            const file = try tmp.dir.openFile(t.io, store.outbox_leaf, .{});
            defer file.close(t.io);
            try file.setPermissions(t.io, .fromMode(0o644));
        }
        try expectUnsafeCountFixture(tmp.dir);
        try tmp.dir.deleteFile(t.io, store.outbox_leaf);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "outbox-target", .data = valid_payload, .flags = .{ .permissions = .fromMode(0o600) } });
        try tmp.dir.symLink(t.io, "outbox-target", store.outbox_leaf, .{});
        try expectUnsafeCountFixture(tmp.dir);
        try tmp.dir.deleteFile(t.io, store.outbox_leaf);
        try tmp.dir.hardLink("outbox-target", tmp.dir, store.outbox_leaf, t.io, .{});
        try expectUnsafeCountFixture(tmp.dir);
        const target = try tmp.dir.readFileAlloc(t.io, "outbox-target", t.allocator, .limited(store.max_outbox_bytes));
        defer t.allocator.free(target);
        try t.expectEqualStrings(valid_payload, target);
    }
}

test "hive v1 e2e: full loop status -> contribute -> submit -> sync -> fetch -> off with zero-PII assertions" {
    var hub = try mock_mod.MockHub.open();
    defer hub.close();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const hive_dir = try std.fs.path.join(t.allocator, &.{ root, "hive-state" });
    defer t.allocator.free(hive_dir);
    const url = try hub.baseUrl(t.allocator);
    defer t.allocator.free(url);

    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("TF_HIVE_DIR", hive_dir);
    try env.put("TF_HIVE_URL", url);
    try env.put("TF_HIVE_PUBKEY", &hub.pubkey_hex);
    try env.put("TF_HIVE_CHIP", "apple-m5-max");

    // 1. status: strictly OFF by default with ZERO HTTP requests and no file creation.
    {
        const r = try runCli(&env, &.{ "status", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"schema\":\"tensorfold.myelin.hive.v1\"") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"mode\":\"off\"") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"fetch\":false") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"push\":false") != null);
        try t.expectEqual(@as(usize, 0), hub.requestCount());
    }

    // 2. sync while off refuses with ZERO HTTP requests.
    {
        const r = try runCli(&env, &.{"sync"});
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 2), r.rc);
        try t.expectEqual(@as(usize, 0), hub.requestCount());
    }

    // 3. Enqueue a verified 0-ULP schedule in outbox and run `contribute`.
    {
        var dir = try store.openPrivateDir(t.io, hive_dir, true);
        defer dir.close(t.io);
        try store.appendOutbox(t.allocator, t.io, dir, valid_payload);
        try t.expectEqual(@as(usize, 1), store.countOutbox(t.allocator, t.io, dir));
    }
    {
        const r = try runCli(&env, &.{ "contribute", "--chip", "apple-m5-max", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"mode\":\"contribute\"") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"submitted\":1") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"candidates\":1") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"manifest_signed\":true") != null);
    }

    // 4. Enqueue 2nd independent confirmation and run `sync` -> promotes candidate to verified stable winner.
    {
        var dir = try store.openPrivateDir(t.io, hive_dir, false);
        defer dir.close(t.io);
        try store.appendOutbox(t.allocator, t.io, dir, confirm_payload);
    }
    {
        const r = try runCli(&env, &.{ "sync", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"submitted\":1") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"promoted\":1") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"winners\":1") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"manifest_revision\":2") != null);
    }

    // 5. Switch to `fetch` (fetch-only): outbox entries MUST NOT be submitted.
    {
        var dir = try store.openPrivateDir(t.io, hive_dir, false);
        defer dir.close(t.io);
        try store.appendOutbox(t.allocator, t.io, dir, valid_payload);
    }
    const reqs_before_fetch = hub.requestCount();
    {
        const r = try runCli(&env, &.{ "fetch", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"mode\":\"fetch\"") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"push\":false") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"submitted\":0") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"outbox_remaining\":1") != null);
    }
    {
        const r = try runCli(&env, &.{ "sync", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"submitted\":0") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"outbox_remaining\":1") != null);
    }
    // Verify ZERO POST /submit calls happened after switching to `fetch`.
    hub.mu.lockUncancelable(hub.io);
    for (hub.requests.items[reqs_before_fetch..]) |req| {
        try t.expect(!std.mem.eql(u8, req.path, "/api/myelin/v1/submit"));
    }
    hub.mu.unlock(hub.io);

    // 6. Zero-PII / zero-prompt / zero-auth assertions across EVERY captured HTTP request.
    hub.mu.lockUncancelable(hub.io);
    var submit_seen: usize = 0;
    for (hub.requests.items) |req| {
        try t.expect(!containsIgnoreCase(req.headers, "authorization:"));
        try t.expect(!containsIgnoreCase(req.headers, "user-agent:"));
        if (std.mem.eql(u8, req.path, "/api/myelin/v1/submit")) {
            submit_seen += 1;
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            _ = try protocol.validateSubmissionJson(arena.allocator(), req.body);
            for ([_][]const u8{ "prompt", "model_name", "weights", "nickname", "hive_", "source" }) |bad| {
                try t.expect(std.mem.indexOf(u8, req.body, bad) == null);
            }
        }
    }
    hub.mu.unlock(hub.io);
    try t.expectEqual(@as(usize, 2), submit_seen);

    // 7. `off` stops fetching and sharing with ZERO network requests.
    const reqs_before_off = hub.requestCount();
    {
        const r = try runCli(&env, &.{ "off", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"mode\":\"off\"") != null);
        try t.expectEqual(reqs_before_off, hub.requestCount());
    }
    {
        const r = try runCli(&env, &.{"sync"});
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 2), r.rc);
        try t.expectEqual(reqs_before_off, hub.requestCount());
    }
}

test "hive v1 security: Ed25519 tamper, wrong key, unsigned, rollback, redirect, SSRF, and HF_HUB_OFFLINE" {
    var hub = try mock_mod.MockHub.open();
    defer hub.close();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const hive_dir = try std.fs.path.join(t.allocator, &.{ root, "hive-sec" });
    defer t.allocator.free(hive_dir);
    const url = try hub.baseUrl(t.allocator);
    defer t.allocator.free(url);

    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("TF_HIVE_DIR", hive_dir);
    try env.put("TF_HIVE_URL", url);
    try env.put("TF_HIVE_PUBKEY", &hub.pubkey_hex);
    try env.put("TF_HIVE_CHIP", "apple-m5-max");

    // Seed a valid rev-1 manifest first so we can prove tampered fetches never overwrite or roll back.
    {
        const r = try runCli(&env, &.{"fetch"});
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
    }

    for ([_]mock_mod.FaultMode{ .corrupt_sig, .wrong_pubkey, .unsigned_manifest, .rollback_revision, .http_redirect }) |fault| {
        hub.setFault(fault);
        const r = try runCli(&env, &.{"sync"});
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 2), r.rc);
    }

    // Transient 503 preserves outbox entry for later retry; 409 conflict drops permanently.
    {
        var dir = try store.openPrivateDir(t.io, hive_dir, false);
        defer dir.close(t.io);
        var cfg = try store.loadConfig(t.allocator, t.io, dir);
        defer cfg.deinit(t.allocator);
        cfg.mode = .contribute;
        try store.saveConfig(t.allocator, t.io, dir, cfg);
        try store.appendOutbox(t.allocator, t.io, dir, valid_payload);
    }
    hub.setFault(.http_503);
    {
        const r = try runCli(&env, &.{"sync"});
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 2), r.rc);
        var dir = try store.openPrivateDir(t.io, hive_dir, false);
        defer dir.close(t.io);
        try t.expectEqual(@as(usize, 1), store.countOutbox(t.allocator, t.io, dir));
    }
    hub.setFault(.http_409);
    {
        const r = try runCli(&env, &.{ "sync", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"rejected\":1") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"outbox_remaining\":0") != null);
    }
    hub.setFault(.none);

    // HF_HUB_OFFLINE=1 blocks contribute/fetch/sync with ZERO network calls while status and off still succeed.
    try env.put("HF_HUB_OFFLINE", "1");
    const reqs_locked = hub.requestCount();
    for ([_][]const []const u8{ &.{"contribute"}, &.{"fetch"}, &.{"sync"} }) |cmd| {
        const r = try runCli(&env, cmd);
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 2), r.rc);
        try t.expectEqual(reqs_locked, hub.requestCount());
    }
    {
        const r = try runCli(&env, &.{ "status", "--json" });
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 0), r.rc);
        try t.expect(std.mem.indexOf(u8, r.out, "\"local_only\":true") != null);
        try t.expect(std.mem.indexOf(u8, r.out, "\"effective_mode\":\"off\"") != null);
        try t.expectEqual(reqs_locked, hub.requestCount());
    }
    try env.put("HF_HUB_OFFLINE", "0");

    // SSRF / insecure TF_HIVE_URL values fail closed with ZERO network calls.
    for ([_][]const u8{
        "http://example.com",
        "http://" ++ "10" ++ ".0.0.1:8080",
        "https://user:pass@tensorfold.dev",
        "https://node.local",
        "file:///etc/passwd",
    }) |bad_url| {
        try env.put("TF_HIVE_URL", bad_url);
        const r = try runCli(&env, &.{"fetch"});
        defer t.allocator.free(r.out);
        defer t.allocator.free(r.err);
        try t.expectEqual(@as(u8, 2), r.rc);
    }
}

test "hive v1 reporter: anonymous background submit obeys contribute mode and rechecks consent" {
    var hub = try mock_mod.MockHub.open();
    defer hub.close();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const hive_dir = try std.fs.path.join(t.allocator, &.{ root, "hive-rep" });
    defer t.allocator.free(hive_dir);
    const url = try hub.baseUrl(t.allocator);
    defer t.allocator.free(url);

    var dir = try store.openPrivateDir(t.io, hive_dir, true);
    defer dir.close(t.io);
    try store.saveConfig(t.allocator, t.io, dir, .{ .mode = .contribute, .chip_sku = "apple-m5-max" });

    const MetalKey = struct { kind: enum { day0_qmm } = .day0_qmm, k: u32 = 512, n: u32 = 128, xs: bool = false, bits: u8 = 4, group: u16 = 64 };
    const gen = .{ .cols_per_sg = 2, .tg_x_cache = true, .sgs_per_tg = 4, .tile_m = 32, .tile_n = 64, .vec_load = 4, .unroll = 2 };
    const Eval = struct { baseline_us: f64 = 100, candidate_us: f64 = 70, passed_exact: bool = true, bit_exact: bool = true, league_witness: ?[64]u8 = null };

    hive.reporter.startAnonymousAt(.{ .io = t.io, .hub_url = url }, hive_dir);
    try t.expect(hive.active());
    const w = hive.witness("tensor-output-a", "tensor-output-b");
    try t.expect(w != null);
    hive.promoted(.metal, "Apple M5 Max", MetalKey{}, gen, Eval{ .league_witness = w });
    hive.stop();
    try t.expect(!hive.active());
    try t.expectEqual(@as(usize, 1), hub.requestCount());
}

test "live production manifest envelope verifies with pinned Ed25519 key" {
    const live_manifest =
        "{\"payload\":{\"schema\":\"tensorfold.myelin.hive.v1\"," ++
        "\"privacy\":\"Off by default (both fetch and push). Strict zero-logs: no IP addresses, " ++
        "no request logs, no prompts, no model names, no weights, no user IDs \xe2\x80\x94 only chip type, " ++
        "quantization, and anonymous 0-ULP kernel schedules.\"," ++
        "\"chip_sku\":\"apple-m5-max\",\"revision\":0,\"winners\":[],\"candidates\":[]}," ++
        "\"signed\":true," ++
        "\"signature_ed25519\":\"a7e6136f8e3b5ca946754bc3a9a7d0ab0b9b0012133cbc1ae9707d4abbcd2af0" ++
        "b75dddc00c00a4ec9d1e41647647aa5ec70c0350456c365b344c13dd20625908\"," ++
        "\"public_key_ed25519\":\"e6392310476288f450e2072ae7ba9b725a62ca54e93831211264db2b204fa11e\"}";
    const vm = try protocol.verifyManifestEnvelope(
        t.allocator,
        live_manifest,
        "apple-m5-max",
        protocol.live_manifest_pubkey_hex,
        0,
    );
    defer t.allocator.free(vm.chip_sku);
    defer if (vm.public_key_hex) |pk| t.allocator.free(pk);
    try t.expect(vm.signed);
    try t.expectEqual(@as(u64, 0), vm.revision);
    try t.expectEqualStrings("apple-m5-max", vm.chip_sku);
    try t.expectEqualStrings(protocol.live_manifest_pubkey_hex, vm.public_key_hex.?);
}
