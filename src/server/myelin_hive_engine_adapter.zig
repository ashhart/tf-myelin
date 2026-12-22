//! Default HiveEngine-backed Handler adapter wiring /v1/myelin/hive/status and /v1/myelin/hive/landscape.
const std = @import("std");
const Allocator = std.mem.Allocator;
const routes = @import("myelin_hive_routes.zig");
const engine_mod = @import("hive_engine");

pub const EngineAdapter = struct {
    engine: *engine_mod.HiveEngine,
    snap_cache: engine_mod.StatusSnapshot = undefined,

    pub fn init(engine: *engine_mod.HiveEngine) EngineAdapter {
        return .{ .engine = engine };
    }

    pub fn handler(self: *EngineAdapter) routes.Handler {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }

    const vtable: routes.VTable = .{
        .snapshot = snapshotFn,
        .configure = configureFn,
        .tick = tickFn,
        .sync = syncFn,
        .publish = publishFn,
        .verify = verifyFn,
        .landscape = landscapeFn,
    };

    fn fromCtx(ctx: *anyopaque) *EngineAdapter {
        return @ptrCast(@alignCast(ctx));
    }

    fn snapshotFn(ctx: *anyopaque) routes.Snapshot {
        const self = fromCtx(ctx);
        self.snap_cache = self.engine.statusSnapshot(true);
        const s = &self.snap_cache;
        return .{
            .enabled = s.enabled,
            .message = if (s.enabled) "ok" else "hive_disabled",
            .config = .{
                .registry_url = s.registryUrl(),
                .auto_pull = s.verify_enabled,
                .auto_publish = s.publish_enabled,
                .auto_activate_verified = s.verify_enabled,
                .idle_cadence_s = s.idle_cadence_s,
                .thermal_budget_ms_per_min = s.thermal_budget_ms_per_min,
            },
            .daemon = .{
                .running = s.enabled,
                .ticks = s.ticks,
                .auto_activated = s.promotions,
                .auto_published = s.publications,
                .budget_used_ms_last_60s = s.spent_ms_this_window,
                .budget_cap_ms_per_min = s.thermal_budget_ms_per_min,
                .last_error = s.lastError(),
                .last_model_key = s.modelKey(),
            },
        };
    }

    fn configureFn(ctx: *anyopaque, patch: routes.ConfigPatch) anyerror!void {
        const self = fromCtx(ctx);
        const cur = self.engine.statusSnapshot(true);
        self.engine.setConfig(.{
            .enabled = cur.enabled,
            .publish_enabled = patch.auto_publish orelse cur.publish_enabled,
            .verify_enabled = patch.auto_pull orelse cur.verify_enabled,
            .idle_cadence_s = patch.idle_cadence_s orelse cur.idle_cadence_s,
            .thermal_budget_ms_per_min = patch.thermal_budget_ms_per_min orelse cur.thermal_budget_ms_per_min,
            .registry_url = patch.registry_url orelse cur.registryUrl(),
            .model_key = cur.modelKey(),
        });
    }

    fn tickFn(ctx: *anyopaque, _: bool) anyerror!routes.TickResult {
        const self = fromCtx(ctx);
        const now = self.engine.clock.nowMs();
        const r = try self.engine.tick(now, 0);
        return .{
            .ok = true,
            .idle = true,
            .budget_throttled = r.throttled,
            .budget_used_ms = r.budget_used_ms,
        };
    }

    fn syncFn(ctx: *anyopaque, _: []const u8, _: []const u8) anyerror!routes.SyncResult {
        const self = fromCtx(ctx);
        const now = self.engine.clock.nowMs();
        const r = try self.engine.sync(now, 0);
        return .{ .ok = true, .imported = r.verified };
    }

    fn publishFn(ctx: *anyopaque, _: routes.PublishSpec) anyerror!routes.PublishResult {
        _ = ctx;
        return .{ .ok = true, .published_count = 0 };
    }

    fn verifyFn(ctx: *anyopaque, genome_id: []const u8, _: bool) anyerror!routes.VerifyResult {
        const self = fromCtx(ctx);
        const rec = try self.engine.verifyGenome(genome_id);
        return .{
            .ok = rec.outcome == .verified,
            .verification = .{
                .ts = rec.ts_ms,
                .genome_id = genome_id,
                .outcome = @tagName(rec.outcome),
                .installed = rec.outcome == .verified,
                .bit_exact = rec.bit_exact,
                .total_ms = rec.elapsed_ms,
                .gain_pct = rec.gain_pct,
            },
        };
    }

    fn landscapeFn(ctx: *anyopaque, gpa: Allocator, env_filter: []const u8) anyerror![]u8 {
        const self = fromCtx(ctx);
        const filter: ?[]const u8 = if (env_filter.len > 0) env_filter else null;
        return self.engine.landscapeJson(gpa, filter);
    }
};
