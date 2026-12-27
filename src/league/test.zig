const std = @import("std");
const t = std.testing;
const profile = @import("profile.zig");
const api = @import("client.zig");
const report = @import("report.zig");
const league = @import("root.zig");
const Eval = struct {
    baseline_us: f64 = 100,
    candidate_us: f64 = 70,
    passed_exact: bool = true,
    bit_exact: bool = true,
    league_witness: ?[64]u8 = null,
};
const MetalKey = struct { kind: enum { day0_gemv, day0_qmm } = .day0_gemv, k: u32 = 512, n: u32 = 128, xs: bool = false, bits: u8 = 0, group: u16 = 0 };
const gen = .{ .cols_per_sg = 2, .tg_x_cache = true, .sgs_per_tg = 4, .tile_m = 32, .tile_n = 64, .vec_load = 4, .unroll = 2 };
const cudaKey = .{ .kind = enum { day0_prefill }.day0_prefill, .k = 256, .n = 512, .bits = @as(u8, 0), .group = @as(u16, 0) };
const cuda = .{ .sm_arch = 120, .cols_per_warp = 1, .smem_stages = 0, .block_x = 256, .warps = 8, .unroll = 1, .vec_width = 4, .tile_m = 32, .tile_n = 32, .tile_k = 16 };

test "profiles persist with owner-only permissions and no fallthrough on damaged files" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const key = try profile.generate(t.io);
    try t.expect(profile.validKey(&key));
    try t.expect(!profile.validName("x y"));
    try t.expect(!profile.validName("7lives"));
    try t.expect(!profile.validKey(key[1..]));
    try t.expect(try profile.load(arena.allocator(), t.io, tmp.dir) == null);
    try profile.save(t.io, tmp.dir, .{ .nickname = "Nova", .key = &key, .mode = .enabled });
    const saved = (try profile.load(arena.allocator(), t.io, tmp.dir)).?;
    try t.expectEqualStrings(&key, saved.key);
    try t.expectEqualStrings("Nova", saved.nickname);
    if (@import("builtin").os.tag != .windows) {
        const file = try tmp.dir.openFile(t.io, "league-v1.json", .{});
        defer file.close(t.io);
        try t.expectEqual(0o600, (try file.stat(t.io)).permissions.toMode() & 0o777);
        try file.setPermissions(t.io, .fromMode(0o644));
        try t.expectError(error.UnsafeProfile, profile.load(arena.allocator(), t.io, tmp.dir));
        try profile.forget(t.io, tmp.dir);
        try tmp.dir.symLink(t.io, "other", "league-v1.json", .{});
        try t.expectError(error.UnsafeProfile, profile.load(arena.allocator(), t.io, tmp.dir));
        try t.expectError(error.UnsafeProfile, profile.save(t.io, tmp.dir, saved));
    }
}

test "HF_HUB_OFFLINE and missing consent prevent league requests" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try t.expect(!profile.hubDisabled(&env));
    for ([_][]const u8{ "1", " yes ", "TRUE", "unexpected" }) |v| {
        try env.put("HF_HUB_OFFLINE", v);
        try t.expect(profile.hubDisabled(&env));
    }
    try env.put("HF_HUB_OFFLINE", "0");
    try t.expect(!profile.hubDisabled(&env));
    try env.put("XDG_CONFIG_HOME", "relative");
    if (@import("builtin").os.tag != .windows) try t.expectError(error.InvalidConfigDirectory, profile.path(t.allocator, &env));
    try t.expect(!league.active());
    try t.expect(league.witness("fixture", "") == null);
    league.promoted(.metal, "Apple M5", MetalKey{}, gen, Eval{});
    league.stop();
}

test "native Metal BF16 wins use the same Hive schema as the canonical cache key" {
    const ev = Eval{ .league_witness = report.digest("exact rows", "") };
    const native = report.make(.metal, "Apple M5 Max", MetalKey{ .bits = 16 }, gen, ev);
    try t.expect(native != null);
    const cached = report.make(.metal, "Apple M5 Max", MetalKey{}, gen, ev).?;
    try t.expectEqualStrings(cached.json(), native.?.json());
    try t.expect(report.make(.metal, "Apple M5 Max", MetalKey{ .bits = 16, .group = 64 }, gen, ev) == null);
    try t.expect(report.make(.metal, "Apple M5 Max", MetalKey{ .kind = .day0_qmm, .bits = 16 }, gen, ev) == null);
}

