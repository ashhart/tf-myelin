# Local work protocol for a single coordinator

This is a transport-free first implementation of a coordinator and local
worker admission contract. It does **not** enable native federation, send
any request, install code, publish a schedule, admit untrusted executables,
or train a model. Only public/synthetic kernel schedule descriptors are
admitted. Inference and training are explicit unsupported tracks. A result
is recorded **unverified**, never installable or promoted.

A work identity is a versioned SHA256 of fixed, canonical little-endian
fields: workload kind, data class, operation, shape, bounded tile/unroll/lane
parameters, seed, and exact environment/model/kernel ABI/reference digests.
There is no field for a prompt, path, shader source/binary or model weight.
Remote systems need not move the model: the worker must already have exactly
the local model identity and hardware environment. Policy defaults off;
local consent, foreground, thermal and memory fit are mandatory for claim.
Tightened policy is checked again at lease time.

The local bounded FIFO uses coordinator-monotonic ticks, a checked expiry and
per-task lease epoch; at most one live lease, retry only after expiry,
exact owner/epoch/expiry matching, stale result refusal and identical duplicate
acknowledgement (conflicting digest refuses). Submission is not verification.
`checkpoint` uses 164-byte work records, 278-byte state entries, fixed
endianness, bounded count, digest, structural validation. On restart every
outstanding lease is fenced; accepted-unverified receipts remain deduplicated.
A trusted monotonic minimum tick can detect rollback; a hash alone cannot
prevent malicious rewrite/rollback. `Local` reuses existing private atomic
file replacement, committing state before returning a lease or first receipt;
failed writes leave in-memory state unchanged. Explicit single-writer private
directory requirement; full power-loss directory sync, multi-coordinator
transactions and authenticated transport remain future gates. The snapshot
pilot is bounded <=1024 records; larger deployments need append-only/WAL or
transactional storage, not rewriting the entire catalogue on every claim.

For catalog jobs use `Local.addSigned` and `Local.claimChecked`. A claim
checks current job approval even after a restart. Removing a digest stops
new claims for that job. An empty list allows none. The lower-level
`add` and `claim` methods are for trusted local use only. This pilot
does not start workers or retract work already in progress.

Rejected scheduler operations advance the in-process clock as they do in
the in-memory book. They do not persist a checkpoint. Failed writes leave
the book unchanged. Pass a trusted minimum tick when reopening a book.
Joining the contributor league does not opt anyone into this pilot.
A receipt in this book earns no XP and cannot activate a kernel.

Focused tests cover default-off/foreground/thermal/model/env refusal,
canonical identity, unsupported data/work tracks, bounds and overflow,
policy tightening, lease expiry/retry and duplicate mismatch, corruption,
rollback, restart fence, atomic write failure and clock monotonicity under
no-effect polls. Run `zig test src/core/hive_work_protocol_test.zig` with
Zig 0.17.0. No public credentials, networking or model usage required.

## Ranked implementation progression (not a claim of completed deployment)

| task | current boundary / next test |
|---|---|
| 1 baseline | Host and synthetic device parity; actual model throughput required before scaling. |
| 2 local consent/resources | Default-off work policy & local permit contract; real OS foreground/thermal sampling and safe cancellation still needed. |
| 3 declarative work / separation | Typed compact public kernel descriptor; inference/training private data refused; strict backend schedule validation/fuzzing next. |
| 4 identities / CAS | Canonical descriptor SHA-256 plus explicit model/env/ABI/oracle digest; signed envelopes and CAS retrieval still pending. |
| 5 durable lease engine | Working exclusive single-writer local snapshot prototype, exact fencing/dedup/restart; transactional log & multi-writer tests next. |
| 6 pull transport | Not implemented. Authenticated, bounded protocol and transport tests. |
| 7 worker | Not enabled. Isolated declarative execution and default refusal until policy and exactness. |
| 8 scoring | Independently verified numeric and performance controls; refuse submitter-only claims. |
| 9 allocation | Simple eligible FIFO first, adaptive batches only with real trace advantage. |
| 10 independent quorum | Real signed independent evidence, identity threats and collusion tests; no single-peer activation. |
| 11 reduce/recovery | Deterministic, audited acceptance and rollback; separate submitted from verified/promoted. |
| 12 pilot | A small explicitly opted-in pilot after all previous safety gates. |
| 13 inference feasibility | Measure bandwidth/latency/energy versus local runner; avoid sending model weights if local resident. |
| 14 inference trust modes | Separate owned trusted LAN from public stateless work, no personal prompt sharing. |
| 15 learning governance | Explicit public/synthetic-or-consented data, rights, privacy and contamination controls. |
| 16 share cheap learning artifacts | Public evaluations, quantization calibration and experiment recipes with exact lineage. |
| 17 adapter learning | Pilot compressed, bounded low-rank updates only if net benefit shown. |
| 18 robust validation | Independent held-out, poisoning/privacy and byzantine tests; no unverified model updates. |
| 19 signed model lineage | Explicit human approval gates for deployment and deterministic rollback. |
| 20 fleet economics | Energy/bytes/valid-work throughput, fairness, chaos and abandonment gates. |

All fleet execution, external machines, telemetry and collaborative model
training remain off by default. Use local synthetic tests before a live pilot.
