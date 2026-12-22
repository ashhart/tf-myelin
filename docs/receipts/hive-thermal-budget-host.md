# Hive thermal ledger host experiment

Baseline `tf-myelin` v0.1.0 (092898734cc387ed01548be328b89ce51a0bd91c).
This is local CPU scheduler bookkeeping, not model inference, GPU speed,
registry throughput, distributed network scaling, or public Hive activity.

The daemon checks thermal use before candidates and publications;
previously every read and charge compacted up to 1,024 live samples and
reads also summed them. The optimization caches the left-to-right binary64
sum and minimum sample timestamp. When `now -| min < 60000`, every live
sample satisfies the old predicate because signed saturating subtraction
is monotone decreasing in the subtrahend; no compaction is required. On
expiry, rebuild both invariants while compacting in old insertion order.
Appending computes precisely the next rounded step of the old prefix sum.
At capacity perform the same original coalescence into index 1, preserve
remaining order, then rebuild before append. No subtractive floating
window update, reordered sum, cap change, or assumption of monotonic clocks.

The unchanged daemon mutex covers the helper; verification, authorization,
backoff, activation, publishing and signature checks remain unchanged.
The original cap and window exports are retained. Tests run without network calls,
model loads, tool installations, or public check-ins.

## Reproduction
Zig exact upstream version 0.17.0:

```
zig test src/core/hive_thermal_budget_test.zig
zig test src/core/hive_daemon_test.zig
zig test src/core/hive_thermal_budget_bench.zig -O ReleaseFast --test-filter 'manual ABBA'
zig build -Dfixed-cpu test --summary all -j2
```

Two independent differential tests compare exact binary64 bit patterns
and complete retained histories with copied baseline logic, including
coalescing, fractional rounding, negative/invalid charges, backwards
clock and signed saturation. Manual host benchmark alternates mirrored
ABBA/BAAB order, eight measured passes per arm after warmups, hashes all
ordered budget readings and checks equality. Timing is an empirical local
scheduler-only measurement; real cost may be dominated by cryptography,
network or candidate verification.

## M4 Max, macOS host receipt

Zig 0.17.0, ReleaseFast, 8,192 iterations/pass. Runtime timestamps vary
each iteration, noinline read/charge calls prevent replacing the workload
with a constant, and a timestamp-mixed checksum escapes the timing loop.
Identical baseline and candidate checksums in every pass.

| initial live entries | pattern | baseline ns/iter | candidate ns/iter | speed ratio |
|---:|---|---:|---:|---:|
| 1 | stable | 2.541 | 1.289 | 1.97 |
| 128 | stable | 121.895 | 1.297 | 94.0 |
| 1024 | stable | 985.499 | 1.299 | 758.7 |
| 1 | mixed | 503.479 | 1.389 | 362.5 |
| 128 | mixed | 638.339 | 10.902 | 58.6 |
| 1024 | mixed | 1028.163 | 75.968 | 13.53 |
| 1 | continuous expiry | 3.344 | 2.828 | 1.18 |
| 128 | continuous expiry | 165.611 | 64.517 | 2.57 |
| 1024 | continuous expiry | 1324.244 | 624.830 | 2.12 |

Mixed starts with the stated count but adds a charge every eighth read;
do not interpret the first row as a one-entry ledger throughout. The
expiry pattern replaces each initial sample once per 60s cycle; no
actual wall-time waiting. First timing pass also showed improvement in
all nine cases, with an earlier weaker timestamp-free checksum. The
final receipt above uses the timestamp-mixed check.

Standalone host suite: 43/43 build steps, 209/209 tests passed, including
17 actual daemon tests and the two new direct thermal differential
tests. No GPU/model or registry run, no inference performance claim.
