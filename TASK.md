# Task: eff3ct0/assay#36, "Skipped and focused tests are suppressions"

Request (verbatim): "implement eff3ct0/assay#36, "Skipped and focused tests are suppressions". Read the issue and its
comments in full: the issue is the spec (its table of markers and its acceptance criteria), and the last comment
records the triage. Open a pull request that says `Closes #36` and leave it ready for p3rkins. Do not merge it."

## Decisions

- Markers are matched on a code view of the line: string contents and comments blanked, so that a marker named in a
  string or a comment is not read as code. Block comments, triple-quoted strings and template literals are followed
  across lines; heredocs and other multi-line strings are not.
- Python: `mark.skip` (with or without `pytest.`), `mark.skipif`, `mark.xfail`, `pytest.skip(`, `pytest.xfail(`,
  `unittest.skip`, `unittest.skipIf`, `unittest.skipUnless`, `unittest.expectedFailure` (no reason field: a comment),
  `<obj>.skipTest(`. `pytest.importorskip` is not a marker: the module it names is its reason. `mark.skip` and
  `pytest.skip` also take the reason as their first positional argument (pytest accepts it; checked with pytest 9);
  `skipif` and `xfail` only as `reason=`; `unittest.skipIf`/`skipUnless` as the second argument. A reason is any
  argument with text that is not `None`, a variable included (a string prefix such as `f""` is no text). The arguments
  of a call over several lines are read from the lines that follow, but every other marker is still read on its own
  line, and the call is new only when its marker's line is.
- JavaScript/TypeScript: `it|test|describe|suite|context|specify` chains ending in `.skip`, `.skipIf`, `.todo`,
  `.fixme`; `xit`, `xdescribe`, `xtest`, `xcontext`; banned: such chains ending in `.only`, `fit(`, `fdescribe(`.
