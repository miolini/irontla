# TLC Command-Line Interface Specification

Reference extracted from official TLA+ Java sources (`vendor/tlaplus-src/tlatools/org.lamport.tlatools/src/tlc2/TLC.java`, `tlc2/output/EC.java`, `tlc2/output/MP.java`) and verified against `vendor/tla2tools.jar` (**v1.7.4** / `TLC2 Version 2.19 of 08 August 2024`, rev `5a47802`).

---

## 1. Invocation Synopsis

```text
java -cp vendor/tla2tools.jar tlc2.TLC [OPTIONS] SPEC[.tla]
```

IronTLA drop-in invocation:

```text
irontla [OPTIONS] SPEC[.tla]
```

- `SPEC` may be given with or without the `.tla` suffix; TLC strips `.tla` if present.
- Exactly one input `SPEC` module is accepted. Passing zero input files (unless running an in-jar model) or more than one input file is a CLI error (exit code `1`).
- Any unrecognized argument beginning with `-` is a CLI error (exit code `1`).

---

## 2. CLI Options & Defaults

### Core Model-Checking Options (Priority for IronTLA)

| Flag | Argument | Default | Semantics |
| :--- | :--- | :--- | :--- |
| `-config` | `file` | `<SPEC>.cfg` | Path to `.cfg` model configuration file (`.cfg` suffix stripped if present). |
| `-deadlock` | *(none)* | Check deadlock (`true`) | Disable deadlock checking. **Overrides** `CHECK_DEADLOCK TRUE` in `.cfg`. |
| `-workers` | `num \| auto` | `1` | Number of worker threads (`>= 1`, or `auto` = available CPU cores). |
| `-nowarning` | *(none)* | Warnings enabled | Suppress all warnings. |
| `-terse` | *(none)* | Expand values | Do not expand values in `Print` / `PrintT` output. |
| `-difftrace` | *(none)* | Full states | Print only variables that changed between consecutive states in counterexample traces. |
| `-continue` | *(none)* | Halt on first error | Continue exploring after an invariant/deadlock violation instead of stopping immediately. |
| `-cleanup` | *(none)* | `false` | Delete temporary state/metadata directory on exit. |
| `-metadir` | `path` | `<specdir>/states` | Directory for checkpoints, state queue files, and metadata. |
| `-depth` | `num` | `100` | Maximum trace depth for `-simulate` mode (note: does **not** bound BFS depth in standard model checking; use `-invlevel` or `CONSTRAINT` for BFS depth bounds). |
| `-dfid` | `num` | *(BFS)* | Use depth-first iterative deepening with initial depth `num` (`>= 0`). |
| `-maxSetSize` | `num` | `1000000` | Maximum finite set cardinality TLC will enumerate (`[0, 2^31-1]`). |
| `-h`, `-help` | *(none)* | — | Print usage help and exit with code `1` (`handleParameters` returns `false`). |

### Additional TLC Options

| Flag | Argument | Default | Semantics |
| :--- | :--- | :--- | :--- |
| `-modelcheck` | *(none)* | Default mode | Explicitly select BFS model-checking mode. |
| `-simulate` | `[num=N,file=F,stats=basic\|full,sched=rl\|rlaction]` | Off | Random trace simulation mode (`-generate` enables probabilistic mode). |
| `-seed` | `long` | Random | PRNG seed for simulation / fingerprinting. |
| `-aril` | `long` | `0` | Seed adjustment for simulation. |
| `-fp` | `0..130` | Random | Index of 64-bit irreducible polynomial in `FP64.Polys`. |
| `-fpmem` | `0.0..1.0` (or MB `> 1` deprecated) | `0.25` | Fraction of heap/RAM reserved for fingerprint set. |
| `-fpbits` | `0..30` | `1` | MSB bits used to partition `MultiFPSet`. |
| `-checkpoint` | `minutes` | `30` | Checkpoint interval in minutes (`0` disables checkpointing). |
| `-recover` | `path` | Off | Recover from checkpoint directory. |
| `-coverage` | `minutes` | Off | Interval in minutes for action/line coverage reporting (`0` = only at end). |
| `-dump` | `[dot [actionlabels,colorize,snapshot,...]] file` | Off | Dump reachable state graph to text (`.dump`) or Graphviz (`.dot`). |
| `-dumpTrace` | `format file` | Off | Dump counterexample traces (`tla`, `json`, `tlc`, `dot`). |
| `-loadTrace` | `tlc\|json file` | Off | Constrain model checking to a previously dumped trace. |
| `-view` | *(none)* | `false` | Apply `VIEW` operator when printing states. |
| `-gzip` | *(none)* | `false` | Compress state/value streams on disk. |
| `-tool` | *(none)* | `false` | Wrap every message in `@!@!@STARTMSG <code>:<severity> @!@!@ ... @!@!@ENDMSG <code> @!@!@` markers for IDE/Toolbox parsing. |
| `-debug` | *(none)* | `false` | Print debug diagnostics (including state fingerprints in traces). |
| `-userFile` | `file` | stdout | Redirect `Print`/`PrintT` output to `file`. |
| `-lncheck` | `final \| default` | `default` | Liveness checking strategy. |
| `-postCondition` | `Module!Op` | Off | Evaluate operator after model checking completes. |
| `-generateSpecTE` | `[nomonolith]` | Off (v1.7.4) | Generate trace-exploration `_TTrace_*.tla` spec on error. |

