//! Canonical Hive v1 sync engine: strict zero-logs submit drain + Ed25519-verified manifest fetch.
const std = @import("std");
const protocol = @import("protocol.zig");
const store = @import("store.zig");
const client_mod = @import("client.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const SyncOutcome = struct {
    mode: store.Mode,
    chip_sku: []const u8,
    hub_url: []const u8,
    submitted: u64 = 0,
    promoted: u64 = 0,
    rejected: u64 = 0,
    outbox_remaining: usize = 0,
    manifest_revision: u64 = 0,
    winners: usize = 0,
    candidates: usize = 0,
    signed: bool = false,
    summary_chips: u64 = 0,
    summary_stable: u64 = 0,
    summary_pending: u64 = 0,
};

/// Runs one canonical Hive v1 sync pass under the persisted mode (fetch-only or contribute).
pub fn runSync(
    a: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    dir: Io.Dir,
    cfg: *store.Config,
    chip_override: ?[]const u8,
    check_policy: bool,
) !SyncOutcome {
    if (store.hubDisabled(env)) return error.HubDisabled;
    if (cfg.mode == .off) return error.HiveOff;
    const chip = if (chip_override) |c| blk: {
        if (!protocol.isValidChipSku(c)) return error.InvalidChipSku;
        break :blk try a.dupe(u8, c);
    } else if (cfg.chip_sku.len > 0)
        try a.dupe(u8, cfg.chip_sku)
    else
        try store.detectHostChipSku(a, env);

    const hub_url = try store.resolveHubUrl(a, env);
    const pubkey_hex = try store.resolvePubkeyHex(a, env, hub_url);
    const cli = client_mod.Client{ .io = io, .hub_url = hub_url };
    if (check_policy) _ = try cli.fetchPolicy(a);

    var outcome: SyncOutcome = .{
        .mode = cfg.mode,
        .chip_sku = chip,
        .hub_url = hub_url,
    };

    if (cfg.mode == .contribute) {
        const entries = try store.readOutbox(a, io, dir);
        defer {
            for (entries) |item| a.free(item);
            a.free(entries);
        }
        var remaining: std.ArrayList([]const u8) = .empty;
        defer remaining.deinit(a);
        var transient_err: ?anyerror = null;
        for (entries, 0..) |entry, idx| {
            const receipt = cli.submitSchedule(a, entry) catch |err| switch (err) {
                error.Rejected, error.Conflict, error.NotBitExact, error.UnexpectedField, error.InsufficientGain => {
                    outcome.rejected += 1;
                    continue;
                },
                else => {
                    for (entries[idx..]) |rest| try remaining.append(a, rest);
                    transient_err = err;
                    break;
                },
            };
            outcome.submitted += 1;
            cfg.submitted_count += 1;
            if (receipt.promoted) {
                outcome.promoted += 1;
                cfg.promoted_count += 1;
            }
        }
        try store.writeOutbox(a, io, dir, remaining.items);
        outcome.outbox_remaining = remaining.items.len;
        if (transient_err) |err| {
            cfg.chip_sku = chip;
            try store.saveConfig(a, io, dir, cfg.*);
            return err;
        }
    } else {
        outcome.outbox_remaining = store.countOutbox(a, io, dir);
    }

    const min_rev: u64 = if (std.mem.eql(u8, cfg.chip_sku, chip)) cfg.last_sync_revision else 0;
    const fetched = try cli.fetchChipManifest(a, chip, pubkey_hex, min_rev);
    defer a.free(fetched.raw_json);
    try store.saveManifest(a, io, dir, chip, fetched.raw_json);

    const summary = try cli.fetchSummary(a);
    outcome.manifest_revision = fetched.verified.revision;
    outcome.winners = fetched.verified.winner_count;
    outcome.candidates = fetched.verified.candidate_count;
    outcome.signed = fetched.verified.signed;
    outcome.summary_chips = summary.chips;
    outcome.summary_stable = summary.stable_schedules;
    outcome.summary_pending = summary.pending_candidates;

    cfg.chip_sku = chip;
    cfg.last_sync_revision = fetched.verified.revision;
    cfg.cached_winners = fetched.verified.winner_count;
    cfg.cached_candidates = fetched.verified.candidate_count;
    cfg.manifest_signed = fetched.verified.signed;
    try store.saveConfig(a, io, dir, cfg.*);
    return outcome;
}
