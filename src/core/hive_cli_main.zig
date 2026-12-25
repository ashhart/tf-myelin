//! Operational Pure-Zig CLI (`hive-cli`) for Canonical Hive v1 (`tensorfold.myelin.hive.v1`) and landscape.
const std = @import("std");
const hive_cli = @import("hive_cli.zig");
const landscape_mod = @import("hive_landscape.zig");
const hive_v1 = @import("tf_myelin_hive_v1");
const Allocator = std.mem.Allocator;

fn loadLandscapeFile(a: Allocator, io: std.Io, path: []const u8, land: *landscape_mod.Landscape) !bool {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    if (std.mem.indexOf(u8, path, "..") != null) return error.InvalidPath;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(landscape_mod.max_file_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer a.free(bytes);
    return land.loadJson(bytes);
}

fn isCanonicalCmd(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "status") or
        std.mem.eql(u8, cmd, "contribute") or
        std.mem.eql(u8, cmd, "fetch") or
        std.mem.eql(u8, cmd, "sync") or
        std.mem.eql(u8, cmd, "off") or
        std.mem.eql(u8, cmd, "interval") or
        std.mem.eql(u8, cmd, "help") or
        std.mem.eql(u8, cmd, "--help") or
        std.mem.eql(u8, cmd, "-h");
}

pub fn runArgsWithEnv(
    a: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    stdout_w: *std.Io.Writer,
    stderr_w: *std.Io.Writer,
) !u8 {
    var landscape_path: ?[]const u8 = null;
    var filtered: std.ArrayList([]const u8) = .empty;
    defer filtered.deinit(a);

    var i: usize = 1;
    while (i < argv.len) {
        if (std.mem.eql(u8, argv[i], "--landscape-file")) {
            if (landscape_path != null) {
                try stderr_w.writeAll("error: duplicate --landscape-file option\n");
                return 2;
            }
            if (i + 1 >= argv.len) {
                try stderr_w.writeAll("error: --landscape-file requires a path\n");
                return 2;
            }
            landscape_path = argv[i + 1];
            i += 2;
        } else {
            try filtered.append(a, argv[i]);
            i += 1;
        }
    }

    if (filtered.items.len == 0 or isCanonicalCmd(filtered.items[0])) {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        return hive_v1.runWithWriters(arena.allocator(), io, env, filtered.items, stdout_w, stderr_w);
    }

    const cmd = hive_cli.parse(filtered.items) catch |err| {
        try stderr_w.print("{s}\n", .{hive_cli.formatError(err)});
        return 2;
    };

    switch (cmd) {
        .landscape => |opts| {
            var land = landscape_mod.Landscape.init(a, io);
            defer land.deinit();
            if (landscape_path) |path| {
                const ok = loadLandscapeFile(a, io, path, &land) catch {
                    try stderr_w.writeAll("error: failed to read landscape file\n");
                    return 2;
                };
                if (!ok) {
                    try stderr_w.writeAll("error: invalid or missing landscape snapshot\n");
                    return 2;
                }
            }
            const rendered = if (opts.json)
                try land.toJsonForEnv(a, opts.env)
            else
                try land.formatHumanForEnv(a, opts.env);
            defer a.free(rendered);
            try stdout_w.writeAll(rendered);
            if (opts.json) try stdout_w.writeByte('\n');
            return 0;
        },
        else => {
            try stderr_w.writeAll(
                "error: legacy PCKG v2 registry commands are deprecated; use `status|contribute|fetch|sync|off` (tensorfold.myelin.hive.v1)\n",
            );
            return 2;
        },
    }
}

pub fn runArgs(a: Allocator, io: std.Io, argv: []const []const u8, stdout_w: *std.Io.Writer, stderr_w: *std.Io.Writer) !u8 {
    var env = try hive_v1.store.envFromProcess(a);
    defer env.deinit();
    return runArgsWithEnv(a, io, &env, argv, stdout_w, stderr_w);
}

pub fn main(init: std.process.Init) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "league")) {
        return hive_v1.league.run(init, argv[2..]);
    }
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    var err = std.Io.File.stderr().writer(init.io, &err_buf);
    const plain = try init.arena.allocator().alloc([]const u8, argv.len);
    for (argv, 0..) |arg, idx| plain[idx] = arg;
    const code = try runArgsWithEnv(init.gpa, init.io, init.environ_map, plain, &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    return code;
}

test "hive-cli executes landscape JSON and human output and real canonical Hive v1 status" {
    const t = std.testing;
    const a = t.allocator;
    const env_a = "apple-m5-max|metal4|zig-0.17|qwen3_5|decode_gemv";

    var land = landscape_mod.Landscape.init(a, t.io);
    defer land.deinit();
    try land.recordAllele(env_a, "al_1", .{ .delta_bps = 310 });
    try land.recordAllele(env_a, "al_2", .{ .delta_bps = 220 });
    try land.recordAllele(env_a, "al_3", .{ .delta_bps = 180 });
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -150 });
    try land.recordPair(env_a, "al_1", "al_2", .{ .delta_bps = -170 });

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try land.save(tmp.dir, "snap.json");
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    const snap_path = try std.fs.path.join(a, &.{ root, "snap.json" });
    defer a.free(snap_path);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const hive_dir = try std.fs.path.join(a, &.{ root, "hive" });
    defer a.free(hive_dir);
    try env.put("TF_HIVE_DIR", hive_dir);

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();

    const rc_json = try runArgsWithEnv(a, t.io, &env, &.{ "hive-cli", "--landscape-file", snap_path, "landscape", "--env", env_a, "--json" }, &out.writer, &err.writer);
    try t.expectEqual(@as(u8, 0), rc_json);
    try t.expect(std.mem.indexOf(u8, out.written(), "\"avoided_pairs\":[{") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "\"recommendations\":[{") != null);

    var out_human: std.Io.Writer.Allocating = .init(a);
    defer out_human.deinit();
    const rc_human = try runArgsWithEnv(a, t.io, &env, &.{ "hive-cli", "--landscape-file", snap_path, "landscape", "--env", env_a }, &out_human.writer, &err.writer);
    try t.expectEqual(@as(u8, 0), rc_human);
    try t.expect(std.mem.indexOf(u8, out_human.written(), "avoided_pairs:") != null);

    var out_status: std.Io.Writer.Allocating = .init(a);
    defer out_status.deinit();
    const rc_status = try runArgsWithEnv(a, t.io, &env, &.{ "hive-cli", "status", "--json" }, &out_status.writer, &err.writer);
    try t.expectEqual(@as(u8, 0), rc_status);
    try t.expect(std.mem.indexOf(u8, out_status.written(), "\"schema\":\"tensorfold.myelin.hive.v1\"") != null);
    try t.expect(std.mem.indexOf(u8, out_status.written(), "\"mode\":\"off\"") != null);

    // Deprecated legacy PCKG v2 verbs must fail honestly instead of printing canned stubs.
    var out_dep: std.Io.Writer.Allocating = .init(a);
    defer out_dep.deinit();
    var err_dep: std.Io.Writer.Allocating = .init(a);
    defer err_dep.deinit();
    const rc_dep = try runArgsWithEnv(a, t.io, &env, &.{ "hive-cli", "enable" }, &out_dep.writer, &err_dep.writer);
    try t.expectEqual(@as(u8, 2), rc_dep);
    try t.expect(std.mem.indexOf(u8, err_dep.written(), "deprecated") != null);
}
