//! One invitation per private configuration. Terminal output never goes to stdout.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("profile.zig");
const api = @import("client.zig");
const seen = "league-invited-v1";
const Posix = struct {
    extern "c" fn tcgetpgrp(fd: c_int) c_int;
    extern "c" fn getpgrp() c_int;
};

pub fn interactive(io: Io, env: *const std.process.Environ.Map) bool {
    if (env.get("CI") != null or std.mem.eql(u8, env.get("TERM") orelse "", "dumb")) return false;
    for ([_]Io.File{ .stdin(), .stdout(), .stderr() }) |file| {
        if (!(file.isTty(io) catch false)) return false;
    }
    // An interactive shell's background job can inherit all three terminals.
    if (comptime builtin.link_libc and (builtin.os.tag == .linux or builtin.os.tag == .macos)) {
        if (Posix.tcgetpgrp(0) != Posix.getpgrp()) return false;
    }
    return true;
}

pub fn dismiss(io: Io, dir: Io.Dir) !void {
    const file = dir.createFile(io, seen, .{
        .exclusive = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    file.close(io);
}

// The caller holds profile.lock. Keep the original key on uncertain network
// failures so a retry can recover a completed registration without a second account.
pub fn register(a: Allocator, client: anytype, dir: Io.Dir, name: []const u8, old: ?store.Profile) !api.Score {
    if (!store.validName(name)) return error.InvalidNickname;
    if (old) |p| if (p.mode != .joining or !std.mem.eql(u8, name, p.nickname)) return error.AlreadyLinked;
    var key = if (old) |p| p.key[0..69].* else try store.generate(client.io);
    defer std.crypto.secureZero(u8, &key);
    if (old == null) try store.save(client.io, dir, .{ .nickname = name, .key = &key, .mode = .joining });
    const score = client.join(a, &key, name) catch |err| {
        if (err == error.Conflict or err == error.Rejected) try store.forget(client.io, dir);
        return err;
    };
    try store.save(client.io, dir, .{ .nickname = score.nickname, .key = &key, .mode = .enabled });
    return score;
}

pub fn prompt(init: std.process.Init, automatic: bool) !bool {
    const io = init.io;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try store.directory(io, try store.path(a, init.environ_map), true);
    defer dir.close(io);
    var input: [256]u8 = undefined;
    var output: [768]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &input);
    var out = Io.File.stderr().writerStreaming(io, &output);
    defer out.interface.flush() catch {};
    return ask(a, api.Client{ .io = io }, dir, automatic, &in.interface, &out.interface);
}

fn line(in: *Io.Reader, out: *Io.Writer, question: []const u8) ![]const u8 {
    try out.writeAll(question);
    try out.flush();
    const raw = in.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.StreamTooLong => {
            // Discard the entire answer, never use its suffix as consent.
            _ = try in.discardDelimiterInclusive('\n');
            return "?";
        },
        else => return err,
    };
    return std.mem.trim(u8, raw, " \t\r\n");
}

const banner =
    \\
    \\  MYELIN  /  HIVE                                       Rookie → Legend
    \\  Help everyone with your chip find faster kernels.
    \\  +100 XP   Discover a verified winner    Spark badge + Scout rank
    \\   +25 XP   Confirm a winner              Witness badge
    \\  Race worldwide in the daily Hive Relay with the same nickname.
    \\
    \\  Your nickname and stats are public. Myelin automatically sends qualifying
    \\  Day-0 schedules, shapes, chip type, timings and verification digests
    \\  to tensorfold.dev. No prompts, weights or model names.
    \\  Pause with 'tensorfold settings hive off'.
    \\
    \\  Use 3–18 ASCII letters, digits, - or _ and start with a letter.
    \\
;

pub fn ask(a: Allocator, client: anytype, dir: Io.Dir, automatic: bool, in: *Io.Reader, out: *Io.Writer) !bool {
    const io = client.io;
    const lock = try store.lock(io, dir);
    defer lock.close(io);
    if (try store.load(a, io, dir) != null) {
        if (automatic) return false;
        return error.AlreadyLinked;
    }
    if (automatic) {
        // Existing anonymous, fetch-only and explicit off preferences all take priority.
        for ([_][]const u8{ seen, "hive-v1.json" }) |path| {
            if (dir.statFile(io, path, .{ .follow_symlinks = false })) |_| return false else |err| {
                if (err != error.FileNotFound) return err;
            }
        }
    }
    try out.writeAll(banner);
    while (true) {
        const name = try line(in, out, "  Public nickname (Enter to skip) > ");
        if (name.len == 0) break;
        if (!store.validName(name)) {
            try out.writeAll("  Start with a letter. Use 3–18 ASCII letters, digits, - or _.\n");
            continue;
        }
        // The next read may overwrite the nickname in the input buffer.
        var buf: [18]u8 = undefined;
        const nickname = buf[0..name.len];
        @memcpy(nickname, name);
        try out.print("  Join as {s} and share eligible results automatically? [y/N] ", .{nickname});
        const yes = try line(in, out, "");
        if (!std.ascii.eqlIgnoreCase(yes, "y") and !std.ascii.eqlIgnoreCase(yes, "yes")) break;
        const score = register(a, client, dir, nickname, null) catch |err| switch (err) {
            error.Conflict, error.Rejected => {
                try out.writeAll("  That nickname is unavailable. Try another or press Enter to skip.\n  Already yours? Use 'tensorfold settings hive link --stdin --public'.\n");
                continue;
            },
            else => {
                try out.print("  Join incomplete. Retry with 'tensorfold settings hive join {s} --public'.\n", .{nickname});
                try out.flush();
                return err;
            },
        };
        try out.print("  Welcome, {s} · {s} · {d} XP\n  Track your badges   tensorfold settings hive score\n  Play Hive Relay     https://tensorfold.dev/myelin#daily\n  Save your private key to a protected file with\n  'tensorfold settings hive key --export'.\n\n", .{ score.nickname, score.tier, score.points });
        return true;
    }
    try dismiss(io, dir);
    try out.writeAll("  No public profile created. Join later with 'tensorfold settings hive join'.\n\n");
    return false;
}
