//! One server's live Hive engine and fitness landscape behind /v1/myelin/hive/status and /v1/myelin/hive/landscape.
const std = @import("std");
const engine_mod = @import("hive_engine");
const adapter_mod = @import("myelin_hive_engine_adapter.zig");
const Allocator = std.mem.Allocator;

pub const EngineAdapter = adapter_mod.EngineAdapter;
pub const HiveEngine = engine_mod.HiveEngine;
pub const Landscape = engine_mod.landscape.Landscape;
pub const Outcome = engine_mod.landscape.Outcome;
pub const LandscapeError = engine_mod.landscape.LandscapeError;
pub const FitnessStatus = engine_mod.landscape.FitnessStatus;
pub const Errors = error{OutOfMemory} || LandscapeError;

/// One server's Hive console: opened by `Server.init` with that server's allocator and I/O and freed by
/// `Server.deinit`, so no I/O provider or landscape record outlives the server that produced it. Owned
/// through the pointer `init` returns, because the engine holds `&self.landscape` until `deinit` ends it.
pub const HiveRuntime = struct {
    /// GPA of the server that owns this runtime; it allocates the runtime `init` returns and frees it in `deinit`.
    owner: Allocator,
    engine: HiveEngine,
    landscape: Landscape,
    adapter: EngineAdapter,
    io: std.Io,
    /// Serializes console reads: the adapter's status snapshot borrows engine buffers until its body is encoded.
    reads: std.Io.Mutex = .init,

    pub fn init(a: Allocator, io: std.Io) Allocator.Error!*HiveRuntime {
        const self = try a.create(HiveRuntime);
        self.* = .{
            .owner = a,
            .engine = HiveEngine.init(io, store, client, verifier, clock),
            .landscape = Landscape.init(a, io),
            .adapter = undefined,
            .io = io,
            .reads = .init,
        };
        // Only the serving instance can record observations, and it answers `status`/`landscape`; it polls no registry.
        self.engine.setConfig(.{ .enabled = true, .publish_enabled = false, .verify_enabled = false });
        self.engine.attachLandscape(&self.landscape);
        self.adapter = EngineAdapter.init(&self.engine);
        return self;
    }

    /// Frees every record this server produced and the runtime `init` made for it.
    pub fn deinit(self: *HiveRuntime) void {
        const a = self.owner;
        self.landscape.deinit();
        self.* = undefined;
        a.destroy(self);
    }

    pub fn lockReads(self: *HiveRuntime) void {
        self.reads.lockUncancelable(self.io);
    }

    pub fn unlockReads(self: *HiveRuntime) void {
        self.reads.unlock(self.io);
    }

    /// The operational producer: a kernel this server installed/verified lands in this server's own landscape.
    pub fn recordObservation(self: *HiveRuntime, obs: Observation) Errors!void {
        if (obs.isPair()) {
            try self.engine.recordLandscapePair(obs.env_key, obs.allele_id, obs.partner_id.?, obs.outcome);
        } else {
            try self.engine.recordLandscapeAllele(obs.env_key, obs.allele_id, obs.outcome);
        }
    }

    /// The status console's snapshot as the route serializes it, with ownership redaction applied by the caller.
    pub fn snapshot(self: *HiveRuntime) engine_mod.StatusSnapshot {
        return self.engine.statusSnapshot(true);
    }

    /// The landscape console's JSON body, filtered to one environment when `env_filter` is non-empty.
    pub fn landscapeJson(self: *HiveRuntime, a: Allocator, env_filter: ?[]const u8) LandscapeError![]u8 {
        return self.engine.landscapeJson(a, env_filter);
    }

    /// Genomes reaching the engine through an HTTP mutation refuse: the console records observations only.
    const store: engine_mod.StoreVTable = .{ .promote_fn = refusePromote };
    const client: engine_mod.ClientVTable = .{ .next_candidate_fn = noCandidate, .vote_fn = refuseVote, .publish_fn = refusePublish };
    const verifier: engine_mod.VerifierVTable = .{ .verify_signature_fn = refuseSignature, .benchmark_fn = refuseBenchmark };
    const clock: engine_mod.ClockVTable = .{ .now_ms_fn = noClock };

    fn refusePromote(_: ?*anyopaque, _: []const u8, _: f64) engine_mod.EngineError!void {
        return error.StoreFailure;
    }
    fn noCandidate(_: ?*anyopaque, _: *[engine_mod.max_genome_id_bytes]u8, _: *u8) engine_mod.EngineError!bool {
        return false;
    }
    fn refuseVote(_: ?*anyopaque, _: []const u8, _: f64) engine_mod.EngineError!void {
        return error.ClientFailure;
    }
    fn refusePublish(_: ?*anyopaque, _: []const u8) engine_mod.EngineError!void {
        return error.ClientFailure;
    }
    fn refuseSignature(_: ?*anyopaque, _: []const u8) engine_mod.EngineError!void {
        return error.SignatureInvalid;
    }
    fn refuseBenchmark(_: ?*anyopaque, _: []const u8) engine_mod.EngineError!engine_mod.BenchmarkResult {
        return error.BenchmarkFailed;
    }
    fn noClock(_: ?*anyopaque) i64 {
        return 0;
    }
};

/// What the serving path observed: one allele's outcome in one environment, or one allele pair's co-outcome.
pub const Observation = struct {
    env_key: []const u8,
    allele_id: []const u8,
    partner_id: ?[]const u8 = null,
    outcome: Outcome = .{},

    pub fn isPair(self: Observation) bool {
        return self.partner_id != null;
    }
};

/// The candidate the install producer records: one observation per verified composition, refused by these caps.
pub const InstallObservation = struct {
    env_key: []const u8,
    allele_id: []const u8,
    partner_id: []const u8 = "",

    pub fn toObservation(self: InstallObservation, outcome: Outcome) Observation {
        return .{ .env_key = self.env_key, .allele_id = self.allele_id, .partner_id = if (self.partner_id.len > 0) self.partner_id else null, .outcome = outcome };
    }

    /// What the install handler records for one install body: the response decides whether there is a sample at all.
    pub fn observed(self: InstallObservation, a: Allocator, body: []const u8) ?Observation {
        const outcome = @import("myelin_install_producer.zig").parseInstallOutcome(a, body) orelse return null;
        return self.toObservation(outcome);
    }
};

pub const install_observation_error = "must be a landscape record: valid environment key, allele ids and non-empty fields";
