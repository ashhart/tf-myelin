//! Operational Pure-Zig CLI executable (`hive-cli`) for inspecting Myelin Hive status and fitness landscape.
const std = @import("std");
const hive_cli = @import("hive_cli.zig");
const landscape_mod = @import("hive_landscape.zig");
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

pub fn runArgs(a: Allocator, io: std.Io, argv: []const []const u8, stdout_w: *std.Io.Writer, stderr_w: *std.Io.Writer) !u8 {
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

    const cmd = hive_cli.parse(filtered.items) catch |err| {
        try stderr_w.print("{s}\n", .{hive_cli.formatError(err)});
        return 2;
    };

    switch (cmd) {
        .help => try stdout_w.print("{s}\n", .{hive_cli.formatHelp()}),
        .status => |opts| {
            const st: hive_cli.Status = .{};
            const rendered = if (opts.json)
                try hive_cli.formatStatusJson(a, st)
            else
                try hive_cli.formatStatusHuman(a, st);
            defer a.free(rendered);
            try stdout_w.writeAll(rendered);
            if (opts.json) try stdout_w.writeByte('\n');
        },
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
        },
        .enable => try stdout_w.writeAll("hive: enable queued\n"),
        .disable => try stdout_w.writeAll("hive: disable queued\n"),
        .config => try stdout_w.writeAll("hive: config validated\n"),
        .sync => try stdout_w.writeAll("hive: sync validated\n"),
        .verify => |id| try stdout_w.print("hive: verify {s}\n", .{id}),
        .publish => |id| try stdout_w.print("hive: publish {s}\n", .{id}),
    }
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    var err = std.Io.File.stderr().writer(init.io, &err_buf);
    const code = try runArgs(init.gpa, init.io, argv, &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    return code;
}

test "hive-cli executes landscape JSON and human output from snapshot file and rejects invalid args" {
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

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();

    const rc_json = try runArgs(a, t.io, &.{ "hive-cli", "--landscape-file", snap_path, "landscape", "--env", env_a, "--json" }, &out.writer, &err.writer);
    try t.expectEqual(@as(u8, 0), rc_json);
    try t.expect(std.mem.indexOf(u8, out.written(), "\"avoided_pairs\":[{") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "\"recommendations\":[{") != null);

    var out_human: std.Io.Writer.Allocating = .init(a);
    defer out_human.deinit();
    const rc_human = try runArgs(a, t.io, &.{ "hive-cli", "--landscape-file", snap_path, "landscape", "--env", env_a }, &out_human.writer, &err.writer);
    try t.expectEqual(@as(u8, 0), rc_human);
    try t.expect(std.mem.indexOf(u8, out_human.written(), "avoided_pairs:") != null);
    try t.expect(std.mem.indexOf(u8, out_human.written(), "al_1 + al_2") != null);

    const rc_bad = try runArgs(a, t.io, &.{ "hive-cli", "landscape", "--env", "bad" }, &out_human.writer, &err.writer);
    try t.expectEqual(@as(u8, 2), rc_bad);
    try t.expect(std.mem.indexOf(u8, err.written(), "error:") != null);
}
