# IronTLA Progress

Updated December 3, 2026.

## Completed in this update

1. The parser retains each `RECURSIVE` declaration name and declared arity. The SANY semantic pass compares that value with the corresponding operator definition. A declaration without the required arity suffix is recorded with an invalid arity and rejected, including when the operator itself has zero parameters.
2. Counterexample action attribution searches inside named operator calls before using the outer call as a fallback label. This is intended to expose the concrete action that produced a transition.
3. The README and architecture guide describe recursive arity checking and action attribution. This file records validation status and the outstanding liveness report.

## Large liveness report

A user reported a signal 11 termination on a wide model with about 1.5 million reached states and liveness properties. The model and a deterministic reproducer are not available yet, so the crash is not confirmed fixed.

The current change set has a separate 4 GiB demand paged arena for liveness graph and SCC storage. The main state arena is increased from 4 GiB to 16 GiB. These capacity changes compile, but have not been validated against the reported model.

## Validation

1. `make -j2` completed successfully for the macOS arm64 target.
2. `git diff --check` completed without errors.
3. Model test suites were not run for this update.

## Follow up

Obtain the model, configuration, exact command, and environment details for the large liveness crash. Reproduce it before treating the memory changes as a confirmed resolution.

## GitHub issue 1: captured lambda scope

The reporter's Chandy Lamport specification and configuration are saved in `tests/fixtures/chandy_lamport_issue1.tla` and `tests/fixtures/chandy_lamport_issue1.cfg`. Running them with IronTLA reports `Function applied off-dom` at line 216 and exits with code 76.

The evaluator now captures the defining environment for lambda arguments and uses it for calls and forwarding to higher order builtins. The reduced regression checks recursive shadowing and forwarding through `FoldSet`. The reporter’s model completed with 453,177 distinct states and no error in IronTLA. The Wave 3 suite passed all 21 checks, and the 10 Gap suite passed all 20 checks. Java TLC comparison could not be run because a Java runtime was unavailable.
