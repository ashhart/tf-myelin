const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("profile.zig");
const api = @import("client.zig");

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const help =
    \\Contributor league · tensorfold settings hive  /  hive-cli league
    \\  join NAME --public      Create a nickname and enable automatic contributions
    \\  link --stdin --public   Read an existing website profile key from redirected stdin
    \\  status [--json]         Show XP, rank, tier, wins, assists and badges
    \\  off                     Pause contributions on this device
    \\  resume --public         Enable contributions again
    \\  key --export            Write the private website recovery key to redirected stdout
    \\  forget                  Remove the local profile after backing up the key
    \\
    \\--public consents to publishing your nickname and earned statistics and sending
    \\qualifying Day-0 schedules, chip type, timings and exactness digests automatically.
    \\Start a new Myelin server after enabling. Confidential sessions and HF_HUB_OFFLINE=1 disable reporting.
    \\Manage or delete your profile at https://tensorfold.dev/myelin#contributors
    \\
;

pub fn dispatch(init: std.process.Init, argv: []const [:0]const u8) ?u8 {
    if (argv.len < 3 or !eq(argv[1], "settings") or !eq(argv[2], "hive")) return null;
    return run(init, argv[3..]);
}
pub fn run(init: std.process.Init, args: []const [:0]const u8) u8 {
    execute(init, args) catch |err| {
        const message: []const u8 = switch (err) {
            error.Usage => help,
            error.InvalidNickname => "Use 3–18 ASCII letters, digits, hyphens or underscores, starting with a letter.\n",
            error.Conflict => "That nickname is taken. Use link if it is yours, or choose another.\n",
            error.Rejected => "The league refused this nickname. Choose another.\n",
            error.AlreadyLinked => "A profile is already linked. Back it up before using forget.\n",
            error.InvalidProfile, error.ProfileMismatch => "Profile unavailable. Check your saved key or use forget to unlink.\n",
            error.HubDisabled => "HF_HUB_OFFLINE blocks league requests.\n",
            error.UnsafeProfile => "Unsafe profile file or directory. Use owner-only permissions and no symlinks.\n",
            error.RedirectRequired => "Use a private pipe or protected file. Profile keys cannot use a terminal or arguments.\n",
            error.NotLinked => "No linked profile. See tensorfold settings hive help.\n",
            error.Busy => "Another profile operation is in progress. Try again.\n",
            error.LeagueUnavailable, error.Timeout, error.RedirectRefused, error.InvalidResponse => "League unavailable. Retry the same command.\n",
            else => "Could not complete the league command. Check your private configuration and connection.\n",
        };
        Io.File.stderr().writeStreamingAll(init.io, message) catch {};
        return 2;
    };
    return 0;
}

