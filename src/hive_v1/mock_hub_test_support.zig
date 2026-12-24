//! Real loopback TCP mock HTTP server implementing `tensorfold.myelin.hive.v1` with Ed25519 manifest signing.
const std = @import("std");
const protocol = @import("protocol.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Ed25519 = protocol.Ed25519;

pub const CapturedRequest = struct {
    method: []u8,
    path: []u8,
    headers: []u8,
    body: []u8,
};

pub const StoredSchedule = struct {
    id: [64]u8,
    chip_sku: []u8,
    quantization: []u8,
    codegen_rev: []u8,
    op_kind: []u8,
    shape_key: []u8,
    dna_json: []u8,
    witness_digest: []u8,
    baseline_us: f64,
    candidate_us: f64,
    gain_pct: f64,
    confirmations: u32,
    stable: bool,
    revision: u64,
};

pub const FaultMode = enum {
    none,
    corrupt_sig,
    wrong_pubkey,
    unsigned_manifest,
    rollback_revision,
    tamper_entry_id,
    http_redirect,
    http_503,
    http_409,
};

pub const MockHub = struct {
    a: Allocator,
    threaded: *Io.Threaded,
    io: Io,
    server: Io.net.Server,
    port: u16,
    kp: Ed25519.KeyPair,
    alt_kp: Ed25519.KeyPair,
    pubkey_hex: [64]u8,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    mu: Io.Mutex = .init,
    revision: u64 = 1,
    fault: FaultMode = .none,
    requests: std.ArrayList(CapturedRequest) = .empty,
    schedules: std.ArrayList(StoredSchedule) = .empty,

    pub fn open() !*MockHub {
        const a = std.heap.page_allocator;
        const self = try a.create(MockHub);
        errdefer a.destroy(self);
        const threaded = try a.create(Io.Threaded);
        errdefer a.destroy(threaded);
        threaded.* = Io.Threaded.init(a, .{});
        errdefer threaded.deinit();
        const io = threaded.io();
        const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try loopback.listen(io, .{});
        errdefer server.deinit(io);
        const seed1: [32]u8 = @splat(0x42);
        const seed2: [32]u8 = @splat(0x99);
        const kp = try Ed25519.KeyPair.generateDeterministic(seed1);
        const alt_kp = try Ed25519.KeyPair.generateDeterministic(seed2);
        self.* = .{
            .a = a,
            .threaded = threaded,
            .io = io,
            .server = server,
            .port = server.socket.address.getPort(),
            .kp = kp,
            .alt_kp = alt_kp,
            .pubkey_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower),
        };
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        return self;
    }

    pub fn close(self: *MockHub) void {
        self.stop_flag.store(true, .release);
        // Unblock accept() with a quick loopback connect.
        const wake_addr: Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (wake_addr.connect(self.io, .{ .mode = .stream })) |s| s.close(self.io) else |_| {}
        if (self.thread) |t| t.join();
        self.server.deinit(self.io);
        for (self.requests.items) |r| {
            self.a.free(r.method);
            self.a.free(r.path);
            self.a.free(r.headers);
            self.a.free(r.body);
        }
        self.requests.deinit(self.a);
        for (self.schedules.items) |s| {
            self.a.free(s.chip_sku);
            self.a.free(s.quantization);
            self.a.free(s.codegen_rev);
            self.a.free(s.op_kind);
            self.a.free(s.shape_key);
            self.a.free(s.dna_json);
            self.a.free(s.witness_digest);
        }
        self.schedules.deinit(self.a);
        self.threaded.deinit();
        self.a.destroy(self.threaded);
        self.a.destroy(self);
    }

    pub fn baseUrl(self: *const MockHub, a: Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{self.port});
    }

    pub fn setFault(self: *MockHub, f: FaultMode) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.fault = f;
    }

    pub fn requestCount(self: *MockHub) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.requests.items.len;
    }

    fn serveLoop(self: *MockHub) void {
        while (!self.stop_flag.load(.acquire)) {
            const conn = self.server.accept(self.io) catch return;
            if (self.stop_flag.load(.acquire)) {
                conn.close(self.io);
                return;
            }
            self.handleConn(conn);
            conn.close(self.io);
        }
    }

    fn handleConn(self: *MockHub, conn: Io.net.Stream) void {
        var buf: [16384]u8 = undefined;
        var end: usize = 0;
        var read_buf: [4096]u8 = undefined;
        var reader = conn.reader(self.io, &read_buf);
        const head_end = while (true) {
            if (std.mem.indexOf(u8, buf[0..end], "\r\n\r\n")) |idx| break idx;
            if (end == buf.len) return;
            var vecs = [_][]u8{buf[end..]};
            const n = reader.interface.readVec(&vecs) catch return;
            if (n == 0) return;
            end += n;
        };
        const head = buf[0..head_end];
        const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return;
        var parts = std.mem.tokenizeScalar(u8, head[0..line_end], ' ');
        const method = parts.next() orelse return;
        const path = parts.next() orelse return;
        const headers_raw = if (line_end + 2 <= head.len) head[line_end + 2 ..] else "";
        var content_len: usize = 0;
        var it = std.mem.splitSequence(u8, headers_raw, "\r\n");
        while (it.next()) |h| {
            const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, h[0..colon], " "), "content-length")) {
                content_len = std.fmt.parseInt(usize, std.mem.trim(u8, h[colon + 1 ..], " "), 10) catch 0;
            }
        }
        const body_start = head_end + 4;
        while (end < body_start + content_len) {
            if (end == buf.len) return;
            var vecs = [_][]u8{buf[end..]};
            const n = reader.interface.readVec(&vecs) catch return;
            if (n == 0) return;
            end += n;
        }
        const body = buf[body_start .. body_start + content_len];
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.requests.append(self.a, .{
            .method = self.a.dupe(u8, method) catch return,
            .path = self.a.dupe(u8, path) catch return,
            .headers = self.a.dupe(u8, headers_raw) catch return,
            .body = self.a.dupe(u8, body) catch return,
        }) catch return;
        self.dispatchLocked(conn, method, path, body);
    }

    fn sendRaw(self: *MockHub, conn: Io.net.Stream, status_line: []const u8, extra_hdr: []const u8, body: []const u8) void {
        var write_buf: [4096]u8 = undefined;
        var w = conn.writer(self.io, &write_buf);
        w.interface.print(
            "HTTP/1.1 {s}\r\nContent-Type: application/json; charset=utf-8\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ status_line, extra_hdr, body.len },
        ) catch return;
        w.interface.writeAll(body) catch return;
        w.interface.flush() catch {};
    }

    fn dispatchLocked(self: *MockHub, conn: Io.net.Stream, method: []const u8, path: []const u8, body: []const u8) void {
        if (self.fault == .http_redirect) {
            return self.sendRaw(conn, "302 Found", "Location: https://example.com/\r\n", "{}");
        }
        if (self.fault == .http_503) {
            return self.sendRaw(conn, "503 Service Unavailable", "", "{\"error\":\"unavailable\"}");
        }
        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/myelin/v1/policy")) {
            return self.sendRaw(conn, "200 OK", "", "{\"default_mode\":\"off\",\"fetch_default\":\"off\",\"push_default\":\"off\",\"logs_retained\":\"none\",\"ip_logged\":false}");
        }
        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/myelin/v1/summary")) {
            var stable: u64 = 0;
            var cand: u64 = 0;
            for (self.schedules.items) |s| {
                if (s.stable) stable += 1 else cand += 1;
            }
            const chips: u64 = if (self.schedules.items.len > 0) 1 else 0;
            var arena = std.heap.ArenaAllocator.init(self.a);
            defer arena.deinit();
            const resp = std.fmt.allocPrint(
                arena.allocator(),
                "{{\"schema\":\"{s}\",\"totals\":{{\"chips\":{d},\"stable_schedules\":{d},\"pending_candidates\":{d}}},\"entries\":[]}}",
                .{ protocol.schema_version, chips, stable, cand },
            ) catch return;
            return self.sendRaw(conn, "200 OK", "", resp);
        }
        if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/myelin/v1/submit")) {
            if (self.fault == .http_409) return self.sendRaw(conn, "409 Conflict", "", "{\"error\":\"conflict\"}");
            return self.handleSubmitLocked(conn, body);
        }
        if (std.mem.eql(u8, method, "GET") and std.mem.startsWith(u8, path, "/api/myelin/v1/chips/") and std.mem.endsWith(u8, path, ".json")) {
            const chip = path["/api/myelin/v1/chips/".len .. path.len - 5];
            return self.handleManifestLocked(conn, chip);
        }
        self.sendRaw(conn, "404 Not Found", "", "{\"error\":\"not_found\"}");
    }

    fn handleSubmitLocked(self: *MockHub, conn: Io.net.Stream, body: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const aa = arena.allocator();
        const sub = protocol.validateSubmissionJson(aa, body) catch {
            return self.sendRaw(conn, "400 Bad Request", "", "{\"error\":\"validation_failed\"}");
        };
        var parsed = std.json.parseFromSlice(std.json.Value, aa, body, .{ .parse_numbers = false }) catch return;
        const dna_json = protocol.canonicalJsonAlloc(aa, parsed.value.object.get("schedule_dna").?) catch return;
        for (self.schedules.items) |*s| {
            if (std.mem.eql(u8, &s.id, &sub.id)) {
                if (!std.mem.eql(u8, s.witness_digest, sub.witness_digest)) {
                    return self.sendRaw(conn, "409 Conflict", "", "{\"error\":\"witness_mismatch\"}");
                }
                s.confirmations += 1;
                var promoted = false;
                if (!s.stable and s.confirmations >= protocol.quorum_min_confirmations) {
                    s.stable = true;
                    self.revision += 1;
                    s.revision = self.revision;
                    promoted = true;
                }
                const resp = std.fmt.allocPrint(
                    aa,
                    "{{\"id\":\"{s}\",\"chip_sku\":\"{s}\",\"quantization\":\"{s}\",\"status\":\"{s}\",\"confirmations\":{d},\"quorum_required\":2,\"promoted\":{s},\"manifest_revision\":{d}}}",
                    .{ &s.id, s.chip_sku, s.quantization, if (s.stable) "stable" else "candidate", s.confirmations, if (promoted) "true" else "false", self.revision },
                ) catch return;
                return self.sendRaw(conn, if (promoted) "201 Created" else "202 Accepted", "", resp);
            }
        }
        self.schedules.append(self.a, .{
            .id = sub.id,
            .chip_sku = self.a.dupe(u8, sub.chip_sku) catch return,
            .quantization = self.a.dupe(u8, sub.quantization) catch return,
            .codegen_rev = self.a.dupe(u8, sub.codegen_rev) catch return,
            .op_kind = self.a.dupe(u8, sub.op_kind) catch return,
            .shape_key = self.a.dupe(u8, sub.shape_key) catch return,
            .dna_json = self.a.dupe(u8, dna_json) catch return,
            .witness_digest = self.a.dupe(u8, sub.witness_digest) catch return,
            .baseline_us = sub.baseline_us,
            .candidate_us = sub.candidate_us,
            .gain_pct = sub.gain_pct,
            .confirmations = 1,
            .stable = false,
            .revision = self.revision,
        }) catch return;
        const resp = std.fmt.allocPrint(
            aa,
            "{{\"id\":\"{s}\",\"chip_sku\":\"{s}\",\"quantization\":\"{s}\",\"status\":\"candidate\",\"confirmations\":1,\"quorum_required\":2,\"promoted\":false,\"manifest_revision\":{d}}}",
            .{ &sub.id, sub.chip_sku, sub.quantization, self.revision },
        ) catch return;
        self.sendRaw(conn, "202 Accepted", "", resp);
    }

    fn handleManifestLocked(self: *MockHub, conn: Io.net.Stream, chip: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const aa = arena.allocator();
        var w_buf: std.Io.Writer.Allocating = .init(aa);
        var c_buf: std.Io.Writer.Allocating = .init(aa);
        var w_n: usize = 0;
        var c_n: usize = 0;
        for (self.schedules.items) |s| {
            if (!std.mem.eql(u8, s.chip_sku, chip)) continue;
            var id_show = s.id;
            if (self.fault == .tamper_entry_id) id_show[0] = if (id_show[0] == '0') '1' else '0';
            const dst = if (s.stable) &w_buf.writer else &c_buf.writer;
            const cnt = if (s.stable) &w_n else &c_n;
            if (cnt.* > 0) dst.writeByte(',') catch return;
            dst.print(
                "{{\"baseline_us\":{d:.2},\"candidate_us\":{d:.2},\"codegen_rev\":\"{s}\",\"confirmations\":{d},\"gain_pct\":{d:.2},\"id\":\"{s}\",\"op_kind\":\"{s}\",\"quantization\":\"{s}\",\"revision\":{d},\"schedule_dna\":{s},\"shape_key\":\"{s}\",\"witness_digest\":\"{s}\"}}",
                .{ s.baseline_us, s.candidate_us, s.codegen_rev, s.confirmations, s.gain_pct, &id_show, s.op_kind, s.quantization, s.revision, s.dna_json, s.shape_key, s.witness_digest },
            ) catch return;
            cnt.* += 1;
        }
        const rev = if (self.fault == .rollback_revision and self.revision > 0) self.revision - 1 else self.revision;
        const payload = std.fmt.allocPrint(
            aa,
            "{{\"candidates\":[{s}],\"chip_sku\":\"{s}\",\"privacy\":\"zero-logs\",\"revision\":{d},\"schema\":\"{s}\",\"winners\":[{s}]}}",
            .{ c_buf.written(), chip, rev, protocol.schema_version, w_buf.written() },
        ) catch return;
        const signer = if (self.fault == .wrong_pubkey) self.alt_kp else self.kp;
        const sig = signer.sign(payload, null) catch return;
        var sig_bytes = sig.toBytes();
        if (self.fault == .corrupt_sig) sig_bytes[0] ^= 0x01;
        const sig_hex = std.fmt.bytesToHex(sig_bytes, .lower);
        const pub_hex = std.fmt.bytesToHex(signer.public_key.toBytes(), .lower);
        const envelope = if (self.fault == .unsigned_manifest)
            std.fmt.allocPrint(aa, "{{\"payload\":{s},\"signed\":false,\"signature_ed25519\":null,\"public_key_ed25519\":null}}", .{payload}) catch return
        else
            std.fmt.allocPrint(aa, "{{\"payload\":{s},\"signed\":true,\"signature_ed25519\":\"{s}\",\"public_key_ed25519\":\"{s}\"}}", .{ payload, &sig_hex, &pub_hex }) catch return;
        self.sendRaw(conn, "200 OK", "", envelope);
    }
};
