# TLA+ Language & TLC Semantics Reference

Concise engineering reference for IronTLA, extracted from official TLA+ Java sources (`tla2sany/parser/Operators.java`, `tla2sany/StandardModules/*.tla`, `tlc2/tool/impl/ModelConfig.java`, `tlc2/tool/ModelChecker.java`).

---

## 1. Module Structure

A TLA+ file may contain arbitrary prose before the header and after the footer. The parser ignores everything before the opening `---- MODULE Name ----` line (at least 4 `-` characters) and everything after the closing `====` line (at least 4 `=` characters).

```tla
---------------- MODULE MySpec ----------------
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS N, Procs
VARIABLES x, y

ASSUME N \in Nat /\ N > 0

LOCAL Helper(a) == a + 1
INSTANCE OtherMod WITH param <- N
M == INSTANCE OtherMod WITH param <- N

Init == ...
Next == ...
Spec == Init /\ [][Next]_<<x, y>> /\ WF_<<x, y>>(Next)
===============================================
```

Top-level units:
- `EXTENDS M1, M2, ...` (imports all non-`LOCAL` definitions from `M1, M2, ...` into current namespace)
- `CONSTANT` / `CONSTANTS` `c1, c2, Op(_, _)`
- `VARIABLE` / `VARIABLES` `v1, v2`
- `ASSUME expr` / `ASSUMPTION expr` / `AXIOM expr`
- `LOCAL` modifier on operator definitions, function definitions, or `INSTANCE`
- Operator definition: `Op == body`, `Op(p1, p2) == body`, `Op(F(_), x) == body`, `a \oplus b == body`
- Recursive operator: `RECURSIVE Fact(_)` followed by `Fact(n) == IF n = 0 THEN 1 ELSE n * Fact(n - 1)`
- Function definition shorthand: `f[x \in S] == expr` (equivalent to `f == [x \in S |-> expr]`, may be recursive in `f`)
- `INSTANCE Mod [WITH p1 <- e1, ...]` and named `M == INSTANCE Mod [WITH ...]` (referenced via `M!Op`)
- `THEOREM ...` / `LEMMA ...` / `COROLLARY ...` / `PROPOSITION ...` (ignored by TLC during model checking)
- Horizontal separator lines `----` (4+ dashes) are allowed between top-level declarations as visual dividers.

---

## 2. Lexical Rules

- **Line comments:** `\*` to end of line.
- **Block comments:** `(* ... *)` — **nested** block comments are valid in TLA+!
- **Identifiers:** `[A-Za-z0-9_]+` containing at least one letter, not starting with `WF_` or `SF_` (reserved for fairness). Keywords are case-sensitive uppercase (`MODULE`, `EXTENDS`, `CONSTANT`, `CONSTANTS`, `VARIABLE`, `VARIABLES`, `ASSUME`, `LOCAL`, `INSTANCE`, `WITH`, `LET`, `IN`, `IF`, `THEN`, `ELSE`, `CASE`, `OTHER`, `CHOOSE`, `SUBSET`, `UNION`, `DOMAIN`, `EXCEPT`, `ENABLED`, `UNCHANGED`, `RECURSIVE`, `THEOREM`, `TRUE`, `FALSE`, `BOOLEAN`, `STRING`).
- **Number literals:**
  - Decimal: `[0-9]+` (TLC uses 32-bit signed `int` in `IntValue`, throwing `TLC_MODULE_OVERFLOW` on overflow; IronTLA may use `i64` or `i32` with overflow check).
  - Binary: `\b[01]+` / `\B[01]+`
  - Octal: `\o[0-7]+` / `\O[0-7]+`
  - Hex: `\h[0-9a-fA-F]+` / `\H[0-9a-fA-F]+`
- **String literals:** `"..."` with escape sequences `\"`, `\\`, `\t`, `\n`, `\f`, `\r`.

---

## 3. Indentation-Sensitive Junction Lists (`/\` and `\/`)

A **critical** TLA+ grammar rule: vertical bulleted lists of `/\` (conjunction) and `\/` (disjunction) use **column alignment** instead of parentheses:

```tla
Next ==
    \/ /\ x < 5
       /\ x' = x + 1
    \/ /\ x >= 5
       /\ x' = 0
