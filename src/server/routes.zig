//! Live /myelin Web UI and /v1/myelin Open-Kernel HTTP + SSE API for the TensorFold Myelin self-evolving runtime.
const std = @import("std");
const api = @import("engine_api");
const json = @import("json");
const hive_routes = @import("myelin_hive_routes.zig");
const hive_v1 = @import("tf_myelin_hive_v1");
const runtime_mod = @import("myelin_hive_runtime.zig");
const prod = @import("myelin_install_producer.zig");
pub const HiveRuntime = runtime_mod.HiveRuntime;
const Allocator = std.mem.Allocator;

pub const page = @embedFile("myelin.html") ++ @embedFile("myelin_guide.html") ++ @embedFile("myelin_help.html") ++
    @embedFile("myelin_script.html") ++ @embedFile("myelin_actions.html");
pub const disabled_json = "{\"enabled\":false,\"mode\":\"baseline\",\"message\":\"Start tensorfold serve with --myelin to enable the live TensorFold Myelin runtime.\"}";

pub fn Handler(comptime Host: type) type {
    const sse = Host.sse;
    const http_body = Host.http_body;
    const keyless_local = Host.keyless_local;
    const routes = Host.routes;
    const page_headers = Host.page_headers;
    const auth_scope = Host.auth_scope;
    const Server = Host.Server;
    const Conn = Host.Conn;
    return struct {
        /// GET /myelin: serves the zero-dependency live Myelin telemetry & Open-Kernel sandbox dashboard.
        pub fn view(_: *Server, conn: *Conn, _: Allocator) void {
            conn.startResponse(200, null) catch return;
            conn.addHeader("Content-Type", "text/html; charset=utf-8") catch return;
            conn.addHeader("Cache-Control", "no-store") catch return;
            page_headers.add(conn, page_headers.no_frame) catch return;
            var len: [24]u8 = undefined;
            conn.addHeader("Content-Length", std.fmt.bufPrint(&len, "{d}", .{page.len}) catch return) catch return;
            conn.finish(page) catch {};
        }

        /// GET /v1/myelin/status: full JSON snapshot of matmul shapes, open kernels, model profile, witness, and receipts.
        pub fn status(srv: *Server, conn: *Conn, a: Allocator) void {
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            conn.quiet_log = true;
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(200, disabled_json);
            const body = ma.statusJson(a) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        /// GET /v1/myelin/source?id=N or ?open_id=N: returns live compilable Metal 4 kernel source executing on GPU.
        pub fn source(srv: *Server, conn: *Conn, a: Allocator) void {
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            if (parseQueryU32(conn.path, "open_id")) |oid| {
                const body = (ma.sourceOpenJson(a, oid) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) orelse
                    return conn.sendJson(404, "{\"error\":\"open_id not found\"}");
                return conn.sendJson(200, body);
            }
            const id = parseQueryU32(conn.path, "id") orelse return conn.sendJson(400, "{\"error\":\"missing or invalid id or open_id parameter\"}");
            const body = (ma.sourceJson(a, id) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) orelse
                return conn.sendJson(404, "{\"error\":\"shape id not found\"}");
            conn.sendJson(200, body);
        }

        /// GET /v1/myelin/receipts: returns the SHA-256 hash-chained immutable mutation receipt ledger + chain verification.
        pub fn receipts(srv: *Server, conn: *Conn, a: Allocator) void {
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            conn.quiet_log = true;
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const body = ma.receiptsJson(a) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        /// POST /v1/myelin/install: compiles Metal source into this serving process; installed if its bytes equal main's.
        /// An optional `observation` object records this install's outcome in this server's Hive landscape.
        pub fn install(srv: *Server, conn: *Conn, a: Allocator) void {
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const has_store = if (srv.keys) |k| k.enabled() else false;
            const auth_ok = (conn.auth_enabled or has_store) and (!has_store or conn.key_label != null);
            if (installRefusal(srv.config.allow_myelin_install, auth_ok, conn.key_scopes)) |body| return conn.sendJson(403, body);
            const val = switch (json.parse(a, if (raw.len == 0) "{}" else raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                .ok => |v| v,
                .err => return conn.sendJson(400, "{\"error\":\"invalid JSON body\"}"),
            };
            const src = val.strField("source") orelse return conn.sendJson(400, "{\"error\":\"missing source string\"}");
            var observation: ?runtime_mod.InstallObservation = null;
            if (val.get("observation")) |ov| observation = parseObservation(a, observationJson(a, ov) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) orelse return conn.sendJson(400, "{\"error\":\"" ++ runtime_mod.install_observation_error ++ "\"}");
            var spec: api.MyelinInstallSpec = .{
                .source = src,
                .label = val.strField("label") orelse "CUSTOM",
            };
            if (parseJsonU32(val, "shape_id")) |v| spec.shape_id = v;
            if (parseJsonU32(val, "open_id")) |v| spec.open_id = v;
            if (spec.shape_id == 0 and spec.open_id == 0) return conn.sendJson(400, "{\"error\":\"expected shape_id or open_id\"}");
            if (parseJsonU8(val, "row_mult")) |v| spec.row_mult = v;
            if (parseJsonU8(val, "tile_mult")) |v| spec.tile_mult = v;
            if (parseJsonU8(val, "sg_m")) |v| spec.sg_m = v;
            if (parseJsonBool(val, "compact_m1")) |v| spec.compact_m1 = v;
            if (parseJsonBool(val, "inline_sums")) |v| spec.inline_sums = v;
            if (parseJsonBool(val, "force_if_exact")) |v| spec.force_if_exact = v;
            const body = ma.installJson(a, spec) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            if (observation) |obs| recordObserved(srv, a, obs, body);
            conn.sendJson(200, body);
        }

        /// POST /v1/myelin/uninstall: instant <1ms zero-recompile journal undo for a matmul shape or open kernel.
        pub fn uninstall(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "uninstall a Myelin kernel", true)) return;
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const val = switch (json.parse(a, if (raw.len == 0) "{}" else raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                .ok => |v| v,
                .err => return conn.sendJson(400, "{\"error\":\"invalid JSON body\"}"),
            };
            const sid = parseJsonU32(val, "shape_id") orelse 0;
            const oid = parseJsonU32(val, "open_id") orelse 0;
            if (sid == 0 and oid == 0) return conn.sendJson(400, "{\"error\":\"expected shape_id or open_id\"}");
            const body = ma.uninstallJson(a, sid, oid) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        /// POST /v1/myelin/check: returns execution witness proof, SHA-256 identity, and journal depth.
        pub fn check(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "verify a Myelin kernel", true)) return;
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const val = switch (json.parse(a, if (raw.len == 0) "{}" else raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                .ok => |v| v,
                .err => return conn.sendJson(400, "{\"error\":\"invalid JSON body\"}"),
            };
            const sid = parseJsonU32(val, "shape_id") orelse 0;
            const oid = parseJsonU32(val, "open_id") orelse 0;
            if (sid == 0 and oid == 0) return conn.sendJson(400, "{\"error\":\"expected shape_id or open_id\"}");
            const body = ma.checkJson(a, sid, oid) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        /// POST /v1/myelin/profile: arms a single-round real GPU hardware profile pass on the next decode token.
        pub fn profile(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "profile Myelin kernels", true)) return;
            _ = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            ma.requestProfile();
            conn.sendJson(200, "{\"ok\":true,\"armed\":true}");
        }

        /// GET /v1/myelin/graph: returns the Day-0 Declarative Block Graph, fusion opportunities, and live GPU profile.
        pub fn graph(srv: *Server, conn: *Conn, a: Allocator) void {
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            conn.quiet_log = true;
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const body = ma.graphJson(a) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        /// POST /v1/myelin/graph/inspect: the served checkpoint's Day-0 Block Graph; a request may not name another path.
        pub fn inspectGraph(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "inspect the Myelin graph", true)) return;
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const val = switch (json.parse(a, if (raw.len == 0) "{}" else raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                .ok => |v| v,
                .err => return conn.sendJson(400, "{\"error\":\"invalid JSON body\"}"),
            };
            if (val.get("dir") != null) return conn.sendJson(400, "{\"error\":\"graph/inspect reads the served model only; it takes no dir\"}");
            const body = ma.inspectGraphJson(a, "") catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        /// POST /v1/myelin/graph/fuse: compiles and 0-ULP GPU-verifies a fused megakernel against the Day-0 Block Oracle.
        pub fn fuseGraph(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "fuse a Myelin graph kernel", true)) return;
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const val = switch (json.parse(a, if (raw.len == 0) "{}" else raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                .ok => |v| v,
                .err => return conn.sendJson(400, "{\"error\":\"invalid JSON body\"}"),
            };
            const pass = val.strField("pass") orelse "fuse_add_norm_xs";
            const width = parseJsonU32(val, "width") orelse 0;
            const body = ma.fuseJson(a, pass, width) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        /// GET /v1/myelin/export-pckg?id=N or ?open_id=N: exports a Proof-Carrying Kernel Genome for the Myelin Hive.
        pub fn exportPckg(srv: *Server, conn: *Conn, a: Allocator) void {
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const sid = parseQueryU32(conn.path, "id") orelse 0;
            const oid = parseQueryU32(conn.path, "open_id") orelse 0;
            if (sid == 0 and oid == 0) return conn.sendJson(400, "{\"error\":\"missing id or open_id parameter\"}");
            const body = (ma.exportPckgJson(a, sid, oid) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) orelse
                return conn.sendJson(404, "{\"error\":\"target not found\"}");
            conn.sendJson(200, body);
        }

        /// GET /v1/myelin/events: SSE stream of discoveries, background compiles, 0-ULP checks, and hot-swaps.
        pub fn events(srv: *Server, conn: *Conn, _: Allocator) void {
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            conn.quiet_log = true;
            sse.open(conn) catch return;
            const ma = srv.engine.myelinApi() orelse {
                conn.writeAll("event: disabled\ndata: " ++ disabled_json ++ "\n\n") catch {};
                return;
            };
            var last_seq: u64 = parseQueryU64(conn.path, "after") orelse 0;
            var idle_ticks: u32 = 0;
            while (!srv.draining.load(.seq_cst) and !conn.peerGone()) {
                var frame: std.heap.ArenaAllocator = .init(conn.gpa);
                const chunk = ma.eventsSse(frame.allocator(), last_seq, &last_seq) catch {
                    frame.deinit();
                    return;
                };
                if (chunk.len > 0) {
                    const wrote = conn.writeAll(chunk);
                    frame.deinit();
                    wrote catch return;
                    idle_ticks = 0;
                } else {
                    frame.deinit();
                    idle_ticks += 1;
                    if (idle_ticks >= 80) {
                        sse.comment(conn) catch return;
                        idle_ticks = 0;
                    }
                    std.Io.sleep(srv.io, .fromMilliseconds(125), .awake) catch {};
                }
            }
        }

        /// POST /v1/myelin/mode: switches live dispatch mode ("myelin"|"baseline"), continuous toggle, or full rollback.
        pub fn mode(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "change Myelin mode", true)) return;
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            const val = switch (json.parse(a, if (raw.len == 0) "{}" else raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                .ok => |v| v,
                .err => return conn.sendJson(400, "{\"error\":\"invalid JSON body\"}"),
            };
            var changed = false;
            if (val.get("rollback_id")) |rv| {
                if (rv != .int) return conn.sendJson(400, "{\"error\":\"rollback_id must be positive integer\"}");
                const rid = std.fmt.parseInt(u32, rv.int, 10) catch return conn.sendJson(400, "{\"error\":\"rollback_id must be positive integer\"}");
                if (rid == 0) return conn.sendJson(400, "{\"error\":\"rollback_id must be positive integer\"}");
                ma.rollback(rid);
                changed = true;
            }
            if (val.get("continuous")) |cv| {
                if (cv != .bool) return conn.sendJson(400, "{\"error\":\"continuous must be boolean\"}");
                ma.setContinuous(cv.bool);
                changed = true;
            }
            if (val.strField("mode")) |m| {
                if (std.mem.eql(u8, m, "myelin")) {
                    ma.setMode(.myelin);
                    return conn.sendJson(200, "{\"ok\":true,\"mode\":\"myelin\"}");
                }
                if (std.mem.eql(u8, m, "baseline")) {
                    ma.setMode(.baseline);
                    return conn.sendJson(200, "{\"ok\":true,\"mode\":\"baseline\"}");
                }
                return conn.sendJson(400, "{\"error\":\"mode must be myelin or baseline\"}");
            }
            if (changed) return conn.sendJson(200, "{\"ok\":true}");
            conn.sendJson(400, "{\"error\":\"expected mode or continuous field\"}");
        }

        /// POST /v1/myelin/step: nudges an immediate background synthesis and verification pass.
        pub fn step(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "trigger a Myelin synthesis step", true)) return;
            _ = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            ma.triggerStep();
            conn.sendJson(200, "{\"ok\":true}");
        }

        /// POST /v1/myelin/reset: clears evolved kernels back to baseline (and removes disk cache if {"clear_cache":true}).
        pub fn reset(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "reset Myelin kernels", true)) return;
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            const ma = srv.engine.myelinApi() orelse return conn.sendJson(501, disabled_json);
            var clear_cache = false;
            if (raw.len > 0) {
                switch (json.parse(a, raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                    .ok => |val| if (val.get("clear_cache")) |cc| if (cc == .bool) {
                        clear_cache = cc.bool;
                    },
                    .err => {},
                }
            }
            ma.reset(clear_cache);
            conn.sendJson(200, if (clear_cache) "{\"ok\":true,\"clear_cache\":true}" else "{\"ok\":true,\"clear_cache\":false}");
        }

        /// GET /v1/myelin/hive/status: this server's Hive status, disabled when it serves no Myelin API.
        pub fn hiveStatus(srv: *Server, conn: *Conn, a: Allocator) void {
            dispatchHiveRead(srv, conn, a, .status);
        }

        /// GET /v1/myelin/hive/landscape: this server's observed fitness landscape, redacted for non-owners.
        pub fn hiveLandscape(srv: *Server, conn: *Conn, a: Allocator) void {
            dispatchHiveRead(srv, conn, a, .landscape);
        }

        /// POST /v1/myelin/hive/sync: runs one canonical Hive v1 sync pass under owner/admin authorization.
        pub fn hiveSync(srv: *Server, conn: *Conn, a: Allocator) void {
            if (!keyless_local.authorizeAdmin(srv, conn, a, "sync Myelin Hive schedules", true)) return;
            const raw = readBodyOrRefuse(conn, a) orelse return;
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            if (srv.config.confidential) return conn.sendJson(403, "{\"error\":\"hive_disabled_confidential\"}");
            var chip_override: ?[]const u8 = null;
            if (raw.len > 0) {
                const val = switch (json.parse(a, raw) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}")) {
                    .ok => |v| v,
                    .err => return conn.sendJson(400, "{\"error\":\"invalid JSON body\"}"),
                };
                if (val.strField("chip_sku")) |cs| {
                    if (!hive_v1.protocol.isValidChipSku(cs)) return conn.sendJson(400, "{\"error\":\"invalid chip_sku\"}");
                    chip_override = cs;
                }
            }
            var env = hive_v1.store.envFromProcess(a) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            defer env.deinit();
            if (hive_v1.store.hubDisabled(&env)) return conn.sendJson(409, "{\"error\":\"hive_disabled_local_only\"}");
            const loc = hive_v1.store.configDirPath(a, &env) catch return conn.sendJson(500, "{\"error\":\"config_path_unavailable\"}");
            var dir = hive_v1.store.openPrivateDir(srv.io, loc, false) catch |err| switch (err) {
                error.FileNotFound => return conn.sendJson(409, "{\"error\":\"hive_off\"}"),
                else => return conn.sendJson(500, "{\"error\":\"hive_config_error\"}"),
            };
            defer dir.close(srv.io);
            var cfg = hive_v1.store.loadConfig(a, srv.io, dir) catch return conn.sendJson(500, "{\"error\":\"hive_config_error\"}");
            if (cfg.mode == .off) return conn.sendJson(409, "{\"error\":\"hive_off\"}");
            const res = hive_v1.sync_ops.runSync(a, srv.io, &env, dir, &cfg, chip_override, false) catch |err| {
                const code: u16 = switch (err) {
                    error.SignatureInvalid, error.UnsignedManifest, error.PublicKeyMismatch, error.RollbackRevision, error.ScheduleIdMismatch => 502,
                    error.UrlRefused, error.InvalidHubUrl, error.InvalidChipSku => 400,
                    else => 503,
                };
                const err_body = std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"{s}\"}}", .{@errorName(err)}) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
                return conn.sendJson(code, err_body);
            };
            const body = std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{
                .ok = true,
                .schema = hive_v1.protocol.schema_version,
                .mode = res.mode.name(),
                .chip_sku = res.chip_sku,
                .submitted = res.submitted,
                .promoted = res.promoted,
                .manifest_revision = res.manifest_revision,
                .winners = res.winners,
                .candidates = res.candidates,
                .manifest_signed = res.signed,
            }, .{})}) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            conn.sendJson(200, body);
        }

        const HiveRead = enum { status, landscape };

        /// A server with no Myelin API has no Hive console: it refuses instead of reporting another server's state.
        fn dispatchHiveRead(srv: *Server, conn: *Conn, a: Allocator, which: HiveRead) void {
            if (srv.draining.load(.seq_cst)) return routes.sendDraining(conn, "{\"status\":\"draining\"}");
            conn.quiet_log = true;
            if (srv.engine.myelinApi() == null) return conn.sendJson(if (which == .status) 200 else 501, disabled_json);
            const hive = srv.myelinHive() orelse return conn.sendJson(503, "{\"error\":\"hive_runtime_unavailable\"}");
            const has_store = if (srv.keys) |k| k.enabled() else false;
            const auth_enabled = conn.auth_enabled or has_store;
            const role: hive_routes.Role = if (!auth_enabled)
                .owner
            else if (conn.key_scopes.admin)
                .owner
            else if (conn.key_label != null)
                .member
            else
                .anonymous;
            var resp = blk: {
                // The engine reads under its own lock; this one keeps a status snapshot's borrowed body intact.
                hive.lockReads();
                defer hive.unlockReads();
                break :blk hive_routes.dispatch(a, hive.adapter.handler(), .{
                    .method = "GET",
                    .path = conn.path,
                    .role = role,
                    .auth_enabled = auth_enabled,
                }) catch return conn.sendJson(500, "{\"error\":\"out of memory\"}");
            };
            defer resp.deinit(a);
            conn.sendJson(resp.status, resp.body);
        }

        /// The install producer's observation lands in the serving server's own landscape; a full landscape keeps the install.
        /// Only a body that reports real exactness evidence becomes a sample: refusals and failures record nothing.
        fn recordObserved(srv: *Server, a: Allocator, obs: runtime_mod.InstallObservation, body: []const u8) void {
            const hive = srv.myelinHive() orelse return;
            const record = obs.observed(a, body) orelse return;
            hive.recordObservation(record) catch {};
        }

        /// The observation as text for the producer's own parse: the document's JSON, so every value keeps its type.
        fn observationJson(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
            return json.stringify(a, v, .{});
        }

        /// The producer's record rules and the install body's meaning: see `myelin_install_producer.zig`.
        const parseObservation = prod.parseObservation;
        const parseInstallOutcome = prod.parseInstallOutcome;

        /// An installed kernel runs inside the serving process with its memory, so it requires opt-in and an admin key.
        pub fn installRefusal(allow_install: bool, auth_enabled: bool, scopes: auth_scope.Scopes) ?[]const u8 {
            if (!allow_install) return "{\"error\":{\"code\":\"myelin_install_disabled\",\"message\":\"installing a kernel via HTTP is disabled by default; start the server with --allow-myelin-install along with API keys and an admin key\"}}";
            if (!auth_enabled) return "{\"error\":{\"code\":\"keys_required\",\"message\":\"installing a kernel needs API keys: it runs inside the serving process\"}}";
            if (!scopes.admin) return "{\"error\":{\"code\":\"admin_required\",\"message\":\"installing a kernel needs an admin key\"}}";
            return null;
        }

        fn readBodyOrRefuse(conn: *Conn, a: Allocator) ?[]const u8 {
            const body = http_body.read(conn, a, http_body.limit) catch {
                conn.close = true;
                conn.sendJson(500, "{\"error\":\"out of memory\"}");
                return null;
            };
            return switch (body) {
                .ok => |b| b,
                .refused => |msg| {
                    conn.sendError(a, 400, msg, null) catch {};
                    return null;
                },
            };
        }

        fn parseJsonU32(val: json.Value, key: []const u8) ?u32 {
            const v = val.get(key) orelse return null;
            if (v != .int) return null;
            return std.fmt.parseInt(u32, v.int, 10) catch null;
        }

        fn parseJsonU8(val: json.Value, key: []const u8) ?u8 {
            const v = val.get(key) orelse return null;
            if (v != .int) return null;
            return std.fmt.parseInt(u8, v.int, 10) catch null;
        }

        fn parseJsonBool(val: json.Value, key: []const u8) ?bool {
            const v = val.get(key) orelse return null;
            return if (v == .bool) v.bool else null;
        }

        fn parseQueryValue(raw_path: []const u8, key: []const u8) ?[]const u8 {
            const q = std.mem.indexOfScalar(u8, raw_path, '?') orelse return null;
            var it = std.mem.splitScalar(u8, raw_path[q + 1 ..], '&');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
            }
            return null;
        }

        fn parseQueryU32(raw_path: []const u8, key: []const u8) ?u32 {
            const v = parseQueryValue(raw_path, key) orelse return null;
            return std.fmt.parseInt(u32, v, 10) catch null;
        }

        fn parseQueryU64(raw_path: []const u8, key: []const u8) ?u64 {
            const v = parseQueryValue(raw_path, key) orelse return null;
            return std.fmt.parseInt(u64, v, 10) catch null;
        }
    };
}
