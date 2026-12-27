//! Shared HTTP, SSE and engine-idle controls for Metal Day-0 runtimes.
const Allocator = @import("std").mem.Allocator;

pub fn hook(comptime api: type, h: anytype) api.MyelinHook {
    const Host = @TypeOf(h.*);
    const Adapter = struct {
        fn of(ctx: *anyopaque) *Host {
            return @ptrCast(@alignCast(ctx));
        }

        fn hasWorkFn(ctx: *anyopaque) bool {
            return of(ctx).myelin.hasEngineWork();
        }
        fn stepFn(ctx: *anyopaque, yctx: ?*anyopaque, yfn: *const fn (?*anyopaque) bool) bool {
            const owner = of(ctx);
            const follow = owner.myelinResidency();
            return owner.myelin.stepEngineThread(.{ .ctx = yctx, .check = yfn }, follow);
        }
        fn statusJsonFn(ctx: *anyopaque, a: Allocator) Allocator.Error![]u8 {
            return of(ctx).myelin.renderStatusJson(a) catch return error.OutOfMemory;
        }
        fn sourceJsonFn(ctx: *anyopaque, a: Allocator, sid: u32) Allocator.Error!?[]u8 {
            return of(ctx).myelin.state.copySourceJson(a, sid) catch return error.OutOfMemory;
        }
        fn sourceOpenJsonFn(ctx: *anyopaque, a: Allocator, oid: u32) Allocator.Error!?[]u8 {
            return of(ctx).myelin.sourceOpenJson(a, oid) catch return error.OutOfMemory;
        }
        fn eventsSseFn(ctx: *anyopaque, a: Allocator, after: u64, last: *u64) Allocator.Error![]u8 {
            return of(ctx).myelin.state.renderEventsSse(a, after, last) catch return error.OutOfMemory;
        }
        fn installJsonFn(ctx: *anyopaque, a: Allocator, spec: api.MyelinInstallSpec) Allocator.Error![]u8 {
            return of(ctx).myelin.installCustom(.{
                .shape_id = spec.shape_id,
                .open_id = spec.open_id,
                .source = spec.source,
                .label = spec.label,
                .row_mult = spec.row_mult,
                .tile_mult = spec.tile_mult,
                .sg_m = spec.sg_m,
                .compact_m1 = spec.compact_m1,
                .inline_sums = spec.inline_sums,
                .force_if_exact = spec.force_if_exact,
            }, a) catch return error.OutOfMemory;
        }
        fn uninstallJsonFn(ctx: *anyopaque, a: Allocator, sid: u32, oid: u32) Allocator.Error![]u8 {
            return of(ctx).myelin.uninstallTarget(sid, oid, a) catch return error.OutOfMemory;
        }
        fn checkJsonFn(ctx: *anyopaque, a: Allocator, sid: u32, oid: u32) Allocator.Error![]u8 {
            return of(ctx).myelin.checkTarget(sid, oid, a) catch return error.OutOfMemory;
        }
        fn receiptsJsonFn(ctx: *anyopaque, a: Allocator) Allocator.Error![]u8 {
            return of(ctx).myelin.receiptsJson(a) catch return error.OutOfMemory;
        }
        fn graphJsonFn(ctx: *anyopaque, a: Allocator) Allocator.Error![]u8 {
            return of(ctx).myelin.graphJson(a) catch return error.OutOfMemory;
        }
        fn inspectGraphJsonFn(ctx: *anyopaque, a: Allocator, dir: []const u8) Allocator.Error![]u8 {
            return of(ctx).myelin.inspectGraphDirJson(a, dir) catch return error.OutOfMemory;
        }
        fn fuseJsonFn(ctx: *anyopaque, a: Allocator, pass: []const u8, width: u32) Allocator.Error![]u8 {
            return of(ctx).myelin.runFusionJson(a, pass, width) catch return error.OutOfMemory;
        }
        fn exportPckgJsonFn(ctx: *anyopaque, a: Allocator, sid: u32, oid: u32) Allocator.Error!?[]u8 {
            return of(ctx).myelin.exportPckgJson(a, sid, oid) catch return error.OutOfMemory;
        }
        fn requestProfileFn(ctx: *anyopaque) void {
            of(ctx).myelin.requestProfile();
        }
        fn setModeFn(ctx: *anyopaque, m: api.MyelinMode) void {
            of(ctx).myelin.setMode(if (m == .baseline) .baseline else .myelin);
        }
        fn setContinuousFn(ctx: *anyopaque, on: bool) void {
            of(ctx).myelin.setContinuous(on);
        }
        fn rollbackFn(ctx: *anyopaque, sid: u32) void {
            of(ctx).myelin.requestRollback(sid);
        }
        fn triggerStepFn(ctx: *anyopaque) void {
            of(ctx).myelin.triggerStep();
        }
        fn resetFn(ctx: *anyopaque, clear_cache: bool) void {
            of(ctx).myelin.requestReset(clear_cache);
        }
    };
    return .{
        .api = .{
            .ctx = h,
            .vtable = &.{
                .status_json = Adapter.statusJsonFn,
                .source_json = Adapter.sourceJsonFn,
                .source_open_json = Adapter.sourceOpenJsonFn,
                .events_sse = Adapter.eventsSseFn,
                .install_json = Adapter.installJsonFn,
                .uninstall_json = Adapter.uninstallJsonFn,
                .check_json = Adapter.checkJsonFn,
                .receipts_json = Adapter.receiptsJsonFn,
                .graph_json = Adapter.graphJsonFn,
                .inspect_graph_json = Adapter.inspectGraphJsonFn,
                .fuse_json = Adapter.fuseJsonFn,
                .export_pckg_json = Adapter.exportPckgJsonFn,
                .request_profile = Adapter.requestProfileFn,
                .set_mode = Adapter.setModeFn,
                .set_continuous = Adapter.setContinuousFn,
                .rollback = Adapter.rollbackFn,
                .trigger_step = Adapter.triggerStepFn,
                .reset = Adapter.resetFn,
            },
        },
        .has_work = Adapter.hasWorkFn,
        .step = Adapter.stepFn,
    };
}