```

- When `/\` or `\/` starts a junction list at column `C`, every subsequent `/\` (or `\/`, matching the list's operator) at the **exact same column `C`** starts the next item of that list.
- All tokens belonging to an item must appear strictly to the **right** of column `C` (column `> C`).
- Any token at column `<= C` (other than the matching `/\` or `\/` at column `C`) terminates the junction list.
- Note: a tab character advances to the next multiple-of-8 column in SANY (or spaces are counted 1-per-char).

---

## 4. Operator Precedence & Synonyms (`Operators.java`)

TLA+ uses **precedence intervals `[low, high]`** (higher number = tighter binding). Two operators with overlapping precedence intervals (e.g., `/\` and `\/` both `[30, 30]`) cannot be mixed without parentheses unless they are the same associative operator.

| Precedence | Fix | Assoc | Canonical Operator | Synonyms |
| :---: | :---: | :---: | :--- | :--- |
| `170` | infix | left | `.` (record field) | |
| `160` | postfix | left | `[...]` (function application) | |
| `150` | postfix | none | `'` (prime), `^+`, `^*`, `^#` | |
| `140` | infix | none | `^`, `^^` | |
| `130` | infix | left | `*`, `**`, `\o`, `\odot`, `\otimes`, `\star`, `\bullet`, `&`, `&&` | `\o` = `\circ`; `\odot` = `(.)`; `\otimes` = `(\X)` |
| `130` | infix | none | `/`, `//`, `\div`, `\oslash` | `\oslash` = `(/)` |
| `120` | prefix | none | `-.` (unary minus) | `-` in prefix position |
| `110` | infix | left | `-`, `--`, `\ominus` | `\ominus` = `(-)` |
| `100..130` | nfix | left | `\times` (Cartesian product) | `\X` |
| `100..110` | infix | none/left | `%` (none), `%%`, `\|`, `\|\|` | |
| `100` | infix | left | `+`, `++`, `\oplus` | `\oplus` = `(+)` |
| `90` | prefix | none | `DOMAIN` | |
| `90` | infix | none | `..`, `...` | |
| `80` | prefix | none | `SUBSET`, `UNION` | |
| `80` | infix | left/none | `\union`, `\intersect`, `\` (set diff, none) | `\union` = `\cup`; `\intersect` = `\cap` |
| `70` | infix | none | `:>` (singleton map), `<:` | |
| `60` | infix | left | `@@` (function merge) | |
| `50` | infix | none | `=`, `/=`, `<`, `\leq`, `>`, `\geq`, `\in`, `\notin`, `\subseteq`, `\subset`, `\supseteq`, `\supset`, `\sqsubseteq`, ... | `/=` = `#`; `\leq` = `<=` = `=<`; `\geq` = `>=` |
| `40..150` | prefix | none | `[]`, `<>`, `ENABLED`, `UNCHANGED` | |
| `40` | prefix | left | `\lnot` | `~`, `\neg` |
| `30` | infix | left | `\land`, `\lor` | `\land` = `/\`; `\lor` = `\/` |
| `20` | infix | none | `\equiv`, `~>`, `-+->` | `\equiv` = `<=>` |
| `10` | infix | none | `=>` | |

Lowest-precedence constructs (bind looser than infix operators):
- `\A x \in S : P`, `\E x \in S : P`, `CHOOSE x \in S : P`
- `IF cond THEN e1 ELSE e2`
- `CASE p1 -> e1 [] p2 -> e2 [] OTHER -> eN`
- `LET defs IN expr`

---

## 5. Core Expressions & Value Model

TLC's runtime value universe consists of 7 value kinds (all immutable):
1. **Boolean:** `TRUE`, `FALSE` (`BOOLEAN == {TRUE, FALSE}`)
2. **Integer:** signed integer (`IntValue`)
3. **String:** UTF-8/ASCII string (`StringValue`)
4. **Model Value:** distinct atomic constant symbol (e.g., `r1`, `m1`, `NoNode`) — equal only to itself; incomparable to ints/strings unless using model value ordering
5. **Set:** finite unordered collection of distinct comparable values (`{e1, e2}`, `{x \in S : P}`, `{e : x \in S}`, `SUBSET S`, `UNION S`, `a..b`, `S \X T`)
6. **Function:** finite map from `DOMAIN f` (a set) to values:
   - `[x \in S |-> e]`, `[x, y \in S |-> e]` (domain is `S \X S`), `[<<x, y>> \in S |-> e]`
   - Function set: `[S -> T]` (all functions from `S` to `T`, size `|T|^|S|`)
   - Application: `f[x]` (or `f[x, y]` = `f[<<x, y>>]`)
   - Update: `[f EXCEPT ![k] = v]` (inside `v`, `@` refers to `f[k]`; nested `![k1][k2] = v` and multiple updates `![k1] = v1, ![k2] = v2` are supported; updates apply sequentially left-to-right!)
7. **Records & Tuples/Sequences** (mathematically special cases of Functions):
   - **Record:** function whose domain is a finite set of strings: `[a |-> 1, b |-> 2]`, field access `r.a` (= `r["a"]`), record set `[a : S1, b : S2]`, update `[r EXCEPT !.a = 3]`.
   - **Tuple / Sequence:** function whose domain is `1..n` (1-indexed!): `<<e1, e2, e3>>`, empty sequence `<< >>`, indexing `s[1]`, `Len(s) = n`.
   - **Important:** `<< >>` (empty tuple), `[x \in {} |-> ...]` (empty function), and `EmptyBag` are all equal in TLA+!

---

## 6. `.cfg` Model Configuration Syntax (`ModelConfig.java`)

Comments (`\*` and `(* ... *)`) are allowed anywhere. Keywords are uppercase:

| Directive | Arity | Syntax & Semantics |
| :--- | :--- | :--- |
| `SPECIFICATION` | 1 | `SPECIFICATION Spec` — mutually exclusive with `INIT`/`NEXT`. TLC extracts `Init`, `Next`, and fairness/temporal conjuncts from `Spec`. |
| `INIT` | 1 | `INIT InitOp` — initial state predicate. |
| `NEXT` | 1 | `NEXT NextOp` — next-state relation. |
| `CONSTANT` / `CONSTANTS` | list | One or more assignments/overrides:<br>• `C = val` (assign literal value: int, string, `TRUE`/`FALSE`, model value `id`, or set `{v1, v2}`)<br>• `C <- Op` (override constant/operator `C` with operator `Op` defined in spec)<br>• `C =[Mod] val` / `C <-[Mod] Op` (module-specific override)<br>• `Op(a, b) = val` (function-style constant assignment) |
| `INVARIANT` / `INVARIANTS` | list | State predicates `Inv1 Inv2 ...` checked on every reachable state (exit `12` on violation). |
| `PROPERTY` / `PROPERTIES` | list | Temporal/action properties `Prop1 Prop2 ...` (exit `13` on violation). |
| `CONSTRAINT` / `CONSTRAINTS` | list | State predicates restricting which states are explored (states failing a constraint are pruned). |
| `ACTION_CONSTRAINT` / `ACTION_CONSTRAINTS` | list | Action predicates restricting which transitions are explored. |
| `VIEW` | 1 | `VIEW ViewOp` — fingerprint `ViewOp` instead of full state for distinct-state deduplication. |
| `SYMMETRY` | 1 | `SYMMETRY SymSet` — set of permutations of model values; states equivalent under `SymSet` share a canonical fingerprint. |
| `CHECK_DEADLOCK` | 1 | `CHECK_DEADLOCK TRUE` or `CHECK_DEADLOCK FALSE`. |
| `ALIAS` | 1 | `ALIAS AliasOp` — transform states when printing counterexample traces. |
| `POSTCONDITION` / `POSTCONDITIONS` | list | Operators evaluated after model checking finishes. |

---

## 7. Standard Modules

### `Naturals`
- `Nat` (infinite set `{0, 1, 2, ...}`; supports membership `x \in Nat`, not enumeration)
- `a + b`, `a - b`, `a * b`, `a ^ b`, `a < b`, `a > b`, `a \leq b` (`<=`), `a \geq b` (`>=`)
- `a .. b` — integer range `{i \in Int : a <= i /\ i <= b}` (empty set `{}` if `a > b`)
- `a \div b`, `a % b` — **Euclidean / floor division** for `b > 0`: `a = b * (a \div b) + (a % b)` with `0 <= (a % b) < b`. (**Warning:** differs from C/LLVM `sdiv`/`srem` for negative `a`! E.g., `-1 % 3 = 2` and `-1 \div 3 = -1`.)

### `Integers` (`EXTENDS Naturals`)
- `Int` (infinite set of all integers; supports `x \in Int`)
- `-a` (unary negation `-. a`)

### `Sequences`
- `Seq(S)` (infinite set of finite sequences over `S`; supports `s \in Seq(S)`)
- `Len(s)` — length `n` (domain `1..n`)
- `s \o t` (`\circ`) — sequence concatenation
- `Append(s, e)` — `s \o <<e>>`
- `Head(s)` — `s[1]` (error on empty sequence `<< >>`)
- `Tail(s)` — `<<s[2], ..., s[Len(s)]>>` (error on empty sequence `<< >>`)
- `SubSeq(s, m, n)` — `<<s[m], ..., s[n]>>` (empty `<< >>` if `m > n`)
- `SelectSeq(s, Test(_))` — subsequence of elements where `Test(e)` is `TRUE`

### `FiniteSets`
- `IsFiniteSet(S)` — `TRUE` for any enumerable finite set
- `Cardinality(S)` — number of elements in finite set `S`

### `TLC`
- `d :> e` — single-element function `[x \in {d} |-> e]`
- `f @@ g` — function merge with domain `DOMAIN f \cup DOMAIN g`; `f[x]` takes precedence if `x \in DOMAIN f`, else `g[x]`
- `Print(out, val)` — prints `out`, returns `val`
- `PrintT(out)` — prints `out`, returns `TRUE`
- `Assert(val, out)` — if `val = TRUE` returns `TRUE`, else halts with exit code `14` (`EC.TLC_VALUE_ASSERT_FAILED`)
- `ToString(v)` — TLA+ string representation of value `v`
- `Permutations(S)` — set of all bijections `[S -> S]`
- `SortSeq(s, Op(_, _))` — sorts sequence `s` using comparator `Op`
- `TLCGet(k)` / `TLCSet(k, v)` — per-worker register array + built-in string keys (`"level"`, `"diameter"`, `"distinct"`, `"queue"`, `"duration"`)
- `RandomElement(S)`, `TLCEval(v)`, `Any`, `JavaTime`

### `Bags`
- Represented as functions `B` mapping elements to positive integer counts (`B[e] >= 1`).
- `EmptyBag`, `IsABag(B)`, `BagToSet(B)`, `SetToBag(S)`, `BagIn(e, B)`, `CopiesIn(e, B)`, `B1 (+) B2`, `B1 (-) B2`, `BagUnion(S)`, `B1 \sqsubseteq B2`, `SubBag(B)`, `BagOfAll(F(_), B)`, `BagCardinality(B)`.

---

## 8. TLC Model-Checking Semantics

### 8.1 State Representation & Fingerprinting
- A **state** is a total assignment of values to all declared `VARIABLES`.
- TLC computes a 64-bit fingerprint (`FP64`, Rabin polynomial over canonical serialized value bytes) for each state (or `VIEW(state)` if `VIEW` is configured; or minimum fingerprint across `SYMMETRY` permutations if `SYMMETRY` is configured).
- Visited states are deduplicated via an open-addressed hash table of 64-bit fingerprints.

### 8.2 Initial State Generation (`Init`)
- Evaluates `Init` in **state-generation mode**:
  - `v = expr` binds variable `v` to `eval(expr)` (if `v` is unbound), or checks equality `state[v] = eval(expr)` (if already bound).
  - `v \in S` branches over all `e \in eval(S)`, binding `v` to each `e`.
  - `A /\ B` threads partial states from `A` into `B` (left-to-right).
  - `A \/ B` unions the partial states produced by `A` and `B`.
  - `\E x \in S : P` branches over `x \in eval(S)` and collects all resulting states.
- Every complete initial state must assign **all** `VARIABLES` (else `EC.TLC_STATE_NOT_COMPLETELY_SPECIFIED_INITIAL`).
- Each distinct initial state is checked against all `INVARIANTS` (and `CONSTRAINTS`). If an invariant fails, TLC exits with code `12`.

### 8.3 Next-State Generation (`Next`) & BFS Loop
- Maintain a FIFO queue of unexplored states (for BFS) and a parent-pointer table (for shortest counterexample trace reconstruction).
- Pop state `s` from queue:
  1. Evaluate `Next` with unprimed variables bound to `s` and primed variables `v'` initially unbound:
     - `v' = expr` binds `v'` (or checks equality if already bound).
     - `v' \in S` branches over `S`.
     - `UNCHANGED v` is equivalent to `v' = v`; `UNCHANGED <<v1, v2>>` binds `v1' = v1 /\ v2' = v2`.
     - `A /\ B`, `A \/ B`, `\E x \in S : A`, `IF c THEN A ELSE B`, `CASE ...` propagate partial next-states.
  2. Every complete successor state `s'` must assign all `v'` (else exit `75`, `TLC_STATE_NOT_COMPLETELY_SPECIFIED_NEXT`).
  3. **Deadlock check:** If `Next` produces **0** successor states (note: a self-loop `s' = s` produced by `Next` is a valid successor and is **not** a deadlock!) and deadlock checking is enabled (`-deadlock` not set and `CHECK_DEADLOCK` not `FALSE`), halt with exit code `11` and reconstruct trace from `s`.
  4. For each successor `s'` passing `CONSTRAINTS` and `ACTION_CONSTRAINTS`:
     - Increment `states_generated`.
     - Compute fingerprint `fp(s')`. If `fp(s')` is not in the visited set:
       - Insert `fp(s')`, record parent `s -> s'`, increment `distinct_states`.
       - Evaluate all `INVARIANTS` on `s'`. If any returns `FALSE`, halt with exit code `12` and print trace `State 1 ... State K`.
       - Enqueue `s'` for BFS expansion.
- When the queue is empty and no violation occurred (and any `PROPERTY` liveness checks pass), report success and exit `0`.
