//! Separate, user-private storage. No key in regular Hive config, server status or arguments.
const std = @import("std");
const Io = std.Io;
const windows = @import("builtin").os.tag == .windows;
const leaf = "league-v1.json";
pub const Key = [69]u8;
pub const Mode = enum { joining, enabled, paused };
pub const Profile = struct {
    nickname: []const u8,
    key: []const u8,
    mode: Mode,
};

pub fn validName(s: []const u8) bool {
    if (s.len < 3 or s.len > 18 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub fn validKey(s: []const u8) bool {
    if (s.len != 69 or !std.mem.startsWith(u8, s, "hive_")) return false;
    for (s[5..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn generate(io: Io) !Key {
    var bytes: [32]u8 = undefined;
    try io.randomSecure(&bytes);
    defer std.crypto.secureZero(u8, &bytes);
    return "hive_".* ++ std.fmt.bytesToHex(bytes, .lower);
}

pub fn hubDisabled(env: *const std.process.Environ.Map) bool {
    const raw = env.get("HF_HUB_OFFLINE") orelse return false;
    const s = std.mem.trim(u8, raw, " \t\r\n");
    for ([_][]const u8{ "", "false", "no", "off", "0" }) |no| if (std.ascii.eqlIgnoreCase(s, no)) return false;
    return true;
}

pub fn path(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const base = env.get(if (windows) "LOCALAPPDATA" else "XDG_CONFIG_HOME") orelse "";
    if (base.len > 0) {
        if (!std.fs.path.isAbsolute(base)) return error.InvalidConfigDirectory;
        return std.fs.path.join(a, &.{ base, "tf-myelin" });
    }
    const home = env.get(if (windows) "USERPROFILE" else "HOME") orelse return error.InvalidConfigDirectory;
    if (!std.fs.path.isAbsolute(home)) return error.InvalidConfigDirectory;
    return std.fs.path.join(a, &.{ home, ".config", "tf-myelin" });
}

pub fn directory(io: Io, loc: []const u8, create: bool) !Io.Dir {
    if (create) _ = try Io.Dir.cwd().createDirPathStatus(io, loc, if (windows) .default_dir else .fromMode(0o700));
    var dir = try Io.Dir.openDirAbsolute(io, loc, .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io);
    const stat = try dir.stat(io);
    if (!windows and stat.permissions.toMode() & 0o077 != 0) return error.UnsafeProfile;
    return dir;
}

fn private(stat: Io.File.Stat) !void {
    if (stat.kind != .file or stat.nlink != 1 or stat.size > 512) return error.UnsafeProfile;
    if (!windows and stat.permissions.toMode() & 0o077 != 0) return error.UnsafeProfile;
}

// The caller owns the arena backing the returned fields.
pub fn load(a: std.mem.Allocator, io: Io, dir: Io.Dir) !?Profile {
    const stat = dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    try private(stat);
    const file = try dir.openFile(io, leaf, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    try private(try file.stat(io));
    var buf: [513]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const n = try file.readPositionalAll(io, &buf, 0);
    if (n == 0 or n > 512) return error.InvalidProfile;
    const p = std.json.parseFromSliceLeaky(Profile, a, buf[0..n], .{ .allocate = .alloc_always }) catch return error.InvalidProfile;
    if (!validName(p.nickname) or !validKey(p.key)) return error.InvalidProfile;
    return p;
}

pub fn save(io: Io, dir: Io.Dir, p: Profile) !void {
    if (!validKey(p.key) or !validName(p.nickname)) return error.InvalidProfile;
    if (dir.statFile(io, leaf, .{ .follow_symlinks = false })) |st| try private(st) else |err| if (err != error.FileNotFound) return err;
    const perms: Io.File.Permissions = if (windows) .default_file else .fromMode(0o600);
    var atomic = try dir.createFileAtomic(io, leaf, .{ .replace = true, .permissions = perms });
    defer atomic.deinit(io);
    var buf: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const bytes = try std.fmt.bufPrint(&buf, "{f}\n", .{std.json.fmt(p, .{})});
    try atomic.file.writePositionalAll(io, bytes, 0);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

pub fn lock(io: Io, dir: Io.Dir) !Io.File {
    return dir.createFile(io, "profile.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = if (windows) .default_file else .fromMode(0o600),
    });
}

pub fn forget(io: Io, dir: Io.Dir) !void {
    try dir.deleteFile(io, leaf);
}
