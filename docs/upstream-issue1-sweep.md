# Upstream issue 1 repository sweep

Tested December 3, 2026 on macOS arm64 using IronTLA at `23e3336` and Java TLC 2.19 (tla2tools 1.7.4), against `kevburnsjr/tla-plus` commit `2d362c6dd9386f8f5a73492627e2f2768ad027fc`. Every `.cfg` with a same-named `.tla` was attempted except the previously checked Chandy–Lamport model. Both used one worker, supplied files unchanged, and a 30-second limit per process. TLC used a 1 GiB heap; initial metadata directory collisions were rerun in separate directories. Counts are generated / distinct; dashes mean unavailable. A timeout is inconclusive. Counts on early errors can vary with traversal order and do not establish state-space parity.

| Configuration | IronTLA exit; counts | TLC exit; counts |
| --- | --- | --- |
| `hello_world/hello_world.cfg` | 12; 41/18 | 12; 41/18 |
| `practical-tla-plus/add.cfg` | 0; 363/242 | 0; 363/242 |
| `practical-tla-plus/dekker.cfg` | 13; 252/132 | 13; 252/132 |
| `practical-tla-plus/linked_list_main.cfg` | 151; — | 0; 0/0 |
| `practical-tla-plus/recycler.cfg` | 75; — | timeout; — |
| `practical-tla-plus/cache.cfg` | 0; 2528/599 | 0; 2552/599 |
| `practical-tla-plus/library.cfg` | 75; — | timeout; — |
| `practical-tla-plus/message_queue.cfg` | 11; 1356/495 | 11; 1339/486 |
| `practical-tla-plus/binary_search.cfg` | 150; — | 0; 141675/117651 |
| `practical-tla-plus/max.cfg` | 150; — | 0; 34175/30270 |
| `practical-tla-plus/tortoise_and_hare.cfg` | 75; — | 0; 2248/2028 |
| `practical-tla-plus/sm_door.cfg` | 0; 12/7 | 0; 12/7 |
| `practical-tla-plus/traffic.cfg` | 0; 6/4 | 0; 6/4 |
| `practical-tla-plus/counter_incrementer.cfg` | 0; 22/16 | 0; 22/16 |
| `practical-tla-plus/map_reduce.cfg` | 150; — | 13; 158160/54640 |
| `practical-tla-plus/wire.cfg` | 0; 332/222 | 13; 332/222 |
| `practical-tla-plus/telephone.cfg` | 11; 15/10 | 11; 15/10 |
| `practical-tla-plus/knapsack.cfg` | 150; — | 0; 8112/2280 |
| `practical-tla-plus/leftpad.cfg` | 150; — | 0; 125632/95028 |
| `practical-tla-plus/sm_database.cfg` | 0; 6098/2264 | 0; 6098/2264 |
| `pantopic/config-bus/spec.cfg` | timeout; — | timeout; — |
| `pantopic/config-bus/async.cfg` | 13; 10873085/1658387 | 150; — |
| `pantopic/config-bus/atomic.cfg` | 13; 5024217/1305215 | timeout; — |
| `pantopic/config-bus/simple.cfg` | 13; 2186076/374514 | timeout; — |
| `lamport/diehard/diehard.cfg` | 12; 73/14 | 12; 73/14 |
| `lamport/tcommit/tcommit.cfg` | 0; 15758/2314 | 0; 15758/2314 |
| `lamport/twophase/twophase.cfg` | 150; — | 150; — |

For each pair, run from its containing directory (replace the names and paths):

```sh
/path/to/irontla -workers 1 -config model.cfg model.tla
java -XX:+UseParallelGC -Xmx1g -cp /path/to/tla2tools.jar tlc2.TLC -metadir /tmp/unique-metadata -workers 1 -config model.cfg model.tla
```

## Follow-up fixes

The table records the original sweep. A later change considers implicit stuttering for singleton SCCs in `<>[]P`: `wire` now exits 13 with the same state counts as TLC. The lexer also recognizes `%%`, so the five models that previously failed to parse progress beyond `PT.tla`. `binary_search` and `max` match TLC verdicts and counts; `map_reduce` matches its violation and counts but prints a primed-variable diagnostic; `knapsack` matches its success verdict and distinct count but reports 3,420 generated versus TLC's 8,112; `leftpad` reports an assertion failure while TLC succeeds. Other findings below remain open. See `PROGRESS.md` for validation.

## Further follow-up

`leftpad` now completes with the same counts as TLC (125,632 / 95,028), as does `tortoise_and_hare` (2,248 / 2,028). The full `recycler` also completes in both tools with 9,323,626 / 7,250,026 at depth 6 (IronTLA one worker; TLC four). Fixes cover function-backed sequences, `SUBSET` precedence, and flat Cartesian product chains with parenthesized nesting preserved. `library` remains unsupported because its temporal property has nested quantifiers; the table and findings below record historical runs, including timeouts.

## Original findings

- `wire`: TLC exits 13 with a temporal-property violation and stuttering counterexample; IronTLA exits 0 despite matching the complete generated and distinct counts. This is an unresolved liveness false negative for this model.
- `binary_search`, `max`, `map_reduce`, `knapsack`, and `leftpad`: IronTLA rejects `PT.tla` at line 81; TLC checks these models (and reports a temporal violation for `map_reduce`).
- `tortoise_and_hare`: IronTLA reports a failed CHOOSE during initialization; TLC completes successfully. `linked_list_main`: IronTLA reports missing INIT or SPECIFICATION; TLC finishes with zero initial states.
- `recycler`: IronTLA reports off-domain function application in next-state evaluation; TLC timed out after generating initial states, so its final verdict is unknown. `library`: IronTLA reports an unsupported temporal node; TLC timed out.
- `cache` has matching distinct counts but different generated counts. Both tools detect deadlock in `message_queue`, with differing partial counts; these are not complete graphs. `async` declares a top-level module named `simple`, so TLC rejects its filename; IronTLA proceeded and reported a liveness violation and unassigned primed-variable diagnostics. Both tools reject `twophase` because `TCommit.tla` is missing. Other timeouts and results are shown above.

Exit codes are tool results, not a general assertion that a nonzero result is a tool failure: some configurations deliberately expose violations. The initial single-worker sweep ran multiple independent models concurrently, so the time limit is not a benchmark.
