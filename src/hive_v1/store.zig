//! Private user storage, URL/SSRF guards, and local outbox/manifest persistence for Canonical Hive v1.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const url_policy = @import("../core/hive_client_url.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const windows = builtin.os.tag == .windows;

pub const config_leaf = "hive-v1.json";
pub const outbox_leaf = "outbox-v1.jsonl";
pub const manifests_sub = "manifests";
pub const max_config_bytes: usize = 16 * 1024;
pub const max_outbox_bytes: usize = 512 * 1024;
pub const max_outbox_entries: usize = 64;
pub const default_interval_minutes: u32 = 30;
pub const min_interval_minutes: u32 = 5;
pub const max_interval_minutes: u32 = 1440;

pub const Mode = enum {
    off,
    fetch,
    contribute,

    pub fn parse(raw: []const u8) ?Mode {
        if (std.mem.eql(u8, raw, "off")) return .off;
        if (std.mem.eql(u8, raw, "fetch")) return .fetch;
        if (std.mem.eql(u8, raw, "contribute")) return .contribute;
        return null;
    }

    pub fn name(self: Mode) []const u8 {
        return @tagName(self);
    }
};

pub const Config = struct {
    schema: []const u8 = protocol.schema_version,
    mode: Mode = .off,
    interval_minutes: u32 = default_interval_minutes,
    chip_sku: []const u8 = "",
    last_sync_revision: u64 = 0,
    cached_winners: u64 = 0,
    cached_candidates: u64 = 0,
    submitted_count: u64 = 0,
    promoted_count: u64 = 0,
    manifest_signed: bool = false,

    pub fn deinit(self: Config, a: Allocator) void {
        if (self.chip_sku.len > 0) a.free(self.chip_sku);
    }
};

pub fn clampInterval(minutes: u32) u32 {
    return std.math.clamp(minutes, min_interval_minutes, max_interval_minutes);
}

pub fn hubDisabled(env: *const std.process.Environ.Map) bool {
    const raw = env.get("HF_HUB_OFFLINE") orelse return false;
    const s = std.mem.trim(u8, raw, " \t\r\n");
    for ([_][]const u8{ "", "false", "no", "off", "0" }) |no| if (std.ascii.eqlIgnoreCase(s, no)) return false;
    return true;
}

pub fn effectiveMode(saved: Mode, confidential: bool, local_only: bool) Mode {
    if (confidential or local_only) return .off;
    return saved;
}

pub fn configDirPath(a: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("TF_HIVE_DIR")) |override| {
        const trimmed = std.mem.trim(u8, override, " \t\r\n");
        if (trimmed.len > 0) {
            if (!std.fs.path.isAbsolute(trimmed)) return error.InvalidConfigDirectory;
            return a.dupe(u8, trimmed);
        }
    }
    const base = env.get(if (windows) "LOCALAPPDATA" else "XDG_CONFIG_HOME") orelse "";
    if (base.len > 0) {
        if (!std.fs.path.isAbsolute(base)) return error.InvalidConfigDirectory;
        return std.fs.path.join(a, &.{ base, "tf-myelin" });
    }
    const home = env.get(if (windows) "USERPROFILE" else "HOME") orelse return error.InvalidConfigDirectory;
    if (!std.fs.path.isAbsolute(home)) return error.InvalidConfigDirectory;
    return std.fs.path.join(a, &.{ home, ".config", "tf-myelin" });
}

pub fn openPrivateDir(io: Io, loc: []const u8, create: bool) !Io.Dir {
    if (create) _ = try Io.Dir.cwd().createDirPathStatus(io, loc, if (windows) .default_dir else .fromMode(0o700));
    var dir = try Io.Dir.openDirAbsolute(io, loc, .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io);
    const st = try dir.stat(io);
    if (!windows and st.permissions.toMode() & 0o077 != 0) return error.UnsafeConfig;
    return dir;
}

