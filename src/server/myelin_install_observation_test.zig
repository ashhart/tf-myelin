//! The install producer's contract: only a well-formed observation and a body that proves a real outcome reach the landscape.
const std = @import("std");
const runtime_mod = @import("myelin_hive_runtime.zig");
const prod = @import("myelin_install_producer.zig");
const t = std.testing;

const env_a = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";

/// `parseObservation` over the raw text of an `"observation"` value, as the install handler receives it. The record it
/// returns borrows the parsed document, so each call keeps its own arena and frees it through `Parsed.deinit`.
const Parsed = struct {
    frame: std.heap.ArenaAllocator,
    record: ?prod.InstallObservation = null,

    fn deinit(self: *Parsed) void {
        self.frame.deinit();
    }
};

fn observation(text: []const u8) !Parsed {
    var out: Parsed = .{ .frame = .init(t.allocator) };
    out.record = prod.parseObservation(out.frame.allocator(), text);
    return out;
}

fn refusedObservation(text: []const u8) !bool {
    var parsed = try observation(text);
    defer parsed.deinit();
    return parsed.record == null;
}

test "install observation: an absent partner is allele-only and every malformed partner is refused" {
    {
        var only = try observation("{\"env\":\"" ++ env_a ++ "\",\"allele\":\"al_1\"}");
        defer only.deinit();
        const record = only.record orelse return error.MissingObservation;
        try t.expectEqualStrings("", record.partner_id);
        try t.expectEqualStrings("al_1", record.allele_id);
        try t.expectEqualStrings(env_a, record.env_key);
    }
    {
        var pair = try observation("{\"env\":\"" ++ env_a ++ "\",\"allele\":\"al_1\",\"partner\":\"al_2\"}");
        defer pair.deinit();
        try t.expectEqualStrings("al_2", (pair.record orelse return error.MissingPair).partner_id);
    }
    for ([_][]const u8{ "123", "true", "[]", "{}", "\"\"", "\"al_1\"", "\"has space\"", "null", "1.5" }) |partner| {
        const text = try std.fmt.allocPrint(t.allocator, "{{\"env\":\"{s}\",\"allele\":\"al_1\",\"partner\":{s}}}", .{ env_a, partner });
        defer t.allocator.free(text);
        try t.expect(try refusedObservation(text));
    }
    try t.expect(try refusedObservation("{\"allele\":\"al_1\"}"));
    try t.expect(try refusedObservation("{\"env\":\"" ++ env_a ++ "\"}"));
    try t.expect(try refusedObservation("{\"env\":\"" ++ env_a ++ "\",\"allele\":7}"));
    try t.expect(try refusedObservation("{\"env\":\"bad\",\"allele\":\"al_1\"}"));
    try t.expect(try refusedObservation("{\"env\":\"unknown-chip|metal4|zig-0.17|qwen3_5|decode_gemv\",\"allele\":\"al_1\"}"));
    try t.expect(try refusedObservation("[]"));
    try t.expect(try refusedObservation("null"));
}

test "install outcome: exactness failures, security refusals and apply conflicts are never samples" {
    const a = t.allocator;
    const failed = prod.parseInstallOutcome(a, "{\"ok\":false,\"installed\":false,\"bit_exact\":false,\"outcome\":\"exactness_failed\"}") orelse
        return error.MissingOutcome;
    try t.expect(failed.exactness_failed);
    try t.expect(!failed.security_rejected and !failed.apply_conflict);
    try t.expectEqual(@as(i32, 0), failed.delta_bps);
    // `bit_exact:false` alone fails exactness, whatever the outcome name says.
    try t.expect((prod.parseInstallOutcome(a, "{\"ok\":false,\"bit_exact\":false,\"outcome\":\"slower_than_incumbent\"}") orelse
        return error.MissingOutcome).exactness_failed);
    try t.expect((prod.parseInstallOutcome(a, "{\"outcome\":\"exactness_failed\",\"bit_exact\":true}") orelse
        return error.MissingOutcome).exactness_failed);
    // A backend refusal that is not an exactness failure is its own outcome (these bodies carry no `bit_exact`).
    try t.expect((prod.parseInstallOutcome(a, "{\"ok\":false,\"installed\":false,\"outcome\":\"security_rejected\"}") orelse
        return error.MissingOutcome).security_rejected);
    try t.expect((prod.parseInstallOutcome(a, "{\"ok\":false,\"installed\":false,\"outcome\":\"apply_conflict\"}") orelse
        return error.MissingOutcome).apply_conflict);
}

test "install outcome: every production CUDA refusal (bit_exact false) records nothing" {
    const a = t.allocator;
    // The five bodies `day0_cuda_hive.refuse()` emits verbatim: `ok`/`installed`/`bit_exact` all false.
    for ([_][]const u8{ "compile_error", "busy", "not_found", "validation_error", "gpu_error" }) |name| {
        const body = try std.fmt.allocPrint(a, "{{\"ok\":false,\"target_kind\":\"open\",\"target_id\":0,\"outcome\":\"{s}\",\"installed\":false,\"bit_exact\":false}}", .{name});
        defer a.free(body);
        try t.expectEqual(@as(?runtime_mod.Outcome, null), prod.parseInstallOutcome(a, body));
    }
    // An unknown refusal name is equally silent, with or without the fields that usually accompany it.
    try t.expect(prod.parseInstallOutcome(a, "{\"outcome\":\"some_future_refusal\",\"bit_exact\":false}") == null);
    try t.expect(prod.parseInstallOutcome(a, "{\"ok\":false,\"installed\":false,\"outcome\":\"some_future_refusal\"}") == null);
    // Named failures keep their own outcome even though they too carry `bit_exact:false`.
    const security = prod.parseInstallOutcome(a, "{\"ok\":false,\"target_kind\":\"open\",\"outcome\":\"security_rejected\",\"installed\":false,\"bit_exact\":false}") orelse
        return error.MissingOutcome;
    try t.expect(security.security_rejected and !security.exactness_failed and !security.apply_conflict);
    const conflict = prod.parseInstallOutcome(a, "{\"ok\":false,\"target_kind\":\"open\",\"outcome\":\"apply_conflict\",\"installed\":false,\"bit_exact\":false}") orelse
        return error.MissingOutcome;
    try t.expect(conflict.apply_conflict and !conflict.exactness_failed and !conflict.security_rejected);
    // The success names are the only ones `bit_exact:false` turns into an exactness failure.
    for ([_][]const u8{ "installed", "slower_than_incumbent", "verified" }) |name| {
        const body = try std.fmt.allocPrint(a, "{{\"ok\":false,\"outcome\":\"{s}\",\"installed\":false,\"bit_exact\":false}}", .{name});
        defer a.free(body);
        try t.expect((prod.parseInstallOutcome(a, body) orelse return error.MissingOutcome).exactness_failed);
    }
}

