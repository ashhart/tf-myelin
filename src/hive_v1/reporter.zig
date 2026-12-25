//! Unified background promotion reporter for Contributor League and Anonymous Hive v1.
const std = @import("std");
const league = @import("../league/root.zig");
const report = @import("../league/report.zig");
const store = @import("store.zig");
const client_mod = @import("client.zig");
const Io = std.Io;

const Queue = Io.Queue(report.Report);
var anon_enabled: std.atomic.Value(bool) = .init(false);
var jobs: Queue = undefined;
var buffer: [64]report.Report = undefined;
var serving_io: Io = undefined;
var sender: ?Io.Future(void) = null;
var stopping: std.atomic.Value(bool) = .init(false);

pub fn active() bool {
    return league.active() or anon_enabled.load(.acquire);
}

pub fn witness(primary: []const u8, secondary: []const u8) ?[64]u8 {
    return if (active()) report.digest(primary, secondary) else null;
}

pub fn promoted(comptime backend: report.Backend, chip: []const u8, key: anytype, genome: anytype, ev: anytype) void {
    if (league.active()) {
        league.promoted(backend, chip, key, genome, ev);
        return;
    }
    if (!anon_enabled.load(.acquire)) return;
    const item = report.make(backend, chip, key, genome, ev) orelse return;
    _ = jobs.putUncancelable(serving_io, &.{item}, 0) catch return;
}

/// Starts opt-in reporting when permitted; confidential sessions and HF_HUB_OFFLINE keep all senders off.
pub fn start(init: std.process.Init, confidential: bool) void {
    if (confidential or store.hubDisabled(init.environ_map)) return;
    league.start(init, confidential);
    const a = init.arena.allocator();
    const loc = store.configDirPath(a, init.environ_map) catch return;
    const hub_url = store.resolveHubUrl(a, init.environ_map) catch return;
    startAnonymousAt(.{ .io = init.io, .hub_url = hub_url }, loc);
}

pub fn startAnonymousAt(cli: client_mod.Client, loc: []const u8) void {
    if (sender != null) return;
    if (!contributeEnabled(cli.io, loc)) return;
    jobs = Queue.init(&buffer);
    serving_io = cli.io;
    stopping.store(false, .release);
    sender = cli.io.concurrent(worker, .{ cli, loc }) catch return;
    anon_enabled.store(true, .release);
}

pub fn stop() void {
    league.stop();
    if (sender == null) return;
    anon_enabled.store(false, .release);
    stopping.store(true, .release);
    jobs.close(serving_io);
    sender.?.await(serving_io);
    sender = null;
}

fn contributeEnabled(io: Io, loc: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var dir = store.openPrivateDir(io, loc, false) catch return false;
    defer dir.close(io);
    const cfg = store.loadConfig(arena.allocator(), io, dir) catch return false;
    return cfg.mode == .contribute;
}

fn deliver(cli: client_mod.Client, loc: []const u8, item: *const report.Report) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try store.openPrivateDir(cli.io, loc, false);
    defer dir.close(cli.io);
    const cfg = try store.loadConfig(a, cli.io, dir);
    if (cfg.mode != .contribute) return error.HiveOff;
    _ = cli.submitSchedule(a, item.json()) catch |err| switch (err) {
        error.Conflict, error.Rejected => return,
        else => {
            store.appendOutbox(a, cli.io, dir, item.json()) catch {};
            return err;
        },
    };
}

fn worker(cli: client_mod.Client, loc: []const u8) void {
    var end: ?Io.Timestamp = null;
    while (jobs.getOneUncancelable(cli.io)) |item| {
        if (stopping.load(.acquire)) {
            const now = Io.Clock.awake.now(cli.io);
            if (end) |ts| {
                if (ts.durationTo(now).toMilliseconds() > 1500) return;
            } else end = now;
        }
        deliver(cli, loc, &item) catch |err| switch (err) {
            error.HiveOff, error.UnsafeConfig, error.InvalidConfig, error.FileNotFound => {
                anon_enabled.store(false, .release);
                return;
            },
            else => {},
        };
    } else |_| {}
}