fn checkPrivateStat(st: Io.File.Stat, max_bytes: usize) !void {
    if (st.kind != .file or st.nlink != 1 or st.size > max_bytes) return error.UnsafeConfig;
    if (!windows and st.permissions.toMode() & 0o077 != 0) return error.UnsafeConfig;
}

fn readPrivateFile(a: Allocator, io: Io, dir: Io.Dir, name: []const u8, max_bytes: usize) !?[]u8 {
    const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    try checkPrivateStat(st, max_bytes);
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const opened = try file.stat(io);
    try checkPrivateStat(opened, max_bytes);
    const alloc_len: usize = @intCast(@min(opened.size + 1, max_bytes + 1));
    const buf = try a.alloc(u8, alloc_len);
    defer a.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    if (n > max_bytes) return error.UnsafeConfig;
    return try a.dupe(u8, buf[0..n]);
}

fn writePrivateAtomic(io: Io, dir: Io.Dir, name: []const u8, data: []const u8, max_bytes: usize) !void {
    if (data.len > max_bytes) return error.PayloadTooLarge;
    if (dir.statFile(io, name, .{ .follow_symlinks = false })) |st| {
        try checkPrivateStat(st, max_bytes);
    } else |err| if (err != error.FileNotFound) return err;
    const perms: Io.File.Permissions = if (windows) .default_file else .fromMode(0o600);
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = perms });
    defer atomic.deinit(io);
    try atomic.file.writePositionalAll(io, data, 0);
    try atomic.file.sync(io);
    if (!windows) try atomic.file.setPermissions(io, perms);
    try atomic.replace(io);
}

/// Loads Hive v1 settings from `hive-v1.json`; defaults strictly to `.off` when absent.
pub fn loadConfig(a: Allocator, io: Io, dir: Io.Dir) !Config {
    const raw = (try readPrivateFile(a, io, dir, config_leaf, max_config_bytes)) orelse return .{};
    defer a.free(raw);
    var parsed = std.json.parseFromSlice(Config, a, raw, .{
        .ignore_unknown_fields = false,
        .duplicate_field_behavior = .@"error",
    }) catch return error.InvalidConfig;
    defer parsed.deinit();
    const cfg = parsed.value;
    if (!std.mem.eql(u8, cfg.schema, protocol.schema_version)) return error.InvalidConfig;
    if (cfg.chip_sku.len > 0 and !protocol.isValidChipSku(cfg.chip_sku)) return error.InvalidConfig;
    var clean = cfg;
    clean.schema = protocol.schema_version;
    clean.chip_sku = if (cfg.chip_sku.len > 0) try a.dupe(u8, cfg.chip_sku) else "";
    clean.interval_minutes = clampInterval(cfg.interval_minutes);
    return clean;
}

pub fn saveConfig(a: Allocator, io: Io, dir: Io.Dir, cfg: Config) !void {
    if (!std.mem.eql(u8, cfg.schema, protocol.schema_version)) return error.InvalidConfig;
    if (cfg.chip_sku.len > 0 and !protocol.isValidChipSku(cfg.chip_sku)) return error.InvalidConfig;
    var clean = cfg;
    clean.interval_minutes = clampInterval(cfg.interval_minutes);
    const bytes = try std.fmt.allocPrint(a, "{f}\n", .{std.json.fmt(clean, .{})});
    defer a.free(bytes);
    try writePrivateAtomic(io, dir, config_leaf, bytes, max_config_bytes);
}

pub fn isLoopbackUrl(url: []const u8) bool {
    const rest = if (std.ascii.startsWithIgnoreCase(url, "http://")) url[7..] else return false;
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const auth = rest[0..end];
    const host = blk: {
        if (auth.len > 0 and auth[0] == '[') {
            const close = std.mem.indexOfScalar(u8, auth, ']') orelse return false;
            break :blk auth[0 .. close + 1];
        }
        const colon = std.mem.indexOfScalar(u8, auth, ':') orelse auth.len;
        break :blk auth[0..colon];
    };
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127" ++ ".0.0.1") or
        std.ascii.eqlIgnoreCase(host, "[::1]");
}