fn execute(init: std.process.Init, args: []const [:0]const u8) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const out = Io.File.stdout();
    const cmd = if (args.len == 0) "status" else args[0];
    if (eq(cmd, "--help") or eq(cmd, "help")) return out.writeStreamingAll(io, help);
    const status = eq(cmd, "status");
    const json = status and args.len == 2 and eq(args[1], "--json");
    const join = eq(cmd, "join");
    const link = eq(cmd, "link");
    const off = eq(cmd, "off");
    const unpause = eq(cmd, "resume");
    const forget = eq(cmd, "forget");
    const export_key = eq(cmd, "key");
    if (join or link) {
        if (args.len != 3 or !eq(args[2], "--public")) return error.Usage;
        if (join and !store.validName(args[1])) return error.InvalidNickname;
        if (link and !eq(args[1], "--stdin")) return error.Usage;
    } else if (unpause or export_key) {
        if (args.len != 2 or !eq(args[1], if (unpause) "--public" else "--export")) return error.Usage;
    } else if (!(off or forget or status) or (args.len > 1 and !json)) return error.Usage;
    const local_only = store.hubDisabled(init.environ_map);
    if (local_only and (join or link or unpause)) return error.HubDisabled;
    const loc = try store.path(a, init.environ_map);
    var dir = store.directory(io, loc, join or link) catch |err| switch (err) {
        error.FileNotFound => return unlinked(io, status or off, json),
        else => return err,
    };
    defer dir.close(io);
    const lock = if (!status and !export_key) try dir.createFile(io, "profile.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    }) else null;
    defer if (lock) |file| file.close(io);
    const old = try store.load(a, io, dir);
    const client = api.Client{ .io = io };
    if (join or link) {
        if (old) |p| if (p.mode != .joining or !join or !eq(args[1], p.nickname)) return error.AlreadyLinked;
        var secret: store.Key = undefined;
        defer std.crypto.secureZero(u8, &secret);
        if (link) {
            if (try Io.File.stdin().isTty(io)) return error.RedirectRequired;
            var buf: [128]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            var reader = Io.File.stdin().readerStreaming(io, &buf);
            const input = try reader.interface.allocRemaining(a, .limited(72));
            defer std.crypto.secureZero(u8, input);
            const key = std.mem.trimEnd(u8, input, "\r\n");
            if (!store.validKey(key)) return error.InvalidProfile;
            secret = key[0..69].*;
        } else {
            secret = if (old) |p| p.key[0..69].* else try store.generate(io);
            if (old == null) try store.save(io, dir, .{ .nickname = args[1], .key = &secret, .mode = .joining });
        }
        const score = if (link) try client.me(a, &secret) else client.join(a, &secret, args[1]) catch |err| {
            if (err == error.Conflict or err == error.Rejected) try store.forget(io, dir);
            return err;
        };
        try store.save(io, dir, .{ .nickname = score.nickname, .key = &secret, .mode = .enabled });
        try out.writeStreamingAll(io, "Automatic Hive credit enabled for new Myelin sessions. Back up your profile key with key --export.\n");
        return display(a, io, score, false);
    }
    var p = old orelse return unlinked(io, status or off, json);
    if (forget) {
        try store.forget(io, dir);
        return out.writeStreamingAll(io, "Local profile removed. Your website profile remains.\n");
    }
    if (export_key) {
        if (try out.isTty(io)) return error.RedirectRequired;
        try out.writeStreamingAll(io, p.key);
        return out.writeStreamingAll(io, "\n");
    }
    if (p.mode == .joining) return error.NotLinked;
    if (off) {
        p.mode = .paused;
        try store.save(io, dir, p);
        return out.writeStreamingAll(io, "Automatic Hive credit paused on this device.\n");
    }
    if (status and (local_only or p.mode == .paused)) {
        const mode: []const u8 = if (local_only) "local_only" else "paused";
        return out.writeStreamingAll(io, if (json) try std.fmt.allocPrint(a, "{{\"mode\":\"{s}\",\"nickname\":\"{s}\"}}\n", .{ mode, p.nickname }) else try std.fmt.allocPrint(a, "{s} · {s} · no league requests\n", .{ p.nickname, mode }));
    }
    const score = try client.me(a, p.key);
    if (!eq(score.nickname, p.nickname)) return error.ProfileMismatch;
    if (unpause) {
        p.mode = .enabled;
        try store.save(io, dir, p);
        try out.writeStreamingAll(io, "Automatic Hive credit enabled for new Myelin sessions.\n");
    }
    return display(a, io, score, json);
}
fn unlinked(io: Io, ok: bool, json: bool) !void {
    if (!ok) return error.NotLinked;
    try Io.File.stdout().writeStreamingAll(io, if (json) "{\"mode\":\"unlinked\"}\n" else "Contributor league off. Use join NAME --public to opt in.\n");
}
fn display(a: Allocator, io: Io, s: api.Score, json: bool) !void {
    if (json) return Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{f}\n", .{std.json.fmt(s, .{})}));
    const rank = if (s.place) |n| try std.fmt.allocPrint(a, "#{d}", .{n}) else "Unranked";
    const badges = if (s.badges.len == 0) "none yet" else try std.mem.join(a, ", ", s.badges);
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s} · {s} · {d} XP · {s}\nWins {d}  Assists {d}  Pending {d}\nBadges · {s}\nhttps://tensorfold.dev/myelin#contributors\n", .{ s.nickname, s.tier, s.points, rank, s.wins, s.assists, s.pending, badges }));
}
