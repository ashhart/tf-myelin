//! Differential oracle copied from the pre-optimization daemon thermal path.
const std = @import("std");
const thermal = @import("hive_thermal_budget.zig");
const t = std.testing;
const Sample = struct { at_ms: i64, ms: f64 };

pub const Reference = struct {
    len: usize = 0,
    entries: [thermal.max_entries]Sample = undefined,

    fn prune(self: *Reference, now_ms: i64) void {
        var keep: usize = 0;
        for (self.entries[0..self.len]) |sample| {
            if (now_ms -| sample.at_ms < thermal.window_ms) {
                self.entries[keep] = sample;
                keep += 1;
            }
        }
        self.len = keep;
    }

    pub fn used(self: *Reference, now_ms: i64) f64 {
        self.prune(now_ms);
        var total: f64 = 0;
        for (self.entries[0..self.len]) |sample| total += sample.ms;
        return total;
    }

    pub fn charge(self: *Reference, at_ms: i64, ms: f64) void {
        self.prune(at_ms);
        const amount = if (std.math.isFinite(ms) and ms > 0) ms else 0;
        if (amount == 0) return;
        if (self.len >= thermal.max_entries) {
            self.entries[1].ms += self.entries[0].ms;
            for (0..thermal.max_entries - 1) |i| self.entries[i] = self.entries[i + 1];
            self.len = thermal.max_entries - 1;
        }
        self.entries[self.len] = .{ .at_ms = at_ms, .ms = amount };
        self.len += 1;
    }
};

fn exact(a: *thermal.Budget, b: *Reference, now: i64) !void {
    const x: u64 = @bitCast(a.used(now));
    const y: u64 = @bitCast(b.used(now));
    try t.expectEqual(y, x);
    try t.expectEqual(b.len, a.len);
    for (a.entries[0..a.len], b.entries[0..b.len]) |l, r| {
        try t.expectEqual(r.at_ms, l.at_ms);
        try t.expectEqual(@as(u64, @bitCast(r.ms)), @as(u64, @bitCast(l.ms)));
    }
}

test "thermal budget exact ordered coalescing, fractional charges, backward clock and saturation" {
    var a: thermal.Budget = .{};
    var b: Reference = .{};
    for (0..4096) |i| {
        const now: i64 = @intCast(i);
        const ms: f64 = switch (i % 4) {
            0 => 0x1p53,
            1 => 1,
            2 => 0x1p-53,
            else => 0.5,
        };
        a.charge(now, ms);
        b.charge(now, ms);
        try exact(&a, &b, now);
    }
    for ([_]i64{ 63_000, -1000, 64_095, 66_000, std.math.maxInt(i64) }) |now| try exact(&a, &b, now);
    const lo = std.math.minInt(i64);
    const hi = std.math.maxInt(i64);
    for ([_]i64{ lo, lo + 1, hi, 0, hi - 2, -1 }) |at| {
        a.charge(at, 0.125);
        b.charge(at, 0.125);
        try exact(&a, &b, at);
    }
    for ([_]f64{ 0, -1, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) }) |ms| {
        a.charge(hi, ms);
        b.charge(hi, ms);
        try exact(&a, &b, hi);
    }
}

test "thermal budget differential 20k deterministic irregular operations" {
    var a: thermal.Budget = .{};
    var b: Reference = .{};
    var rng: u64 = 123456789;
    var clock: i64 = 0;
    for (0..20_000) |_| {
        rng = rng *% 6364136223846793005 +% 1;
        const step: i64 = @intCast((rng >> 32) % 140);
        clock = if (rng & 7 == 0) clock -| step else clock +| step;
        if (rng & 3 != 0) {
            const ms = @as(f64, @floatFromInt((rng >> 8) % 3000)) / 37;
            a.charge(clock, ms);
            b.charge(clock, ms);
        }
        try exact(&a, &b, clock);
    }
}