pub fn validHubUrl(raw: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    if (trimmed.len == 0 or trimmed.len > url_policy.max_bytes) return false;
    if (std.mem.indexOfAny(u8, trimmed, "?#") != null) return false;
    return url_policy.allowed(trimmed);
}

/// Resolves the Hive v1 hub origin (`TF_HIVE_URL` override or default `https://tensorfold.dev`).
pub fn resolveHubUrl(a: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("TF_HIVE_URL")) |raw| {
        const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
        if (trimmed.len > 0) {
            if (!validHubUrl(trimmed)) return error.InvalidHubUrl;
            return a.dupe(u8, trimmed);
        }
    }
    return a.dupe(u8, protocol.default_origin);
}

/// Resolves the expected Ed25519 manifest public key hex (`TF_HIVE_PUBKEY` or pinned production key).
pub fn resolvePubkeyHex(a: Allocator, env: *const std.process.Environ.Map, hub_url: []const u8) !?[]const u8 {
    if (env.get("TF_HIVE_PUBKEY")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            if (!protocol.isValidSha256Hex(trimmed)) return error.InvalidPublicKey;
            var raw_bytes: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&raw_bytes, trimmed) catch return error.InvalidPublicKey;
            if (std.mem.allEqual(u8, &raw_bytes, 0)) return error.InvalidPublicKey;
            return try a.dupe(u8, trimmed);
        }
    }
    if (std.ascii.eqlIgnoreCase(hub_url, protocol.default_origin)) {
        return try a.dupe(u8, protocol.live_manifest_pubkey_hex);
    }
    return null;
}

pub fn detectHostChipSku(a: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("TF_HIVE_CHIP")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            if (!protocol.isValidChipSku(trimmed)) return error.InvalidChipSku;
            return a.dupe(u8, trimmed);
        }
    }
    const fallback: []const u8 = switch (builtin.os.tag) {
        .macos => "apple-silicon",
        .linux => if (builtin.cpu.arch == .aarch64) "linux-aarch64" else "linux-x86_64",
        .windows => "windows-x86_64",
        else => "generic-host",
    };
    return a.dupe(u8, fallback);
}

const OutboxLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    remaining: usize = max_outbox_entries,

    fn next(self: *OutboxLines, a: Allocator) ?[]const u8 {
        if (self.remaining == 0) return null;
        while (self.lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            _ = protocol.validateSubmissionJson(arena.allocator(), trimmed) catch continue;
            self.remaining -= 1;
            return trimmed;
        }
        return null;
    }
};

pub fn readOutbox(a: Allocator, io: Io, dir: Io.Dir) ![][]const u8 {
    const raw = (try readPrivateFile(a, io, dir, outbox_leaf, max_outbox_bytes)) orelse return &.{};
    defer a.free(raw);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |item| a.free(item);
        list.deinit(a);
    }
    var entries = OutboxLines{ .lines = std.mem.splitScalar(u8, raw, '\n') };
    while (entries.next(a)) |entry| {
        const copy = try a.dupe(u8, entry);
        errdefer a.free(copy);
        try list.append(a, copy);
    }
    return list.toOwnedSlice(a);
}

