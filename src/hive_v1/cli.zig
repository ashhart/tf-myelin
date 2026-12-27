//! Unified `tensorfold settings hive` CLI: canonical zero-logs Hive v1 + optional contributor league.
const std = @import("std");
const protocol = @import("protocol.zig");
const store = @import("store.zig");
const sync_ops = @import("sync_ops.zig");
const league_cli = @import("../league/cli.zig");
const league_profile = @import("../league/profile.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const help =
    \\Myelin Hive (tensorfold.myelin.hive.v1) · 100% off by default, strict zero-logs
    \\
    \\usage: tensorfold settings hive <command> [options]
    \\
    \\commands:
    \\  status [--chip SKU] [--json]               Show current mode, cached manifest, and outbox state
    \\  contribute [--chip SKU] [--no-sync] [--json]
    \\                                             Fetch verified schedules and share 0-ULP wins anonymously
    \\  fetch [--chip SKU] [--no-sync] [--json]    Receive verified schedules without sharing results
    \\  sync [--chip SKU] [--json]                 Run one sync pass using your selected mode
    \\  off [--json]                               Stop fetching and sharing (also pauses league credit)
    \\  interval <minutes> [--json]                Set sync interval in minutes (5..1440)
    \\  help                                       Show this help
    \\
    \\optional contributor league:
    \\  join (interactive) | join NAME --public | score [--json]
    \\  link --stdin --public | resume --public | key --export | forget
    \\
    \\environment:
    \\  TF_HIVE_URL       Hub origin override (default https://tensorfold.dev; loopback HTTP allowed)
    \\  TF_HIVE_PUBKEY    Override pinned 64-hex Ed25519 manifest public key for staging/mock hubs
    \\  TF_HIVE_CHIP      Override detected canonical chip_sku
    \\  HF_HUB_OFFLINE=1  Blocks all Hive network requests
    \\
;

const Action = enum { help, status, contribute, fetch, sync, off, interval };

const Parsed = struct {
    action: Action,
    chip_sku: ?[]const u8 = null,
    interval_minutes: ?u32 = null,
    no_sync: bool = false,
    json: bool = false,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isLeagueSubcommand(cmd: []const u8) bool {
    return eq(cmd, "score") or eq(cmd, "join") or eq(cmd, "link") or eq(cmd, "resume") or eq(cmd, "key") or eq(cmd, "forget");
}

fn parseArgs(args: []const []const u8) !Parsed {
    if (args.len == 0) return .{ .action = .status };
    const sub = args[0];
    if (eq(sub, "help") or eq(sub, "--help") or eq(sub, "-h")) return .{ .action = .help };
    var out: Parsed = .{ .action = .status };
    var i: usize = 1;
    if (eq(sub, "status")) {
        out.action = .status;
    } else if (eq(sub, "contribute")) {
        out.action = .contribute;
    } else if (eq(sub, "fetch")) {
        out.action = .fetch;
    } else if (eq(sub, "sync")) {
        out.action = .sync;
    } else if (eq(sub, "off")) {
        out.action = .off;
    } else if (eq(sub, "interval")) {
        if (i >= args.len) return error.Usage;
        const mins = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidInterval;
        if (mins < store.min_interval_minutes or mins > store.max_interval_minutes) return error.InvalidInterval;
        out.action = .interval;
        out.interval_minutes = mins;
        i += 1;
    } else {
        return error.Usage;
    }
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (eq(flag, "--json")) {
            out.json = true;
        } else if (eq(flag, "--no-sync") and (out.action == .contribute or out.action == .fetch)) {
            out.no_sync = true;
        } else if (eq(flag, "--chip") and (out.action == .status or out.action == .contribute or out.action == .fetch or out.action == .sync)) {
            if (i + 1 >= args.len) return error.Usage;
            i += 1;
            if (!protocol.isValidChipSku(args[i])) return error.InvalidChipSku;
            out.chip_sku = args[i];
        } else if (eq(flag, "--help") or eq(flag, "-h")) {
            out.action = .help;
        } else {
            return error.Usage;
        }
    }
    return out;
}

/// Dispatches `tensorfold settings hive ...` from process argv; returns null for non-settings commands.
pub fn dispatch(init: std.process.Init, argv: []const [:0]const u8) ?u8 {
    if (argv.len < 2 or !eq(argv[1], "settings")) return null;
    if (argv.len == 2 or eq(argv[2], "--help") or eq(argv[2], "-h") or eq(argv[2], "help")) {
        Io.File.stdout().writeStreamingAll(init.io, help) catch {};
        return if (argv.len == 2) 2 else 0;
    }
    if (!eq(argv[2], "hive")) {
        Io.File.stderr().writeStreamingAll(init.io, "tensorfold settings: unknown topic; expected `hive`\n") catch {};
        return 2;
    }
    return run(init, argv[3..]);
}

pub fn run(init: std.process.Init, args: []const [:0]const u8) u8 {
    if (args.len >= 1 and isLeagueSubcommand(args[0])) return league_cli.run(init, args);
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writer(init.io, &out_buf);
    var err = Io.File.stderr().writer(init.io, &err_buf);
    const plain = init.arena.allocator().alloc([]const u8, args.len) catch return 2;
    for (args, 0..) |arg, idx| plain[idx] = arg;
    const code = runWithWriters(init.arena.allocator(), init.io, init.environ_map, plain, &out.interface, &err.interface);
    out.interface.flush() catch {};
    err.interface.flush() catch {};
    return code;
}

/// Core testable entrypoint accepting plain slices, custom environment map, and captured writers.
pub fn runWithWriters(
    a: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    out: *Io.Writer,
    err_w: *Io.Writer,
) u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    execute(arena.allocator(), io, env, args, out) catch |e| {
        const msg: []const u8 = switch (e) {
            error.Usage => help,
            error.InvalidChipSku => "error: invalid chip_sku; expected [a-z0-9][a-z0-9_-]{2,63}\n",
            error.InvalidInterval => "error: interval must be an integer between 5 and 1440 minutes\n",
            error.InvalidHubUrl, error.UrlRefused => "error: invalid TF_HIVE_URL; expected public HTTPS or loopback HTTP\n",
            error.InvalidPublicKey => "error: invalid TF_HIVE_PUBKEY; expected 64 lowercase hex characters\n",
            error.HubDisabled => "error: HF_HUB_OFFLINE is set; Hive network requests are blocked\n",
            error.HiveOff => "Hive is off. Run `tensorfold settings hive fetch` or `tensorfold settings hive contribute` first.\n",
            error.UnsafeConfig, error.InvalidConfig => "error: Hive configuration file or directory is unsafe or corrupt\n",
            error.InvalidConfigDirectory => "error: cannot resolve private config directory; check HOME or XDG_CONFIG_HOME\n",
            error.SignatureInvalid, error.UnsignedManifest, error.PublicKeyMismatch => "error: manifest Ed25519 signature verification failed (refused)\n",
            error.RollbackRevision => "error: manifest revision rollback detected (refused)\n",
            error.ScheduleIdMismatch, error.InvalidManifest => "error: manifest payload integrity verification failed (refused)\n",
            error.RedirectRefused => "error: unexpected HTTP redirect refused by zero-logs policy\n",
            error.Timeout, error.HubUnavailable => "error: Hive hub unavailable; retry later\n",
            error.RateLimited => "error: Hive hub rate-limited request; retry later\n",
            else => "error: Hive command failed\n",
        };
        err_w.writeAll(msg) catch {};
        return 2;
    };
    return 0;
}

fn execute(
    a: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    out: *Io.Writer,
) !void {
    const parsed = try parseArgs(args);
    if (parsed.action == .help) return out.writeAll(help);

    const local_only = store.hubDisabled(env);
    const hub_url = try store.resolveHubUrl(a, env);
    const loc = try store.configDirPath(a, env);

    switch (parsed.action) {
        .help => unreachable,
        .status => {
            var cfg: store.Config = .{};
            var outbox_pending: usize = 0;
            var league_mode: []const u8 = "unlinked";
            var league_nick: ?[]const u8 = null;
            if (store.openPrivateDir(io, loc, false)) |dir_val| {
                var dir = dir_val;
                defer dir.close(io);
                cfg = try store.loadConfig(a, io, dir);
                outbox_pending = store.countOutbox(a, io, dir);
                if (league_profile.load(a, io, dir) catch null) |lp| {
                    league_mode = @tagName(lp.mode);
                    league_nick = lp.nickname;
                }
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            const chip = parsed.chip_sku orelse if (cfg.chip_sku.len > 0) cfg.chip_sku else try store.detectHostChipSku(a, env);
            const eff = store.effectiveMode(cfg.mode, false, local_only);
            try writeStatus(a, out, parsed.json, cfg, eff, local_only, hub_url, chip, outbox_pending, league_mode, league_nick);
        },
        .off => {
            if (store.openPrivateDir(io, loc, true)) |dir_val| {
                var dir = dir_val;
                defer dir.close(io);
                const lock = try league_profile.lock(io, dir);
                defer lock.close(io);
                var cfg = store.loadConfig(a, io, dir) catch store.Config{};
                cfg.mode = .off;
                try store.saveConfig(a, io, dir, cfg);
                if (league_profile.load(a, io, dir) catch null) |lp| {
                    if (lp.mode == .enabled) {
                        var paused = lp;
                        paused.mode = .paused;
                        try league_profile.save(io, dir, paused);
                    }
                }
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            if (parsed.json) {
                try out.print("{f}\n", .{std.json.fmt(.{
                    .schema = protocol.schema_version,
                    .mode = "off",
                    .fetch = false,
                    .push = false,
                }, .{})});
            } else {
                try out.writeAll("Myelin Hive is off (fetch: off, push: off).\n");
            }
        },
        .interval => {
            var dir = try store.openPrivateDir(io, loc, true);
            defer dir.close(io);
            var cfg = try store.loadConfig(a, io, dir);
            cfg.interval_minutes = store.clampInterval(parsed.interval_minutes.?);
            try store.saveConfig(a, io, dir, cfg);
            if (parsed.json) {
                try out.print("{f}\n", .{std.json.fmt(.{
                    .schema = protocol.schema_version,
                    .mode = cfg.mode.name(),
                    .interval_minutes = cfg.interval_minutes,
                }, .{})});
            } else {
                try out.print("Myelin Hive sync interval set to {d} minutes (mode: {s}).\n", .{ cfg.interval_minutes, cfg.mode.name() });
            }
        },
        .fetch, .contribute => {
            if (local_only) return error.HubDisabled;
            const target_mode: store.Mode = if (parsed.action == .contribute) .contribute else .fetch;
            const chip = parsed.chip_sku orelse try store.detectHostChipSku(a, env);
            var dir = try store.openPrivateDir(io, loc, true);
            defer dir.close(io);
            var cfg = try store.loadConfig(a, io, dir);
            cfg.mode = target_mode;
            cfg.chip_sku = chip;
            if (parsed.no_sync) {
                try store.saveConfig(a, io, dir, cfg);
                try writeModeSet(out, parsed.json, cfg, hub_url);
                return;
            }
            const res = try sync_ops.runSync(a, io, env, dir, &cfg, chip, true);
            try writeSyncOutcome(out, parsed.json, res);
        },
        .sync => {
            if (local_only) return error.HubDisabled;
            var dir = store.openPrivateDir(io, loc, false) catch |err| switch (err) {
                error.FileNotFound => return error.HiveOff,
                else => return err,
            };
            defer dir.close(io);
            var cfg = try store.loadConfig(a, io, dir);
            if (cfg.mode == .off) return error.HiveOff;
            const res = try sync_ops.runSync(a, io, env, dir, &cfg, parsed.chip_sku, false);
            try writeSyncOutcome(out, parsed.json, res);
        },
    }
}

fn writeModeSet(out: *Io.Writer, as_json: bool, cfg: store.Config, hub_url: []const u8) !void {
    if (as_json) {
        try out.print("{f}\n", .{std.json.fmt(.{
            .schema = protocol.schema_version,
            .mode = cfg.mode.name(),
            .fetch = cfg.mode != .off,
            .push = cfg.mode == .contribute,
            .chip_sku = cfg.chip_sku,
            .hub_url = hub_url,
            .synced = false,
        }, .{})});
        return;
    }
    try out.print(
        "Myelin Hive mode set to {s} (fetch: {s}, push: {s}, chip: {s}).\n",
        .{ cfg.mode.name(), if (cfg.mode != .off) "on" else "off", if (cfg.mode == .contribute) "on" else "off", cfg.chip_sku },
    );
}

fn writeSyncOutcome(out: *Io.Writer, as_json: bool, res: sync_ops.SyncOutcome) !void {
    if (as_json) {
        try out.print("{f}\n", .{std.json.fmt(.{
            .schema = protocol.schema_version,
            .mode = res.mode.name(),
            .fetch = res.mode != .off,
            .push = res.mode == .contribute,
            .chip_sku = res.chip_sku,
            .hub_url = res.hub_url,
            .submitted = res.submitted,
            .promoted = res.promoted,
            .rejected = res.rejected,
            .outbox_remaining = res.outbox_remaining,
            .manifest_revision = res.manifest_revision,
            .winners = res.winners,
            .candidates = res.candidates,
            .manifest_signed = res.signed,
            .summary = .{
                .chips = res.summary_chips,
                .stable_schedules = res.summary_stable,
                .pending_candidates = res.summary_pending,
            },
        }, .{})});
        return;
    }
    try out.print(
        "Myelin Hive sync complete ({s}, chip: {s})\n" ++
            "  submitted: {d} (promoted: {d}, outbox_remaining: {d})\n" ++
            "  manifest: rev {d}, winners: {d}, candidates: {d}, signed: {s}\n" ++
            "  network: chips {d}, verified {d}, pending {d}\n",
        .{
            res.mode.name(),                 res.chip_sku,
            res.submitted,                   res.promoted,
            res.outbox_remaining,            res.manifest_revision,
            res.winners,                     res.candidates,
            if (res.signed) "yes" else "no", res.summary_chips,
            res.summary_stable,              res.summary_pending,
        },
    );
}

fn writeStatus(
    _: Allocator,
    out: *Io.Writer,
    as_json: bool,
    cfg: store.Config,
    eff: store.Mode,
    local_only: bool,
    hub_url: []const u8,
    chip_sku: []const u8,
    outbox_pending: usize,
    league_mode: []const u8,
    league_nick: ?[]const u8,
) !void {
    const fetch_on = eff != .off;
    const push_on = eff == .contribute;
    if (as_json) {
        try out.print("{f}\n", .{std.json.fmt(.{
            .schema = protocol.schema_version,
            .mode = cfg.mode.name(),
            .effective_mode = eff.name(),
            .fetch = fetch_on,
            .push = push_on,
            .local_only = local_only,
            .hub_url = hub_url,
            .chip_sku = chip_sku,
            .interval_minutes = cfg.interval_minutes,
            .outbox_pending = outbox_pending,
            .last_sync_revision = cfg.last_sync_revision,
            .cached_winners = cfg.cached_winners,
            .cached_candidates = cfg.cached_candidates,
            .submitted_count = cfg.submitted_count,
            .promoted_count = cfg.promoted_count,
            .manifest_signed = cfg.manifest_signed,
            .league_mode = league_mode,
            .league_nickname = league_nick,
        }, .{})});
        return;
    }
    try out.print(
        "Myelin Hive ({s})\n" ++
            "  mode: {s} (effective: {s}, fetch: {s}, push: {s})\n" ++
            "  hub: {s}\n" ++
            "  chip_sku: {s}\n" ++
            "  interval_minutes: {d}\n" ++
            "  outbox_pending: {d}\n" ++
            "  cached_manifest: rev {d}, winners {d}, candidates {d}, signed {s}\n" ++
            "  totals: submitted {d}, promoted {d}\n" ++
            "  league: {s}\n",
        .{
            protocol.schema_version,
            cfg.mode.name(),
            eff.name(),
            if (fetch_on) "on" else "off",
            if (push_on) "on" else "off",
            hub_url,
            chip_sku,
            cfg.interval_minutes,
            outbox_pending,
            cfg.last_sync_revision,
            cfg.cached_winners,
            cfg.cached_candidates,
            if (cfg.manifest_signed) "yes" else "no",
            cfg.submitted_count,
            cfg.promoted_count,
            league_nick orelse league_mode,
        },
    );
}