> **Version note (v1.7.4 vs `tlaplus` master):** `vendor/tla2tools.jar` (v1.7.4) does **not** accept newer master flags such as `-noGenerateSpecTE`, `-noTE`, `-suppressMessages`, `-messagesAsErrors`, `-inv`, or `-invlevel`. In v1.7.4, `-generateSpecTE` is off by default.

---

## 3. Process Exit Codes (`EC.ExitStatus`)

Defined in `tlc2.output.EC.ExitStatus.errorConstantToExitStatus(int)`:

| Exit Code | Constant | Trigger Condition |
| :---: | :--- | :--- |
| **`0`** | `SUCCESS` | Model checking completed with no errors (`EC.NO_ERROR`). |
| **`1`** | *(CLI/env)* | Invalid CLI arguments, `-h`/`-help`, missing spec file, or environment failure in `TLC.main`. |
| **`10`** | `VIOLATION_ASSUMPTION` | `ASSUME` false/eval error, `POSTCONDITION` false/eval error, or unwitnessed `_POSSIBLE`. |
| **`11`** | `VIOLATION_DEADLOCK` | Deadlock reached (`EC.TLC_DEADLOCK_REACHED`). |
| **`12`** | `VIOLATION_SAFETY` | `INVARIANT` violated in initial state (`2107`) or reachable behavior (`2110`). |
| **`13`** | `VIOLATION_LIVENESS` | `PROPERTY` / temporal / action property violated (`2108`, `2112`, `2113`, `2116`). |
| **`14`** | `VIOLATION_ASSERT` | `TLC!Assert(FALSE, msg)` failed (`2132`). |
| **`75`** | `FAILURE_SPEC_EVAL` | Spec evaluation error: next state not completely specified (`2109`), no next action (`2115`), nested expression (`2103`), fingerprint exception (`2147`). |
| **`76`** | `FAILURE_SAFETY_EVAL` | Invariant evaluation failed (`2111`) or invariant is not a state predicate (`2146`). |
| **`77`** | `FAILURE_LIVENESS_EVAL` | Liveness formula tautology / evaluation failure (`2253`). |
| **`150`** | `ERROR_SPEC_PARSE` | SANY lexical, syntax, or semantic analysis failure (`2171`, `3002`). |
| **`151`** | `ERROR_CONFIG_PARSE` | `.cfg` parse error or config/spec mismatch (`5001`–`5007`, `2222`–`2245`, `2272`–`2281`). |
| **`152`** | `ERROR_STATESPACE_TOO_LARGE` | State space / fingerprint table overflow. |
| **`153`** | `ERROR_SYSTEM` | System/IO error. |
| **`255`** | `ERROR` | Unmapped/unexpected exception (e.g., unhandled runtime exception). |

---

## 4. Standard Output Format (`MP.java`)

### 4.1 Startup & Parsing
```text
TLC2 Version 2.19 of 08 August 2024 (rev: 5a47802)
Running breadth-first search Model-Checking with fp <N> and seed <S> with <W> worker[s] ...
Parsing file <path/to/Spec.tla>
Semantic processing of module <Spec>
Starting... (<YYYY-MM-DD HH:MM:SS>)
Computing initial states...
Finished computing initial states: <K> distinct state[s] generated at <YYYY-MM-DD HH:MM:SS>.
```

### 4.2 Successful Completion (Exit Code `0`)
```text
Model checking completed. No error has been found.
  Estimates of the probability that TLC did not check all reachable states
  because two distinct states had the same fingerprint:
  calculated (optimistic):  val = <prob>
<G> states generated, <D> distinct states found, 0 states left on queue.
The depth of the complete state graph search is <DEPTH>.
The average outdegree of the complete state graph is <AVG> (minimum is <MIN>, the maximum <MAX> and the 95th percentile is <P95>).
Finished in <MM>min <SS>s at (<YYYY-MM-DD HH:MM:SS>)
```
*(For runs under 1 minute, duration is formatted as `00s`, `01s`, etc.)*