pub fn writeOutbox(a: Allocator, io: Io, dir: Io.Dir, entries: []const []const u8) !void {
    if (entries.len == 0) {
        dir.deleteFile(io, outbox_leaf) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const limit = @min(entries.len, max_outbox_entries);
    for (entries[0..limit]) |entry| {
        try out.writer.writeAll(entry);
        try out.writer.writeByte('\n');
    }
    try writePrivateAtomic(io, dir, outbox_leaf, out.written(), max_outbox_bytes);
}

/// Validates and enqueues a 0-ULP zero-logs Hive v1 submission into `outbox-v1.jsonl` (deduplicated by id).
pub fn appendOutbox(a: Allocator, io: Io, dir: Io.Dir, payload_json: []const u8) !void {
    const trimmed = std.mem.trim(u8, payload_json, " \t\r\n");
    var check_arena = std.heap.ArenaAllocator.init(a);
    defer check_arena.deinit();
    const incoming = try protocol.validateSubmissionJson(check_arena.allocator(), trimmed);
    const existing = try readOutbox(a, io, dir);
    defer {
        for (existing) |item| a.free(item);
        a.free(existing);
    }
    var next: std.ArrayList([]const u8) = .empty;
    defer next.deinit(a);
    for (existing) |item| {
        var item_arena = std.heap.ArenaAllocator.init(a);
        defer item_arena.deinit();
        const parsed = protocol.validateSubmissionJson(item_arena.allocator(), item) catch continue;
        if (std.mem.eql(u8, &parsed.id, &incoming.id)) continue;
        try next.append(a, item);
    }
    if (next.items.len >= max_outbox_entries) {
        _ = next.orderedRemove(0);
    }
    try next.append(a, trimmed);
    try writeOutbox(a, io, dir, next.items);
}

/// Advisory local telemetry only; never authority to submit, discard, or sync.
/// Uses the same private-file checks and valid-row cap as readOutbox, without
/// allocating the returned row copies. Under resource pressure, unreadable files
/// yield zero and validator failures may omit rows, so this is not a proof that
/// the outbox is empty or that its rows can all be materialized. A count can
/// succeed even when readOutbox cannot allocate its owned copies.
pub fn countOutbox(a: Allocator, io: Io, dir: Io.Dir) usize {
    const raw = (readPrivateFile(a, io, dir, outbox_leaf, max_outbox_bytes) catch return 0) orelse return 0;
    defer a.free(raw);
    var entries = OutboxLines{ .lines = std.mem.splitScalar(u8, raw, '\n') };
    while (entries.next(a)) |_| {}
    return max_outbox_entries - entries.remaining;
}

pub fn saveManifest(a: Allocator, io: Io, dir: Io.Dir, chip_sku: []const u8, raw_json: []const u8) !void {
    if (!protocol.isValidChipSku(chip_sku)) return error.InvalidChipSku;
    _ = try dir.createDirPathStatus(io, manifests_sub, if (windows) .default_dir else .fromMode(0o700));
    var sub = try dir.openDir(io, manifests_sub, .{ .follow_symlinks = false });
    defer sub.close(io);
    const st = try sub.stat(io);
    if (!windows and st.permissions.toMode() & 0o077 != 0) return error.UnsafeConfig;
    const leaf = try std.fmt.allocPrint(a, "{s}.json", .{chip_sku});
    defer a.free(leaf);
    try writePrivateAtomic(io, sub, leaf, raw_json, protocol.max_manifest_bytes);
}

pub fn loadManifest(a: Allocator, io: Io, dir: Io.Dir, chip_sku: []const u8) !?[]u8 {
    if (!protocol.isValidChipSku(chip_sku)) return error.InvalidChipSku;
    var sub = dir.openDir(io, manifests_sub, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer sub.close(io);
    const leaf = try std.fmt.allocPrint(a, "{s}.json", .{chip_sku});
    defer a.free(leaf);
    return readPrivateFile(a, io, sub, leaf, protocol.max_manifest_bytes);
}

/// Builds an Environ.Map containing only the allowlisted Hive path/origin variables from the process environment.
pub fn envFromProcess(a: Allocator) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(a);
    errdefer map.deinit();
    const names = [_][:0]const u8{
        "HOME",           "USERPROFILE", "XDG_CONFIG_HOME", "LOCALAPPDATA",
        "TF_HIVE_DIR",    "TF_HIVE_URL", "TF_HIVE_PUBKEY",  "TF_HIVE_CHIP",
        "HF_HUB_OFFLINE",
    };
    for (names) |name| {
        if (std.c.getenv(name.ptr)) |val| {
            try map.put(name, std.mem.span(val));
        }
    }
    return map;
}
