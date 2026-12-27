//! Only typed, declarative parameters and synthetic fixture evidence cross the league boundary.
const std = @import("std");
pub const Report = struct {
    bytes: [1024]u8 = undefined,
    len: usize = 0,

    pub fn json(self: *const Report) []const u8 {
        return self.bytes[0..self.len];
    }
};
pub const Backend = enum { metal, cuda };

pub fn digest(first: []const u8, second: []const u8) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(first);
    hash.update(second);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn chipSlug(buffer: *[64]u8, raw: []const u8) ?[]const u8 {
    var n: usize = 0;
    var dash = false;
    for (raw) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            dash = n > 0;
            continue;
        }
        if (n + @as(usize, @intFromBool(dash)) >= buffer.len) return null;
        if (dash) {
            buffer[n] = '-';
            n += 1;
            dash = false;
        }
        buffer[n] = std.ascii.toLower(c);
        n += 1;
    }
    if (n < 3 or std.mem.startsWith(u8, buffer[0..n], "unknown")) return null;
    return buffer[0..n];
}

pub fn make(comptime backend: Backend, chip: []const u8, key: anytype, g: anytype, ev: anytype) ?Report {
    if (!ev.passed_exact or !ev.bit_exact) return null;
    const witness = ev.league_witness orelse return null;
    const base: f64 = ev.baseline_us;
    const time: f64 = ev.candidate_us;
    if (!std.math.isFinite(base) or !std.math.isFinite(time) or base > 1e8 or time < 0.01 or time >= base) return null;
    if ((base - time) * 100 < base * 1.5) return null;
    var sku: [64]u8 = undefined;
    const chip_sku = chipSlug(&sku, chip) orelse return null;
    const op: []const u8 = if (std.mem.eql(u8, @tagName(key.kind), "day0_prefill")) "day0_gqa_prefill" else @tagName(key.kind);
    if (!std.mem.startsWith(u8, op, "day0_") or key.k == 0) return null;
    const quantized = std.mem.startsWith(u8, op, "day0_q");
    // The live Metal dispatcher uses bits=16 for BF16. The cache uses bits=0.
    const bf16 = key.bits == 0 or (backend == .metal and key.bits == 16);
    if (!quantized and (!bf16 or key.group != 0)) return null;
    var qbuf: [32]u8 = undefined;
    const quant: []const u8 = if (quantized) blk: {
        const bits: u8 = if (key.bits > 0) key.bits else if (backend == .cuda or key.xs) 4 else 8;
        const group: u16 = if (key.group > 0) key.group else 64;
        if ((bits < 2 or bits > 4) and bits != 6 and bits != 8) return null;
        if (group != 32 and group != 64 and group != 128) return null;
        break :blk std.fmt.bufPrint(&qbuf, "mlx_q{d}_g{d}", .{ bits, group }) catch return null;
    } else "bf16";
    var shape: [64]u8 = undefined;
    const shape_key = std.fmt.bufPrint(&shape, "k={d},n={d}", .{ key.k, key.n }) catch return null;
    var rev: [32]u8 = undefined;
    const codegen_rev: []const u8 = if (backend == .metal) "day0-metal-v1" else std.fmt.bufPrint(&rev, "day0-cuda-sm{d}-v1", .{g.sm_arch}) catch return null;
    // Versioned templates distinguish column grouping, scratch use and pipeline stages without sending source.
    const dna = if (backend == .metal) .{
        .template_id = @as(u16, g.cols_per_sg) * 2 + @as(u16, @intFromBool(g.tg_x_cache)),
        .simdgroups = g.sgs_per_tg,
        .tile_m = g.tile_m,
        .tile_n = g.tile_n,
        .vec_width = g.vec_load,
        .unroll = g.unroll,
    } else .{
        .template_id = @as(u16, g.cols_per_warp) * 16 + g.smem_stages,
        .warps = g.warps,
        .threads_x = g.block_x,
        .tile_m = g.tile_m,
        .tile_n = g.tile_n,
        .tile_k = g.tile_k,
        .vec_width = g.vec_width,
        .unroll = g.unroll,
    };
    var report: Report = .{};
    const raw = std.fmt.bufPrint(&report.bytes, "{f}", .{std.json.fmt(.{
        .schema = "tensorfold.myelin.hive.v1",
        .chip_sku = chip_sku,
        .op_kind = op,
        .quantization = quant,
        .codegen_rev = codegen_rev,
        .shape_key = shape_key,
        .schedule_dna = dna,
        .baseline_us = base,
        .candidate_us = time,
        .witness_digest = @as([]const u8, &witness),
        .exact_0ulp = true,
    }, .{})}) catch return null;
    report.len = raw.len;
    return report;
}
