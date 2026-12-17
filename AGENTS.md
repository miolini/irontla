# Repository Work Instructions

Apply these rules at the end of every task in this repository.

1. After every task, review and refresh all repository documentation so it reflects the current implementation. Update `README.md` and `PROGRESS.md` at minimum, along with every other document affected by the task.
2. Keep documentation factual. Record completed work, validation results, and unresolved reports in `PROGRESS.md`.
3. When a task is complete, commit and push all task changes to the current branch. Preserve existing user changes and do not force push.
4. Implementation code in IronTLA must be 100% LLVM IR (`.ll`) and MLIR (`.mlir`) — no C, C++, Rust, Python, Go, or any other general-purpose programming language. `Makefile` and shell scripts (`.sh`) are allowed for secondary roles only (building, testing, and benchmarking).
5. When working from a multi-item user checklist or bug report, account for every requested item in the final report (explicitly noting anything deferred or out of scope), and verify GPU changes with exact GPU vs. CPU distinct-state and invariant parity before committing.
6. Follow semantic versioning (`MAJOR.MINOR.PATCH`) tracked in `VERSION`, `src/main.ll` (`@.str_version`), and the version badge in `README.md`. After every big change (new backend, major feature, or significant architectural milestone), increment the minor version (`MAJOR.(MINOR+1).0`) and verify sync with `make check-version` before committing.
7. On every release, also move the `latest` git tag to the new release commit (`git tag -f latest v<VERSION>` and `git push -f <remote> refs/tags/latest`), and publish the versioned GitHub Release `v<VERSION>` with `--latest`. Do not create a separate GitHub Release named `latest`, so `https://github.com/miolini/irontla/releases/latest` always redirects cleanly to `v<VERSION>`.
