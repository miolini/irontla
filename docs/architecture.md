# IronTLA Architecture & LLVM IR ABI Specification

IronTLA is an end-to-end, drop-in replacement for TLA+/TLC implemented **100% in `no_std` LLVM IR (`.ll`)** with zero C/Rust/libc dependencies.

This document is the single source of truth for:
1. Module boundaries and ownership across Phase 2 workers.
2. Exact memory layouts (field indices, LLVM types, byte offsets, sizes) of all shared structs defined in [`src/abi.ll`](../src/abi.ll).
3. Shared enum constants (`TOK_*`, `AST_*`, `UOP_*`, `BOP_*`, `VAL_*`, `EC_*`).
4. Cross-module function signatures and LLVM IR calling conventions.

---

## 1. Global LLVM IR Conventions (Mandatory for All Modules)

1. **Modern Opaque Pointers Only**: Use `ptr` everywhere. Never use typed pointers (`i8*`, `%Val*`, etc.) in function signatures or GEP/load/store instructions.
2. **No Struct-by-Value in Function Calls**: Never pass or return aggregate structs (`%Str`, `%Val`, `%Token`, etc.) by value in function signatures. Always pass `ptr` or decomposed scalar arguments `(ptr %data, i64 %len)`. This guarantees ABI uniformity on ARM64 macOS and avoids AAPCS struct-splitting bugs.
3. **Zero Implicit Padding**: Every shared struct in `src/abi.ll` is laid out with explicit natural alignment so that there is **zero compiler-inserted padding** anywhere. Every `getelementptr inbounds %Type, ptr %p, i32 0, i32 <idx>` maps deterministically to the documented byte offset.
4. **Canonical Type Block**: LLVM IR has no `#include`. Every `src/*.ll` file **MUST** copy the `; === BEGIN IRON_TLA_ABI_TYPES ===` ... `; === END IRON_TLA_ABI_TYPES ===` block from `src/abi.ll` verbatim at the top of the file (along with the `target datalayout` and `target triple`).
5. **Arena Allocation Only (`no_std`)**: No `malloc`/`free`/libc. All persistent allocations (source text, tokens, ASTs, modules, configs) use the permanent arena (`@g_perm_arena`); all BFS values and states use the state arena (`@g_state_arena`). Lexical environments (`%Env`) are stack-allocated via `alloca %Env`.
6. **Runtime Layer**: All OS syscalls, memory routines, buffered I/O, hashing, fingerprint hash set, and string interning are provided by `runtime/*.ll` (see Section 6, synchronized with `@toolchain`).

---

## 2. Module Breakdown & Ownership

