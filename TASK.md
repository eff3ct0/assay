# Task: eff3ct0/assay#36, "Skipped and focused tests are suppressions"

Request (verbatim): "implement eff3ct0/assay#36, "Skipped and focused tests are suppressions". Read the issue and its
comments in full: the issue is the spec (its table of markers and its acceptance criteria), and the last comment
records the triage. Open a pull request that says `Closes #36` and leave it ready for p3rkins. Do not merge it."

## Decisions

- Markers are matched on a code view of the line: string contents and comments blanked, so that a marker named in a
  string or a comment is not read as code. Multi-line strings and heredocs are not tracked.
- Python: `mark.skip` (with or without `pytest.`), `mark.skipif`, `mark.xfail`, `pytest.skip(`, `pytest.xfail(`,
  `unittest.skip`, `unittest.skipIf`, `unittest.skipUnless`, `unittest.expectedFailure` (no reason field: a comment),
  `<obj>.skipTest(`. `pytest.importorskip` is not a marker: the module it names is its reason. `mark.skip` and
  `pytest.skip` also take the reason as their first positional argument (pytest accepts it; checked with pytest 9);
  `skipif` and `xfail` only as `reason=`; `unittest.skipIf`/`skipUnless` as the second argument. A reason is any
  argument with text that is not `None`, a variable included. A call over several lines is read whole.
- JavaScript/TypeScript: `it|test|describe|suite|context|specify` chains ending in `.skip`, `.skipIf`, `.todo`,
  `.fixme`; `xit`, `xdescribe`, `xtest`, `xcontext`; banned: such chains ending in `.only`, `fit(`, `fdescribe(`.
- Rust: `#[ignore]` needs `= "<why>"`; a comment does not count (it has a reason field).
- Scala: munit `"…".ignore`, ScalaTest `ignore(` / `ignore should|must|can|in`, `@Ignore`; munit `"…".only` banned.
  `.ignore` on anything but a string literal (ZIO's `.ignore`) is not a marker.
- bats: `skip` at a command's position, only in `.bats` files (and scripts whose shebang runs bats), with an argument
  that has text.

## Remaining steps

1. Implement in `assay.sh` (`suppressions_awk`), tests in `test/suppressions.bats`.
2. README's table and the check's description, GLOSSARY's "Suppression".
3. `devenv test`, critic, PR with `Closes #36`.
