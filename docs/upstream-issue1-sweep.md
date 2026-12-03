# Upstream issue 1 repository sweep

Tested December 3, 2026 on macOS arm64 against `kevburnsjr/tla-plus` commit `2d362c6dd9386f8f5a73492627e2f2768ad027fc`. The table covers 27 `.cfg` files with same-named `.tla` files, excluding the separately verified Chandy–Lamport model. IronTLA and TLC 2.19 (tla2tools 1.7.4) each used one worker and a 30-second per-process limit; TLC used a 1 GiB heap and a unique metadata directory per run. Counts are generated / distinct. A dash means the run produced no final count. Timeouts are inconclusive.

| Configuration | IronTLA exit; counts | TLC exit; counts |
| --- | --- | --- |
| `hello_world/hello_world.cfg` | 12; 41/18 | 12; 41/18 |
| `practical-tla-plus/add.cfg` | 0; 363/242 | 0; 363/242 |
| `practical-tla-plus/dekker.cfg` | 13; 252/132 | 13; 252/132 |
| `practical-tla-plus/linked_list_main.cfg` | 0; 0/0 | 0; 0/0 |
| `practical-tla-plus/recycler.cfg` | 0; 9,323,626/7,250,026 | 0; 9,323,626/7,250,026 |
| `practical-tla-plus/cache.cfg` | 0; 2,528/599 | 0; 2,552/599 |
| `practical-tla-plus/library.cfg` | 0; 647,946/114,210 | timeout; — |
| `practical-tla-plus/message_queue.cfg` | 11; 1,356/495 | 11; 1,339/486 |
| `practical-tla-plus/binary_search.cfg` | 0; 141,675/117,651 | 0; 141,675/117,651 |
| `practical-tla-plus/max.cfg` | 0; 34,175/30,270 | 0; 34,175/30,270 |
| `practical-tla-plus/tortoise_and_hare.cfg` | 0; 2,248/2,028 | 0; 2,248/2,028 |
| `practical-tla-plus/sm_door.cfg` | 0; 12/7 | 0; 12/7 |
| `practical-tla-plus/traffic.cfg` | 0; 6/4 | 0; 6/4 |
| `practical-tla-plus/counter_incrementer.cfg` | 0; 22/16 | 0; 22/16 |
| `practical-tla-plus/map_reduce.cfg` | 13; 158,160/54,640 | 13; 105,305/37,330 |
| `practical-tla-plus/wire.cfg` | 13; 332/222 | 13; 332/222 |
| `practical-tla-plus/telephone.cfg` | 11; 15/10 | 11; 15/10 |
| `practical-tla-plus/knapsack.cfg` | 0; 3,420/2,280 | 0; 8,112/2,280 |
| `practical-tla-plus/leftpad.cfg` | 0; 125,632/95,028 | 0; 125,632/95,028 |
| `practical-tla-plus/sm_database.cfg` | 0; 6,098/2,264 | 0; 6,098/2,264 |
| `pantopic/config-bus/spec.cfg` | timeout; — | timeout; — |
| `pantopic/config-bus/async.cfg` | 150; — | 150; — |
| `pantopic/config-bus/atomic.cfg` | 13; 5,024,217/1,305,215 | timeout; — |
| `pantopic/config-bus/simple.cfg` | 13; 2,186,076/374,514 | timeout; — |
| `lamport/diehard/diehard.cfg` | 12; 73/14 | 12; 73/14 |
| `lamport/tcommit/tcommit.cfg` | 0; 15,758/2,314 | 0; 15,758/2,314 |
| `lamport/twophase/twophase.cfg` | 150; — | 150; — |

Every one of the 23 TLC runs that completed within the one-worker 30-second limit had the same exit verdict as IronTLA. TLC separately completed `library.cfg` with four workers: exit 0, 660,042 generated and 114,210 distinct states. Its distinct count matches IronTLA's one-worker result. `config-bus/spec.cfg` timed out in both tools; TLC timed out on `atomic.cfg` and `simple.cfg`, so their verdict parity remains unknown.

Different generated counts do not always indicate a different reachable state set. `cache` and `knapsack` have matching distinct counts but different generated counts. `message_queue` reaches a deadlock in both tools, and its partial counts depend on traversal order. For `map_reduce`, TLC reports the temporal violation with 4,572 states still queued, while IronTLA finishes its graph search before reporting the violation; these partial counts are not directly comparable. IronTLA also prints a primed-variable diagnostic at line 199 after the `map_reduce` liveness violation. Full edge/count parity for those early-exit cases remains unverified.

## Fixes verified in this sweep

- `wire` now reports the same temporal-property violation as TLC, with matching counts.
- `library` nested quantified liveness is supported; IronTLA completes it with 114,210 distinct states.
- `linked_list_main` has a constants-only configuration and no initial specification. IronTLA now completes it with zero states, matching TLC.
- `binary_search`, `max`, `tortoise_and_hare`, `leftpad`, and `recycler` match TLC verdicts and distinct-state counts.
- The `async.tla` module declares `MODULE simple` despite being named `async.tla`. IronTLA now rejects the module/file mismatch with exit 150, matching TLC.

## Append crash report

The supplied `SeqTest` predicate calls `Cardinality(q)` where `q` is a sequence; `Cardinality` is defined by `FiniteSets` and expects a finite set. As supplied, TLC rejects the unknown operator because the model omits `FiniteSets`; adding the extension still leaves an invalid argument, which TLC rejects during evaluation. The earlier IronTLA evaluator treated the invalid sequence cardinality as `-1`, so `Cardinality(q) < 3` stayed true and the sequence grew without bound until deep-copy allocation failure dereferenced a null pointer.

IronTLA now reports a type error for `Cardinality(sequence)`, and shared deep-copy routines propagate allocation failure instead of dereferencing a null allocation. The corrected sequence guard uses `Len(q) < 3`; TLC and IronTLA both complete the resulting three-state model. The regression script runs that valid Append model 12 times.

For each pair, run from its containing directory:

```sh
/path/to/irontla -workers 1 -config model.cfg model.tla
java -XX:+UseParallelGC -Xmx1g -cp /path/to/tla2tools.jar tlc2.TLC \
  -metadir /tmp/unique-metadata -workers 1 -config model.cfg model.tla
```