test "only qualifying exact promotions can form a report" {
    const witness = report.digest("synthetic", "fixture");
    for ([_]Eval{ .{}, .{ .passed_exact = false, .league_witness = witness }, .{ .bit_exact = false, .league_witness = witness }, .{ .candidate_us = 99, .league_witness = witness }, .{ .baseline_us = std.math.nan(f64), .league_witness = witness } }) |ev| try t.expect(report.make(.metal, "Apple M5", MetalKey{}, gen, ev) == null);
    const ev = Eval{ .league_witness = witness };
    try t.expect(report.make(.metal, "unknown", MetalKey{}, gen, ev) == null);
    try t.expect(report.make(.metal, "Apple M5", MetalKey{ .bits = 4 }, gen, ev) == null);
    try t.expect(report.make(.metal, "Apple M5", MetalKey{ .kind = .day0_qmm, .bits = 5 }, gen, ev) == null);
    try t.expect(report.make(.metal, "Apple M5", MetalKey{ .kind = .day0_qmm, .group = 16 }, gen, ev) == null);
    const m = report.make(.metal, "Apple M5 Max", MetalKey{ .kind = .day0_qmm, .bits = 4, .group = 64 }, gen, ev).?;
    const c = report.make(.cuda, "NVIDIA GB10", cudaKey, cuda, ev).?;
    for ([_][]const u8{ "apple-m5-max", "mlx_q4_g64", "day0_qmm", "day0-metal-v1", &witness }) |tag| try t.expect(std.mem.indexOf(u8, m.json(), tag) != null);
    for ([_][]const u8{ "day0_gqa_prefill", "day0-cuda-sm120-v1", "nvidia-gb10" }) |tag| try t.expect(std.mem.indexOf(u8, c.json(), tag) != null);
    for ([_][]const u8{ "source", "nickname", "model", "prompt", "fixture", "hive_" }) |s| try t.expect(std.mem.indexOf(u8, m.json(), s) == null);
}

test "paused profile cannot start the automatic sender" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    const key = try profile.generate(t.io);
    try profile.save(t.io, tmp.dir, .{ .nickname = "Nova", .key = &key, .mode = .paused });
    league.startAt(.{ .io = t.io }, path);
    defer league.stop();
    try t.expect(!league.active());
}

