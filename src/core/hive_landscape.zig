//! Per-environment epistasis, fitness landscape tracking, admission gating, and prediction for Myelin Hive.
const std = @import("std");
const builtin = @import("builtin");
const json_mod = @import("hive_landscape_json.zig");
const Allocator = std.mem.Allocator;

pub const schema = "myelin.hive.landscape.v1";
pub const max_env_key_bytes: usize = 192;
pub const max_allele_id_bytes: usize = 64;
pub const max_envs: usize = 32;
pub const max_allele_records: usize = 512;
pub const max_pair_records: usize = 1024;
pub const max_file_bytes: usize = 2 * 1024 * 1024;
pub const max_recommendations: usize = 16;
pub const min_poor_samples: u32 = 2;
pub const poor_threshold_bps: i32 = -100; // -1.00%
pub const promising_threshold_bps: i32 = 100; // +1.00%

pub const LandscapeError = Allocator.Error || error{
    InvalidEnvKey,
    InvalidAlleleId,
    DuplicatePairAllele,
    TooManyEnvs,
    TooManyAlleleRecords,
    TooManyPairRecords,
    ToxicCombinationForEnv,
    PoorCombinationForEnv,
    TooLarge,
    InvalidJson,
};

pub const EnvComponents = struct {
    chip_norm: []const u8,
    backend: []const u8,
    runtime: []const u8,
    model_family: []const u8,
    target_role: []const u8,
};

pub const FitnessStatus = enum { unknown, promising, neutral, poor, toxic };

pub const Outcome = struct {
    delta_bps: i32 = 0,
    exactness_failed: bool = false,
    security_rejected: bool = false,
    apply_conflict: bool = false,
};

pub const Stats = struct {
    sum_delta_bps: i64 = 0,
    mean_delta_bps: i32 = 0,
    min_delta_bps: i32 = 0,
    max_delta_bps: i32 = 0,
    samples: u32 = 0,
    exactness_failures: u32 = 0,
    security_rejections: u32 = 0,
    apply_conflicts: u32 = 0,

    pub fn record(self: *Stats, o: Outcome) void {
        if (o.exactness_failed) self.exactness_failures +|= 1;
        if (o.security_rejected) self.security_rejections +|= 1;
        if (o.apply_conflict) self.apply_conflicts +|= 1;
        if (!o.exactness_failed and !o.security_rejected and !o.apply_conflict) {
            if (self.samples == 0) {
                self.min_delta_bps = o.delta_bps;
                self.max_delta_bps = o.delta_bps;
            } else {
                self.min_delta_bps = @min(self.min_delta_bps, o.delta_bps);
                self.max_delta_bps = @max(self.max_delta_bps, o.delta_bps);
            }
            self.samples +|= 1;
            self.sum_delta_bps +|= o.delta_bps;
            const mean = @divTrunc(self.sum_delta_bps, @as(i64, self.samples));
            self.mean_delta_bps = @intCast(std.math.clamp(mean, std.math.minInt(i32), std.math.maxInt(i32)));
        }
    }

    pub fn classify(self: Stats) FitnessStatus {
        if (self.exactness_failures > 0 or self.security_rejections > 0) return .toxic;
        if (self.samples == 0) return .unknown;
        if (self.samples >= min_poor_samples and self.mean_delta_bps <= poor_threshold_bps) return .poor;
        if (self.samples >= 1 and self.mean_delta_bps >= promising_threshold_bps) return .promising;
        return .neutral;
    }
};

pub const AlleleEntry = struct {
    env_key: []u8,
    allele_id: []u8,
    stats: Stats = .{},

    fn deinit(self: *AlleleEntry, a: Allocator) void {
        a.free(self.env_key);
        a.free(self.allele_id);
    }
};

pub const PairEntry = struct {
    env_key: []u8,
    allele_a: []u8,
    allele_b: []u8,
    stats: Stats = .{},

    fn deinit(self: *PairEntry, a: Allocator) void {
        a.free(self.env_key);
        a.free(self.allele_a);
        a.free(self.allele_b);
    }
};

pub const RecommendationKind = enum { untested_promising_pair, cross_env_transfer, mutation_base };

pub const Recommendation = struct {
    kind: RecommendationKind,
    allele_a: []const u8,
    allele_b: ?[]const u8 = null,
    source_env: ?[]const u8 = null,
    score_bps: i32,
};

fn validSeg(seg: []const u8) bool {
    if (seg.len == 0 or seg.len > 48) return false;
    for (seg) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.')) return false;
    }
    return true;
}

