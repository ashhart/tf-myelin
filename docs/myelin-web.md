# Myelin & Pure-Zig Hive Protocol (`v0.1.0`)

Myelin's kernel search runs in the native serving engine when built with `-Dmyelin=true` and started with `--myelin`.
Every optimization and Hive feature is off by default until explicitly enabled by the host owner.

**An installed kernel runs inside the serving engine's process.** Before any candidate kernel is promoted, the engine
statically pre-screens its materialized source, compiles it, and compares its output bytes against the baseline kernel
on verification inputs. Only bit-exact candidates (`bit_exact == true`) are admitted.

## Post-Quantum Cryptographic Envelopes (NIST FIPS 204 ML-DSA-65)

All Hive genomes, votes, mutations, and Horizontal Gene Transfer (HGT) submissions are signed exclusively with
**ML-DSA-65** (`std.crypto.sign.mldsa.MLDSA65`, `sig_alg: "ml-dsa-65"`) under FIPS 204 domain-separation context
`"tensorfold.myelin.hive.v1"`.

- **Wire encoding:** Strict canonical unpadded base64url for public keys (`1952B` -> `2603` chars), secret keys
  (`4032B` -> `5376` chars), and signatures (`3309B` -> `4412` chars). Padding (`=`), whitespace, non-canonical
  trailing bits, and legacy elliptic-curve algorithms are rejected fail-closed.
- **Pinning:** Publishers and voters are pinned by compact lowercase 64-hex `SHA-256(pk_bytes)` `key_id` fingerprints
  (or full canonical base64url public keys) using constant-time comparison.
- **Size bounds:** Bounded envelope caps (`max_pckg_bytes = 128 KiB`, `max_vote_bytes = 32 KiB`,
  `max_genome_bytes = 256 KiB`) prevent DoS while accommodating post-quantum keys and signatures.

## Ancestor + Canonical Git Unified Diff Submissions

Allele submissions specify a validated `ancestor_id` plus a strict single-file canonical unified `git_diff` rather than
opaque source blobs (`src/core/hive_allele_diff.zig`):

- Rejects path traversal (`..`), absolute paths, backslashes, Windows drive prefixes, NUL/control bytes, non-ASCII,
  symlink modes (`120000`), binary patches (`GIT binary patch`), multi-file headers, overlapping or unsorted hunks,
  integer overflows, and mismatched context or line counts.
- Deterministically applies the diff in memory, checks `SHA-256(materialized_source) == code_sha256`, and runs the
  Phase-2 splice-aware static pre-screen (`screenKernelSource`) on the materialized source.

## Horizontal Gene Transfer (HGT) Recombination

Submissions declare `kind: "mutation"` (`ancestor_id` + non-empty `git_diff`) or `kind: "horizontal_transfer"`
(`ancestor_id` + `2..=4` distinct previously approved/promoted `parent_alleles` + optional glue `git_diff`):

- Enforces strict lineage integrity: rejects unknown, unapproved, quarantined, duplicate, self-referential, mismatched-
  ancestor, or cyclic `parent_alleles`.
- Composes disjoint parent diffs deterministically onto `ancestor_id` (or rejects conflicting hunks unless resolved by
  an explicit verified glue diff).
- Re-runs the full **ML-DSA-65 signature gate**, **Phase-2 splice-aware static security pre-screen on the final
  composed source** (defeating emergent cross-allele smuggling such as `#inc\` + `lude` or comment-stripping attacks),
  and **bit-exactness gate** before acceptance.

## Per-Environment Epistasis & Fitness Landscape

`src/core/hive_landscape.zig` tracks single-allele and canonical unordered pairwise `(min(a,b), max(a,b))` outcomes per
canonical `EnvKey` (`chip_norm|backend|runtime|model_family|target_role`) using integer basis points:

- Classifies alleles and pairs per environment as `unknown`, `promising` (`>= +100 bps`, 0 failures), `neutral`,
  `poor` (`samples >= 2` and `mean <= -100 bps`), or `toxic` (any exactness failure or security rejection).
- **Per-environment admission:** Rejects HGT submissions containing any `.poor` or `.toxic` pair **in that `env_key`**
  (`PoorCombinationForEnv` / `ToxicCombinationForEnv`) while permitting the same pair in other environments where it
  is untested or promising.
- **Predictive recommendations & inspection:** Ranks untested promising pairs, cross-environment transfers, and top
  mutation bases via `recommendForEnv`, exposed via `GET /v1/myelin/hive/landscape` (with optional `?env=<env_key>`)
  and `myelin-hive landscape [--env KEY] [--json]`.
- **Persistence:** Strictly bounded caps with atomic `0o600` (POSIX) snapshot persistence and fail-closed reload.
- **Per-server console:** The TensorFold server serves this landscape from its own `HiveRuntime` (`src/server/myelin_hive_runtime.zig`),
  opened in `Server.init` with that server's allocator and I/O and freed in `Server.deinit`, so a console never outlives the server
  that produced it or reads another server's records. A server whose engine has no Myelin API answers `status` with
  `enabled:false` and `landscape` with `501`.
- **Operational producer:** A `POST /v1/myelin/install` on a server serving Myelin accepts an optional
  `"observation":{"env":ENV_KEY,"allele":ID,"partner":ID}` object. `env` and `allele` must be valid landscape keys; an
  omitted `partner` is an allele-only observation, while a present `partner` must be a non-empty genome id other than
  `allele`. Any other shape (a non-string or empty `partner`, a duplicate id, a bad environment key) is refused with
  `400` before the kernel is installed.
- **What becomes a sample:** The producer records only what the install response body proves. `bit_exact:false` or
  `outcome:"exactness_failed"` records an exactness failure (`.toxic`, no sample); `security_rejected` and
  `apply_conflict` record their own outcomes; a response that is not JSON, reports `ok:false`, or reports
  `installed:false` without `ok:true` records nothing. A measured exact result (for example
  `outcome:"slower_than_incumbent"`, `bit_exact:true`) records one sample with its `delta_bps` when the body carries one.

## Operational Controls

- **Owner-only mutations:** `POST /v1/myelin/hive/{config,tick,sync,publish,verify}` require owner role; non-owner
  status and landscape reads are redacted.
- **SSRF-guarded sync client:** Registry URLs must be public `https://` or explicit loopback `http://`, with bounded
  response sizes, no redirects, and bearer token redaction.
- **Thermal-budget idle daemon:** Verification work runs only while the engine is idle and within configured
  `idle_cadence_s` (`2..600`) and `thermal_budget_ms_per_min` (`200..60000`) limits.
