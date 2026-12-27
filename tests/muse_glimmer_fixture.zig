//! Host-only ownership and failure injection for the optional Apple GPU bridge.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const LaneHost = struct {
    myelin: ?*Myelin = null,
    pub fn wakeForMyelin(_: *anyopaque) void {}
};
pub const Device = struct {
    pub fn name(_: Device) [*:0]const u8 {
        return "Test GPU";
    }
};
pub const CompileOptions = struct {
    pub fn mlx() CompileOptions {
        return .{};
    }
};
pub const ResidencySet = struct {
    pub const Follow = void;
};
pub const Pipeline = struct {
    pub var live: usize = 0;
    pub fn fromSource(_: Device, _: []const u8, _: CompileOptions, _: []const u8) !Pipeline {
        live += 1;
        return .{};
    }
    pub fn deinit(_: Pipeline) void {
        live -= 1;
    }
};
pub const day0_tuner = struct {
    pub fn chipSlug(_: []const u8, _: []u8) []const u8 {
        return "gpu";
    }
    pub fn modelIdentityHash(_: []const u8) [16]u8 {
        return "0123456789abcdef".*;
    }
};
pub const day0_kernels = struct {
    pub const gemv_source = "probe";
};
pub const tx = struct {
    pub fn idleGemv(m: *Myelin, k: u32, n: u32, _: []const u8, _: Pipeline) void {
        m.shapes[m.count] = .{ k, n };
        m.count += 1;
    }
};
pub const Myelin = struct {
    pub var fail_start: bool = false;
    a: Allocator,
    path: ?[]u8,
    count: usize = 0,
    shapes: [2][2]u32 = undefined,
    started: bool = false,

    pub fn init(a: Allocator, _: std.Io, _: Device, _: void, opts: anytype) !*Myelin {
        const m = try a.create(Myelin);
        m.* = .{ .a = a, .path = opts.cache_path };
        return m;
    }
    pub fn start(m: *Myelin) !void {
        if (fail_start) return error.StartFailed;
        m.started = true;
    }
    pub fn deinit(m: *Myelin, _: ?void) void {
        std.debug.assert(Pipeline.live == 1);
        if (m.path) |p| m.a.free(p);
        m.a.destroy(m);
    }
};

pub fn metalHook(comptime _: type, owner: anytype) *Myelin {
    return owner.myelin;
}
