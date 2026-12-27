//! Package root for Canonical Myelin Hive v1 (`tensorfold.myelin.hive.v1`).
pub const protocol = @import("hive_v1/protocol.zig");
pub const store = @import("hive_v1/store.zig");
pub const client = @import("hive_v1/client.zig");
pub const sync_ops = @import("hive_v1/sync_ops.zig");
pub const cli = @import("hive_v1/cli.zig");
pub const reporter = @import("hive_v1/reporter.zig");
pub const league = @import("league/root.zig");

pub const dispatch = cli.dispatch;
pub const run = cli.run;
pub const runWithWriters = cli.runWithWriters;
pub const start = reporter.start;
pub const stop = reporter.stop;
pub const active = reporter.active;
pub const witness = reporter.witness;
pub const promoted = reporter.promoted;

/// Called only after a Myelin API has actually been attached to a foreground server.
pub fn firstRun(init: @import("std").process.Init, confidential: bool) void {
    const invite = @import("league/invite.zig");
    if (confidential or store.hubDisabled(init.environ_map) or reporter.active()) return;
    if (init.environ_map.get("TF_HIVE_DIR") != null or init.environ_map.get("TF_HIVE_URL") != null) return;
    if (!invite.interactive(init.io, init.environ_map)) return;
    if (invite.prompt(init, true) catch return) league.start(init, confidential);
}
