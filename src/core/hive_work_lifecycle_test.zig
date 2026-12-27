const std = @import("std");
const t = std.testing;
const p = @import("hive_work_protocol.zig");
const d = @import("hive_work_durable.zig");
const admission = @import("hive_artifact_admission.zig");
const crypto = @import("hive_crypto.zig");
const policy = p.Policy{ .enabled = true };
const model = admission.ModelIdentity{ .digest = @splat(2), .bytes = 4096, .profile = .synthetic_fixture, .validation = @splat(6) };
const permit = p.LocalPermit{ .consent = true, .foreground_busy = false, .memory_fit = true, .thermal_ok = true, .peer = @splat(7), .env = @splat(1), .local_model = @splat(2) };
const result = p.Result{ .artifact = @splat(10), .evidence = @splat(9) };
fn job(seed: u64) p.Work {
    return .{ .env = @splat(1), .model = model.digest, .kernel_abi = @splat(3), .oracle = @splat(4), .operation = .matvec, .shape = .{ 32, 8, 0, 0 }, .rank = 2, .tile = 4, .unroll = 1, .lanes = 2, .seed = seed, .receipt_bytes = 64 };
}

test "checked claim skips withdrawn jobs after a restart but can issue another approved job" {
    const keys = try crypto.generateDeterministic(@splat(12));
    const pk = crypto.publicKeyB64(keys.public_key);
    var catalog = admission.Catalog{ .models = &.{model}, .work = &.{ job(1).digest(), job(2).digest() }, .coordinator_pins = &.{crypto.keyIdFromPublicKey(keys.public_key)} };
    var book: p.Book(2) = .{};
    for ([_]u64{ 1, 2 }) |i| {
        const sig = try crypto.sign(keys, &admission.signingBytes(job(i)));
        _ = try admission.addSigned(2, &book, catalog, policy, &p.encodeWork(job(i)), &pk, &sig);
    }
    const snapshot = try p.checkpoint(2, &book, t.allocator);
    defer t.allocator.free(snapshot);
    var restored = try p.restore(2, snapshot, policy, 0);
    catalog.work = &.{job(2).digest()};
    const current = (try admission.claimChecked(2, &restored, catalog, model, policy, permit, 7, 4)) orelse return error.MissedApprovedWork;
    if (!std.mem.eql(u8, &current.task, &job(2).digest())) return error.WithdrawnJobClaimed;
    try t.expect((try admission.claimChecked(2, &restored, catalog, model, policy, permit, 8, 4)) == null);
}

test "durable rejection keeps the same monotonic tick as the in-memory scheduler" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "pilot.bin" });
    defer t.allocator.free(path);
    var local: d.Local(2) = .{ .a = t.allocator, .io = t.io, .path = path };
    _ = try local.add(job(1), policy);
    const lease = (try local.claim(policy, permit, 10, 10)).?;
    var memory = local.state;
    try t.expectError(error.StaleLease, memory.submit(lease, result, 20));
    try t.expectError(error.StaleLease, local.submit(lease, result, 20));
    try t.expectError(error.ClockRewind, memory.submit(lease, result, 19));
    try t.expectError(error.ClockRewind, local.submit(lease, result, 19));
}

test "a denied claim has consistent clock semantics across adapters" {
    var local: d.Local(1) = .{ .a = t.allocator, .io = t.io, .path = "unused" };
    var memory = local.state;
    try t.expectError(error.NotAllowed, memory.claim(.{}, permit, 11, 3));
    try t.expectError(error.NotAllowed, local.claim(.{}, permit, 11, 3));
    try t.expectError(error.ClockRewind, memory.claim(policy, permit, 10, 3));
    try t.expectError(error.ClockRewind, local.claim(policy, permit, 10, 3));
}

test "foreground and withdrawal of consent prevent assignment after restart" {
    var b: p.Book(1) = .{};
    _ = try b.add(job(1), policy);
    const old = (try b.claim(policy, permit, 1, 10)).?;
    const snapshot = try p.checkpoint(1, &b, t.allocator);
    defer t.allocator.free(snapshot);
    var reopened = try p.restore(1, snapshot, policy, 1);
    var paused = permit;
    paused.consent = false;
    try t.expect((try reopened.claim(policy, paused, 2, 5)) == null);
    paused.consent = true;
    paused.foreground_busy = true;
    try t.expect((try reopened.claim(policy, paused, 3, 5)) == null);
    try t.expectError(error.StaleLease, reopened.submit(old, result, 4));
    const next = (try reopened.claim(policy, permit, 4, 5)).?;
    try t.expectEqual(old.epoch + 1, next.epoch);
    try t.expectEqual(p.Submission.recorded_unverified, try reopened.submit(next, result, 5));
    try t.expectEqual(p.Submission.duplicate, try reopened.submit(next, result, 6));
}

test "durable signed jobs recheck current catalog after restart and still require consent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "approved.bin" });
    defer t.allocator.free(path);
    const keys = try crypto.generateDeterministic(@splat(12));
    const pk = crypto.publicKeyB64(keys.public_key);
    const sig = try crypto.sign(keys, &admission.signingBytes(job(1)));
    var catalog = admission.Catalog{ .models = &.{model}, .work = &.{job(1).digest()}, .coordinator_pins = &.{crypto.keyIdFromPublicKey(keys.public_key)} };
    var local: d.Local(2) = .{ .a = t.allocator, .io = t.io, .path = path };
    _ = try local.addSigned(catalog, policy, &p.encodeWork(job(1)), &pk, &sig);
    var reopened = try d.Local(2).open(t.allocator, t.io, path, policy, 0);
    catalog.work = &.{};
    try t.expect((try reopened.claimChecked(catalog, model, policy, permit, 5, 10)) == null);
    catalog.work = &.{job(1).digest()};
    var paused = permit;
    paused.consent = false;
    try t.expect((try reopened.claimChecked(catalog, model, policy, paused, 6, 10)) == null);
    const lease = (try reopened.claimChecked(catalog, model, policy, permit, 7, 10)).?;
    try t.expectEqual(@as(u64, 1), lease.epoch);
    try t.expectEqual(p.Submission.recorded_unverified, try reopened.submit(lease, result, 8));
    var again = try d.Local(2).open(t.allocator, t.io, path, policy, 8);
    try t.expectEqual(p.Submission.duplicate, try again.submit(lease, result, 9));
}

test "failed checkpoint writes never acknowledge a lease or a receipt" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "atomic.bin" });
    defer t.allocator.free(path);
    var local: d.Local(1) = .{ .a = t.allocator, .io = t.io, .path = path };
    _ = try local.add(job(1), policy);

    // A directory cannot be replaced by the checkpoint file.
    local.path = root;
    try t.expectError(error.UnsafePath, local.claim(policy, permit, 1, 10));
    local.path = path;
    const lease = (try local.claim(policy, permit, 2, 10)) orelse return error.MissingLease;
    try t.expectEqual(@as(u64, 1), lease.epoch);
    local.path = root;
    try t.expectError(error.UnsafePath, local.submit(lease, result, 3));
    local.path = path;
    try t.expectEqual(p.Submission.recorded_unverified, try local.submit(lease, result, 4));
    var restored = try d.Local(1).open(t.allocator, t.io, path, policy, 4);
    try t.expectEqual(p.Submission.duplicate, try restored.submit(lease, result, 5));
}
