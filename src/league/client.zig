//! The only production origin for contributor credentials. Never use a configured registry.
const std = @import("std");
const profile = @import("profile.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_test = @import("builtin").is_test;
pub const origin = "https://tensorfold.dev/api/myelin/v1/league";
pub const Score = struct {
    nickname: []const u8,
    wins: u64,
    assists: u64,
    points: u64,
    place: ?u64,
    tier: []const u8,
    badges: []const []const u8,
    pending: u64,
};
pub const Outcome = enum { pending, verified, not_winner };
pub const Receipt = struct { outcome: Outcome, profile: Score };
pub const Client = struct {
    io: Io,
    // Optional loopback-only base origin for local mock testing (never sends credentials to third-party hosts).
    base_origin: ?[]const u8 = null,
    test_submit: if (is_test) ?*const fn ([]const u8, []const u8) anyerror!Receipt else void = if (is_test) null else {},
    pub fn join(self: Client, a: Allocator, key: []const u8, nickname: []const u8) !Score {
        if (!profile.validName(nickname)) return error.InvalidNickname;
        const body = try std.json.Stringify.valueAlloc(a, .{ .nickname = nickname, .consent = true }, .{});
        const score = try self.call(Score, a, "/join", key, body);
        if (!std.mem.eql(u8, score.nickname, nickname)) return error.ProfileMismatch;
        return score;
    }
    pub fn me(self: Client, a: Allocator, key: []const u8) !Score {
        return self.call(Score, a, "/me", key, null);
    }
    pub fn submit(self: Client, a: Allocator, key: []const u8, body: []const u8) !Receipt {
        if (is_test) {
            if (self.test_submit) |submitFn| return submitFn(key, body);
        }
        return self.call(Receipt, a, "/submit", key, body);
    }

    fn call(self: Client, comptime T: type, a: Allocator, comptime route: []const u8, key: []const u8, body: ?[]const u8) !T {
        if (!profile.validKey(key)) return error.InvalidProfile;
        if (body) |b| if (b.len > 8192) return error.ReportTooLarge;
        const url = try self.resolveRoute(a, route);
        if (is_test and !isLoopback(url)) return error.LeagueUnavailable;
        var op = Exchange{ .io = self.io, .url = url, .key = key, .body = body, .a = a };
        var future = try self.io.concurrent(Exchange.run, .{&op});
        const start = Io.Clock.awake.now(self.io);
        while (!op.done.load(.acquire)) {
            if (start.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds() >= 8000) break;
            self.io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        if (!op.done.load(.acquire)) {
            future.cancel(self.io);
            return error.LeagueUnavailable;
        }
        future.await(self.io);
        const raw = try op.result;
        const result = std.json.parseFromSliceLeaky(T, a, raw, .{}) catch return error.InvalidResponse;
        const score = if (T == Receipt) result.profile else result;
        if (!profile.validName(score.nickname) or !safeText(score.tier) or score.badges.len > 32) return error.InvalidResponse;
        for (score.badges) |badge| if (!safeText(badge)) return error.InvalidResponse;
        return result;
    }

    fn resolveRoute(self: Client, a: Allocator, comptime route: []const u8) ![]const u8 {
        if (self.base_origin) |base| {
            const trimmed = std.mem.trimEnd(u8, base, "/");
            if (isLoopback(trimmed) or std.ascii.eqlIgnoreCase(trimmed, "https://tensorfold.dev")) {
                return std.fmt.allocPrint(a, "{s}/api/myelin/v1/league{s}", .{ trimmed, route });
            }
            return error.LeagueUnavailable;
        }
        return origin ++ route;
    }
};

fn isLoopback(url: []const u8) bool {
    const rest = if (std.ascii.startsWithIgnoreCase(url, "http://")) url[7..] else return false;
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const auth = rest[0..end];
    const host = if (auth.len > 0 and auth[0] == '[')
        auth[0 .. (std.mem.indexOfScalar(u8, auth, ']') orelse return false) + 1]
    else
        auth[0 .. std.mem.indexOfScalar(u8, auth, ':') orelse auth.len];
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127" ++ ".0.0.1") or
        std.ascii.eqlIgnoreCase(host, "[::1]");
}

fn safeText(text: []const u8) bool {
    if (text.len > 64 or text.len == 0) return false;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != ' ' and c != '-') return false;
    return true;
}
const Exchange = struct {
    io: Io,
    a: Allocator,
    url: []const u8,
    key: []const u8,
    body: ?[]const u8,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror![]const u8 = error.LeagueUnavailable,
    fn run(self: *Exchange) void {
        defer self.done.store(true, .release);
        self.result = self.exchange();
    }
    fn exchange(self: *Exchange) ![]const u8 {
        var client = std.http.Client{ .io = self.io, .allocator = self.a };
        defer client.deinit();
        var auth: [76]u8 = undefined;
        defer std.crypto.secureZero(u8, &auth);
        const header = try std.fmt.bufPrint(&auth, "Bearer {s}", .{self.key});
        var req = try client.request(if (self.body != null) .POST else .GET, try std.Uri.parse(self.url), .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = .{ .override = header },
                .user_agent = .omit,
                .accept_encoding = .{ .override = "identity" },
                .content_type = if (self.body != null) .{ .override = "application/json" } else .omit,
            },
        });
        defer req.deinit();
        if (self.body) |b| try req.sendBodyComplete(@constCast(b)) else try req.sendBodiless();
        var res = try req.receiveHead(&.{});
        switch (@backingInt(res.head.status)) {
            200, 201, 202 => {},
            401 => return error.InvalidProfile,
            409 => return error.Conflict,
            400, 413, 415 => return error.Rejected,
            300...399 => return error.RedirectRefused,
            else => return error.LeagueUnavailable,
        }
        var transfer: [4096]u8 = undefined;
        return res.reader(&transfer).allocRemaining(self.a, .limited(8192));
    }
};