fn writeNormSeg(buf: []u8, pos: *usize, raw: []const u8) error{InvalidEnvKey}!void {
    const start = pos.*;
    for (raw) |c| {
        if (c == '|') return error.InvalidEnvKey;
        const lower = std.ascii.toLower(c);
        if (!((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9') or lower == '-' or lower == '_' or lower == '.'))
            return error.InvalidEnvKey;
        if (pos.* >= buf.len) return error.InvalidEnvKey;
        buf[pos.*] = lower;
        pos.* += 1;
    }
    if (pos.* == start or pos.* - start > 48) return error.InvalidEnvKey;
}

pub fn formatEnvKey(buf: *[max_env_key_bytes]u8, c: EnvComponents) error{InvalidEnvKey}![]const u8 {
    var pos: usize = 0;
    const parts = [_][]const u8{ c.chip_norm, c.backend, c.runtime, c.model_family, c.target_role };
    for (parts, 0..) |part, i| {
        if (i != 0) {
            if (pos >= buf.len) return error.InvalidEnvKey;
            buf[pos] = '|';
            pos += 1;
        }
        try writeNormSeg(buf, &pos, part);
    }
    const key = buf[0..pos];
    if (!validEnvKey(key)) return error.InvalidEnvKey;
    return key;
}

pub fn validEnvKey(key: []const u8) bool {
    if (key.len == 0 or key.len > max_env_key_bytes) return false;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, key, '|');
    while (it.next()) |seg| {
        if (!validSeg(seg)) return false;
        if (count == 0 and std.mem.eql(u8, seg, "unknown-chip")) return false;
        count += 1;
    }
    return count == 5;
}

pub fn validAlleleId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_allele_id_bytes) return false;
    for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

fn canonicalPair(a_id: []const u8, b_id: []const u8) error{DuplicatePairAllele}!struct { []const u8, []const u8 } {
    const ord = std.mem.order(u8, a_id, b_id);
    if (ord == .eq) return error.DuplicatePairAllele;
    return if (ord == .lt) .{ a_id, b_id } else .{ b_id, a_id };
}

const PairIndex = struct {
    entries: [max_pair_records]*const PairEntry = undefined,
    len: usize = 0,

    fn init(pairs: []const PairEntry, env_key: []const u8) PairIndex {
        var self: PairIndex = .{};
        for (pairs) |*entry| {
            if (!std.mem.eql(u8, entry.env_key, env_key)) continue;
            self.entries[self.len] = entry;
            self.len += 1;
        }
        std.mem.sort(*const PairEntry, self.entries[0..self.len], {}, before);
        return self;
    }

    fn order(entry: *const PairEntry, a_id: []const u8, b_id: []const u8) std.math.Order {
        const a = std.mem.order(u8, entry.allele_a, a_id);
        return if (a == .eq) std.mem.order(u8, entry.allele_b, b_id) else a;
    }

    fn before(_: void, a: *const PairEntry, b: *const PairEntry) bool {
        return order(a, b.allele_a, b.allele_b) == .lt;
    }

    fn status(self: *const PairIndex, a_id: []const u8, b_id: []const u8) FitnessStatus {
        var lo: usize = 0;
        var hi = self.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (order(self.entries[mid], a_id, b_id) == .lt) lo = mid + 1 else hi = mid;
        }
        if (lo == self.len or order(self.entries[lo], a_id, b_id) != .eq) return .unknown;
        return self.entries[lo].stats.classify();
    }
};

const TopRecommendations = struct {
    entries: [max_recommendations]Recommendation = undefined,
    len: usize = 0,
    cap: usize,

    fn add(self: *TopRecommendations, rec: Recommendation) void {
        if (self.len == self.cap and !recBefore({}, rec, self.entries[self.len - 1])) return;
        var at = @min(self.len, self.cap - 1);
        while (at > 0 and recBefore({}, rec, self.entries[at - 1])) : (at -= 1) {
            self.entries[at] = self.entries[at - 1];
        }
        self.entries[at] = rec;
        self.len = @min(self.len + 1, self.cap);
    }
};

