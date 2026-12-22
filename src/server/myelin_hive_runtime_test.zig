//! The serving Hive runtime's lifetime: one value per server, its own I/O, and its own landscape records.
const std = @import("std");
const runtime_mod = @import("myelin_hive_runtime.zig");
const routes = @import("myelin_hive_routes.zig");
const HiveRuntime = runtime_mod.HiveRuntime;
const t = std.testing;
const Allocator = std.mem.Allocator;

const env_a = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";
const env_b = "apple-m5-max|metal4|zig-0.17|qwen3_5|prefill_gemm";

fn landscape(a: Allocator, view: *HiveRuntime, env_filter: []const u8) ![]u8 {
    const filter: ?[]const u8 = if (env_filter.len > 0) env_filter else null;
    view.lockReads();
    defer view.unlockReads();
    return view.landscapeJson(a, filter);
}

fn status(a: Allocator, view: *HiveRuntime) ![]u8 {
    view.lockReads();
    defer view.unlockReads();
    var resp = try routes.dispatch(a, view.adapter.handler(), .{ .method = "GET", .path = "/v1/myelin/hive/status", .role = .owner, .auth_enabled = true });
    defer resp.deinit(a);
    return a.dupe(u8, resp.body);
}

test "runtime lifecycle: a second I/O provider never inherits the first runtime's provider or records" {
    const a = t.allocator;
    var provider_one: std.Io.Threaded = .init(a, .{});
    const io_one = provider_one.io();
    const first: *HiveRuntime = try HiveRuntime.init(a, io_one);
    try first.recordObservation(.{ .env_key = env_a, .allele_id = "al_1", .outcome = .{ .delta_bps = 250 } });
    try first.recordObservation(.{ .env_key = env_a, .allele_id = "al_2", .outcome = .{ .delta_bps = 120 } });
    try first.recordObservation(.{ .env_key = env_a, .allele_id = "al_1", .partner_id = "al_2", .outcome = .{ .delta_bps = -240 } });
    try first.recordObservation(.{ .env_key = env_a, .allele_id = "al_2", .partner_id = "al_1", .outcome = .{ .delta_bps = -260 } });
    try t.expect(first.engine.isPairAvoidedForEnv(env_a, "al_1", "al_2"));
    {
        const body = try landscape(a, first, "");
        defer a.free(body);
        try t.expect(std.mem.indexOf(u8, body, "\"allele_id\":\"al_1\"") != null);
        try t.expect(std.mem.indexOf(u8, body, "\"mean_delta_bps\":-250") != null);
    }
    const seen = first.io;
    try t.expectEqual(io_one.userdata, seen.userdata);
    try t.expect(seen.vtable == io_one.vtable);
    first.deinit(); // its records, lock and engine end here...
    provider_one.deinit(); // ...before the provider that backed them

    var provider_two: std.Io.Threaded = .init(a, .{});
    defer provider_two.deinit();
    const io_two = provider_two.io();
    const second: *HiveRuntime = try HiveRuntime.init(a, io_two);
    // The fresh runtime carries the second provider and nothing the first one observed.
    try t.expectEqual(io_two.userdata, second.io.userdata);
    try t.expect(second.io.vtable == io_two.vtable);
    try t.expect(second.io.userdata != io_one.userdata);
    const empty = try landscape(a, second, "");
    defer a.free(empty);
    try t.expect(std.mem.indexOf(u8, empty, "\"alleles\":[]") != null);
    try t.expect(std.mem.indexOf(u8, empty, "al_1") == null);
    // And its own lock and engine work over the second provider.
    try second.recordObservation(.{ .env_key = env_b, .allele_id = "bl_1", .outcome = .{ .delta_bps = 400 } });
    const own = try landscape(a, second, env_b);
    defer a.free(own);
    try t.expect(std.mem.indexOf(u8, own, "\"allele_id\":\"bl_1\"") != null);
    try t.expect(std.mem.indexOf(u8, own, "al_1") == null);
    const st = try status(a, second);
    defer a.free(st);
    try t.expect(std.mem.indexOf(u8, st, "\"enabled\":true") != null);
    second.deinit(); // before the provider that backs it, as `Server.deinit` precedes its I/O owner's end
}

