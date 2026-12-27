//! Standalone Zig 0.17 build for `ashhart/tf-myelin` (Pure-Zig Myelin + Canonical Hive v1 package).
const std = @import("std");

pub fn build(b: *std.Build) void {
    const fixed_cpu = b.option(bool, "fixed-cpu", "Compile host code for one CPU, so a kept build cache fits other machines") orelse false;
    if (fixed_cpu and b.graph.host.result.cpu.arch == .x86_64) {
        b.graph.host = b.resolveTargetQuery(.{ .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 } });
    }
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Named modules exported for TensorFold when built with `-Dmyelin=true`.
    const hive_engine_mod = b.addModule("hive_engine", .{ .root_source_file = b.path("src/core/hive_engine.zig") });
    const hive_v1_mod = b.addModule("hive_v1", .{
        .root_source_file = b.path("src/hive_v1_pkg.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    _ = b.addModule("league", .{
        .root_source_file = b.path("src/league/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const day0_admit_mod = b.addModule("day0_admit", .{ .root_source_file = b.path("src/core/day0_admit.zig") });
    const core_root_mod = b.addModule("core_root", .{ .root_source_file = b.path("src/core/root.zig") });
    core_root_mod.addImport("tf_myelin_day0_admit", day0_admit_mod);
    _ = b.addModule("myelin_contract", .{ .root_source_file = b.path("src/core/myelin_contract.zig") });
    _ = b.addModule("cuda_root", .{ .root_source_file = b.path("src/cuda/root.zig") });
    const server_routes_mod = b.addModule("server_routes", .{ .root_source_file = b.path("src/server/routes.zig") });
    server_routes_mod.addImport("hive_engine", hive_engine_mod);
    server_routes_mod.addImport("tf_myelin_hive_v1", hive_v1_mod);
    const hive_routes_mod = b.addModule("hive_routes", .{ .root_source_file = b.path("src/server/myelin_hive_routes.zig") });
    hive_routes_mod.addImport("hive_engine", hive_engine_mod);
    _ = b.addModule("native_day0_cuda", .{ .root_source_file = b.path("src/native/day0_cuda.zig") });
    _ = b.addModule("native_day0_metal", .{ .root_source_file = b.path("src/native/day0_metal.zig") });
    _ = b.addModule("native_muse_glimmer_myelin", .{ .root_source_file = b.path("src/native/muse_glimmer_myelin.zig") });
    _ = b.addModule("native_qwen27_myelin", .{ .root_source_file = b.path("src/native/qwen27_myelin.zig") });

    // Operational standalone `hive-cli` executable (installable + cross-compilable to Windows).
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/core/hive_cli_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_mod.addImport("tf_myelin_hive_v1", hive_v1_mod);
    const cli_exe = b.addExecutable(.{ .name = "hive-cli", .root_module = cli_mod });
    b.installArtifact(cli_exe);
    const cli_step = b.step("hive-cli", "Build the operational Pure-Zig Myelin Hive CLI");
    cli_step.dependOn(&b.addInstallArtifact(cli_exe, .{}).step);

    const test_step = b.step("test", "Run standalone Pure-Zig Myelin & Hive host tests");

    const standalone_tests = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "muse-glimmer-bridge", .path = "tests/muse_glimmer_bridge.zig" },
        .{ .name = "hive-v1-e2e", .path = "src/hive_v1_e2e_test.zig" },
        .{ .name = "hive-league", .path = "src/league/test.zig" },
        .{ .name = "cache-io", .path = "src/core/cache_io.zig" },
        .{ .name = "myelin-contract", .path = "src/core/myelin_contract.zig" },
        .{ .name = "day0-admit", .path = "src/core/day0_admit_test.zig" },
        .{ .name = "hive-store", .path = "src/core/hive_store_test.zig" },
        .{ .name = "hive-canonical", .path = "src/core/hive_canonical_test.zig" },
        .{ .name = "hive-config", .path = "src/core/hive_config_test.zig" },
        .{ .name = "hive-daemon", .path = "src/core/hive_daemon_test.zig" },
        .{ .name = "hive-thermal-budget", .path = "src/core/hive_thermal_budget_test.zig" },
        .{ .name = "hive-client", .path = "src/core/hive_client_test.zig" },
        .{ .name = "hive-engine", .path = "src/core/hive_engine_test.zig" },
        .{ .name = "hive-cli", .path = "src/core/hive_cli_test.zig" },
        .{ .name = "hive-cli-main", .path = "src/core/hive_cli_main.zig" },
        .{ .name = "hive-pckg-verify", .path = "src/core/hive_pckg_verify_test.zig" },
        .{ .name = "hive-reputation", .path = "src/core/hive_reputation_test.zig" },
        .{ .name = "hive-journal", .path = "src/core/hive_journal_test.zig" },
        .{ .name = "hive-work-protocol", .path = "src/core/hive_work_protocol_test.zig" },
        .{ .name = "hive-work-lifecycle", .path = "src/core/hive_work_lifecycle_test.zig" },
        .{ .name = "hive-artifact-admission", .path = "src/core/hive_artifact_admission_test.zig" },
        .{ .name = "hive-metrics", .path = "src/core/hive_metrics_test.zig" },
        .{ .name = "hive-allele-diff", .path = "src/core/hive_allele_diff_test.zig" },
        .{ .name = "hive-hgt", .path = "src/core/hive_hgt_test.zig" },
        .{ .name = "hive-landscape", .path = "src/core/hive_landscape_test.zig" },
        .{ .name = "hive-landscape-topk", .path = "src/core/hive_landscape_topk_test.zig" },
        .{ .name = "hive-routes", .path = "src/server/myelin_hive_routes_test.zig" },
        .{ .name = "hive-runtime", .path = "src/server/myelin_hive_runtime_test.zig" },
        .{ .name = "install-producer", .path = "src/server/myelin_install_observation_test.zig" },
    };

    const compile_step = b.step("compile-all", "Compile hive-cli and all standalone test targets without running (for cross-compilation)");
    compile_step.dependOn(&cli_exe.step);

    const mo_stub = b.createModule(.{
        .root_source_file = b.path("src/module_ownership_stub.zig"),
        .target = target,
        .optimize = optimize,
    });
    const mo_core = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "tf_myelin_day0_admit", .module = day0_admit_mod },
            .{ .name = "tf_host", .module = mo_stub },
            .{ .name = "metal", .module = mo_stub },
            .{ .name = "lanes", .module = mo_stub },
            .{ .name = "sys", .module = mo_stub },
        },
    });
    const mo_server = b.createModule(.{
        .root_source_file = b.path("src/server/routes.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "hive_engine", .module = hive_engine_mod },
            .{ .name = "tf_myelin_hive_v1", .module = hive_v1_mod },
            .{ .name = "engine_api", .module = mo_stub },
            .{ .name = "json", .module = mo_stub },
        },
    });
    const mo_mod = b.createModule(.{
        .root_source_file = b.path("src/module_ownership_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "tf_myelin_core", .module = mo_core },
            .{ .name = "tf_myelin_server", .module = mo_server },
            .{ .name = "tf_myelin_hive_v1", .module = hive_v1_mod },
            .{ .name = "tf_myelin_day0_admit", .module = day0_admit_mod },
        },
    });
    const mo_exe = b.addTest(.{ .name = "module-ownership", .root_module = mo_mod });
    compile_step.dependOn(&mo_exe.step);
    const mo_run = b.addRunArtifact(mo_exe);
    b.step("test-module-ownership", "module-ownership").dependOn(&mo_run.step);
    test_step.dependOn(&mo_run.step);

    for (standalone_tests) |spec| {
        const mod = b.createModule(.{
            .root_source_file = b.path(spec.path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        mod.addImport("hive_engine", hive_engine_mod);
        if (std.mem.eql(u8, spec.name, "muse-glimmer-bridge")) {
            const fixture = b.createModule(.{ .root_source_file = b.path("tests/muse_glimmer_fixture.zig") });
            const bridge = b.createModule(.{ .root_source_file = b.path("src/native/muse_glimmer_myelin.zig") });
            for ([_][]const u8{ "metal", "engine_api", "tf_myelin_core" }) |name| bridge.addImport(name, fixture);
            mod.addImport("fixture", fixture);
            mod.addImport("bridge", bridge);
        }
        if (std.mem.eql(u8, spec.name, "hive-cli-main")) {
            mod.addImport("tf_myelin_hive_v1", hive_v1_mod);
        }
        const test_exe = b.addTest(.{ .name = spec.name, .root_module = mod });
        compile_step.dependOn(&test_exe.step);
        const run = b.addRunArtifact(test_exe);
        const one = b.step(b.fmt("test-{s}", .{spec.name}), spec.name);
        one.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }
}
