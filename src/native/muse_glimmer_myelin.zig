//! Muse Glimmer on Metal. Tune synthetic Day-0 projections at the loaded
//! model's MLP dimensions while idle. EXL3, Q4_K and native BF16 execution
//! retain their own kernels and arithmetic, including speculative verification.
const std = @import("std");
const mtl = @import("metal");
const api = @import("engine_api");
const my = @import("tf_myelin_core");
const Allocator = std.mem.Allocator;

pub const Config = struct {
    on: bool = false,
    cache_dir: ?[]const u8 = null,
    no_cache: bool = false,
    model_dir: []const u8 = "",
};

fn cachePath(a: Allocator, io: std.Io, chip: []const u8, cfg: Config) !?[]u8 {
    if (cfg.no_cache) return null;
    const dir = cfg.cache_dir orelse return null;
    if (dir.len == 0) return null;
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var slug: [64]u8 = undefined;
    const file = try std.fmt.allocPrint(a, "muse-idle-{s}-{s}.myelin", .{
        my.day0_tuner.chipSlug(chip, &slug),
        my.day0_tuner.modelIdentityHash(cfg.model_dir),
    });
    defer a.free(file);
    return try std.fs.path.join(a, &.{ dir, file });
}

pub fn BridgeFor(comptime Host: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        lane: *api.LaneHost,
        myelin: *my.Myelin,
        baseline: mtl.Pipeline,

        pub fn attach(a: Allocator, io: std.Io, host: *Host, cfg: Config) !*Self {
            if (!cfg.on) return error.MyelinDisabled;
            const gpu = if (host.gpu) |*g| g else return error.MissingDevice;
            const model = if (host.model) |*m| m else return error.MissingModel;
            const lane = if (host.host) |*l| l else return error.MissingLane;
            if (lane.myelin != null) return error.AlreadyAttached;
            const c = model.c;
            const chip = std.mem.span(gpu.device.name());
            const source = my.day0_kernels.gemv_source;
            const baseline = try mtl.Pipeline.fromSource(gpu.device, source, mtl.CompileOptions.mlx(), "day0_gemv_bf16");
            errdefer baseline.deinit();
            var cache = try cachePath(a, io, chip, cfg);
            errdefer if (cache) |path| a.free(path);
            const runtime = try my.Myelin.init(a, io, gpu.device, gpu.queue, .{
                .chip_name = chip,
                .model_name = "Muse Glimmer · idle BF16 probes",
                .model_dir = cfg.model_dir,
                .cache_path = cache,
                .wake_engine = .{ .ctx = lane, .call = api.LaneHost.wakeForMyelin },
            });
            cache = null;
            errdefer runtime.deinit(null);
            const b = try a.create(Self);
            errdefer a.destroy(b);
            b.* = .{ .allocator = a, .lane = lane, .myelin = runtime, .baseline = baseline };
            my.tx.idleGemv(runtime, c.hidden, c.intermediate, source, baseline);
            my.tx.idleGemv(runtime, c.intermediate, c.hidden, source, baseline);
            lane.myelin = my.metalHook(api, b);
            errdefer lane.myelin = null;
            try runtime.start();
            std.log.info("Myelin: Muse Glimmer idle BF16 probes on {s}. Native model kernels unchanged.", .{chip});
            return b;
        }

        pub fn myelinResidency(_: *Self) ?mtl.ResidencySet.Follow {
            return null;
        }

        pub fn deinit(b: *Self) void {
            b.lane.myelin = null;
            b.myelin.deinit(null);
            b.baseline.deinit();
            b.allocator.destroy(b);
        }
    };
}
