//! The install producer's two pure decisions, compiled into the server from `routes.zig` and shared with the standalone
//! tests under the textual import `myelin_install_producer.zig`: what an optional observation means, and whether an
//! install response proves a real fitness outcome.
const std = @import("std");
const hive_routes = @import("myelin_hive_routes.zig");
const runtime_mod = @import("myelin_hive_runtime.zig");
const Allocator = std.mem.Allocator;
const Outcome = runtime_mod.Outcome;
const exactness_failed = Outcome{ .exactness_failed = true };
const security_rejected = Outcome{ .security_rejected = true };
const apply_conflict = Outcome{ .apply_conflict = true };

pub const InstallObservation = runtime_mod.InstallObservation;

/// The producer's record, refused by the same key and id rules the landscape applies before it stores one.
/// An absent `partner` is an allele-only observation; a present one must be a non-empty id other than `allele`.
/// The record borrows the document's strings, so it lives as long as the caller's arena.
pub fn parseObservation(a: Allocator, text: []const u8) ?runtime_mod.InstallObservation {
    var parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch return null;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const env = strField(obj, "env") orelse return null;
    const allele = strField(obj, "allele") orelse return null;
    if (!hive_routes.validEnvKey(env) or !hive_routes.validGenomeId(allele)) return null;
    var partner: []const u8 = "";
    if (obj.get("partner")) |p| {
        partner = switch (p) {
            .string => |s| s,
            else => return null,
        };
        if (partner.len == 0 or !hive_routes.validGenomeId(partner) or std.mem.eql(u8, partner, allele)) return null;
    }
    const owned_env = a.dupe(u8, env) catch return null;
    const owned_allele = a.dupe(u8, allele) catch return null;
    const owned_partner = a.dupe(u8, partner) catch return null;
    return .{ .env_key = owned_env, .allele_id = owned_allele, .partner_id = owned_partner };
}

/// What `ma.installJson`'s body says the backend did. `null` means "no fitness sample": an unreadable body, a
/// refusal, or a failed install. Exactness failures and security refusals keep their own landscape outcome.
pub fn parseInstallOutcome(a: Allocator, body: []const u8) ?runtime_mod.Outcome {
    var parsed = std.json.parseFromSlice(std.json.Value, a, body, .{ .parse_numbers = false }) catch return null;
    defer parsed.deinit();
    const doc = parsed.value;
    if (doc != .object) return null;
    const raw = doc.object;
    var ok: ?bool = null;
    var installed: ?bool = null;
    var bit_exact: ?bool = null;
    var outcome: ?[]const u8 = null;
    var it = raw.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "outcome")) {
            if (v != .string) return null;
            outcome = v.string;
        } else if (std.mem.eql(u8, key, "ok")) {
            if (v != .bool) return null;
            ok = v.bool;
        } else if (std.mem.eql(u8, key, "installed")) {
            if (v != .bool) return null;
            installed = v.bool;
        } else if (std.mem.eql(u8, key, "bit_exact")) {
            if (v != .bool) return null;
            bit_exact = v.bool;
        }
    }
    // An explicit outcome decides first: every backend's refusals carry `bit_exact:false`, so reading that flag before
    // the name would misread a refused install as an exactness failure. Only the success names tolerate `bit_exact`;
    // any other name is a refusal that writes no landscape record.
    if (outcome) |name| {
        if (std.mem.eql(u8, name, "exactness_failed")) return exactness_failed;
        if (std.mem.eql(u8, name, "security_rejected")) return security_rejected;
        if (std.mem.eql(u8, name, "apply_conflict")) return apply_conflict;
        if (!successName(name)) return null;
    }
    if (bit_exact) |bx| {
        if (!bx) return exactness_failed;
    }
    if (ok) |v| {
        if (!v) return null;
    } else if (installed) |v| {
        if (!v) return null;
    } else if (bit_exact == null and outcome == null) {
        return null;
    }
    return Outcome{ .delta_bps = deltaOf(&raw) };
}

/// The outcome names that can describe a completed evaluation; they alone may carry a sample. A backend names its own
/// refusals (`compile_error`, `busy`, `not_found`, `validation_error`, `gpu_error`, ...) and none of them records.
fn successName(name: []const u8) bool {
    return std.mem.eql(u8, name, "installed") or
        std.mem.eql(u8, name, "slower_than_incumbent") or
        std.mem.eql(u8, name, "verified");
}

pub fn deltaOf(obj: *const std.json.ObjectMap) i32 {
    const v = obj.get("delta_bps") orelse return 0;
    return switch (v) {
        .integer => |i| std.math.cast(i32, i) orelse 0,
        .number_string => |s| std.fmt.parseInt(i32, s, 10) catch 0,
        else => 0,
    };
}

/// A string field of a JSON object, or `null` when it is absent or holds another JSON type.
fn strField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}