- Rust: `#[ignore]` and `#[cfg_attr(…, ignore)]` need `= "<why>"`; a comment does not count (a reason field).
- Scala: munit `"…".ignore` (also after other options, `"…".tag(Slow).ignore`, and on `new TestOptions(…)`), ScalaTest
  `ignore(` / `ignore should|must|can|in` / `"…" ignore {`, `@Ignore`; munit `.only` (same forms) banned.
  `.ignore` on anything but a string literal (ZIO's `.ignore`) is not a marker.
- bats: `skip` at a command's position, only in `.bats` files (and scripts whose shebang runs bats), with an argument
  that has text.

## Remaining steps

1. Done: `assay.sh` (`suppressions_awk`: `code_view`, `scan_tests`), tests in `test/suppressions.bats`.
2. Done: README, GLOSSARY.
3. Done: `devenv test`, PR #59 with `Closes #36`.
4. First critic: fail (F1 a multi-line skip at the base failed; F2 joined lines changed older markers; F3 ScalaTest
   `"…" ignore {`; F4 munit options after `.tag`; F5 markers in multi-line comments and strings). All fixed; left as
   is on purpose: the closing line's wording (unchanged output), `from unittest import skip`, `it .only(` with a
   space or split over lines, a Scala `def ignore(`, a bats heredoc line `skip`.
5. Recheck critic (the last round of that round): F1 to F5 fixed, no regression for the existing suppressions, but one
   new failure: the code view did not know JavaScript regex literals, so one holding `/*` or a backtick
   (`p.replace(/\/*$/, "")`) opened a block comment or a template literal that hid every later skip and `.only` in the
   file. Left open in cb40328 and reported on PR #59.
6. p3rkins (relayed): «si algun agente necesita preguntarme algo, que haga lo que recomiende», so the recommendation is
   taken in a new round: `code_view` blanks a regex literal as a string where a `/` starts an operand (`regex_start`,
   `regex_end`); test "a JavaScript regex literal is no comment and no template literal" (fails without the fix).
7. New round, critic: fail. F-A1 a backtick in a regex inside `${}` and F-A3 nested templates still opened a
   template; F-A2 a regex after `default` or an `if`'s condition was not seen; F-A4 `i++ / 2` and `</div>` were taken
   for a regex start (same-line false negatives); F-A5 a JSX `{/* … */}` lost its comment.
8. Fix: templates nest through `${…}` (a stack in the code view's state); a regex starts only after `( , = : [ ! & | ?
   { } ; =>`, a keyword (`default` included) or an `if`/`while`/`for` condition. Test "JavaScript templates nest, a
   regex literal is told from a division, and no marker after them is hidden" (fails at 8fb95a9). README says the
   check reads code with a lexer, not a parser.
9. Recheck (the last round of round 2): F-A1 to F-A5 fixed (a probe `it.only` appended to 7,591 public JS/TS files is
   hidden in none), but fail: left open for p3rkins, recorded in the commit after a3e6c5b and on PR #59:
   - a regex literal after `+` (or `- * % < > ~ ^`), dropped from `regex_start`, opens a template again when it holds
     a backtick (``"\\" + /`/.source;``) and hides every later marker in the file (a regression against 8fb95a9);
   - `default` as a property before a division (`mod.default / 2; it.only(…)`) hides a marker on the same line;
   - a `/` after `}` of a JSX attribute (`<Icon size={16}/>`) starts a regex: a JSX comment `{/*` after it loses its
     comment (false positive), and a marker on the same line is hidden (`render(<Foo a={b}/>); it.only("x/y", …)`).
     Recommended next round: `+` and `-` start a regex unless doubled (`++`, `--`), and `* % ~ ^` always; `default`
     only when no `.` precedes it; a `/` right before `>` is no regex start (a self-closing JSX tag).
     This file stays until a critic passes.
10. Round 3 (orchestrator, relaying p3rkins's «si algun agente necesita preguntarme algo, que haga lo que recomiende»:
    one more round with its own critic; weigh ast-grep before patching the lexer again; whatever its recheck still
    finds stays open as documented limits in README and the PR). Decision: JavaScript and TypeScript markers come from
    ast-grep's parser (`test_marker_rules` in `assay.sh`: a `member_expression` chain, a call of `fit`/`xit` and kin,
    Playwright's described skip), run from `/` so that the repo's `sgconfig.yml` does not apply; exit 127 without
    ast-grep. The lexer stays for `vue`/`svelte` and removed lines. Tests: "JavaScript and TypeScript markers come
    from ast-grep's parser…" and "without ast-grep…" (both fail at a3e6c5b).
11. Round 3 critic: fail. Fixed: F1 a non-UTF-8 file, F2 a non-UTF-8 name (ast-grep panicked), F3 a tab, newline or
    backslash in a name (those files keep the lexer); F5 `it .skip` at the base (the lexer allows blanks around
    dots); F7 `//` in JSX text (a reason comment must be one ast-grep finds); F8 Playwright's description keyed by
    the marker's line and column; F9 `fit.each` and kin; F11 a template as a description; a `fit` the file declares
    itself is no marker. Documented as limits in README: F4 removed lines read one at a time by the lexer, F6 a split
    chain new only when its first line is, F10 optional chaining and aliases.
12. Round 3 recheck (the last round): fail. F1-F3, F5, F7-F9, F11, the PR body and the differential fixed; F4, F6, F10
    documented accurately. New: a declaration of `fit`, `xit` or kin anywhere in a file, in any scope, excuses every
    call of that name in it, a real focus included (the `call` rule's `not inside program has declarator` ignores
    scope), and that look-up makes a file with thousands of such calls slow (30 s for 6,000). Left open as a
    documented limit in README and the PR, per the orchestrator's last-round instruction; open decision for p3rkins.
    This file stays: no critic has passed.
13. p3rkins: «quita la excepción del fit local, una ronda más con crítico». Done: the `call` rule has no
    declaration exception, so every call of `fit`, `xit` or kin is a marker, a local helper of that name included
    (README says such a helper takes another name). Test "ast-grep: a description is its own call's, .each and
    template reasons count, a declared fit is still a marker, JSX text no reason" (fails at 1c78c9e). Remaining: this
    round's critic, then one recheck; remove this file once a critic passes.
14. Round 4 critic: fail, one failure. F1: the `call` rule took `fit` or kin as the object of any member expression,
    so `fit.width` or `xit.call(null)` was a marker (contrary to README and the PR). Fixed: only `.each` and
    `.failing` (Jest's) count; the same test adds `d.test.js` (fails at e747364). Remaining: one recheck of F1 and the
    fix's diff; remove this file if it passes, else record what it finds.
