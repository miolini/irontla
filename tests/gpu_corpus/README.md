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
distinct=5             # optional exact distinct-state check on both GPU and CPU
exit=0                 # optional expected model-checker exit code (default: 0)
```

If `Name.expect` is omitted, `tests/test_gpu_corpus.sh` defaults to `eligible=true` and verifies exact GPU vs CPU distinct-state and exit-code parity.
