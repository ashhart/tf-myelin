# TensorFold Myelin (`ashhart/tf-myelin`)

Optional, 100% Pure-Zig companion package for [TensorFold](https://github.com/ashhart/TensorFold) containing:

- **Myelin Metal & Day-0 runtime** (`src/core/`): self-evolving Metal 4 kernel synthesis, 0-ULP verification sandbox, Proof-Carrying Kernel Genomes (PCKG), and Day-0 Universal Block Graph execution.
- **Myelin CUDA NVRTC & Day-0 runtime** (`src/cuda/`, `src/native/day0_cuda*.zig`): NVRTC PTX JIT compilation, launch-spec admission, 0-ULP verification gate, Hive round-trip export/install/check/uninstall for verified Day-0 CUDA open kernels, and Day-0 CUDA serving host.
- **Post-Quantum Pure-Zig Hive (`v0.1.0`)** (`src/core/hive*.zig`, `src/server/myelin_hive_*.zig`):
  - **NIST FIPS 204 ML-DSA-65 signatures** (`std.crypto.sign.mldsa.MLDSA65`, domain context `"tensorfold.myelin.hive.v1"`, strict canonical unpadded base64url keys/signatures, SHA-256 `key_id` pinning).
  - **Ancestor + Canonical Git Unified Diff submissions** (`hive_allele_diff.zig`): strict single-file diff validation, deterministic in-memory materialization, SHA-256 digest binding, and Phase-2 splice-aware static pre-screen on the materialized source.
  - **Horizontal Gene Transfer (HGT) recombination** (`hive_hgt.zig`): lineage integrity and cycle checks over 2..=4 approved parents, deterministic composition, mandatory ML-DSA-65 + post-composition security pre-screen (blocking emergent cross-allele smuggling) + bit-exactness verification.
  - **Per-Environment Epistasis & Fitness Landscape** (`hive_landscape.zig`): canonical `chip_norm|backend|runtime|model_family|target_role` tracking in integer basis points, per-environment `.poor`/`.toxic` pair admission gating with cross-environment isolation, predictive recommendations, atomic snapshots, `GET /v1/myelin/hive/landscape`, and `myelin-hive landscape` CLI. The server's landscape is one `HiveRuntime` per `Server` (`src/server/myelin_hive_runtime.zig`), opened with that server's I/O and freed with it, and `POST /v1/myelin/install` records the observation it carries there, but only when the install body proves an exact result (`bit_exact:true`); an `exactness_failed` body records a toxic failure with no sample and a refused or unreadable body records nothing.
  - **Verifier, Quorum Reputation, Journal, Metrics, Sync Client, Idle Daemon, Engine, CLI & HTTP Routes**: PCKG v1 verification and static pre-screen, Sybil-resistant quorum consensus, atomic snapshots and hash-chained journal, lock-free metrics/histograms, SSRF-guarded HTTPS sync client, and thermal-budget idle orchestrator.
- **Live `/myelin` Web UI & `/v1/myelin/*` HTTP/SSE API** (`src/server/`): embedded zero-dependency HTML/JS dashboard and control endpoints.

Core `ashhart/TensorFold` ships with **zero** Myelin or Hive source files on disk by default (`-Dmyelin=false`). Users opt in explicitly:

```sh
# Build TensorFold with a local tf-myelin checkout
zig build -Dmyelin=true -Dmyelin-path=/path/to/tf-myelin

# Or via the release installer (downloads the opt-in -myelin edition archive)
sh install.sh --with-myelin
```

## Standalone Verification

Run all standalone Pure-Zig Hive, ML-DSA-65, ancestor diff, HGT, fitness landscape, and Myelin admission/contract test suites directly inside this package without TensorFold or a GPU:

```sh
zig build -Dfixed-cpu test --summary all
```

## Attribution & Notes

- **Contributors:** Includes Day-0 CUDA open-kernel Hive round-trip support (`src/native/day0_cuda_hive.zig`, `src/native/day0_cuda.zig`, `src/cuda/day0_cuda_codegen.zig`, `src/cuda/day0_cuda_tuner.zig`, `src/cuda/sandbox.zig`) contributed by Joshua Warren (TensorFold PR #11207).
- **100% Pure Zig:** Zero Python runtime or build scripts are included in `tf-myelin`.
- **License:** Apache-2.0 (see [LICENSE](LICENSE) and [NOTICE](NOTICE)).
