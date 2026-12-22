const std = @import("std");
const admission = @import("hive_artifact_admission.zig");
const w = @import("hive_work_protocol.zig");
const crypto = @import("hive_crypto.zig");
const t = std.testing;
const model: admission.ModelIdentity = .{ .digest = @splat(2), .bytes = 1234, .profile = .synthetic_fixture, .validation = @splat(9) };
const work: w.Work = .{ .env = @splat(1), .model = @splat(2), .kernel_abi = @splat(3), .oracle = @splat(4), .operation = .matmul_q4k, .shape = .{ 32, 4096, 0, 0 }, .rank = 2, .tile = 64, .unroll = 4, .lanes = 8, .seed = 1, .receipt_bytes = 64 };
test "pinned signed exact work; default catalog refuses; authentic but unknown work refused" {
    const k = try crypto.generateDeterministic(@splat(1));
    const k2 = try crypto.generateDeterministic(@splat(2));
    const pk = crypto.publicKeyB64(k.public_key);
    const pk2 = crypto.publicKeyB64(k2.public_key);
    const sig = try crypto.sign(k, &admission.signingBytes(work));
    const sig2 = try crypto.sign(k2, &admission.signingBytes(work));
    const catalog: admission.Catalog = .{ .models = &.{model}, .work = &.{work.digest()}, .coordinator_pins = &.{crypto.keyIdFromPublicKey(k.public_key)} };
    const payload = w.encodeWork(work);
    try t.expectError(error.UnapprovedWork, admission.admit(.{}, .{}, &payload, &pk, &sig));
    try t.expectEqual(work, try admission.admit(catalog, .{}, &payload, &pk, &sig));
    try t.expectError(error.UntrustedCoordinator, admission.admit(catalog, .{}, &payload, &pk2, &sig2));
    try t.expectError(error.InvalidSignature, admission.admit(catalog, .{}, &payload, &pk, &sig2));
    var changed = work;
    changed.seed += 1;
    const signed_changed = try crypto.sign(k, &admission.signingBytes(changed));
    try t.expectError(error.UnapprovedWork, admission.admit(catalog, .{}, &w.encodeWork(changed), &pk, &signed_changed));
    var no_model = catalog;
    no_model.models = &.{};
    try t.expectError(error.UnknownModel, admission.admit(no_model, .{}, &payload, &pk, &sig));
}
test "raw uploads cannot be interpreted as descriptors; no trailing data, unknown enum or private work" {
    const c: admission.Catalog = .{};
    const policy: w.Policy = .{};
    for ([_][]const u8{ "GGUF\x03\x00\x00\x00", "PK\x03\x04", "{\"prompt\":\"secret\"}", "#!/bin/sh" }) |raw| try t.expectError(error.InvalidDescriptorLength, admission.admit(c, policy, raw, "", ""));
    const payload = w.encodeWork(work);
    for (0..payload.len) |n| try t.expectError(error.InvalidDescriptorLength, admission.admit(c, policy, payload[0..n], "", ""));
    try t.expectError(error.InvalidDescriptorLength, admission.admit(c, policy, &(payload ++ [_]u8{0}), "", ""));
    var bad = payload;
    bad[0] = 255;
    try t.expectError(error.InvalidCheckpoint, admission.admit(c, policy, &bad, "", ""));
    var private = work;
    private.data_class = .private;
    try t.expectError(error.UnsupportedTrack, admission.admit(c, policy, &w.encodeWork(private), "", ""));
}
test "local parser receipt must match exact approved identity, size and profile" {
    const c: admission.Catalog = .{ .models = &.{model} };
    const p: w.LocalPermit = .{ .local_model = model.digest };
    try t.expectEqual(p, try admission.permit(c, model, p));
    try t.expectError(error.UnknownModel, admission.permit(.{}, model, p));
    var bad = model;
    bad.validation = @splat(0);
    try t.expectError(error.UnknownModel, admission.permit(c, bad, p));
    bad = model;
    bad.bytes += 1;
    try t.expectError(error.UnknownModel, admission.permit(c, bad, p));
    bad = model;
    bad.profile = .muse_glimmer_q4k_v3;
    try t.expectError(error.UnknownModel, admission.permit(c, bad, p));
    bad = model;
    bad.digest = @splat(7);
    try t.expectError(error.UnknownModel, admission.permit(c, bad, p));
}

test "signed admission cannot mutate queue on refusal; unvalidated local model cannot lease" {
    const k = try crypto.generateDeterministic(@splat(1));
    const pk = crypto.publicKeyB64(k.public_key);
    const sig = try crypto.sign(k, &admission.signingBytes(work));
    const catalog: admission.Catalog = .{ .models = &.{model}, .work = &.{work.digest()}, .coordinator_pins = &.{crypto.keyIdFromPublicKey(k.public_key)} };
    var book: w.Book(1) = .{};
    const policy: w.Policy = .{ .enabled = true };
    try t.expectError(error.InvalidDescriptorLength, admission.addSigned(1, &book, catalog, policy, "GGUF", &pk, &sig));
    try t.expectEqual(@as(usize, 0), book.len);
    try t.expectEqual(work.digest(), try admission.addSigned(1, &book, catalog, policy, &w.encodeWork(work), &pk, &sig));
    const p: w.LocalPermit = .{ .consent = true, .foreground_busy = false, .thermal_ok = true, .memory_fit = true, .local_model = model.digest, .env = work.env, .peer = @splat(6) };
    var invalid = model;
    invalid.validation = @splat(0);
    try t.expectError(error.UnknownModel, admission.claimChecked(1, &book, catalog, invalid, policy, p, 0, 10));
    try t.expect((try admission.claimChecked(1, &book, catalog, model, policy, p, 0, 10)) != null);
}