### 4.3 Invariant Violation (Exit Code `12`)
Initial state violation:
```text
Error: Invariant <InvName> is violated by the initial state:
/\ var1 = <val1>
/\ var2 = <val2>
```

Behavior violation (BFS shortest counterexample):
```text
Error: Invariant <InvName> is violated.
Error: The behavior up to this point is:
State 1: <Initial predicate>
/\ var1 = <val1>
/\ var2 = <val2>

State 2: <<ActionName> line L1, col C1 to line L2, col C2 of module <Mod>>
/\ var1 = <val1'>
/\ var2 = <val2'>
...
<G> states generated, <D> distinct states found, <Q> states left on queue.
The depth of the complete state graph search is <DEPTH>.
Finished in 00s at (<YYYY-MM-DD HH:MM:SS>)
```
*(When there is only 1 state variable, TLC omits `/\` and prints `var = <val>` directly.)*

### 4.4 Deadlock Reached (Exit Code `11`)
```text
Error: Deadlock reached.
Error: The behavior up to this point is:
State 1: <Initial predicate>
...
State N: <...>
...
<G> states generated, <D> distinct states found, <Q> states left on queue.
The depth of the complete state graph search is <DEPTH>.
Finished in 00s at (<YYYY-MM-DD HH:MM:SS>)
```

---

## 5. Key Compatibility Details for IronTLA

1. **Deadlock Precedence:** Deadlock checking is **ON by default**. `-deadlock` on the CLI always disables deadlock checking, even if the `.cfg` contains `CHECK_DEADLOCK TRUE`. Conversely, `CHECK_DEADLOCK FALSE` in `.cfg` disables deadlock checking when `-deadlock` is not passed.
2. **State Count Semantics:**
   - **Initial states:** Each distinct initial state counts as 1 generated state and 1 distinct state.
   - **Depth:** Initial states are at depth `1` (note: a spec with 12 initial states and no new states found on transitions, like `HourClock`, reports `depth = 1`). Every BFS frontier expansion increments depth by 1.
   - **Deterministic counts with `-workers 1`:** With 1 worker, total `states generated`, `distinct states found`, and `depth` are deterministic for complete BFS runs. On error runs (`die_hard`, `tcommit_deadlock`, `missionaries_and_cannibals`), the shortest trace length is deterministic, though the exact `states generated` before halting depends on action/disjunct evaluation order.
3. **Config Path Resolution:** In `tla2tools.jar` v1.7.4, passing a `-config` file outside the spec directory works cleanly with a relative path (resolved from CWD), whereas `SimpleFilenameToStream` can fail on some out-of-tree absolute `.cfg` paths. IronTLA should resolve both relative (CWD / spec-dir) and absolute `-config` paths cleanly.
4. **Module Search Path:** Imported modules (`EXTENDS`, `INSTANCE`) are searched first in the main `.tla` file's parent directory, then in `TLA-Library` (if set), then in built-in standard modules (`Naturals`, `Integers`, `Sequences`, `FiniteSets`, `TLC`, `Bags`, `Reals`).


---

## 6. IronTLA CLI Extensions & Drop-In Parity

In addition to full TLC v1.7.4 flag compatibility (including `-dfid <N>`, `-checkpoint <path>`, `-recover <path>`, `-coverage <N>`, `-workers N` with `PROPERTY`, and authentic `MP.java` `-tool` codes `2185`/`2186`/`2189`/`2190`/`2193`/`2199`/`2110`/`2114`/`2116`/`2121`/`2217`), IronTLA (`src/main.ll`) provides:

| Flag | Argument | Semantics |
| :--- | :--- | :--- |
| `-workers auto` | *(keyword)* | Queries available CPU cores via `@sys_ncpu()` (Darwin `SYS_sysctl` / Linux `sched_getaffinity` / Win32 `GetSystemInfo`), clamped to `min(ncpu, 128)`, and runs the persistent futex-synchronized parallel BFS worker pool (supporting `PROPERTY` liveness). |
| `-noTrace` | *(none)* | Enables frontier-only ping-pong state arenas (`ping_arena` / `pong_arena`), reclaiming explored BFS levels immediately after each depth completes for minimal peak RSS (automatically disabled when `PROPERTY` or `-dump dot` requires states for post-BFS checking). |
| `-TLA-Library` | `<dir1:dir2:...>` | Additional colon-separated search directories for `EXTENDS`/`INSTANCE` modules (searched after spec directory; also honors `TLA_LIBRARY` environment variable via `@sys_getenv`). |
| `-checkpoint` | `<minutes\|path>` | Saves periodic checkpoints every `<minutes>` (default `irontla.ckpt`) or writes an explicit binary BFS snapshot to `<path>`. |
| `--aot` | `<out.ll>` | Invokes IronTLA's AOT spec-to-LLVM-IR compiler (`@codegen_emit_ll` in `src/codegen.ll`) to emit a standalone compilable LLVM IR module (`@aot_init_native`/`@aot_next_native`) for the loaded spec & config, exiting `0` on success. |
| `--aot-cpu` | *(none)* | Forces immediate native packed-state CPU AOT compilation (`src/aot_cpu.ll` linked against `build/aot_runtime.bc`, cached in `/tmp/irontla_aot3<hex16>.bin`) and executes the lock-free parallel BFS runtime (`runtime/aot_bfs_runtime.ll`). By default, safety specs automatically promote to native CPU AOT at `4,096` distinct states using all host CPUs (`-workers auto`). |
| `--no-aot` | *(none)* | Disables automatic tiered native CPU AOT promotion and forces the pure `no_std` interpreter / bytecode VM. |
| `--compact` | *(none)* | Uses a fixed pre-sized 4-byte/slot compact tag fingerprint table (`N` slot bits + `32` tag bits = `N + 32` effective fingerprint bits, zero rehashing; auto-sizes `N` to fit within 50% of host RAM via `@sys_total_ram()` when `--fp-bits` is omitted). |
| `--compact-bits` | `<16\|24\|32\|64>` | Selects compact tag width: `16` (2 B/slot lock-free `i16`), `24` (3.2 B/slot 64B cache-line-bucketed 20-way tags with lock-free read-first scan), `32` (4 B/slot `i32`), or `64` (8 B/slot full `i64`). |
| `--fp-bits` | `<N>` | Sets a fixed fingerprint table size of `2^N` slots (`20 <= N <= 36`) in the native AOT BFS runtime. Disables dynamic rehashing. |
| `--shards` | `<K>` | Partitions fixed/compact fingerprint tables into `K` power-of-2 (`1..64`) independent `MAP_SHARED` shards routed by top hash bits to eliminate cross-CCD/NUMA contention. |
| `--spill` | `<dir>` | Backs the AOT fingerprint table(s) and double-buffered `256 GiB` virtual BFS frontiers with sparse `MAP_SHARED` files under `<dir>` (`irontla_fp_a.bin`, `irontla_fr_a.bin`, `irontla_fr_b.bin`); automatically truncated to `0` bytes on clean exit unless `-checkpoint` is active. |
| `--disk-dedup` | `<dir>` | Enables **100B+ level-synchronous 64-partition external-memory disk deduplication** (`cand_p00..63.bin` + sorted `fp_p00..63.bin` O(N+M) sequential merge) fronted by a lock-free RAM hot-cache (`--cache-mb`). |
| `--cache-mb` | `<M>` | Sets the lock-free RAM hot-cache size in MB for `--disk-dedup` (default `256` MB). |
| `--gpu-device` | `<idx>` | Selects an explicit Vulkan physical GPU device index (default auto-prefers discrete GPUs). |
| `--gpu-ooc` | *(none)* | Enables out-of-core GPU handoff: if GPU VRAM overflows (`EC=152`), automatically falls back to the 100B+ CPU AOT engine. |
| `-diskfp` | `<path>` | Uses a file-backed `mmap` SwissTable fingerprint set (`@fp_set_init_file`) for multi-GB state spaces. |
| `-disktrace` | `<path>` | Backs the `(fp, parent_idx, depth, action_sym, action_line)` trace store on disk via `@sys_ftruncate` + `@sys_mmap_file` (`MAP_SHARED`). |
| `-generateSpecTE` | *(none)* | Emits `<Module>_TTrace.tla` containing the counterexample trace sequence on violation via raw syscalls. |
| `tlc2.TLC` / `sany` / `pcal` / `tlatex` / `repl` | *(subcommand)* | Drop-in companion subcommand dispatch: `tlc2.TLC` (strip prefix), `sany`/`tla2sany.SANY` (`@sany_check_module` + `@sany_check_invariants`), `pcal`/`pcal.trans` (`@pcal_transpile`, multi-process + `procedure`/`call`/`return` + `||` + macro + C-syntax + in-place replacement), `tlatex`/`tla2tex.TLA` (`@tlatex_render`), and `repl`/`tlc2.REPL` (`@eval_repl`). |
