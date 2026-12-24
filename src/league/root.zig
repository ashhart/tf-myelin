//! Process-wide opt-in reporter. The serving thread never waits for disk or HTTP on a promotion.
const std = @import("std");
const Io = std.Io;
const store = @import("profile.zig");
const api = @import("client.zig");
const report = @import("report.zig");
pub const run = @import("cli.zig").run;
pub const dispatch = @import("cli.zig").dispatch;
const Queue = Io.Queue(report.Report);
var enabled: std.atomic.Value(bool) = .init(false);
var jobs: Queue = undefined;
var buffer: [64]report.Report = undefined;
var serving_io: Io = undefined;
var sender: ?Io.Future(void) = null;
var stopping: std.atomic.Value(bool) = .init(false);

pub fn active() bool {
    return enabled.load(.acquire);
}
pub fn witness(primary: []const u8, secondary: []const u8) ?[64]u8 {
    return if (active()) report.digest(primary, secondary) else null;
}
pub fn promoted(comptime backend: report.Backend, chip: []const u8, key: anytype, genome: anytype, ev: anytype) void {
    if (!active()) return;
    const item = report.make(backend, chip, key, genome, ev) orelse return;
    _ = jobs.putUncancelable(serving_io, &.{item}, 0) catch return;
}

pub fn start(init: std.process.Init, confidential: bool) void {
    if (confidential or store.hubDisabled(init.environ_map)) return;
    const loc = store.path(init.arena.allocator(), init.environ_map) catch return;
    startAt(.{ .io = init.io }, loc);
}

// Called once by the host, before starting any tuners. Missing or damaged profiles fail closed.
pub fn startAt(client: api.Client, loc: []const u8) void {
    if (sender != null) return;
    const io = client.io;
    const identity = linked(io, loc) orelse return;
    jobs = Queue.init(&buffer);
    serving_io = io;
    stopping.store(false, .release);
    sender = io.concurrent(worker, .{ client, loc, identity }) catch return;
    enabled.store(true, .release);
}

// Host teardown has stopped the tuners. Finish outstanding sends within a bounded grace period.
pub fn stop() void {
    if (sender == null) return;
    enabled.store(false, .release);
    stopping.store(true, .release);
    jobs.close(serving_io);
    sender.?.await(serving_io);
    sender = null;
}

fn linked(io: Io, loc: []const u8) ?[32]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var dir = store.directory(io, loc, false) catch return null;
    defer dir.close(io);
    const p = (store.load(arena.allocator(), io, dir) catch return null) orelse return null;
    if (p.mode != .enabled) return null;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(p.key, &hash, .{});
    return hash;
}

fn send(client: api.Client, loc: []const u8, identity: [32]u8, item: *const report.Report) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try store.directory(client.io, loc, false);
    defer dir.close(client.io);
    // Re-read consent at delivery. A replacement account never receives an older session's credit.
    const p = try store.load(a, client.io, dir) orelse return error.Unlinked;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(p.key, &hash, .{});
    if (p.mode != .enabled or !std.mem.eql(u8, &hash, &identity)) return error.Unlinked;
    const receipt = try client.submit(a, p.key, item.json());
    if (!std.mem.eql(u8, p.nickname, receipt.profile.nickname)) return error.Unlinked;
}

fn worker(client: api.Client, loc: []const u8, identity: [32]u8) void {
    var end: ?Io.Timestamp = null;
    while (jobs.getOneUncancelable(client.io)) |item| {
        if (stopping.load(.acquire)) {
            const now = Io.Clock.awake.now(client.io);
            if (end) |ts| {
                if (ts.durationTo(now).toMilliseconds() > 1500) return;
            } else end = now;
        }
        for (0..3) |attempt| {
            send(client, loc, identity, &item) catch |err| switch (err) {
                error.Conflict, error.Rejected => break,
                error.InvalidProfile, error.Unlinked, error.FileNotFound, error.UnsafeProfile => {
                    enabled.store(false, .release);
                    return;
                },
                else => {
                    if (stopping.load(.acquire)) return;
                    if (attempt == 2) break;
                    client.io.sleep(.fromMilliseconds(if (attempt == 0) 250 else 1000), .awake) catch return;
                    continue;
                },
            };
            break;
        }
    } else |_| {}
}
