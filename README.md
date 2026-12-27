# TensorFold Myelin (`ashhart/tf-myelin`)

Optional, 100% Pure-Zig companion package for [TensorFold](https://github.com/ashhart/TensorFold) containing:

- **Myelin Metal & Day-0 runtime** (`src/core/`): self-evolving Metal 4 kernel synthesis, 0-ULP verification sandbox, Day-0 Universal Block Graph execution, and symlink-safe private schedule caches (`cache_io.zig`).
- **Myelin CUDA NVRTC & Day-0 runtime** (`src/cuda/`, `src/native/day0_cuda*.zig`): NVRTC PTX JIT compilation, launch-spec admission, 0-ULP verification gate, Hive round-trip export/install/check/uninstall for verified Day-0 CUDA open kernels, and hardened safetensors/cache bounds.
- **Canonical Myelin Hive v1 (`tensorfold.myelin.hive.v1`)** (`src/hive_v1/`, `src/league/`):
  - **Strict zero-logs, 100% off by default (both fetch and push):** talks to `https://tensorfold.dev/api/myelin/v1/*` (`TF_HIVE_URL` env override for local/staging testing; strictly blocked under `--confidential` or `HF_HUB_OFFLINE=1`).
  - **Strict zero-lossy 0-ULP contract:** every submitted and fetched schedule requires `exact_0ulp: true`, a 64-char SHA-256 `witness_digest`, measured gain `>= 1.5%`, declarative `schedule_dna` bounds (11-key allowlist), and deterministic schedule ID verification.
  - **Pinned Ed25519 manifest verification:** verifies `signature_ed25519` over recursive sorted `canonicalJson(payload)` against the pinned production Ed25519 public key (`TF_HIVE_PUBKEY` override for staging/mock hubs) with anti-rollback revision enforcement.
  - **Unified CLI (`tensorfold settings hive` / `hive-cli`):** `status`, `contribute`, `fetch`, `sync`, `off`, `interval`, plus optional contributor league commands (`join`, `link`, `resume`, `key`, `forget`).
  - **Local fitness landscape & `HiveRuntime`** (`src/core/hive_landscape.zig`, `src/server/myelin_hive_runtime.zig`): per-server epistasis landscape console (`/v1/myelin/hive/status`, `/v1/myelin/hive/landscape`, `/v1/myelin/hive/sync`).
  - Legacy experimental PCKG v2 registry client (`src/core/hive_client.zig` targeting `/v1/genomes` and `/v1/votes`) is deprecated and isolated from live code paths.
- **Live `/myelin` Web UI & `/v1/myelin/*` HTTP/SSE API** (`src/server/`): embedded zero-dependency HTML/JS dashboard and control endpoints.

Core `ashhart/TensorFold` ships with **zero** Myelin or Hive source files on disk by default (`-Dmyelin=false`). Users opt in explicitly:

```sh
# Build TensorFold with a local tf-myelin checkout
zig build -Dmyelin=true -Dmyelin-path=/path/to/tf-myelin

# Or via the release installer (downloads the opt-in -myelin edition archive)
sh install.sh --with-myelin
```

## Join the Hive

The first time a compatible TensorFold server starts Myelin in a foreground terminal, it offers a public nickname. Press Enter to skip and stay private. To join, choose a nickname and confirm with **y**. The profile applies to this session and later sessions on this device. You can also run `tensorfold settings hive join` or `hive-cli league join` later.

A verified discovery earns **100 XP**, the Spark badge and Scout rank. Confirm a winning schedule for **25 XP** and the Witness badge. An independent confirmation is required before points are awarded. Use `tensorfold settings hive score` to see your progress. Your profile also works in [daily Hive Relay](https://tensorfold.dev/myelin#daily). Keep your recovery key private and export it only to a protected destination.

Your nickname and statistics are public. Only qualifying synthetic Day-0 kernel results are shared automatically, including chip type, operation, shape, quantization, schedule parameters, timings and verification digests. Prompts, model names and weights stay private. Joining does not enable anonymous sync or downloads. Run `tensorfold settings hive off` to pause. Existing profiles and Hive preferences, unattended jobs, custom Hive directories or endpoints, `HF_HUB_OFFLINE=1` and confidential sessions skip the invitation.

## Muse Glimmer on Metal

With a compatible TensorFold host and `--myelin`, Muse Glimmer runs idle BF16 matrix-vector experiments at the loaded MLP dimensions. Inspect `/v1/myelin/status` for activity and verified schedules. The results describe synthetic kernels. Native BF16, EXL3 and Q4_K inference keeps its original dispatch and arithmetic. A serving speedup needs a separate matched device measurement.

## Canonical Hive v1 CLI

```sh
tensorfold settings hive status
tensorfold settings hive contribute
tensorfold settings hive fetch
tensorfold settings hive sync
tensorfold settings hive off
```

Optional contributor league (separate explicit opt-in):

```sh
tensorfold settings hive join Nova_7 --public
tensorfold settings hive score --json
tensorfold settings hive link --stdin --public
tensorfold settings hive resume --public
tensorfold settings hive key --export
tensorfold settings hive forget
```

## Standalone Verification

```sh
zig build -Dfixed-cpu test --summary all
```

## License

Apache-2.0 (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).
