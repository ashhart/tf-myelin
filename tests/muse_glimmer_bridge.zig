const std = @import("std");
const t = std.testing;
const fx = @import("fixture");
const bridge = @import("bridge");
const Host = struct {
    gpu: ?struct { device: fx.Device = .{}, queue: void = {} } = .{},
    model: ?struct { c: struct { hidden: u32 = 6656, intermediate: u32 = 19968 } = .{} } = .{},
    host: ?fx.LaneHost = .{},
};
const Bridge = bridge.BridgeFor(Host);

test "Muse: the idle probes use the model dimensions and never replace an existing hook" {
    var h = Host{};
    try t.expectError(error.MyelinDisabled, Bridge.attach(t.allocator, t.io, &h, .{}));
    {
        const b = try Bridge.attach(t.allocator, t.io, &h, .{ .on = true, .cache_dir = "unused", .no_cache = true });
        defer b.deinit();
        const m = h.host.?.myelin.?;
        try t.expect(m.started and m.path == null);
        try t.expectEqual(2, m.count);
        try t.expectEqual([2]u32{ 6656, 19968 }, m.shapes[0]);
        try t.expectEqual([2]u32{ 19968, 6656 }, m.shapes[1]);
        try t.expectError(error.AlreadyAttached, Bridge.attach(t.allocator, t.io, &h, .{ .on = true }));
        try t.expectEqual(m, h.host.?.myelin.?);
    }
    try t.expect(h.host.?.myelin == null);
    try t.expectEqual(0, fx.Pipeline.live);
}

test "Muse: failed background startup clears the hook and frees the pipeline and cache" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var h = Host{};
    fx.Myelin.fail_start = true;
    defer fx.Myelin.fail_start = false;
    try t.expectError(error.StartFailed, Bridge.attach(t.allocator, t.io, &h, .{ .on = true, .cache_dir = path }));
    try t.expect(h.host.?.myelin == null);
    try t.expectEqual(0, fx.Pipeline.live);
}
