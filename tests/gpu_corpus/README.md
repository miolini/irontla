# IronTLA GPU Regression Corpus (`tests/gpu_corpus/`)

Drop standalone `(Name.tla, Name.cfg)` pairs here to validate GPU eligibility, `--gpu-report=json` schema & exit codes (`0` = eligible, `1` = ineligible), bitset-product bounds, and exact GPU vs CPU distinct-state parity via:

```sh
make test-gpu-corpus
# or directly:
bash tests/test_gpu_corpus.sh
```

## Optional `Name.expect` Sidecar File

Each `Name.tla` may optionally include a `Name.expect` file with `key=value` lines:

```ini
eligible=true          # or false (asserts --gpu-report=json exit code 0 or 1 and JSON "eligible")
max_bitset_states=512  # optional upper bound on bitset_states to catch span-inference regressions
distinct=5             # optional exact distinct-state check on both GPU and CPU (when exit=0)
exit=0                 # optional expected model-checker exit code (e.g. 0, 12, 13)
violated_inv=InvBad    # optional expected violated invariant name (when exit=12; also asserted GPU == CPU)
zero_fail=true         # optional: assert 0-state GPU run fails loudly with nonzero exit code
```

If `Name.expect` is omitted, `tests/test_gpu_corpus.sh` defaults to `eligible=true` and runs a full **CPU-vs-GPU differential verdict check** (asserting identical exit codes, non-zero distinct states with `GPU distinct == CPU distinct` on pass, and identical violated invariant names on `exit=12`).
