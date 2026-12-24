//! Pure-Zig zero-logs HTTP/HTTPS client for `tensorfold.myelin.hive.v1` under `/api/myelin/v1`.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const store = @import("store.zig");
const url_policy = @import("../core/hive_client_url.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

pub const ClientError = error{
    OutOfMemory,
    UrlRefused,
    HubUnavailable,
    Timeout,
    RedirectRefused,
    ResponseTooLarge,
    InvalidResponse,
    Rejected,
    Conflict,
    RateLimited,
    NotFound,
} || protocol.ValidationError;

pub const PolicyInfo = struct {
    default_mode: []const u8,
    logs_retained: []const u8,
    ip_logged: bool,
};

pub const SummaryTotals = struct {
    chips: u64 = 0,
    stable_schedules: u64 = 0,
    pending_candidates: u64 = 0,
};

pub const ManifestFetch = struct {
    raw_json: []u8,
    verified: protocol.VerifiedManifest,
};

pub const SubmitReceipt = struct {
    id: [64]u8,
    chip_sku: []const u8,
    quantization: []const u8,
    status: []const u8,
    confirmations: u64,
    quorum_required: u64,
    promoted: bool,
    manifest_revision: u64,
};

pub const Client = struct {
    io: Io,
    hub_url: []const u8 = protocol.default_origin,
    timeout_ms: u32 = 8_000,

    pub fn fetchPolicy(self: Client, a: Allocator) ClientError!PolicyInfo {
        const url = try std.fmt.allocPrint(a, "{s}/api/myelin/v1/policy", .{self.trimmedOrigin()});
        defer a.free(url);
        const raw = try self.exchange(a, .GET, url, null, protocol.max_policy_bytes);
        defer a.free(raw);
        var parsed = std.json.parseFromSlice(Value, a, raw, .{ .duplicate_field_behavior = .@"error" }) catch return error.InvalidResponse;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidResponse,
        };
        const def_mode = strOf(obj, "default_mode") orelse return error.InvalidResponse;
        const logs = strOf(obj, "logs_retained") orelse return error.InvalidResponse;
        const ip_v = obj.get("ip_logged") orelse return error.InvalidResponse;
        if (ip_v != .bool) return error.InvalidResponse;
        if (!std.mem.eql(u8, def_mode, "off") or !std.mem.eql(u8, logs, "none") or ip_v.bool) return error.InvalidResponse;
        return .{
            .default_mode = try a.dupe(u8, def_mode),
            .logs_retained = try a.dupe(u8, logs),
            .ip_logged = ip_v.bool,
        };
    }

    pub fn fetchSummary(self: Client, a: Allocator) ClientError!SummaryTotals {
        const url = try std.fmt.allocPrint(a, "{s}/api/myelin/v1/summary", .{self.trimmedOrigin()});
        defer a.free(url);
        const raw = try self.exchange(a, .GET, url, null, protocol.max_summary_bytes);
        defer a.free(raw);
        var parsed = std.json.parseFromSlice(Value, a, raw, .{ .duplicate_field_behavior = .@"error" }) catch return error.InvalidResponse;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidResponse,
        };
        const schema = strOf(obj, "schema") orelse return error.UnsupportedSchema;
        if (!std.mem.eql(u8, schema, protocol.schema_version)) return error.UnsupportedSchema;
        const totals_v = obj.get("totals") orelse return error.InvalidResponse;
        const tobj = switch (totals_v) {
            .object => |o| o,
            else => return error.InvalidResponse,
        };
        return .{
            .chips = u64Of(tobj, "chips") orelse return error.InvalidResponse,
            .stable_schedules = u64Of(tobj, "stable_schedules") orelse return error.InvalidResponse,
            .pending_candidates = u64Of(tobj, "pending_candidates") orelse return error.InvalidResponse,
        };
    }

    pub fn fetchChipManifest(
        self: Client,
        a: Allocator,
        chip_sku: []const u8,
        expected_pubkey_hex: ?[]const u8,
        min_revision: u64,
    ) ClientError!ManifestFetch {
        if (!protocol.isValidChipSku(chip_sku)) return error.InvalidChipSku;
        const url = try std.fmt.allocPrint(a, "{s}/api/myelin/v1/chips/{s}.json", .{ self.trimmedOrigin(), chip_sku });
        defer a.free(url);
        const raw = try self.exchange(a, .GET, url, null, protocol.max_manifest_bytes);
        errdefer a.free(raw);
        const verified = try protocol.verifyManifestEnvelope(a, raw, chip_sku, expected_pubkey_hex, min_revision);
        return .{ .raw_json = raw, .verified = verified };
    }

    pub fn submitSchedule(self: Client, a: Allocator, payload_json: []const u8) ClientError!SubmitReceipt {
        var check_arena = std.heap.ArenaAllocator.init(a);
        defer check_arena.deinit();
        const local = try protocol.validateSubmissionJson(check_arena.allocator(), payload_json);
        const url = try std.fmt.allocPrint(a, "{s}/api/myelin/v1/submit", .{self.trimmedOrigin()});
        defer a.free(url);
        const raw = try self.exchange(a, .POST, url, payload_json, 32 * 1024);
        defer a.free(raw);
        var parsed = std.json.parseFromSlice(Value, a, raw, .{ .duplicate_field_behavior = .@"error" }) catch return error.InvalidResponse;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidResponse,
        };
        const rid = strOf(obj, "id") orelse return error.InvalidResponse;
        if (!std.mem.eql(u8, rid, &local.id)) return error.ScheduleIdMismatch;
        const chip = strOf(obj, "chip_sku") orelse return error.InvalidResponse;
        const quant = strOf(obj, "quantization") orelse return error.InvalidResponse;
        const status_s = strOf(obj, "status") orelse return error.InvalidResponse;
        if (!std.mem.eql(u8, status_s, "candidate") and !std.mem.eql(u8, status_s, "stable")) return error.InvalidResponse;
        const promoted_v = obj.get("promoted") orelse return error.InvalidResponse;
        if (promoted_v != .bool) return error.InvalidResponse;
        return .{
            .id = local.id,
            .chip_sku = try a.dupe(u8, chip),
            .quantization = try a.dupe(u8, quant),
            .status = try a.dupe(u8, status_s),
            .confirmations = u64Of(obj, "confirmations") orelse return error.InvalidResponse,
            .quorum_required = u64Of(obj, "quorum_required") orelse protocol.quorum_min_confirmations,
            .promoted = promoted_v.bool,
            .manifest_revision = u64Of(obj, "manifest_revision") orelse 0,
        };
    }

    fn trimmedOrigin(self: Client) []const u8 {
        return std.mem.trimEnd(u8, self.hub_url, "/");
    }

    fn exchange(
        self: Client,
        a: Allocator,
        method: std.http.Method,
        url: []const u8,
        body: ?[]const u8,
        max_resp_bytes: usize,
    ) ClientError![]u8 {
        if (!store.validHubUrl(self.trimmedOrigin()) or !url_policy.allowed(url)) return error.UrlRefused;
        if (builtin.is_test and !store.isLoopbackUrl(url)) return error.HubUnavailable;
        if (self.timeout_ms == 0) return error.Timeout;
        var op: Exchange = .{
            .io = self.io,
            .a = a,
            .method = method,
            .url = url,
            .body = body,
            .max_resp_bytes = max_resp_bytes,
        };
        const deadline = Io.Clock.awake.now(self.io).toNanoseconds() +
            @as(i96, @min(self.timeout_ms, 60_000)) * std.time.ns_per_ms;
        var future = self.io.concurrent(Exchange.run, .{&op}) catch return error.HubUnavailable;
        while (!op.done.load(.acquire)) {
            if (Io.Clock.awake.now(self.io).toNanoseconds() >= deadline) break;
            self.io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        if (!op.done.load(.acquire)) {
            future.cancel(self.io);
            if (op.result) |buf| a.free(buf) else |_| {}
            return error.Timeout;
        }
        future.await(self.io);
        return op.result;
    }
};