pub const Landscape = struct {
    allocator: Allocator,
    io: std.Io,
    envs: std.ArrayList([]u8) = .empty,
    alleles: std.ArrayList(AlleleEntry) = .empty,
    pairs: std.ArrayList(PairEntry) = .empty,

    pub fn init(a: Allocator, io: std.Io) Landscape {
        return .{ .allocator = a, .io = io };
    }

    pub fn deinit(self: *Landscape) void {
        for (self.envs.items) |e| self.allocator.free(e);
        for (self.alleles.items) |*e| e.deinit(self.allocator);
        for (self.pairs.items) |*e| e.deinit(self.allocator);
        self.envs.deinit(self.allocator);
        self.alleles.deinit(self.allocator);
        self.pairs.deinit(self.allocator);
        self.* = undefined;
    }

    fn ensureEnv(self: *Landscape, env_key: []const u8) LandscapeError!void {
        if (!validEnvKey(env_key)) return error.InvalidEnvKey;
        for (self.envs.items) |e| if (std.mem.eql(u8, e, env_key)) return;
        if (self.envs.items.len >= max_envs) return error.TooManyEnvs;
        try self.envs.append(self.allocator, try self.allocator.dupe(u8, env_key));
    }

    pub fn recordAllele(self: *Landscape, env_key: []const u8, allele_id: []const u8, outcome: Outcome) LandscapeError!void {
        if (!validAlleleId(allele_id)) return error.InvalidAlleleId;
        try self.ensureEnv(env_key);
        for (self.alleles.items) |*e| {
            if (std.mem.eql(u8, e.env_key, env_key) and std.mem.eql(u8, e.allele_id, allele_id)) {
                e.stats.record(outcome);
                return;
            }
        }
        if (self.alleles.items.len >= max_allele_records) return error.TooManyAlleleRecords;
        var entry = AlleleEntry{
            .env_key = try self.allocator.dupe(u8, env_key),
            .allele_id = try self.allocator.dupe(u8, allele_id),
        };
        errdefer entry.deinit(self.allocator);
        entry.stats.record(outcome);
        try self.alleles.append(self.allocator, entry);
    }

    pub fn recordPair(self: *Landscape, env_key: []const u8, a_id: []const u8, b_id: []const u8, outcome: Outcome) LandscapeError!void {
        if (!validAlleleId(a_id) or !validAlleleId(b_id)) return error.InvalidAlleleId;
        const pair = try canonicalPair(a_id, b_id);
        try self.ensureEnv(env_key);
        for (self.pairs.items) |*e| {
            if (std.mem.eql(u8, e.env_key, env_key) and
                std.mem.eql(u8, e.allele_a, pair[0]) and std.mem.eql(u8, e.allele_b, pair[1]))
            {
                e.stats.record(outcome);
                return;
            }
        }
        if (self.pairs.items.len >= max_pair_records) return error.TooManyPairRecords;
        var entry = PairEntry{
            .env_key = try self.allocator.dupe(u8, env_key),
            .allele_a = try self.allocator.dupe(u8, pair[0]),
            .allele_b = try self.allocator.dupe(u8, pair[1]),
        };
        errdefer entry.deinit(self.allocator);
        entry.stats.record(outcome);
        try self.pairs.append(self.allocator, entry);
    }

    pub fn alleleStats(self: *const Landscape, env_key: []const u8, allele_id: []const u8) ?Stats {
        for (self.alleles.items) |e| {
            if (std.mem.eql(u8, e.env_key, env_key) and std.mem.eql(u8, e.allele_id, allele_id)) return e.stats;
        }
        return null;
    }

    pub fn pairStats(self: *const Landscape, env_key: []const u8, a_id: []const u8, b_id: []const u8) ?Stats {
        const pair = canonicalPair(a_id, b_id) catch return null;
        for (self.pairs.items) |e| {
            if (std.mem.eql(u8, e.env_key, env_key) and
                std.mem.eql(u8, e.allele_a, pair[0]) and std.mem.eql(u8, e.allele_b, pair[1])) return e.stats;
        }
        return null;
    }

    pub fn alleleStatus(self: *const Landscape, env_key: []const u8, allele_id: []const u8) FitnessStatus {
        return if (self.alleleStats(env_key, allele_id)) |s| s.classify() else .unknown;
    }

    pub fn pairStatus(self: *const Landscape, env_key: []const u8, a_id: []const u8, b_id: []const u8) FitnessStatus {
        return if (self.pairStats(env_key, a_id, b_id)) |s| s.classify() else .unknown;
    }

    pub fn isPairAvoidedForEnv(self: *const Landscape, env_key: []const u8, a_id: []const u8, b_id: []const u8) bool {
        return switch (self.pairStatus(env_key, a_id, b_id)) {
            .poor, .toxic => true,
            .unknown, .promising, .neutral => false,
        };
    }

    /// Per-environment epistasis admission gate: rejects pairs known poor or toxic in `env_key` only.
    pub fn checkCombinationAllowed(self: *const Landscape, env_key: []const u8, parent_alleles: []const []const u8) error{
        InvalidEnvKey,
        ToxicCombinationForEnv,
        PoorCombinationForEnv,
    }!void {
        if (!validEnvKey(env_key)) return error.InvalidEnvKey;
        for (parent_alleles) |id| {
            if (self.alleleStatus(env_key, id) == .toxic) return error.ToxicCombinationForEnv;
        }
        for (parent_alleles, 0..) |a_id, i| {
            for (parent_alleles[i + 1 ..]) |b_id| {
                switch (self.pairStatus(env_key, a_id, b_id)) {
                    .toxic => return error.ToxicCombinationForEnv,
                    .poor => return error.PoorCombinationForEnv,
                    .unknown, .promising, .neutral => {},
                }
            }
        }
    }

    /// Bounded predictive recommendation engine for `env_key` (untested promising pairs, cross-env transfers, mutation bases).
    pub fn recommendForEnv(self: *const Landscape, a: Allocator, env_key: []const u8, limit: usize) LandscapeError![]Recommendation {
        if (!validEnvKey(env_key)) return error.InvalidEnvKey;
        const cap = @min(limit, max_recommendations);
        if (cap == 0) return a.alloc(Recommendation, 0);

        var recs: TopRecommendations = .{ .cap = cap };
        const pair_index = PairIndex.init(self.pairs.items, env_key);

        // 1. Untested pairs formed from individually promising alleles in `env_key`.
        var local_promising: [max_allele_records]*const AlleleEntry = undefined;
        var promising_len: usize = 0;
        for (self.alleles.items) |*e| {
            if (std.mem.eql(u8, e.env_key, env_key) and e.stats.classify() == .promising) {
                local_promising[promising_len] = e;
                promising_len += 1;
            }
        }
        for (local_promising[0..promising_len], 0..) |ea, i| {
            for (local_promising[i + 1 .. promising_len]) |eb| {
                const pair = canonicalPair(ea.allele_id, eb.allele_id) catch continue;
                if (pair_index.status(pair[0], pair[1]) != .unknown) continue;
                recs.add(.{
                    .kind = .untested_promising_pair,
                    .allele_a = pair[0],
                    .allele_b = pair[1],
                    .score_bps = ea.stats.mean_delta_bps +| eb.stats.mean_delta_bps,
                });
            }
        }

        // 2. Cross-environment HGT/transfer candidates promising elsewhere and unknown/non-poor in `env_key`.
        for (self.pairs.items) |p| {
            if (std.mem.eql(u8, p.env_key, env_key) or p.stats.classify() != .promising) continue;
            if (pair_index.status(p.allele_a, p.allele_b) != .unknown) continue;
            if (self.alleleStatus(env_key, p.allele_a) == .toxic or self.alleleStatus(env_key, p.allele_b) == .toxic) continue;
            recs.add(.{
                .kind = .cross_env_transfer,
                .allele_a = p.allele_a,
                .allele_b = p.allele_b,
                .source_env = p.env_key,
                .score_bps = p.stats.mean_delta_bps,
            });
        }
        for (self.alleles.items) |e| {
            if (std.mem.eql(u8, e.env_key, env_key) or e.stats.classify() != .promising) continue;
            if (self.alleleStatus(env_key, e.allele_id) != .unknown) continue;
            recs.add(.{
                .kind = .cross_env_transfer,
                .allele_a = e.allele_id,
                .source_env = e.env_key,
                .score_bps = e.stats.mean_delta_bps,
            });
        }

        // 3. Promising mutation bases in `env_key`.
        for (local_promising[0..promising_len]) |e| {
            recs.add(.{
                .kind = .mutation_base,
                .allele_a = e.allele_id,
                .score_bps = e.stats.mean_delta_bps,
            });
        }

        return a.dupe(Recommendation, recs.entries[0..recs.len]);
    }

    pub fn toJsonForEnv(self: *const Landscape, a: Allocator, env_filter: ?[]const u8) LandscapeError![]u8 {
        return json_mod.toJsonForEnv(self, a, env_filter);
    }

    pub fn toJson(self: *const Landscape, a: Allocator) LandscapeError![]u8 {
        return json_mod.toJsonForEnv(self, a, null);
    }

    pub fn formatHumanForEnv(self: *const Landscape, a: Allocator, env_filter: ?[]const u8) LandscapeError![]u8 {
        return json_mod.formatHumanForEnv(self, a, env_filter);
    }

    pub fn save(self: *const Landscape, dir: std.Io.Dir, path: []const u8) !void {
        const bytes = try self.toJson(self.allocator);
        defer self.allocator.free(bytes);
        const permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
            .default_file
        else
            .fromMode(0o600);
        var atomic = try dir.createFileAtomic(self.io, path, .{ .replace = true, .permissions = permissions });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, bytes);
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);
    }

    pub fn loadJson(self: *Landscape, bytes: []const u8) Allocator.Error!bool {
        if (bytes.len == 0 or bytes.len > max_file_bytes) return false;
        const RawAllele = struct {
            env_key: []const u8,
            allele_id: []const u8,
            sum_delta_bps: i64,
            mean_delta_bps: i32,
            min_delta_bps: i32,
            max_delta_bps: i32,
            samples: u32,
            exactness_failures: u32,
            security_rejections: u32,
            apply_conflicts: u32,
        };
        const RawPair = struct {
            env_key: []const u8,
            allele_a: []const u8,
            allele_b: []const u8,
            sum_delta_bps: i64,
            mean_delta_bps: i32,
            min_delta_bps: i32,
            max_delta_bps: i32,
            samples: u32,
            exactness_failures: u32,
            security_rejections: u32,
            apply_conflicts: u32,
        };
        const RawDoc = struct { schema: []const u8, alleles: []RawAllele, pairs: []RawPair };
        const parsed = std.json.parseFromSlice(RawDoc, self.allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else false;
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.schema, schema)) return false;
        if (parsed.value.alleles.len > max_allele_records or parsed.value.pairs.len > max_pair_records) return false;

        var staged = Landscape.init(self.allocator, self.io);
        defer staged.deinit();
        for (parsed.value.alleles) |r| {
            if (!validAlleleId(r.allele_id)) return false;
            staged.ensureEnv(r.env_key) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
            try staged.alleles.append(self.allocator, .{
                .env_key = try self.allocator.dupe(u8, r.env_key),
                .allele_id = try self.allocator.dupe(u8, r.allele_id),
                .stats = .{
                    .sum_delta_bps = r.sum_delta_bps,
                    .mean_delta_bps = r.mean_delta_bps,
                    .min_delta_bps = r.min_delta_bps,
                    .max_delta_bps = r.max_delta_bps,
                    .samples = r.samples,
                    .exactness_failures = r.exactness_failures,
                    .security_rejections = r.security_rejections,
                    .apply_conflicts = r.apply_conflicts,
                },
            });
        }
        for (parsed.value.pairs) |r| {
            if (!validAlleleId(r.allele_a) or !validAlleleId(r.allele_b)) return false;
            const pair = canonicalPair(r.allele_a, r.allele_b) catch return false;
            staged.ensureEnv(r.env_key) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
            try staged.pairs.append(self.allocator, .{
                .env_key = try self.allocator.dupe(u8, r.env_key),
                .allele_a = try self.allocator.dupe(u8, pair[0]),
                .allele_b = try self.allocator.dupe(u8, pair[1]),
                .stats = .{
                    .sum_delta_bps = r.sum_delta_bps,
                    .mean_delta_bps = r.mean_delta_bps,
                    .min_delta_bps = r.min_delta_bps,
                    .max_delta_bps = r.max_delta_bps,
                    .samples = r.samples,
                    .exactness_failures = r.exactness_failures,
                    .security_rejections = r.security_rejections,
                    .apply_conflicts = r.apply_conflicts,
                },
            });
        }
        std.mem.swap(std.ArrayList([]u8), &self.envs, &staged.envs);
        std.mem.swap(std.ArrayList(AlleleEntry), &self.alleles, &staged.alleles);
        std.mem.swap(std.ArrayList(PairEntry), &self.pairs, &staged.pairs);
        return true;
    }

    pub fn load(self: *Landscape, dir: std.Io.Dir, path: []const u8) !bool {
        const bytes = dir.readFileAlloc(self.io, path, self.allocator, .limited(max_file_bytes + 1)) catch |err|
            return switch (err) {
                error.FileNotFound, error.StreamTooLong => false,
                else => err,
            };
        defer self.allocator.free(bytes);
        return self.loadJson(bytes);
    }
};

fn recBefore(_: void, x: Recommendation, y: Recommendation) bool {
    if (@backingInt(x.kind) != @backingInt(y.kind)) return @backingInt(x.kind) < @backingInt(y.kind);
    if (x.score_bps != y.score_bps) return x.score_bps > y.score_bps;
    const ord_a = std.mem.order(u8, x.allele_a, y.allele_a);
    if (ord_a != .eq) return ord_a == .lt;
    return std.mem.order(u8, x.allele_b orelse "", y.allele_b orelse "") == .lt;
}
