//! Exact ordered thermal history; repeated reads avoid scanning live samples.
const std = @import("std");
pub const max_entries: usize = 1024;
pub const window_ms: i64 = 60_000;
const Sample = struct { at_ms: i64, ms: f64 };

pub const Budget = struct {
    len: usize = 0,
    entries: [max_entries]Sample = undefined,
    min_ms: i64 = std.math.maxInt(i64),
    total: f64 = 0,

    fn prune(self: *Budget, now_ms: i64) void {
        if (self.len == 0 or now_ms -| self.min_ms < window_ms) return;
        var keep: usize = 0;
        var total: f64 = 0;
        var minimum: i64 = std.math.maxInt(i64);
        for (self.entries[0..self.len]) |sample| {
            if (now_ms -| sample.at_ms < window_ms) {
                self.entries[keep] = sample;
                keep += 1;
                total += sample.ms;
                minimum = @min(minimum, sample.at_ms);
            }
        }
        self.len = keep;
        self.total = total;
        self.min_ms = minimum;
    }

    pub fn used(self: *Budget, now_ms: i64) f64 {
        self.prune(now_ms);
        return self.total;
    }

    pub fn charge(self: *Budget, at_ms: i64, ms: f64) void {
        self.prune(at_ms);
        const amount = if (std.math.isFinite(ms) and ms > 0) ms else 0;
        if (amount == 0) return;
        if (self.len >= max_entries) {
            // Retain the old coalescing order and rebuild the rounded prefix.
            self.entries[1].ms += self.entries[0].ms;
            var total: f64 = 0;
            var minimum: i64 = std.math.maxInt(i64);
            for (0..max_entries - 1) |i| {
                const sample = self.entries[i + 1];
                self.entries[i] = sample;
                total += sample.ms;
                minimum = @min(minimum, sample.at_ms);
            }
            self.len = max_entries - 1;
            self.total = total;
            self.min_ms = minimum;
        }
        self.entries[self.len] = .{ .at_ms = at_ms, .ms = amount };
        self.len += 1;
        self.total += amount;
        self.min_ms = @min(self.min_ms, at_ms);
    }
};