const Exchange = struct {
    io: Io,
    a: Allocator,
    method: std.http.Method,
    url: []const u8,
    body: ?[]const u8,
    max_resp_bytes: usize,
    done: std.atomic.Value(bool) = .init(false),
    result: ClientError![]u8 = error.HubUnavailable,

    fn run(self: *Exchange) void {
        defer self.done.store(true, .release);
        self.result = self.exec();
    }

    fn exec(self: *Exchange) ClientError![]u8 {
        var uri = std.Uri.parse(self.url) catch return error.UrlRefused;
        uri.scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) "https" else "http";
        const proto: std.http.Client.Protocol = if (std.mem.eql(u8, uri.scheme, "https")) .tls else .plain;
        var host_buf: [url_policy.max_bytes]u8 = undefined;
        const component = uri.host orelse return error.UrlRefused;
        var host = component.toRaw(&host_buf) catch return error.UrlRefused;
        if (host.len >= 2 and host[0] == '[') host = host[1 .. host.len - 1];
        const port = uri.port orelse if (proto == .tls) @as(u16, 443) else @as(u16, 80);
        const ip = url_policy.resolve(self.io, host, port) catch |err| return switch (err) {
            error.UrlRefused => error.UrlRefused,
            error.Timeout => error.Timeout,
            error.TransportFailure => error.HubUnavailable,
        };
        var ip_buf: [80]u8 = undefined;
        const numeric = switch (ip) {
            .ip4 => |v| std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{ v.bytes[0], v.bytes[1], v.bytes[2], v.bytes[3] }) catch unreachable,
            .ip6 => |v| std.fmt.bufPrint(&ip_buf, "{f}", .{Io.net.Ip6Address.Unresolved{ .bytes = v.bytes, .interface_name = null }}) catch unreachable,
        };
        var http: std.http.Client = .{ .allocator = self.a, .io = self.io };
        http.connection_pool.free_size = 0;
        defer http.deinit();
        if (proto == .tls) {
            http.now = Io.Clock.real.now(self.io);
            http.ca_bundle.rescan(self.a, self.io, http.now.?) catch |err| return mapErr(err);
        }
        const conn = http.connectTcpOptions(.{
            .host = .{ .bytes = numeric },
            .port = port,
            .protocol = proto,
            .proxied_host = .{ .bytes = host },
            .proxied_port = port,
        }) catch |err| return mapErr(err);
        // Zero-logs anonymous headers: omit User-Agent and Authorization completely.
        const headers: std.http.Client.Request.Headers = .{
            .user_agent = .omit,
            .authorization = .omit,
            .accept_encoding = .{ .override = "identity" },
            .content_type = if (self.body != null) .{ .override = "application/json" } else .omit,
        };
        const extra = [_]std.http.Header{.{ .name = "accept", .value = "application/json" }};
        var req = http.request(self.method, uri, .{
            .connection = conn,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = headers,
            .extra_headers = &extra,
        }) catch |err| {
            http.connection_pool.release(conn, self.io);
            return mapErr(err);
        };
        defer req.deinit();
        if (self.body) |b| {
            req.sendBodyComplete(@constCast(b)) catch |err| return mapErr(err);
        } else {
            req.sendBodiless() catch |err| return mapErr(err);
        }
        var resp = req.receiveHead(&.{}) catch |err| return mapErr(err);
        const status: u16 = @backingInt(resp.head.status);
        switch (status) {
            200, 201, 202 => {},
            300...399 => return error.RedirectRefused,
            400, 413, 415 => return error.Rejected,
            404 => return error.NotFound,
            409 => return error.Conflict,
            429 => return error.RateLimited,
            else => return error.HubUnavailable,
        }
        if (resp.head.content_length) |len| if (len > self.max_resp_bytes) return error.ResponseTooLarge;
        var transfer: [16 << 10]u8 = undefined;
        return resp.reader(&transfer).allocRemaining(self.a, .limited(self.max_resp_bytes)) catch |err| return mapErr(err);
    }
};

fn mapErr(err: anyerror) ClientError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Timeout,
        error.StreamTooLong => error.ResponseTooLarge,
        error.TooManyHttpRedirects => error.RedirectRefused,
        else => error.HubUnavailable,
    };
}

fn strOf(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn u64Of(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}