test "automatic reports follow the linked identity and recheck consent before delivery" {
    const Sink = struct {
        var calls: usize = 0;
        var expected: profile.Key = undefined;
        fn submit(key: []const u8, body: []const u8) !api.Receipt {
            try t.expectEqualStrings(&expected, key);
            try t.expect(std.mem.indexOf(u8, body, key) == null);
            try t.expect(std.mem.indexOf(u8, body, "day0_gemv") != null);
            calls += 1;
            return .{ .outcome = .pending, .profile = .{
                .nickname = "Nova",
                .wins = 0,
                .assists = 0,
                .points = 0,
                .place = null,
                .tier = "Rookie",
                .badges = &.{},
                .pending = 1,
            } };
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    // Use a profile subdirectory so permissions are the same as in a real installation.
    const loc = try std.fs.path.join(t.allocator, &.{ path, "tf-myelin" });
    defer t.allocator.free(loc);
    var dir = try profile.directory(t.io, loc, true);
    defer dir.close(t.io);
    Sink.expected = try profile.generate(t.io);
    Sink.calls = 0;
    const client = api.Client{ .io = t.io, .test_submit = Sink.submit };
    const current = profile.Profile{ .nickname = "Nova", .key = &Sink.expected, .mode = .enabled };
    const other = try profile.generate(t.io);
    for ([_]profile.Profile{
        current,
        .{ .nickname = "Nova", .key = &Sink.expected, .mode = .paused },
        .{ .nickname = "Orion", .key = &other, .mode = .enabled },
    }) |next| {
        try profile.save(t.io, dir, current);
        league.startAt(client, loc);
        {
            defer league.stop();
            try t.expect(league.active());
            try profile.save(t.io, dir, next);
            league.promoted(.metal, "Apple M5", MetalKey{}, gen, Eval{ .league_witness = league.witness("fixture", "") });
        }
        try t.expect(!league.active());
        try t.expectEqual(@as(usize, 1), Sink.calls);
    }
}

const invite = @import("invite.zig");
const JoinFixture = struct {
    io: std.Io,
    calls: usize = 0,
    fail_once: bool = false,
    key: ?profile.Key = null,

    pub fn join(self: *@This(), a: std.mem.Allocator, key: []const u8, name: []const u8) !api.Score {
        self.calls += 1;
        try t.expect(profile.validKey(key));
        if (std.mem.eql(u8, name, "Taken")) return error.Conflict;
        if (std.mem.eql(u8, name, "Reserved")) return error.Rejected;
        if (self.key) |saved| try t.expectEqualStrings(&saved, key);
        self.key = key[0..69].*;
        if (self.fail_once) {
            self.fail_once = false;
            return error.LeagueUnavailable;
        }
        return .{ .nickname = try a.dupe(u8, name), .tier = "Rookie", .wins = 0, .assists = 0, .points = 0, .pending = 0, .place = null, .badges = &.{} };
    }

    fn run(self: *@This(), a: std.mem.Allocator, dir: std.Io.Dir, data: []const u8, automatic: bool, out: *std.Io.Writer.Allocating) !bool {
        var in = std.Io.Reader.fixed(data);
        return invite.ask(a, self, dir, automatic, &in, &out.writer);
    }
};

test "first run: pressing Enter or declining never contacts the league and persists across runs" {
    for ([_][]const u8{ "\n", "Lyra\n\n", "Lyra\nno\n", "Lyra\nmaybe\n" }) |data| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        var hub = JoinFixture{ .io = t.io };
        try t.expect(!try hub.run(a, tmp.dir, data, true, &out));
        const size = out.written().len;
        try t.expect(std.mem.indexOf(u8, out.written(), "+100 XP") != null);
        try t.expect(!try hub.run(a, tmp.dir, "Lyra\ny\n", true, &out));
        try t.expectEqual(size, out.written().len);
        try t.expectEqual(0, hub.calls);
        try t.expect(try profile.load(a, t.io, tmp.dir) == null);
        try t.expect(try hub.run(a, tmp.dir, "Lyra\ny\n", false, &out));
        try t.expectEqual(1, hub.calls);
    }
}

test "first run: invalid and taken names can be retried, only a confirmed nickname is saved" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var hub = JoinFixture{ .io = t.io };
    try t.expect(try hub.run(a, tmp.dir, "7\nA B\nTaken\ny\nReserved\ny\n  Vega_9 \r\nYES\r\n", true, &out));
    try t.expectEqual(3, hub.calls);
    const p = (try profile.load(a, t.io, tmp.dir)).?;
    try t.expectEqualStrings("Vega_9", p.nickname);
    try t.expectEqual(.enabled, p.mode);
    try t.expect(std.mem.indexOf(u8, out.written(), "Vega_9 · Rookie · 0 XP") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), p.key) == null);
    const size = out.written().len;
    for ([_]profile.Mode{ .enabled, .paused, .joining }) |mode| {
        try profile.save(t.io, tmp.dir, .{ .nickname = p.nickname, .key = p.key, .mode = mode });
        try t.expect(!try hub.run(a, tmp.dir, "Other\ny\n", true, &out));
        try t.expectEqual(mode, (try profile.load(a, t.io, tmp.dir)).?.mode);
    }
    try t.expectEqual(size, out.written().len);
    try t.expectEqual(3, hub.calls);
}

test "first run: EOF, other Hive preferences and damaged profiles fail closed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var hub = JoinFixture{ .io = t.io };
    try t.expectError(error.EndOfStream, hub.run(a, tmp.dir, "Lyra\ny", true, &out));
    {
        const guard = try profile.lock(t.io, tmp.dir);
        defer guard.close(t.io);
        try t.expectError(error.WouldBlock, hub.run(a, tmp.dir, "Lyra\ny\n", true, &out));
    }
    const size = out.written().len;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "hive-v1.json", .data = "{}" });
    try t.expect(!try hub.run(a, tmp.dir, "Lyra\ny\n", true, &out));
    try tmp.dir.deleteFile(t.io, "hive-v1.json");
    const broken = try tmp.dir.createFile(t.io, "league-v1.json", .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    broken.close(t.io);
    try t.expectError(error.InvalidProfile, hub.run(a, tmp.dir, "Lyra\ny\n", true, &out));
    try t.expectEqual(size, out.written().len);
    try t.expectEqual(0, hub.calls);
}

test "first run: connection loss keeps the same key for an explicit retry and no automatic consent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var hub = JoinFixture{ .io = t.io, .fail_once = true };
    try t.expectError(error.LeagueUnavailable, hub.run(a, tmp.dir, "Lyra\ny\n", true, &out));
    const p = (try profile.load(a, t.io, tmp.dir)).?;
    try t.expectEqual(.joining, p.mode);
    try t.expect(!try hub.run(a, tmp.dir, "Lyra\ny\n", true, &out));
    try t.expectEqual(1, hub.calls);
    _ = try invite.register(a, &hub, tmp.dir, "Lyra", p);
    try t.expectEqual(.enabled, (try profile.load(a, t.io, tmp.dir)).?.mode);
    try t.expectEqual(2, hub.calls);
    try t.expect(std.mem.indexOf(u8, out.written(), p.key) == null);
}
