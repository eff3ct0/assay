# Task: assay#16, `assay collect` (remove once the last critic passes)

## Request, verbatim

p3rkins: «vale pues despliega agentes en herdr para que terminen de trabajar todas las tareas que faltan.»

Orchestrator's brief: work https://github.com/eff3ct0/assay/issues/16 until it has a pull request ready, continuing
from the failures recorded in the last `wip:` commit (2ba2ba1), and following the maintainer's decision in the issue's
latest comment:

> Decision by the maintainer (2026-12-02), on retention: once a batch is imported into SQLite successfully, the
> imported bytes are truncated from the append-only hits log; the database is the durable copy. The concurrent-writer
> interleaving and the ignored pending batch from the last review remain to fix.

## Decisions

- Writers (`log_hit` in `assay.sh`) open the log for append, then take `flock` on that same descriptor before writing
  the line, so large lines never interleave. Without `flock` on the PATH they append unlocked (best-effort, as before).
- The collector imports complete lines without the lock and commits rows plus a cursor (device, inode, end, sha256 of
  the imported prefix). Then, holding the log's lock, it truncates the file in place, keeping any bytes past the
  imported end, and deletes the cursor. A crash between commit and truncation resumes at the cursor; a crash after
  truncation is detected by the prefix digest no longer matching, and import restarts at 0.
- Lines that are not JSON objects with `"v": 1` go to `hit_rejects` (raw text) with a warning, instead of blocking the
  whole import forever.
- Every line is stored, not only the configured repos' (truncation would otherwise lose them): `hits.repo` is
  `<owner>/<repo>` for a collected main checkout, NULL otherwise.
- Upgrade paths: `<log>.pending-<id>` batches left by 9de76ce are imported once (receipt in `batches`) and removed; a
  d2fd166 cursor with no digest is trusted as an append-only position.
- The service's PATH puts the user's profile before the module's devenv, so measuring uses the devenv the user runs.

## Remaining steps

1. Done in 6bd5978: the decisions above, with tests in `test/collect.bats`; the suites, `devenv test` and
   `nix flake check` pass.
2. First critic: four passes, findings A-E fixed in the next commit (stronger concurrency test, documented limit of
   unlocked writers, collect's Python needs in AGENTS.md, an unset `ASSAY_COLLECT_OWNERS` message, AGENTS.md's
   opening paragraph).
3. One recheck of those findings; remove this file; PR "Closes https://github.com/eff3ct0/assay/issues/16".