test "install outcome: refusals and unproven bodies record nothing while an exact measurement is one sample" {
    const a = t.allocator;
    for ([_][]const u8{
        "{\"ok\":false,\"installed\":false,\"outcome\":\"compile_error\"}",
        "{\"ok\":false,\"outcome\":\"not_found\"}",
        "{\"ok\":false,\"installed\":false,\"bit_exact\":true,\"outcome\":\"busy\"}",
        "{\"installed\":false,\"outcome\":\"gpu_error\"}",
        "{\"ok\":false,\"installed\":false,\"outcome\":\"validation_error\"}",
        "not json",
        "[]",
        "",
        "{\"ok\":\"true\"}",
        "{\"ok\":1,\"installed\":\"yes\",\"bit_exact\":0,\"outcome\":7}",
        // a success claim alongside a field of the wrong type proves nothing: it is never a neutral sample
        "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"outcome\":7}",
        "{\"ok\":true,\"installed\":true,\"bit_exact\":\"true\"}",
        "{\"ok\":\"yes\",\"bit_exact\":true}",
    }) |body| try t.expect(prod.parseInstallOutcome(a, body) == null);
    // A verified kernel that lost the speed comparison is a real, exact, zero-delta sample.
    const slow = prod.parseInstallOutcome(a, "{\"ok\":true,\"installed\":false,\"bit_exact\":true,\"outcome\":\"slower_than_incumbent\",\"gain_pct\":-2.5}") orelse
        return error.MissingOutcome;
    try t.expectEqual(@as(i32, 0), slow.delta_bps);
    try t.expect(!slow.exactness_failed and !slow.security_rejected and !slow.apply_conflict);
    const installed = prod.parseInstallOutcome(a, "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"outcome\":\"installed\"}") orelse
        return error.MissingOutcome;
    try t.expectEqual(@as(i32, 0), installed.delta_bps);
    const measured = prod.parseInstallOutcome(a, "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"outcome\":\"installed\",\"delta_bps\":137}") orelse
        return error.MissingOutcome;
    try t.expectEqual(@as(i32, 137), measured.delta_bps);
    const negative = prod.parseInstallOutcome(a, "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"delta_bps\":-137}") orelse
        return error.MissingOutcome;
    try t.expectEqual(@as(i32, -137), negative.delta_bps);
    // A delta that does not fit i32, a non-numeric delta and a textual delta are not measurements.
    try t.expectEqual(@as(i32, 0), (prod.parseInstallOutcome(a, "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"delta_bps\":9000000000}") orelse
        return error.MissingOutcome).delta_bps);
    try t.expectEqual(@as(i32, 0), (prod.parseInstallOutcome(a, "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"delta_bps\":\"137\"}") orelse
        return error.MissingOutcome).delta_bps);
    try t.expectEqual(@as(i32, 0), (prod.parseInstallOutcome(a, "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"delta_bps\":1.5}") orelse
        return error.MissingOutcome).delta_bps);
}

test "install producer: the install body alone decides whether a sample is recorded" {
    const outcomes = [_]struct { text: []const u8, records: bool }{
        .{ .text = "{\"ok\":false,\"installed\":false,\"bit_exact\":false,\"outcome\":\"exactness_failed\"}", .records = true },
        .{ .text = "{\"ok\":true,\"installed\":true,\"bit_exact\":true,\"outcome\":\"installed\"}", .records = true },
        .{ .text = "{\"ok\":false,\"installed\":false,\"outcome\":\"compile_error\"}", .records = false },
        .{ .text = "not json", .records = false },
    };
    for (outcomes) |o| try t.expectEqual(o.records, prod.parseInstallOutcome(t.allocator, o.text) != null);
    // The tracked delta is the body's own integer, or zero when it carries none.
    var parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, "{\"delta_bps\":-137}", .{});
    defer parsed.deinit();
    try t.expectEqual(@as(i32, -137), prod.deltaOf(&parsed.value.object));
    var none = try std.json.parseFromSlice(std.json.Value, t.allocator, "{}", .{});
    defer none.deinit();
    try t.expectEqual(@as(i32, 0), prod.deltaOf(&none.value.object));
    const pair_text = "{\"env\":\"" ++ env_a ++ "\",\"allele\":\"al_1\",\"partner\":\"al_2\"}";
    var pair_frame: std.heap.ArenaAllocator = .init(t.allocator);
    defer pair_frame.deinit();
    try t.expectEqualStrings("al_2", (prod.parseObservation(pair_frame.allocator(), pair_text) orelse return error.MissingObservation).partner_id);
}