test "runtime producer: an observation is served by the dispatcher for its environment and pair outcome" {
    const a = t.allocator;
    const view: *HiveRuntime = try HiveRuntime.init(a, t.io);
    defer view.deinit();
    try view.recordObservation(.{ .env_key = env_a, .allele_id = "al_1", .outcome = .{ .delta_bps = 320 } });
    try view.recordObservation(.{ .env_key = env_a, .allele_id = "al_2", .outcome = .{ .delta_bps = 210 } });
    try view.recordObservation(.{ .env_key = env_a, .allele_id = "al_1", .partner_id = "al_2", .outcome = .{ .delta_bps = -180 } });
    try view.recordObservation(.{ .env_key = env_a, .allele_id = "al_1", .partner_id = "al_2", .outcome = .{ .delta_bps = -220 } });
    try view.recordObservation(.{ .env_key = env_b, .allele_id = "bl_1", .outcome = .{ .delta_bps = 400 } });
    try t.expect(view.engine.isPairAvoidedForEnv(env_a, "al_1", "al_2"));
    try t.expect(!view.engine.isPairAvoidedForEnv(env_b, "al_1", "al_2"));

    const filtered_path = try std.fmt.allocPrint(a, "/v1/myelin/hive/landscape?env={s}", .{env_b});
    defer a.free(filtered_path);
    view.lockReads();
    var resp = try routes.dispatch(a, view.adapter.handler(), .{ .method = "GET", .path = filtered_path, .role = .owner, .auth_enabled = true });
    view.unlockReads();
    defer resp.deinit(a);
    try t.expectEqual(@as(u16, 200), resp.status);
    const alleles_at = std.mem.indexOf(u8, resp.body, "\"alleles\":[") orelse return error.MissingAlleles;
    const pairs_at = std.mem.indexOf(u8, resp.body, "],\"pairs\":") orelse return error.MissingPairs;
    const filled = resp.body[alleles_at..pairs_at];
    try t.expect(std.mem.indexOf(u8, filled, "\"allele_id\":\"bl_1\"") != null);
    try t.expect(std.mem.indexOf(u8, filled, "al_1") == null);
    try t.expect(std.mem.indexOf(u8, resp.body, "\"avoided_pairs\":[]") != null);

    view.lockReads();
    var all = try routes.dispatch(a, view.adapter.handler(), .{ .method = "GET", .path = "/v1/myelin/hive/landscape", .role = .owner, .auth_enabled = true });
    view.unlockReads();
    defer all.deinit(a);
    try t.expect(std.mem.indexOf(u8, all.body, "\"avoided_pairs\":[{\"env_key\"") != null);
    try t.expect(std.mem.indexOf(u8, all.body, "\"mean_delta_bps\":-200") != null);
}

test "runtime producer: invalid observations are refused and recorded nowhere" {
    const a = t.allocator;
    const view: *HiveRuntime = try HiveRuntime.init(a, t.io);
    defer view.deinit();
    try t.expectError(error.InvalidEnvKey, view.recordObservation(.{ .env_key = "bad", .allele_id = "al_1" }));
    try t.expectError(error.InvalidEnvKey, view.recordObservation(.{ .env_key = "unknown-chip|metal4|zig-0.17|qwen3_5|decode_gemv", .allele_id = "al_1" }));
    try t.expectError(error.InvalidAlleleId, view.recordObservation(.{ .env_key = env_a, .allele_id = "" }));
    try t.expectError(error.InvalidAlleleId, view.recordObservation(.{ .env_key = env_a, .allele_id = "has space" }));
    try t.expectError(error.DuplicatePairAllele, view.recordObservation(.{ .env_key = env_a, .allele_id = "al_1", .partner_id = "al_1" }));
    const body = try landscape(a, view, "");
    defer a.free(body);
    try t.expect(std.mem.indexOf(u8, body, "\"alleles\":[]") != null);
}