| File | Owner Role | Responsibility |
|---|---|---|
| `runtime/sys_*.ll`, `mem.ll`, `io.ll`, `hash.ll` | `@arch` / `@toolchain` | `no_std` OS backends (`sys_arm64_darwin.ll`, `sys_x86_64_darwin.ll`, `sys_x86_64_linux.ll`, `sys_riscv64_linux.ll`, `sys_x86_64_windows.ll`, Linux `MAP_NORESERVE`, `@sys_madvise_dontneed`, `@sys_total_ram`, 128-core `@sys_ncpu`, `@sys_time_ms`, `@sys_getenv`), `_start` -> `@irontla_main`, auto-chaining `%Arena` (256 MB chunks), `rt_mem*`, buffered I/O, FNV-1a/mix64, 16-way SIMD SwissTable, barrier-grown shared `%FpSet` (`@fp_set_grow_shared`), disk-backed `%FpSet`, string interner. |
| `runtime/aot_bfs_runtime.ll` | Native AOT 100B+ Runtime | Portable `no_std` lock-free parallel BFS runtime (`build/aot_runtime.bc`) supporting 1B–100B+ states: auto-adaptive host CPU/RAM sizing (`@sys_ncpu`, `@sys_total_ram`), 2-pass `@llvm.prefetch` 32-entry L1 candidate batch probing, static incremental invariant checks (`@aot_check_invariants_mask`), `--compact-bits 16\|24\|32\|64` (incl. 64B cache-line-bucketed 24-bit tags), power-of-2 NUMA/multi-CCD `--shards <K>`, `--spill <dir>` sparse file-backed `256 GiB` frontiers, **100B+ level-synchronous 64-partition external-memory disk dedup (`--disk-dedup <dir>`) + RAM hot-cache front-end (`--cache-mb <M>`)**, AOT `-checkpoint`/`-recover`, immediate `madvise(MADV_DONTNEED)` reclamation, and live 2s TLC-style progress. |
| `src/abi.ll` | `@arch` | Canonical LLVM IR struct definitions, exported struct-size constants, enum/tag constants, and ABI sanity helpers. |
| `src/lexer.ll` | Phase 2: Lexer | TLA+ and `.cfg` tokenizer (line/block comments, CRLF `\r\n` handling, unclosed token/OOM checks, module header/footer, multi-char TLA+ operators, digit-prefixed idents, backslash & parenthesized user-defined infix `TOK_USER_INFIX (120)` incl. `(+)`, `(-)`, `&`/`|`/`^^`, postfix `^+`/`^*`, 1-based line & column tracking, string interning). |
| `src/parser.ll` | Phase 2: Parser | Recursive-descent + precedence-climbing TLA+ & `.cfg` parser (layout-sensitive `/\` and `\/` incl. unaligned first bullets, `col_stack[64]` & 512-level expr depth guards, `[Module]`-scoped `.cfg` overrides, user infix & postfix `^+`/`^*`, TLAPS proof skip, `ACTION_CONSTRAINT`/`VIEW`/`ALIAS`/`POSTCONDITION`, nested modules, named `ASSUME` lookup), retained `RECURSIVE` declaration arities checked against definitions, and null-safe `@sany_check_module` & `@sany_check_invariants` (`EC=150`). |
| `src/pcal.ll` | Phase 2: PlusCal | PlusCal P-syntax & C-syntax (`{ ... }`) transpiler (`@pcal_transpile`, multi-process `process`/`fair process`, `procedure`/`call`/`return`, `||` parallel assignment, `macro` expansion, in-place `BEGIN/END TRANSLATION` replacement). |
| `src/tlatex.ll` | Phase 2: TLATeX | TLATeX LaTeX pretty-printer (`@tlatex_render`) emitting standalone math-mode `.tex` via raw syscalls. |
| `src/value.ll` | Phase 2: Value | Canonical TLA+ `%Val` constructors, static scalar pools, lock-free `MAP_SHARED` `VAL_RECORD` hash-consing, total ordering (`@val_cmp`), structural equality (`@val_eq`), 64-bit fingerprinting (`@val_hash`, `@state_fp`), pretty-printing, and pointer-sharing deep-copy allocation failure propagation. |
| `src/eval.ll` | Phase 2: Eval | Pure expression & action-property evaluator (`@eval_expr`, `@eval_action_prop`), `RECURSIVE` ops, call-by-name state-var params (`Lose(msgQ)`), `1..n` canonical `VAL_SEQ`, recursive sub-module/enclosing-module `INSTANCE` lookup, lazy `UNION`/`FUNC_SET`/`MODULE_REF`, constant `RandomElement` caching, tuple-domain functions & multi-arg `EXCEPT` with nonfunction checks, finite-set `Cardinality` type checking, `M!Spec` refinement resolution, standard & `CommunityModules`, bytecode VM, streaming `@eval_next_cb`, and `@eval_repl`. |
| `src/checker.ll` | Phase 2: Checker | Zero-copy streaming BFS, `-dfid <N>`, recursive `PROPERTY` expander (`@checker_expand_prop`) & Tarjan SCC nested LTL / action liveness (modes `1..18`: `P => <>Q`, `[](P => []Q)`, `P => []Q`, `([]P) => <>Q`, `[](P => <>[]Q)`, `WF`/`SF` as `PROPERTY`, `([]<>P) \/ ([]<><<A>>_v)`, nested quantified temporal properties, `[](P => <>Q)`, `<>(P /\ <>Q)`, `[]<>(P /\ []<>Q)`, `(<>[]P) => ([]<>Q)`, `[](P => (Q ~> R))`, `[]<><<A>>_v`, `<>[] [A]_v`, multi-bound quantified fairness, state-level `[]P` checked once per distinct state, fail-loud `EC=75` on unsupported temporal `PROPERTY` nodes, `EC=13`), refinement mapping (`PROPERTY M!Spec`), true mid-BFS `-checkpoint`/`-recover`, `-disktrace <path>`, named action attribution through called operators + `-generateSpecTE`, graph-sized liveness arena with checked allocations and exit code 152 on exhaustion, `-coverage <N>`, factored symmetry + SIMD orbit cache, persistent futex worker pool (with `PROPERTY`), `-simulate`, `-difftrace`, `-continue`, `-dump dot`, authentic `MP.java` `-tool` codes, `-diskfp`, `-noTrace`. |
| `src/codegen.ll` | Phase 2: AOT | Portable AOT spec-to-LLVM-IR compiler (`--aot <out.ll>`) emitting standalone target-agnostic specialized `.ll` modules (`@aot_init_native`/`@aot_next_native`) directly via raw syscalls. |
| `src/aot_cpu.ll` | Native CPU & GPU AOT | Packed-state TLA+ → native LLVM IR (`--aot-cpu` & automatic tiered promotion at `4,096` distinct states) AND portable MLIR `gpu.module` (`@aot_gpu_emit_mlir`, fallback for `--gpu`/`--emit-mlir` on nested specs) with `TypeOK`/`Init`-guided packed struct layout, compile-time constant folding, small-bitset unrolling, continuation-stack action lowering, `SYMMETRY` orbit canonicalization, and content-addressed caching. |
| `src/main.ll` | Phase 2: CLI | `@irontla_main(i32 %argc, ptr %argv)` CLI flag parsing matching `tlc2.TLC` (incl. `-generateSpecTE`, `-disktrace`, SANY invariant check) plus companion subcommands (`tlc2.TLC`, `sany`, `pcal`, `tlatex`, `repl`), `.tla`/`.cfg` loading with top-level module/file name validation, `EXTENDS`/`INSTANCE` resolution, and exact TLC exit codes. |

---

## 3. Shared Data Structures & Exact Memory Layouts

All types below are defined verbatim in `src/abi.ll`. Target pointer size is 8 bytes (64-bit ARM64 / x86_64).

### 3.1 `%Str` (16 bytes, align 8)
Non-owning byte slice (not guaranteed NUL-terminated).
```llvm
%Str = type { ptr, i64 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `ptr` | 0 | `data` | Pointer to UTF-8 / ASCII bytes |
| 1 | `i64` | 8 | `len` | Length in bytes |

### 3.2 `%Token` (40 bytes, align 8)
Single lexed token from a `.tla` or `.cfg` file.
```llvm
%Token = type { i32, i32, i64, ptr, i32, i32, i32, i32 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `i32` | 0 | `kind` | `TOK_*` enum value |
| 1 | `i32` | 4 | `sym_id` | Interned symbol ID (for `TOK_IDENT`, `TOK_STR`, keywords), or `0` |
| 2 | `i64` | 8 | `int_val` | Parsed signed 64-bit value (for `TOK_INT`), or `0` |
| 3 | `ptr` | 16 | `text_ptr` | Slice pointer into source buffer |
| 4 | `i32` | 24 | `text_len` | Byte length of token text |
| 5 | `i32` | 28 | `line` | 1-based line number |
| 6 | `i32` | 32 | `col` | 1-based column number (used for TLA+ `/\` and `\/` indentation) |
| 7 | `i32` | 36 | `flags` | Bit 0: `TOK_FLAG_BOL` (first token on line) |

### 3.3 `%AstNode` (64 bytes, align 8)
Uniform arena-allocated AST node for all TLA+ expressions, actions, definitions, and `.cfg` assignments.
```llvm
%AstNode = type { i32, i32, i32, i32, i64, ptr, ptr, ptr, ptr, i64 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `i32` | 0 | `kind` | `AST_*` enum value |
| 1 | `i32` | 4 | `op_or_sym` | Operator sub-kind (`UOP_*`/`BOP_*`/`QUANT_*`) or interned `sym_id` |
| 2 | `i32` | 8 | `line` | 1-based source line for diagnostics |
| 3 | `i32` | 12 | `flags` | Node-specific flags (e.g., `AST_FLAG_LOCAL`, `AST_FLAG_RECURSIVE`, `AST_FLAG_CFG_MODEL`) |
| 4 | `i64` | 16 | `int_val` | Integer/bool literal value, or secondary `sym_id` (e.g., `AST_MODULE_REF` op name) |
| 5 | `ptr` | 24 | `child0` | Primary child (`%AstNode*`: lhs / cond / body / target / expr) |
| 6 | `ptr` | 32 | `child1` | Secondary child (`%AstNode*`: rhs / then_branch / predicate / codomain) |
| 7 | `ptr` | 40 | `child2` | Tertiary child (`%AstNode*`: else_branch / `CASE OTHER` / tuple pattern) |
| 8 | `ptr` | 48 | `items` | Pointer to array of `ptr` (`%AstNode*[]`) or `i32` (`sym_id[]`) |
| 9 | `i64` | 56 | `count` | Element count in `items` |

### 3.4 `%KVEntry` (16 bytes, align 8)
Key-value pair used inside canonical `VAL_RECORD` and `VAL_FUNC` arrays.
```llvm
%KVEntry = type { ptr, ptr }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `ptr` | 0 | `key` | `%Val*` key (`VAL_STR` for records; any `%Val*` for functions) |
| 1 | `ptr` | 8 | `val` | `%Val*` mapped value |

### 3.5 `%Val` (40 bytes, align 8)
Canonical immutable TLA+ runtime value.
```llvm
%Val = type { i32, i32, i64, i64, i64, ptr }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `i32` | 0 | `tag` | `VAL_*` enum (0..8) |
| 1 | `i32` | 4 | `flags` | Bit 0 (`1`): `VAL_FLAG_HASHED`; Bit 1 (`2`): `VAL_FLAG_MODEL_KNOWN`; Bit 2 (`4`): `VAL_FLAG_HAS_MODEL` |
| 2 | `i64` | 8 | `hash` | Cached 64-bit canonical fingerprint |
| 3 | `i64` | 16 | `a` | `BOOL`: 0/1; `INT`: i64; `STR`/`MODEL`: sym_id; `SET`/`SEQ`/`REC`/`FUNC`: len; `INTERVAL`: `lo` |
| 4 | `i64` | 24 | `b` | `INTERVAL`: `hi` (empty if `lo > hi`); `SET`/`SEQ`/`REC`/`FUNC`: cached commutative hash `sum` (when `VAL_FLAG_HASHED`) |
| 5 | `ptr` | 32 | `data` | `SET`/`SEQ`: `%Val*[]`; `RECORD`/`FUNC`: `%KVEntry[]` (sorted by `@val_cmp(key)`); else `null` |

**Canonical Equivalence Invariant (Critical for TLA+ Semantics)**:
- `VAL_SET` elements are strictly sorted ascending by `@val_cmp` and deduplicated.
- `VAL_RECORD` and `VAL_FUNC` `%KVEntry` arrays are strictly sorted ascending by `@val_cmp(key)`.
- `VAL_INTERVAL(lo, hi)` is semantically identical to the finite integer set `{lo, lo+1, ..., hi}` (empty if `lo > hi`): `@val_cmp`, `@val_eq`, and `@val_hash` MUST treat `VAL_INTERVAL(lo, hi)` identically to the corresponding `VAL_SET` so that `1..3 = {1, 2, 3}` evaluates to `TRUE` and produces the exact same 64-bit fingerprint!
- Similarly, `VAL_SEQ(<<v1, ..., vn>>)` has domain `1..n` (`1`-indexed); `@val_eq`, `@val_cmp`, and `@val_hash` treat a `VAL_FUNC` with domain `1..n` identically to `VAL_SEQ`, and a `VAL_FUNC` with all `VAL_STR` keys identically to `VAL_RECORD` (or `value.ll` normalizes functions with `1..n` domain / string keys as appropriate).

### 3.6 `%State` (32 bytes, align 8)
A TLA+ state (or partial state during `Init`/`Next` evaluation).
```llvm
%State = type { ptr, i32, i32, i64, i64 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `ptr` | 0 | `vals` | Pointer to array of `num_vars` `%Val*` pointers (`null` = unassigned during action eval) |
| 1 | `i32` | 8 | `num_vars` | Number of state variables (`module.num_vars`) |
| 2 | `i32` | 12 | `depth` | BFS depth (1 for initial states, matching TLC) |
| 3 | `i64` | 16 | `fp` | 64-bit canonical state fingerprint |
| 4 | `i64` | 24 | `parent_idx` | Index of predecessor in BFS state array, or `-1` for initial states |

### 3.7 `%StateList` (24 bytes, align 8)
Growable list of `%State*` pointers returned by `@eval_init` / `@eval_next`.
```llvm
%StateList = type { ptr, i64, i64 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `ptr` | 0 | `items` | Pointer to array of `%State*` |
| 1 | `i64` | 8 | `len` | Number of states currently in list |
| 2 | `i64` | 16 | `cap` | Allocated capacity |

### 3.8 `%Env` (48 bytes, align 8)
Stack-allocated lexical scope chain for expression & action evaluation.
```llvm
%Env = type { ptr, ptr, ptr, ptr, ptr, i32, i32 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `ptr` | 0 | `module` | `%Module*` current module context |
| 1 | `ptr` | 8 | `cur_state` | `%State*` unprimed state (may be null during constant folding) |
| 2 | `ptr` | 16 | `next_state` | `%State*` primed state (null in state-only expressions like invariants) |
| 3 | `ptr` | 24 | `parent` | `%Env*` enclosing lexical scope (or null) |
| 4 | `ptr` | 32 | `val` | `%Val*` bound value (or `%AstNode*` `AST_OP_DEF` if `ENV_FLAG_LOCAL_OP` is set) |
| 5 | `i32` | 40 | `sym_id` | Bound symbol ID (`0` = root env, `-1` = `EXCEPT` `@` value) |
| 6 | `i32` | 44 | `flags` | Bit 0: `ENV_FLAG_PRIMED` (inside prime); Bit 1: `ENV_FLAG_LOCAL_OP` (`LET` op) |

### 3.9 `%Module` (96 bytes, align 8)
Parsed TLA+ module and its resolved declarations.
```llvm
%Module = type { i32, i32, ptr, i32, i32, ptr, ptr, ptr, ptr, i64, ptr, i64, ptr, i64 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `i32` | 0 | `name_sym` | Interned module name |
| 1 | `i32` | 4 | `num_vars` | Number of declared `VARIABLES` |
| 2 | `ptr` | 8 | `var_syms` | `i32[num_vars]` interned variable names (index = slot in `%State.vals`) |
| 3 | `i32` | 16 | `num_consts` | Number of declared `CONSTANTS` |
| 4 | `i32` | 20 | `num_extends` | Number of `EXTENDS` module names |
| 5 | `ptr` | 24 | `const_syms` | `i32[num_consts]` interned constant names |
| 6 | `ptr` | 32 | `const_vals` | `%Val*[num_consts]` evaluated constant values (populated from `%Config`) |
| 7 | `ptr` | 40 | `extends_syms` | `i32[num_extends]` interned extended module names |
| 8 | `ptr` | 48 | `ops` | `%AstNode*[num_ops]` array of `AST_OP_DEF` nodes |
| 9 | `i64` | 56 | `num_ops` | Number of operator definitions |
| 10 | `ptr` | 64 | `instances` | `%AstNode*[num_instances]` array of `AST_INSTANCE` nodes |
| 11 | `i64` | 72 | `num_instances` | Number of `INSTANCE` declarations |
| 12 | `ptr` | 80 | `sub_modules` | `%Module*[num_sub_modules]` loaded user-defined `EXTENDS`/`INSTANCE` modules |
| 13 | `i64` | 88 | `num_sub_modules` | Number of loaded sub-modules |

### 3.10 `%Config` (96 bytes, align 8)
Parsed `.cfg` configuration merged with CLI flags.
```llvm
%Config = type { i32, i32, i32, i32, ptr, i64, ptr, i64, ptr, i64, ptr, i64, i64, i32, i32 }
```
| GEP Idx | Type | Offset | Name | Description |
|---:|---|---:|---|---|
| 0 | `i32` | 0 | `init_sym` | Interned `INIT` operator name (or `0`) |
| 1 | `i32` | 4 | `next_sym` | Interned `NEXT` operator name (or `0`) |
| 2 | `i32` | 8 | `spec_sym` | Interned `SPECIFICATION` operator name (or `0`) |
| 3 | `i32` | 12 | `check_deadlock` | `1` = enabled (TLC default), `0` = disabled (`-deadlock` or `CHECK_DEADLOCK FALSE`) |
| 4 | `ptr` | 16 | `inv_syms` | `i32[num_invs]` interned `INVARIANT` operator names |
| 5 | `i64` | 24 | `num_invs` | Number of invariants |
| 6 | `ptr` | 32 | `prop_syms` | `i32[num_props]` interned `PROPERTY` operator names |
| 7 | `i64` | 40 | `num_props` | Number of properties |
| 8 | `ptr` | 48 | `const_assigns` | `%AstNode*[num_const_assigns]` (`AST_SUBST`: `op_or_sym` = const name, `child0` = value AST) |
| 9 | `i64` | 56 | `num_const_assigns` | Number of constant assignments |
| 10 | `ptr` | 64 | `constraint_syms` | `i32[num_constraints]` interned `CONSTRAINT` / `STATE_CONSTRAINT` names |
| 11 | `i64` | 72 | `num_constraints` | Number of state constraints |
| 12 | `i64` | 80 | `max_depth` | Maximum BFS depth (`0` = unlimited; set by `-depth N`) |
| 13 | `i32` | 88 | `flags` | Bit 0: `CFG_FLAG_TERSE`, Bit 1: `CFG_FLAG_NOWARNING`, Bit 2: `CFG_FLAG_VERBOSE` |
| 14 | `i32` | 92 | `symmetry_sym` | Interned `SYMMETRY` operator name (or `0` if none) |

---

## 4. Enum Constants (Canonical Values in `src/abi.ll`)

### 4.1 Value Tags (`VAL_*`)
| Name | Value | Representation |
|---|---:|---|
| `VAL_BOOL` | `0` | `a` = 0 (`FALSE`) or 1 (`TRUE`) |
| `VAL_INT` | `1` | `a` = signed `i64` |
| `VAL_STR` | `2` | `a` = `sym_id` |
| `VAL_MODEL` | `3` | `a` = `sym_id` (model value) |
| `VAL_SET` | `4` | `a` = len, `data` = sorted `%Val*[]` |
| `VAL_SEQ` | `5` | `a` = len, `data` = `%Val*[]` (1-indexed in TLA+) |
| `VAL_RECORD` | `6` | `a` = len, `data` = sorted `%KVEntry[]` (`VAL_STR` keys) |
| `VAL_FUNC` | `7` | `a` = len, `data` = sorted `%KVEntry[]` |
| `VAL_INTERVAL` | `8` | `a` = `lo`, `b` = `hi` |

### 4.2 Token Kinds (`TOK_*`)
- **Special**: `TOK_EOF = 0`, `TOK_ERROR = 1`, `TOK_MODULE_START = 2` (`----`), `TOK_MODULE_END = 3` (`====`)
- **Literals & Identifiers**: `TOK_IDENT = 10`, `TOK_INT = 11`, `TOK_STR = 12`
- **Keywords**: `TOK_MODULE = 20`, `TOK_EXTENDS = 21`, `TOK_VARIABLE = 22` (`VARIABLE`/`VARIABLES`), `TOK_CONSTANT = 23` (`CONSTANT`/`CONSTANTS`), `TOK_ASSUME = 24`, `TOK_THEOREM = 25`, `TOK_LOCAL = 26`, `TOK_INSTANCE = 27`, `TOK_WITH = 28`, `TOK_LET = 29`, `TOK_IN = 30`, `TOK_IF = 31`, `TOK_THEN = 32`, `TOK_ELSE = 33`, `TOK_CASE = 34`, `TOK_OTHER = 35`, `TOK_CHOOSE = 36`, `TOK_EXCEPT = 37`, `TOK_UNCHANGED = 38`, `TOK_ENABLED = 39`, `TOK_DOMAIN = 40`, `TOK_SUBSET = 41`, `TOK_UNION = 42`, `TOK_TRUE = 43`, `TOK_FALSE = 44`, `TOK_BOOLEAN = 45`, `TOK_RECURSIVE = 46`, `TOK_SF = 47`, `TOK_WF = 48`
- **Delimiters**: `TOK_LPAREN = 60` `(`, `TOK_RPAREN = 61` `)`, `TOK_LBRACKET = 62` `[`, `TOK_RBRACKET = 63` `]`, `TOK_LBRACE = 64` `{`, `TOK_RBRACE = 65` `}`, `TOK_LANGLE = 66` `<<`, `TOK_RANGLE = 67` `>>`, `TOK_COMMA = 68` `,`, `TOK_COLON = 69` `:`, `TOK_DOT = 70` `.`, `TOK_BANG = 71` `!`, `TOK_AT = 72` `@`, `TOK_PRIME = 73` `'`, `TOK_UNDERSCORE = 74` `_`
- **Operators**: `TOK_DEF = 80` `==`, `TOK_AND = 81` `/\`, `TOK_OR = 82` `\/`, `TOK_NOT = 83` `~`/`\lnot`/`\neg`, `TOK_IMPLIES = 84` `=>`, `TOK_IFF = 85` `<=>`, `TOK_EQ = 86` `=`, `TOK_NEQ = 87` `#`/`/=`, `TOK_LT = 88` `<`, `TOK_LE = 89` `<=`/`=<`, `TOK_GT = 90` `>`, `TOK_GE = 91` `>=`, `TOK_PLUS = 92` `+`, `TOK_MINUS = 93` `-`, `TOK_STAR = 94` `*`, `TOK_DIV = 95` `\div`, `TOK_MOD = 96` `%`, `TOK_POW = 97` `^`, `TOK_DOTDOT = 98` `..`, `TOK_IN_OP = 99` `\in`, `TOK_NOTIN = 100` `\notin`, `TOK_SUBSETEQ = 101` `\subseteq`, `TOK_CUP = 102` `\cup`/`\union`, `TOK_CAP = 103` `\cap`/`\intersect`, `TOK_SETMINUS = 104` `\`, `TOK_CROSS = 105` `\X`/`\times`, `TOK_CONCAT = 106` `\o`/`\circ`, `TOK_MAPSTO = 107` `|->`, `TOK_ARROW = 108` `->`, `TOK_LARROW = 109` `<-`, `TOK_FORALL = 110` `\A`/`\AA`, `TOK_EXISTS = 111` `\E`/`\EE`, `TOK_BOX = 112` `[]`, `TOK_DIAMOND = 113` `<>`, `TOK_LEADSTO = 114` `~>`, `TOK_COLONGT = 115` `:>`, `TOK_ATAT = 116` `@@`, `TOK_CASE_SEP = 117` `[]` (context-disambiguated with `TOK_BOX`)

### 4.3 AST Node Kinds (`AST_*`)
| Range | Kinds |
|---|---|
| 1..9 | `AST_INT = 1`, `AST_BOOL = 2`, `AST_STR = 3`, `AST_IDENT = 4`, `AST_PRIME = 5`, `AST_AT = 6`, `AST_MODEL_VAL = 7` |
| 10..19 | `AST_UNARY = 10`, `AST_BINARY = 11`, `AST_AND_LIST = 12`, `AST_OR_LIST = 13`, `AST_IF = 14`, `AST_CASE = 15`, `AST_CASE_ARM = 16`, `AST_LET = 17`, `AST_UNCHANGED = 18` |
| 20..29 | `AST_QUANT = 20`, `AST_CHOOSE = 21`, `AST_BOUND = 22`, `AST_SET_ENUM = 23`, `AST_SET_FILTER = 24`, `AST_SET_MAP = 25`, `AST_TUPLE = 26` |
| 30..39 | `AST_RECORD = 30`, `AST_RECORD_SET = 31`, `AST_FIELD = 32`, `AST_FIELD_ACCESS = 33`, `AST_FUNC_DEF = 34`, `AST_FUNC_SET = 35`, `AST_FUNC_APP = 36`, `AST_EXCEPT = 37`, `AST_EXCEPT_SPEC = 38` |
| 40..49 | `AST_CALL = 40`, `AST_MODULE_REF = 41`, `AST_OP_DEF = 42`, `AST_INSTANCE = 43`, `AST_SUBST = 44`, `AST_STUTTER = 45` (`[A]_v` / `<<A>>_v`), `AST_TEMPORAL = 46` (`[]P`, `<>P`) |

### 4.4 Unary & Binary Operator Sub-kinds (`UOP_*`, `BOP_*`) & `%AstNode.flags`
- `UOP_NOT = 1`, `UOP_NEG = 2`, `UOP_SUBSET = 3`, `UOP_UNION = 4`, `UOP_DOMAIN = 5`, `UOP_ENABLED = 6`, `UOP_UNCHANGED = 7`, `UOP_BOX = 8`, `UOP_DIAMOND = 9`
- `BOP_AND = 1`, `BOP_OR = 2`, `BOP_IMPLIES = 3`, `BOP_IFF = 4`, `BOP_EQ = 5`, `BOP_NEQ = 6`, `BOP_LT = 7`, `BOP_LE = 8`, `BOP_GT = 9`, `BOP_GE = 10`, `BOP_ADD = 11`, `BOP_SUB = 12`, `BOP_MUL = 13`, `BOP_DIV = 14`, `BOP_MOD = 15`, `BOP_POW = 16`, `BOP_DOTDOT = 17`, `BOP_IN = 18`, `BOP_NOTIN = 19`, `BOP_SUBSETEQ = 20`, `BOP_CUP = 21`, `BOP_CAP = 22`, `BOP_SETMINUS = 23`, `BOP_CROSS = 24`, `BOP_CONCAT = 25`, `BOP_COLONGT = 26`, `BOP_ATAT = 27`, `BOP_LEADSTO = 28`
- `QUANT_FORALL = 1`, `QUANT_EXISTS = 2`
- **`%AstNode.flags` bits**:
  - `AST_FLAG_LOCAL = 1`, `AST_FLAG_RECURSIVE = 2`, `AST_FLAG_CFG_OVERRIDE = 4`, `AST_FLAG_TUPLE_BOUND = 8`, `AST_FLAG_ASSUME = 16`, `AST_FLAG_RECURSIVE_DECL = 32` (internal marker; `int_val` stores declared arity)
  - Load-time resolution & bytecode flags (set by `@eval_resolve_module`):
    - `AST_FLAG_RES_VAR = 64` (`int_val` = state var index)
    - `AST_FLAG_RES_CONST = 128` (`child2` = `%Val*`)
    - `AST_FLAG_RES_OP = 256` (`child2` = 0-arg `%AstNode*`)
    - `AST_FLAG_RES_CALL = 512` (`child2` = target `%AstNode*`)
    - `AST_FLAG_RES_BUILTIN = 1024` (`int_val` = builtin ID `1..25`)
    - `AST_FLAG_RES_LOCAL = 2048` (shadowed local variable -> O(1) `@g_loc_vals[sym_id]` load)
    - `AST_FLAG_HAS_BC = 4096` (compiled bytecode chunk in `@g_bc_keys`/`@g_bc_chunks` side-table)

### 4.5 TLC Exit Codes (`EC_*`)
*(To be cross-checked against `@researcher`'s `research/cli_spec.md` once posted.)*
- `EC_SUCCESS = 0`: Model checking completed with no errors.
- `EC_GENERAL = 10`: General / evaluation / runtime error.
- `EC_DEADLOCK = 11`: Deadlock reached.
- `EC_INVARIANT = 12`: Safety / Invariant violation.
- `EC_LIVENESS = 13`: Temporal / Liveness violation.
- `EC_CONFIG = 150` (or parse/CLI error; will align exact codes with `research/cli_spec.md`).

---

## 5. Cross-Module Exported Function Signatures

All modules expose a minimal, clean C-ABI-compatible LLVM IR interface using only scalar and `ptr` arguments.

### 5.1 `src/lexer.ll`
```llvm
; Lex a TLA+ source buffer into an arena-allocated array of %Token.
; Writes token count to *%out_count. Returns ptr to %Token array (terminated by TOK_EOF), or null on error.
declare ptr @lex_tla(ptr %arena, ptr %src, i64 %len, ptr %out_count)

; Lex a TLC .cfg file buffer into an arena-allocated array of %Token.
declare ptr @lex_cfg(ptr %arena, ptr %src, i64 %len, ptr %out_count)
```

### 5.2 `src/parser.ll`
```llvm
; Parse a TLA+ token stream into an arena-allocated %Module*. Returns null on parse error (prints diagnostic to stderr).
declare ptr @parse_module(ptr %arena, ptr %tokens, i64 %num_tokens)

; Parse a .cfg token stream into an arena-allocated %Config* (or populate an existing %Config*).
; Returns 0 on success, non-zero on error.
declare i32 @parse_cfg(ptr %arena, ptr %tokens, i64 %num_tokens, ptr %out_cfg)

; Look up an operator definition (%AstNode* AST_OP_DEF) by sym_id in %Module (including sub_modules). Returns null if not found.
declare ptr @module_find_op(ptr %mod, i32 %sym_id)

; Look up a variable index (0..num_vars-1) by sym_id in %Module. Returns -1 if not a state variable.
declare i32 @module_find_var(ptr %mod, i32 %sym_id)

; Look up a constant index (0..num_consts-1) by sym_id in %Module. Returns -1 if not a constant.
declare i32 @module_find_const(ptr %mod, i32 %sym_id)
```

### 5.3 `src/value.ll`
```llvm
; Constructors (allocate %Val in %arena)
declare ptr @val_make_bool(ptr %arena, i64 %b)
declare ptr @val_make_int(ptr %arena, i64 %n)
declare ptr @val_make_str(ptr %arena, i32 %sym_id)
declare ptr @val_make_model(ptr %arena, i32 %sym_id)
declare ptr @val_make_interval(ptr %arena, i64 %lo, i64 %hi)
declare ptr @val_make_set(ptr %arena, ptr %elems, i64 %len)      ; sorts & deduplicates!
declare ptr @val_make_set_presorted(ptr %arena, ptr %items, i64 %len) ; copies already-sorted, deduped %Val*[] (0 sorting)
declare ptr @val_make_seq(ptr %arena, ptr %elems, i64 %len)      ; copies array
declare ptr @val_make_record(ptr %arena, ptr %entries, i64 %len) ; sorts %KVEntry[] by key
declare ptr @val_make_func(ptr %arena, ptr %entries, i64 %len)   ; sorts %KVEntry[] by key

; Set operations (all handle VAL_SET and VAL_INTERVAL seamlessly)
declare i64 @val_set_card(ptr %v)
declare i32 @val_set_contains(ptr %set_v, ptr %elem_v)           ; returns 1 or 0
declare i32 @val_in(ptr %elem_v, ptr %set_v)                     ; alias for val_set_contains(set_v, elem_v)
declare ptr @val_set_to_array(ptr %arena, ptr %set_v, ptr %out_len)
declare ptr @val_set_union(ptr %arena, ptr %a, ptr %b)
declare ptr @val_set_insert_one(ptr %arena, ptr %set_v, ptr %elem_v) ; O(n) single-element insert (0 sorting, 0 alloc if present)
declare ptr @val_set_intersect(ptr %arena, ptr %a, ptr %b)
declare ptr @val_set_diff(ptr %arena, ptr %a, ptr %b)
declare i32 @val_set_subseteq(ptr %a, ptr %b)                    ; returns 1 or 0
declare ptr @val_set_powerset(ptr %arena, ptr %s)                ; SUBSET s
declare ptr @val_set_big_union(ptr %arena, ptr %s)               ; UNION s

; Sequence / Record / Function operations & EXCEPT helpers
declare ptr @val_func_apply(ptr %func_v, ptr %key_v)             ; works on VAL_FUNC, VAL_RECORD, VAL_SEQ (1-based)
declare ptr @val_record_get_sym(ptr %rec, i32 %sym_id)           ; direct sym_id scan on VAL_RECORD (0 alloc, 0 val_cmp)
declare ptr @val_func_domain(ptr %arena, ptr %func_v)            ; returns VAL_SET or VAL_INTERVAL
declare ptr @val_func_except(ptr %arena, ptr %func_v, ptr %key_v, ptr %new_val)
declare ptr @val_func_merge(ptr %arena, ptr %f, ptr %g)          ; f @@ g
declare ptr @val_seq_concat(ptr %arena, ptr %a, ptr %b)          ; a \o b
declare ptr @val_seq_append(ptr %arena, ptr %seq, ptr %elem)     ; Append(seq, elem)
declare ptr @val_seq_subseq(ptr %arena, ptr %seq, i64 %m, i64 %n); SubSeq(seq, m, n)

; Canonical comparison, equality, hashing (handles SET<->INTERVAL and SEQ<->RECORD<->FUNC equivalence)
declare i32 @val_cmp(ptr %a, ptr %b)                             ; returns -1, 0, or 1
declare i32 @val_eq(ptr %a, ptr %b)                              ; returns 1 if equal, 0 otherwise
declare i64 @val_hash(ptr %v)                                    ; canonical 64-bit hash (cached in %Val.hash)
declare i64 @val_fp(ptr %v)                                      ; alias for @val_hash
declare i64 @state_fp(ptr %state)                                ; canonical 64-bit state fingerprint

; Symmetry reduction & deep-copy helpers
declare ptr @val_permute(ptr %arena, ptr %v, ptr %perm_func)     ; recursively applies bijection %perm_func (zero-alloc on unchanged subtrees)
declare i64 @state_permute_fp(ptr %scratch_arena, ptr %st, ptr %perm_func) ; permutes state in scratch arena & returns fp
declare ptr @val_perm_compose(ptr %arena, ptr %p1, ptr %p2)      ; canonical (p1 o p2) stripping fixed points
declare i64 @val_hash_permuted(ptr %v, ptr %lut, i32 %lut_len)   ; zero-alloc in-place commutative symmetry hash via flat sym_id LUT
declare i64 @state_fp_permuted(ptr %st, ptr %lut, i32 %lut_len)  ; zero-alloc in-place symmetry state fingerprint via flat sym_id LUT
declare i64 @val_hash_permuted_models(ptr %v, ptr %lut, i32 %lut_len) ; model-only O(1) subtree-skipping symmetry hash
declare i64 @state_fp_permuted_models(ptr %st, ptr %lut, i32 %lut_len) ; model-only O(1) subtree-skipping state fingerprint
declare i64 @val_sym_mask(ptr %v, ptr %sym_to_group, i32 %lut_len) ; 64-bit bitmask of factor groups present in %v (sym_to_group: 0=none, g>0 -> bit g-1)
declare ptr @val_deep_copy(ptr %arena, ptr %v)                   ; deep-copies %Val into %arena (reuses static bool/small-int globals)
declare ptr @state_deep_copy(ptr %arena, ptr %st)                ; deep-copies %State and all var %Val* into %arena
declare ptr @val_deep_copy_shared(ptr %dst_arena, ptr %scratch_base, ptr %scratch_end, ptr %v) ; copies only nodes inside [scratch_base, scratch_end), shares everything else by pointer
declare ptr @state_deep_copy_shared(ptr %dst_arena, ptr %scratch_arena, ptr %st) ; pointer-sharing state copy out of scratch_arena

; TLC-formatted pretty-printing (uses runtime io.ll)
declare void @val_print_fd(i32 %fd, ptr %v)
declare void @val_print(ptr %v)
declare void @state_print(ptr %mod, ptr %state)
```

### 5.4 `src/eval.ll`
```llvm
; Pure expression evaluation -> returns %Val* (or null on runtime error, printing diagnostic to stderr).
declare ptr @eval_expr(ptr %arena, ptr %env, ptr %node)

; Evaluate a boolean predicate -> returns 1 (TRUE), 0 (FALSE), or -1 (runtime error).
declare i32 @eval_bool(ptr %arena, ptr %env, ptr %node)

; Enumerate all initial states satisfying Init operator into %out_list (%StateList*).
; Returns 0 on success, non-zero on runtime error.
declare i32 @eval_init(ptr %arena, ptr %mod, ptr %init_node, ptr %out_list)

; Enumerate all next states from %cur_state satisfying Next operator into %out_list (%StateList*).
; Returns 0 on success, non-zero on runtime error.
declare i32 @eval_next(ptr %arena, ptr %mod, ptr %cur_state, ptr %next_node, ptr %out_list)

; Zero-copy streaming next-state enumeration: invokes %cb_fn(%cb_ctx, %cand_state) -> i32
; directly on a stack-allocated mutable %State (with %cand_state->fp precomputed).
; Returns >= 0 (number of successors streamed; 0 = deadlock), or < 0 on eval error.
declare i64 @eval_next_cb(ptr %arena, ptr %mod, ptr %next_node, ptr %cur_state, ptr %cb_fn, ptr %cb_ctx)

; Invalidate the per-state 0-arg operator cache (called before resetting scratch_arena).
declare void @eval_clear_state_cache()

; Resolve SPECIFICATION Spec == Init /\ [][Next]_vars into out_init_node and out_next_node.
; Returns 0 on success, non-zero on error.
declare i32 @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %out_init_node, ptr %out_next_node)

; Populate %Module.const_vals from %Config.const_assigns and run load-time AST resolution + bytecode compilation.
declare i32 @eval_bind_constants(ptr %arena, ptr %mod, ptr %cfg)
```

### 5.5 `src/checker.ll`
```llvm
; Configure worker count (1 = single-process fast path, 2..16 = persistent parallel worker pool).
declare void @checker_set_workers(i32 %n)

; Enable/disable frontier-only ping-pong state arenas (-noTrace).
declare void @checker_set_no_trace(i32 %enabled)

; Run BFS model checking on %mod with %cfg.
; Prints TLC-compatible progress, counterexample trace (if any), and summary statistics.
; Returns TLC exit code (0 = success, 11 = deadlock, 12 = invariant violation, 10 = eval error).
declare i32 @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg)
```

### 5.6 `src/main.ll`
```llvm
; Entrypoint called by runtime/sys.ll `_start`.
declare i32 @irontla_main(i32 %argc, ptr %argv)
```

### 5.7 `src/codegen.ll`
```llvm
; Emit a standalone, compilable specialized LLVM IR (.ll) file for %mod / %cfg to %out_path.
; Returns 0 on success, non-zero on I/O error.
declare i32 @codegen_emit_ll(ptr %arena, ptr %mod, ptr %cfg, ptr %out_path)
```

---

## 6. Runtime Interface (`runtime/*.ll`) & Multi-Architecture Build

All 12 portable `.ll` modules (`runtime/mem.ll`, `runtime/io.ll`, `runtime/hash.ll`, `runtime/test_main.ll`, and `src/*.ll`) omit hardcoded `target datalayout` and `target triple` lines so `llvm-link` inherits the target from the selected OS/ISA backend (`runtime/sys_<target>.ll`):

| `TARGET` | Syscall Backend | `llc` Optimization Flags | Output Binary |
| :--- | :--- | :--- | :--- |
| `arm64-darwin` *(default)* | `runtime/sys_arm64_darwin.ll` | `-O3 -mcpu=native -relocation-model=pic` | `build/irontla` (Mach-O arm64, NEON) |
| `x86_64-darwin` | `runtime/sys_x86_64_darwin.ll` | `-O3 -march=x86-64 -mattr=+avx2,+sse4.2,+popcnt,+bmi2 -relocation-model=pic` | `build/irontla-x86_64-darwin` (Mach-O x86_64) |
| `x86_64-linux` | `runtime/sys_x86_64_linux.ll` | `-O3 -march=x86-64 -mcpu=x86-64-v3 -mattr=+avx2,+bmi2,+popcnt -relocation-model=static` | `build/irontla-x86_64-linux` (static ELF via `ld.lld`) |
| `riscv64-linux` | `runtime/sys_riscv64_linux.ll` | `-O3 -march=riscv64 -mcpu=generic-rv64 -mattr=+m,+a,+f,+d,+c,+zba,+zbb,+v -relocation-model=static` | `build/irontla-riscv64-linux` (static ELF RV64GC+Zba+Zbb+V) |
| `riscv64-linux-gc` | `runtime/sys_riscv64_linux.ll` | `-O3 -march=riscv64 -mcpu=generic-rv64 -mattr=+m,+a,+f,+d,+c,+zba,+zbb -relocation-model=static` | `build/irontla-riscv64-linux-gc` (static ELF RV64GC+Zba+Zbb) |

Whole-program LTO pipeline (`Makefile`, `make all-targets` builds & checks all 5):
- `llvm-link $(RT_SRCS) $(SRC_SRCS) -o build/$(TARGET).bc`
- `opt --disable-simplify-libcalls --internalize-public-api-list=start,irontla_entry -passes='internalize,default<O3>'`
- `llc $(LLC_FLAGS)` -> Darwin `clang -nostdlib -lSystem -e _start` or Linux `ld.lld -static -nostdlib -e _start` (**0 undefined libc symbols**).

### Runtime Structs (included in `src/abi.ll`)
```llvm
%Arena = type { ptr, i64, i64 }       ; 24 bytes: { base, used, cap }
%Buf   = type { ptr, i64, i64 }       ; 24 bytes: { data, len, cap }
%FpSet = type { ptr, i64, i64, i1 }   ; 32 bytes: { table, cap, count, has_zero } (tail byte 25 = is_swiss)
```

### Exported Runtime Functions (`runtime/*.ll`)
```llvm
; runtime/sys.ll
declare i64  @sys_write(i32 %fd, ptr %buf, i64 %len)
declare i64  @sys_read(i32 %fd, ptr %buf, i64 %len)
declare i32  @sys_open(ptr %path, i32 %flags, i32 %mode)
declare i32  @sys_close(i32 %fd)
declare i32  @sys_fstat(i32 %fd, ptr %statbuf)
declare i64  @sys_file_size(i32 %fd)
declare i64  @sys_lseek(i32 %fd, i64 %offset, i32 %whence)
declare ptr  @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset)
declare ptr  @sys_mmap_shared(i64 %len)
declare i32  @sys_munmap(ptr %addr, i64 %len)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32 %pid, ptr %status)
declare void @sys_sched_yield()
declare i32  @sys_ncpu()
declare i32  @sys_ulock_wait(ptr %addr, i32 %val)
declare i32  @sys_ulock_wake_all(ptr %addr)
declare void @sys_exit(i32 %code) noreturn

; runtime/mem.ll
declare i32  @arena_init(ptr %arena, i64 %cap)
declare ptr  @arena_alloc(ptr %arena, i64 %size)        ; 8-byte aligned, zero-initialized
declare void @arena_reset(ptr %arena)
declare void @arena_destroy(ptr %arena)
declare i32  @buf_init(ptr %buf, i64 %init_cap)
declare i32  @buf_reserve(ptr %buf, i64 %needed)
declare i32  @buf_push_bytes(ptr %buf, ptr %src, i64 %n)
declare i32  @buf_push_i64(ptr %buf, i64 %val)
declare i32  @buf_push_ptr(ptr %buf, ptr %val)
declare void @buf_free(ptr %buf)
declare ptr  @rt_memcpy(ptr %dst, ptr %src, i64 %n)
declare ptr  @rt_memset(ptr %dst, i8 %val, i64 %n)
declare i32  @rt_memcmp(ptr %a, ptr %b, i64 %n)
declare i64  @rt_strlen(ptr %s)
declare i1   @rt_streq(ptr %a, i64 %alen, ptr %b, i64 %blen)
declare i32  @rt_strcmp(ptr %a, i64 %alen, ptr %b, i64 %blen)
declare i32  @rt_cstrcmp(ptr %a, ptr %b)
declare i1   @rt_cstreq(ptr %a, ptr %b)

; runtime/io.ll (fd: 1 = stdout, 2 = stderr)
declare void @io_flush(i32 %fd)
declare void @io_flush_all()
declare void @io_write_str(i32 %fd, ptr %buf, i64 %len)
declare void @io_write_cstr(i32 %fd, ptr %cstr)
declare void @io_write_char(i32 %fd, i8 %ch)
declare void @io_write_i64(i32 %fd, i64 %val)
declare void @io_write_u64(i32 %fd, i64 %val)
declare void @io_write_nl(i32 %fd)
declare ptr  @io_read_file(ptr %arena, ptr %path, ptr %out_len)
declare i64  @str_to_i64(ptr %buf, i64 %len, ptr %out_ok)

; runtime/hash.ll
declare i64  @fnv1a_64(ptr %data, i64 %len)
declare i64  @hash_mix64(i64 %x)
declare i64  @hash_bytes(ptr %data, i64 %len)
declare i64  @hash_combine(i64 %h1, i64 %h2)
declare i32  @fp_set_init(ptr %set, i64 %init_cap)      ; NEON 16-way SwissTable (87.5% load)
declare i32  @fp_set_init_shared(ptr %set, i64 %cap_pow2) ; lock-free MAP_SHARED atomic table
declare i32  @fp_set_insert(ptr %set, i64 %fp)          ; 1 if new, 0 if already present
declare i32  @fp_set_insert_atomic(ptr %set, i64 %fp)   ; lock-free cmpxchg insert
declare void @fp_set_insert_batch(ptr %set, ptr %fps, i64 %n) ; prefetch-pipelined batch insert
declare void @fp_set_insert_batch_atomic(ptr %set, ptr %fps, i64 %n)
declare i32  @fp_set_contains(ptr %set, i64 %fp)        ; 1 if present, 0 if not
declare i32  @fp_set_contains_atomic(ptr %set, i64 %fp)
declare i64  @fp_set_count(ptr %set)
declare void @fp_set_free(ptr %set)
declare i32  @intern_str(ptr %buf, i64 %len)            ; returns unique i32 symbol ID >= 1
declare ptr  @intern_get_str(i32 %id, ptr %out_len)     ; returns NUL-terminated ptr, writes len to *out_len
```

### Shared ABI Helpers Exported by `src/abi.ll`
```llvm
; Allocate a zero-initialized %AstNode in %arena and set kind, op_or_sym, line.
declare ptr  @ast_new(ptr %arena, i32 %kind, i32 %op_or_sym, i32 %line)

; Allocate a %State with `num_vars` null value slots and parent_idx = -1.
declare ptr  @state_new(ptr %arena, i32 %num_vars)

; Deep-copy a %State's variable-pointer array into a newly allocated %State.
declare ptr  @state_clone(ptr %arena, ptr %src)

; Append %state (%State*) to %list (%StateList*), growing in %arena as needed.
declare void @state_list_push(ptr %arena, ptr %list, ptr %state)

; Self-check returning 0 if all compiled struct sizes match this specification.
declare i32  @abi_verify_sizes()
```

---

## 7. Key TLA+ Implementation Guidelines for Phase 2 Workers

1. **Indentation-Sensitive Junction Lists (`parser.ll`)**:
   - In TLA+, `/\` and `\/` can be either binary infix operators OR aligned bulleted lists:
     ```tla
     Init == /\ x = 0
             /\ y = 0
     ```
   - Maintain a small stack of active junction columns `col_stack[64]` in the parser.
   - When parsing an expression at column `c` that begins with `/\` (or `\/`), push `c` onto `col_stack`. After parsing each conjunct/disjunct, while the next token is `/\` (same kind) at column `== c`, consume it and parse the next item. If the next token is at column `< c`, stop the current junction list and return to the outer list.
2. **Nondeterministic Action Expansion (`eval.ll`)**:
   - Maintain a partial `%State` (array of `num_vars` `%Val*`, initialized to `null`).
   - Clone the partial state only when branching (`\/`, `\E`, `x' \in S`).
   - For `A /\ B`: run `A` to get a `%StateList` of partial states, then for each partial state in that list, run `B` to accumulate into the final `%StateList`.
   - When `eval_init` / `eval_next` finishes a branch, verify all `num_vars` slots are non-null (otherwise report an unassigned-variable error) and compute `@state_fp`.
3. **Standard Modules (`eval.ll`)**:
   - Built-in operators for `Naturals`, `Integers`, `Sequences`, `FiniteSets`, `TLC`, `Bags` are recognized directly in `eval.ll` when an operator is not shadowed by a user definition in `%Module.ops`.
   - `Nat` and `Int` as infinite sets are supported in membership checks (`x \in Nat`, `x \in Int`) without materializing an infinite set!
4. **BFS & Trace Reconstruction (`checker.ll`)**:
   - Store discovered `%State*` pointers in a contiguous growable array `states[]` (index `0..distinct-1`).
   - BFS queue head is simply an integer index `head` advancing from `0` to `distinct` — no separate queue structure needed!
   - When a state violates an invariant or deadlocks, walk `idx -> states[idx]->parent_idx` until `-1`, reverse the path, and print `State 1: <Initial predicate>`, `State 2: <Action>`, ..., with `/\ var = val` lines matching TLC's output format.

---

## 8. v1–v7 High-Performance Runtime Subsystems

1. **Canonical Static Scalar Pools & Lock-Free `MAP_SHARED` Record Hash-Consing (`src/value.ll`)**:
   - `@G_VAL_FALSE`, `@G_VAL_TRUE`, `@G_SMALL_INTS[144]` (`-16..127`), `@G_STR_VALS[1024]`, and `@G_MODEL_VALS[1024]` are static writable globals (so `@val_hash` lazily caches their 64-bit hashes once in place). Every canonical scalar has a unique pointer (`0` arena allocs, 1-cycle pointer equality in `@val_eq`, `0` copy in `@val_deep_copy_shared`).
   - Canonical-scalar `VAL_RECORD`s (`len <= 8`, canonical `VAL_STR` keys and static scalar values) are interned in a lock-free 4096-slot direct-mapped table + 4 MB `MAP_SHARED` bump pool (`@G_REC_POOL`, pre-initialized before any `fork()` via `@rec_pool_ensure` in `@state_fp`).
   - `@val_set_insert_one` and `@val_func_except` update commutative hash sums (`%Val.b`) and cached hashes in **O(1)**; `@val_set_contains`, `@val_func_apply`, and `@val_func_except` use direct `i64` scalar fast-paths; `@val_set_subseteq` and `@val_set_intersect` use 64-bit bitmasks for small (`<= 64`) homogeneous `VAL_INT`/`VAL_MODEL` sets (`a < 64`).

2. **Load-Time Resolution, Bytecode VM & Zero-Copy Streaming Evaluation (`src/eval.ll`)**:
   - Lambda operator arguments carry their defining environment as a closure. Calls and supported higher order builtins use that environment, with local fast paths disabled while the closure body is evaluated so shadowing cannot change captured bindings.
   - `@eval_resolve_module` annotates ASTs with `AST_FLAG_RES_*` and `AST_FLAG_RES_LOCAL` (indexed into a flat `@g_loc_vals[1024]` register file) and compiles hot predicates, guards, `AST_SET_FILTER` bodies, and single-bound `\A`/`\E` quantifiers into linear 16-byte `%BcInst` bytecode (`BC_LOAD_LOCAL_FIELD`, `BC_FORALL`, `BC_EXISTS`, etc.) stored in `@g_bc_keys`/`@g_bc_chunks` (`AST_FLAG_HAS_BC = 4096`).
   - `@eval_next_cb` mutates a stack-allocated working `%State` with undo-save (`alloca [32 x ptr]`) and streams candidates directly into `%cb_fn` with zero `%StateList` allocations and zero cloning on duplicate/pruned branches.
   - Pure 0-arg module operators are memoized in `perm_arena`; state-dependent pure 0-arg operators are cached per `cur_state` and invalidated via `@eval_clear_state_cache()`.

3. **Factored Product-Group Symmetry, NEON Orbit Cache & Canonical Fallback (`src/checker.ll`)**:
   - `@checker_build_sym_factor` detects 2 disjoint-domain model-only factor groups `G = G0 × G1` (`|G| <= 256`). Using `@val_sym_mask`, variables with mask `0`/`1`/`2` hash `1`/`|G0|`/`|G1|` times respectively; `VAL_SET` variables with mask `3` partition elements by mask and cache per-element `mask == 3` orbit vectors in a 512-entry direct-mapped cache accumulated via `<2 x i64>` NEON SIMD.
   - For `|G| > 256`, `@checker_canon_relabel_fp` falls back to O(`|state|`) canonical first-appearance relabeling (1 fingerprint per state).
   - Orbit fingerprints are inserted via prefetch-pipelined `@fp_set_insert_batch` / `@fp_set_insert_batch_atomic`.

4. **Persistent Multi-Core Worker Pool & `-noTrace` Ping-Pong Arenas (`src/checker.ll`, `runtime/sys.ll`, `runtime/hash.ll`)**:
   - When `-workers N` (`N > 1`) or `-workers auto` (`@sys_ncpu()` clamped to `1..8`) is active, `@checker_run` lazily forks `W - 1` persistent workers on the first BFS level with `frontier >= 64`.
   - Workers synchronize via Darwin raw futexes (`@sys_ulock_wait` / `@sys_ulock_wake_all` on `MAP_SHARED` `level_gen`), dynamically cap active workers to `W_eff = clamp(front_len / 16, 2, W)`, claim work with guided self-scheduling (`batch = clamp(rem / (4*W), 1, 16)`), and deduplicate into a lock-free `MAP_SHARED` `%FpSet`.
   - With `-noTrace`, single-worker BFS alternates two dedicated ping-pong arenas (`ping_arena` / `pong_arena`) at each depth boundary, resetting the previous level's arena immediately while keeping `state_arena` (constants & pure op cache) intact.

5. **AOT Spec-to-LLVM-IR Compiler (`src/codegen.ll`)**:
   - `--aot <out.ll>` invokes `@codegen_emit_ll` to emit a standalone compilable LLVM IR module containing constant-folded spec metadata (`@aot_spec_info`) and direct native LLVM IR invariant checkers (`@aot_check_inv_0..K`), written via raw macOS syscalls.

---

## 9. Full Drop-In TLA+ Parity Extensions (v8)

- **PlusCal Transpiler (`src/pcal.ll`)**: Exports `@pcal_transpile(ptr %arena, ptr %src, i64 %len, ptr %out_path) -> i32`, translating P-syntax `(* --algorithm ... *)` / `(* --fair algorithm ... *)` into model-checkable TLA+ (`VARIABLES`, `Init`, `Next`, `Spec`, `pc`) between `\* BEGIN TRANSLATION` / `\* END TRANSLATION`.
- **Standalone SANY & Extended `.cfg` (`src/parser.ll`, `src/lexer.ll`)**: Nested sub-modules, parameterized `INSTANCE`, chained `A!B!Op`, `@sany_check_module(ptr %mod) -> i32`, and `%CfgExt` getters `@cfg_get_action_constraint`, `@cfg_get_view`, `@cfg_get_alias`, `@cfg_get_postcondition`.
- **Action Properties, `RECURSIVE` Ops, Community Stdlib & REPL (`src/eval.ll`)**: `@eval_action_prop`, `@eval_set_seed`, `@eval_repl`, `RECURSIVE` call-depth guard (max 256), `TLCGet("level"|"distinct"|"generated"|"diameter")` via `@checker_get_stat`, `SequencesExt`, `FiniteSetsExt`, `Functions`.
- **Tarjan SCC Liveness, Action Safety & TLC Modes (`src/checker.ll`, `src/main.ll`)**: Full `<>`, `[]<>`, `<>[]`, `~>`, `WF_v(A)`, `SF_v(A)` liveness with lasso counterexample traces (`EC=13`), action safety (`[][A]_v`, `EC=12`), `ACTION_CONSTRAINT`/`VIEW`/`ALIAS`/`POSTCONDITION`, `-simulate`, `-difftrace`, `-continue`, `-dump dot`, `-tool`, `-diskfp` (`@fp_set_init_file`), and subcommands `tlc2.TLC`, `sany`, `pcal`, `repl`.
- **Disk-Backed `%FpSet` (`runtime/sys_*.ll`, `runtime/hash.ll`)**: `@sys_ftruncate`, `@sys_mmap_file`, and `@fp_set_init_file` across all 4 syscall backends.

---

## 10. Portable GPU Mode over MLIR (`src/gpu_mlir.ll`, `gpu/irontla_gpu_runner.ll`)

To support any GPU vendor while keeping `build/irontla` strictly `no_std` (`0` undefined libc/CRT symbols across all 6 targets), GPU mode is split into two clean layers:

1. **Pure `no_std` MLIR `gpu` Dialect Emitter (`src/gpu_mlir.ll`)**:
   - Exported signature: `declare i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %out_path)` (returns `0` on success, `-1` if the spec uses dynamic/non-flat constructs so `--gpu` seamlessly falls back to the CPU engine).
   - Emits a metadata header (`// IRONTLA_GPU_META nvars=<N> dedup=<0|1> visited_words=<W> max_frontier=<F> has_inv=<0|1> check_deadlock=<0|1>`) followed by a `gpu.module @irontla_gpu` with 5 kernels (`@init_kernel`, `@bfs_step_ab`, `@prepare_next_ab`, `@bfs_step_ba`, `@prepare_next_ba`) and 5 `set = 0` `memref<?xi32>` storage buffers (`binding 0=front_a`, `1=front_b`, `2=visited`, `3=ctrl[0..15]`, `4=indirect[0..3]`).
   - Uses strictly `i32` storage-buffer atomics (`memref.atomic_rmw ori|addi|maxs`) and structured `scf.if`/`scf.for` so the identical `.mlir` module lowers cleanly via MLIR 23.1.4 to **SPIR-V** (`--convert-gpu-to-spirv` -> `spirv-val` PASS), **NVIDIA NVPTX** (`--convert-gpu-to-nvvm` -> `sm_80` PTX), and **AMD ROCDL** (`--convert-gpu-to-rocdl` -> `gfx90a` AMDGPU ISA).
   - Optimizations & Coverage: Booleans, finite-enum string/model sets, flat-record & fixed-domain function/array flattening (`TCommit`, `AsynchInterface`), violation state snapshots (`var_names=` + `ctrl[8] = logical_nvars`, `ctrl[16..16+nvars-1]`), parallel grid-stride `@init_kernel` (`init_wg=64` for loop `Init` finalized via `@prepare_next_ba`), bit-packed `1×i32` frontier states when `total_bits <= 32` (`3×` lower VRAM & bandwidth) with density-guarded 0-`muli` shift/mask bitset indexing, tight `max_frontier` (`clamp(prod, 256, 4194304)`), non-atomic `visited` pre-check before `atomic_rmw ori`, 4× thread coarsening (`indirect[0] = (n + 1023) / 1024`), 4-way striped generation counters (`ctrl[10..13]`), and nested/multi-bound `\E` lowering.
2. **Optional Standalone Vulkan/MLIR Host Runner (`gpu/irontla_gpu_runner.ll`, `make gpu` -> `build/irontla-gpu-runner`)**:
   - Written in 100% pure target-independent LLVM IR (`0` `target` lines; compiled directly via `opt -O3` -> `llc -O3 -filetype=obj` -> link `-lvulkan`) and invoked by `src/main.ll` on `--gpu` via raw `@sys_fork` + `@sys_execve` + `@sys_wait4`.
   - Compiles `.mlir` -> content-addressed `/tmp/irontla_gpu_cache/<fnv64>.spv` + persistent `VkPipelineCache` (`<fnv64>.vkcache`), executes fused single-submit init + lazy `cb_batch` adaptive batched `vkCmdDispatchIndirect` multi-level BFS on Vulkan 1.1+ / MoltenVK with zero host-GPU sync per level, prints TLC-formatted `/\ var = val` violating states on `EC=11`/`EC=12`, or exports `.spv` / `.ptx` / `.s` for `--gpu-backend spirv|nvptx|rocdl`.
