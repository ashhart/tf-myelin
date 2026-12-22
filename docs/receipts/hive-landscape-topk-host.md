# Bounded Hive landscape recommendations (host only)

The original recommendation engine enumerates up to 130,816 local pairs
of 512 promising alleles, linearly scans up to 1,024 observed pair entries
for every pair, allocates every recommendation, fully stable-sorts them
and returns only the requested first 16. This patch uses a transient
sorted pointer index of the current environment's existing pair entries;
binary search finds the original first matching pair. Stable sort and
lower-bound lookup preserve the first-record rule even for duplicate
pairs loaded from old snapshots. Unknown-status records remain eligible,
unlike a presence-only lookup. No change to admission, exactness,
signature, source verification, environment isolation or persistence.

A bounded sorted array retains the original comparator's top 16;
strict insertion after equal keys is equivalent to the former stable
full sort. No tie sorting by source environment was added. Equal-score
cross-env transfers remain in input traversal order. Promising allele
pointers also use the already bounded 512-entry stack buffer; no
unbounded candidate materialization. All input counts are existing
Landscape record caps. Original catalog enumeration remains unchanged.

## Exact regression fixtures and timings

    zig test src/core/hive_landscape_topk_test.zig
    zig test src/core/hive_landscape_test.zig
    zig test src/core/hive_landscape_topk_bench.zig -O ReleaseFast --test-filter 'manual ABBA'

Old original full scan/sort method compiled in the independent test
oracle; compare every returned field, not just count or aggregate score,
across 20 cap values for both a 128-allele/256-pair mixed status fixture
and a duplicate/tied-source-env fixture. Five previous landscape tests
also pass. First candidate reduced large cases but regressed the tiny
2-allele fixture (334.313 to 354.172 ns, +5.94%). Refinement replaced
the remaining temporary local-promising ArrayList with bounded
pointers. Final ABBA/BAAB 8 measured passes each arm, identical values
and checksums, Zig 0.17.0 ReleaseFast, local macOS M4 Max:

| local alleles | recorded pairs | baseline ns | candidate ns | speed ratio |
|---:|---:|---:|---:|---:|
| 2 | 0 | 385.414 | 340.500 | 1.13 |
| 8 | 4 | 2666.016 | 1063.156 | 2.51 |
| 64 | 128 | 798312.500 | 49682.250 | 16.07 |
| 128 | 256 | 6274354.500 | 200250.000 | 31.33 |
| 512 | 1024 | 442239688.000 | 2973792.000 | 148.71 |

Baseline allocates and frees the original recommendation vector;
candidate includes all setup, pointer sort, scan, top selection, final
allocation/free. Manual fixture uses explicit fabricated IDs and varies
cap within repeated calls; no GPU, model, registry call or public
telemetry. Large-case ratio is worst-case catalog-recommendation host
work, not model inference or fleet throughput. No claim of improvements
for every unmeasured traffic mix.

## Distributed architecture caveat

Current native server's HiveRuntime records install observations, but
its ClientVTable/VerifierVTable are explicitly refusal/noCandidate
callbacks. The host library contains registry transport, signed
genomes, PCKG checks, quorum, dedup/backoff and idle thermal logic;
those are not evidence of a serving process actually sharing work.
This optimization makes the local recommendation phase faster and
does not enable public federation. No upstream issue, PR or telemetry
has been opened by this experiment.

Incremental standalone host build passed 45/45 steps, 107/107 rerun
tests and 104 previously passed cached tests, including recompiled
dependent engine, daemon, HGT, routes and runtime. Then the separate
ReleaseFast allocation/OOM test passed. On 64/128 cap16, cumulative
allocator bytes were 432,904 vs 896 (10 allocations vs 1); all output
bytes freed, injected final allocation failure returns OutOfMemory,
subsequent replay exact. Removed temporary allocations can avoid earlier
OOM failures, but final output OOM remains explicit. No claim of peak
process RSS from cumulative allocator statistics.
