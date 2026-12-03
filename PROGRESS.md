# IronTLA Progress

Updated December 3, 2026.

## Completed in this update

1. The parser retains each `RECURSIVE` declaration name and declared arity. The SANY semantic pass compares that value with the corresponding operator definition. A declaration without the required arity suffix is recorded with an invalid arity and rejected, including when the operator itself has zero parameters.
2. Counterexample action attribution searches inside named operator calls before using the outer call as a fallback label. This is intended to expose the concrete action that produced a transition.
3. The README and architecture guide describe recursive arity checking and action attribution. This file records validation status and the outstanding liveness report.

## Large liveness report

The reporter clarified that the crash occurred after enumeration of 16,057,231 distinct states when liveness checking began. The original model and configuration have been requested and are not yet available for direct verification.

The liveness CSR and SCC work arrays now use a dedicated arena sized from the graph. Size calculations are checked for overflow, every CSR and work allocation is checked, and allocation failure prints state and edge counts and requested bytes before returning exit code 152. Output is flushed before liveness checking. A constrained test build verified clean failure at both CSR and work array allocation stages.

The earlier recursive declaration implementation was found to consume the declared name twice and to run its arity check only in the SANY subcommand. It now parses declared underscore signatures and checks arity during normal model loading, including loaded submodules. The supplied `RecArity` model exits 150 with the arity diagnostic; an existing valid factorial model passes. A focused trace regression identifies `FetchPiece` and its line. TLC style end line and column ranges are not yet recorded.

## Validation

The macOS arm64 build succeeded. The drop in suite passed 25 checks, the Wave 3 suite passed 22 checks, and the 10 Gap suite passed 20 checks. `tests/test_liveness_oom.sh` passed both allocation failure cases using an instrumented build. A 100,000 state synthetic liveness cycle completed successfully. These checks do not reproduce the reporter's full 16 million state model. Java TLC comparison was unavailable because no Java runtime was installed.

## GitHub issue 1: captured lambda scope

The reporter's Chandy Lamport specification and configuration are saved in `tests/fixtures/chandy_lamport_issue1.tla` and `tests/fixtures/chandy_lamport_issue1.cfg`. Before the lambda scope fix, running them with IronTLA reported `Function applied off-dom` at line 216 and exited with code 76.

The evaluator now captures the defining environment for lambda arguments and uses it for calls and forwarding to higher order builtins. The reduced regression checks recursive shadowing and forwarding through `FoldSet`. The reporter’s model completed with 453,177 distinct states and no error in IronTLA. The Wave 3 suite passed all 21 checks, and the 10 Gap suite passed all 20 checks. Java TLC comparison could not be run because a Java runtime was unavailable.
