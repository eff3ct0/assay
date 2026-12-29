# assay

A repo's named checks, declared once in its devenv and run the same way from pre-commit, `devenv test` and an agent's
`devenv shell`.

## In a repo

An existing repo adopts assay in a change of its own, before other work: [docs/adoption.md](docs/adoption.md).

`devenv.yaml`:

```yaml
inputs:
  nixpkgs:
    url: github:cachix/devenv-nixpkgs/rolling
  # devenv 2.4.0 needs it here; from 2.4.1 assay's own devenv/devenv.yaml brings it.
  git-hooks:
    url: github:cachix/git-hooks.nix
    inputs:
      nixpkgs:
        follows: nixpkgs
  assay:
    url: github:eff3ct0/assay
    flake: false
imports:
  - assay/devenv
```

`devenv.nix`:

```nix
{
  assay.checks.fmt = {
    exec = "cargo fmt --check";
    fast = true;
    requires = "Cargo.toml";
  };
  assay.checks.test = {
    exec = "cargo test";
    requires = "Cargo.toml";
  };
}
```

The module builds the CLI with the repo's own nixpkgs and puts it on the PATH, adds the
[built-in checks](#built-in-checks) with their tools, adds a pre-commit hook, `devenv shell -- assay check --fast`
(git runs hooks outside the devenv), and appends `assay check` to `enterTest`. So `git commit` runs the fast checks
over what is staged, and `devenv test` runs every pre-commit hook over all files, then every check. `devenv.lock` pins
assay; `devenv update assay` moves it.

### Python templates without a manifest

A template that already sets `languages.python.uv.sync.enable = true` can also set
`assay.python.uv.syncIfManifest = true`. On each run, devenv skips its `devenv:python:uv` task if
`languages.python.directory` (the project root by default) has no `pyproject.toml`. Once the file exists, the
normal task runs with the repo's sync settings and reports errors as usual. This uses the task's `status` option
in devenv 2.4.0; it requires a devenv version that provides that task and option. The switch defaults to `false`
and does not enable Python, uv, synchronization or a venv.

### `assay.checks.<name>`

- `exec`: a shell command (bash) run from the repo root inside the devenv. A non-zero exit fails the check.
- `fast` (default `false`): the check only reads source files: no type checking, no build, no test run, no network.
  The whole fast set's budget is 5 s with a warm cache.
- `enable` (default `true`): whether `assay check` runs it.
- `requires` (default `null`): a glob relative to the repo root, in git's glob pathspec syntax (`**/` crosses
  directories). When no file git sees in the working tree matches it, the check is skipped and counts as passing: a
  new repo has no project yet.
- `coverage` (default `null`): the coverage report the check writes, LCOV or Cobertura (see below): a path, absolute
  or relative to the repo root, in which `$ASSAY_DIR` (or `${ASSAY_DIR}`) stands for `<git-dir>/assay`.
- `reason` (default `null`): why the repo loosens one of assay's default checks.

Names match `[A-Za-z0-9][A-Za-z0-9._-]*`.

assay's own default checks are set with `lib.mkDefault`, so a plain definition in the repo overrides one. Turning a
default off, redefining its `exec` or changing its `coverage` is a **loosening**: evaluation fails until the check has
a `reason`, and `assay check` lists every loosening with its reason in its header on every run.

`assay.seed` (a positive 32-bit integer, `42` unless set) is exported as `ASSAY_SEED`, so that property-based tests run
with a fixed seed ([properties](#properties-and-the-tla-and-lean-checks)).

`assay.rulePacks` (default `[]`) names the [rule packs](#rule-packs) the repo turns on.

### Coverage of new code

A check that declares `coverage` is measured on the change. `assay check` removes the report before the check runs;
when the check passes, it runs diff-cover on the report against the base (the base's tree against the working tree,
untracked files included), and the check fails unless `assay.coverage.newCode` percent (`80` unless set) of the new
lines the report can cover are covered. No exemption for small changes. A missing report, or a diff-cover that cannot
run, fails the check too. diff-cover comes from the module, which adds it to the devenv when an enabled check
declares `coverage`.

- Only the lines the report lists count: a file the report does not list counts neither as covered nor as
  uncovered. So each test check's report lists exactly its own language's sources, the ones no test loads included,
  and one language's report never counts another's new lines as uncovered.
- Lowering `assay.coverage.newCode` is a loosening: evaluation fails until `assay.coverage.reason` says why. Raising it
  is free.
- Whole-tree coverage is a metric, never a check.

## `assay measure`

Run `devenv shell -- assay measure` from the repo root or a directory extracted with `git archive`. No base
revision is needed. The command runs the enabled whole-tree checks, including slow checks, and emits one JSON
document on stdout conforming to [`schema/measure.json`](schema/measure.json). Check failures appear in `failed`;
they do not change the exit code. Unavailable metrics, including a failed test's coverage, are `null`. A measured
zero remains zero. Exit `2` means the command could not run, for example in a repo that has not adopted assay.
The command does not append to the hits log. The Nix package (`nix build .#assay`) installs the same schema under
`share/assay/schema/measure.json` in its output.

Snapshot checks exclude `commit-trailers`, `findings`, `suppressions`, `mutation`, diff-cover and advisory checks.
Name advisory checks `advisory`, `advisories`, `*-advisory`, `*-advisories`, or `osv-scanner` (optionally with a
suffix such as `osv-scanner-python`), so that they are kept out of measurements.

## `assay check`

```
assay check [--fast] [--base <rev>] [<check>...]    run the repo's checks
assay check --list                                  list them, fast and off ones marked
```

- `--list` prints every check in name order, one per line, its name followed by `(fast)`, `(off)` or `(fast, off)`
  where that applies.
- Every selected check runs, one after another in name order, without stopping at the first failure. `--fast` selects
  the fast checks; names select those checks. A check runs over the whole working tree, never over the staged or
  changed files only.
- `--list` prints every check in name order, with `(fast)`, `(off)` or `(fast, off)` after its name: an off check is
  one the repo can turn on.
- Output, on stdout: a header with the mode and the base, the loosenings, the skipped checks and the theorem statements
  the change edits ([the `lean` check](#lean-proofs-and-the-lean-check)); one line per check
  (`ok`, `FAIL` or `skip`, its name, its seconds, and for a check with `coverage` how many new lines its report
  covers); for each failure its command, the first 100 lines of its output (of diff-cover's report, when it failed
  on coverage) and its full log, `<git-dir>/assay/<check>.log`; a last line with the count and the command that
  reruns the failures.
- Exit codes: `0` every selected check passed, `1` at least one failed, `2` assay could not run (usage, no
  configuration, no base, not in a git repo, a repo that has not adopted assay), with an `assay:` message on stderr.
- The base of the change, exported to each check as `ASSAY_BASE`: `--base`, else `ASSAY_BASE`, else GitHub's event
  when `GITHUB_EVENT_PATH` is set (`pull_request.base.sha`, or a push's `before` unless all zeros), else
  `git merge-base --fork-point <default> HEAD`, else `git merge-base <default> HEAD`. The default branch is
  `origin/HEAD`'s target, else `origin/main`, `origin/master`, `main` or `master`. assay never fetches: a base missing
  from the clone is exit 2.
- Each check also gets `ASSAY_DIR`, assay's directory in the git directory (`<git-dir>/assay`), where a check writes
  what must stay out of the tree, such as its coverage report.

### From outside the devenv

`assay` knows it runs inside the repo's devenv when `ASSAY_CONFIG` is set. Outside it, as in a shell that does not
activate direnv, `assay check <args>` re-executes itself as `devenv shell -- assay check <args>`, entering the devenv
from the repo root and running from the caller's directory, so the version the repo pins always decides and a path
among the arguments means what the caller meant; `nix run github:eff3ct0/assay -- check` behaves the same. So do
`assay preset`, `assay builtin`, `assay new-code` and `assay rule new`; outside a git repo, each of them exits 2. A repo
without `devenv.nix`, or whose devenv does not import assay's module, is exit 2: the message names
[docs/adoption.md](docs/adoption.md) and says that an adoption is a change of its own, made before other work.

The machine-level subcommands, [`guard` and `git-hook`](#on-a-machine-the-guard-and-the-global-git-hooks) and
`collect`, never delegate.

## `assay preset`

```
assay preset [<language>...]    write the languages' presets into the repo, or merge newer versions in
```

A language's **preset** is the configuration files, development dependencies and package manager settings its default
checks need in a repo (bash's has no dependency; Python's sets uv's
[release-age cooldown](#python-and-uvs-release-age-cooldown)). assay holds every version of each, under [`preset/`](preset/README.md); `assay preset`
writes the version the repo pins (the highest) into the repo, which owns the files from then on, and merges later
versions in. assay injects no configuration at run time.

- With no language named, it takes every language the repo's devenv enables whose preset applies: bash's once the
  repo tracks a shell script, as `shfmt -f` finds them; Python's once `pyproject.toml` is at the root (tracked, or
  untracked and not ignored); Scala's once `build.sbt` is, the same way; Rust's once `Cargo.toml` is, the same way;
  TypeScript's, which is JavaScript's
  (`languages.javascript.enable`; `languages.typescript` alone takes none), once `package.json` is in
  `languages.javascript.directory`, the same way. Nix has no preset. A language named is taken as given; one assay has
  no preset for is exit 2.
- TypeScript's preset writes into `languages.javascript.directory` and runs pnpm there; every other preset, at the
  root. Its output names each file from the root (`wrote frontend/tsconfig.json`); the record stays at the root.
- Settings come first: the keys a version sets in the project's manifest (Python: `exclude-newer = "7 days"` under
  `pyproject.toml`'s `[tool.uv]`). A key the manifest lacks, or holds at the recorded version's value, is set on a line
  of its own, then the package manager locks the project with it (`uv lock`), so that the dependencies resolve under it;
  its failing puts the manifest back and exits 2 with its output. A key the repo holds at another value is kept and
  shown, as is one assay cannot place (a table written with dotted keys) and, when the repo has a `uv.toml`, which uv
  reads in place of `[tool.uv]`, one that file lacks: exit 1, once.
- A language's files come next, then its development dependencies, with the project's own package manager, so that
  they land in its manifest and lockfile (Python: `uv add --dev`, into `[dependency-groups] dev`; TypeScript:
  `pnpm add -D`, into `devDependencies`), and so that the package manager adds them under the preset's own
  configuration of it (`pnpm-workspace.yaml`'s [release-age cooldown](#typescript-and-pnpms-release-age-cooldown)). A
  dependency the project lacks is added; one whose spec the preset changed since the recorded version is upgraded
  (added again with the new spec); one the preset dropped since then is removed, when the project still has it. A
  dependency only one check needs (Python's `import-linter`, TypeScript's `dependency-cruiser`) is added while that
  check is on, and never removed. For Python, a check's required dev dependency must have an unconditional entry.
  When a preset tightens a direct requirement, Assay gives uv the intersection with the project's existing
  constraints and keeps its extras. Ambiguous upgrades (such as marker variants) need manual resolution. For pnpm, a
  package in any of `package.json`'s dependency lists counts as present; a preset spec that names a major version
  (`typescript@7`) upgrades a `devDependencies` range outside that major and leaves one within it (`^7.0.2`, `~7.1`,
  `7.x`) alone. Outside that major, it is refused (exit 2) for a package the project lists only outside
  `devDependencies`: in `dependencies` or `optionalDependencies`, which `pnpm add -D` would move it out of, or in
  `peerDependencies`, the range the project asks of its users, which pnpm would keep beside a new `devDependencies`
  range and assay leaves to the project. One in `devDependencies` and `peerDependencies` is taken by its `devDependencies` range; one also in
  `dependencies` or `optionalDependencies` is refused all the same. `pnpm remove` deletes a package from every list
  that holds it, so a package any list but `devDependencies` holds is never removed.
  Planning errors leave the manifest and record unchanged; a package manager failure exits 2 with its output, and
  removes the files this run wrote for that language where the repo had none (a file it merged into stays merged).
- A file the repo lacks is written from the pinned preset.
- A file the repo has at an older recorded version is merged three ways with `git merge-file`: the base is the
  recorded version's file, theirs the pinned one's, ours the repo's. A conflict is left as markers, with the base
  between `|||||||` and `=======`, for a person, or an agent asked to, to resolve; every later run reports the markers
  (exit 1) until they are gone.
- A file the repo has with no version recorded (an adoption) is kept, and shown against the preset: the lines with `+`
  are the preset's. The agent extends it by hand.
- When the repo configures the tool in another file the tool reads first (`shellcheckrc` for shellcheck, `.ruff.toml`
  for ruff, `.oxlintrc.jsonc` or `oxlint.config.ts` for oxlint, `.oxfmtrc.jsonc` or `oxfmt.config.ts` for oxfmt, any
  `vitest.config.*` for Vitest, and `vite.config.*`, which Vitest reads without one; `.deny.toml` or `.cargo/deny.toml`
  for cargo-deny, and `.cargo/config`, which cargo reads in place of `.cargo/config.toml`), that file is the tool's: the
  preset writes none of its own beside it, which would silently replace it, and merges into it and shows it instead.
- When the repo configures the tool in a section of a file of another format (`[tool.ruff]`, `[tool.pyright]` or
  `[tool.coverage]` in `pyproject.toml`; `[coverage:*]` in `setup.cfg` or `tox.ini`), that section is the tool's too:
  the preset writes no file beside it, and since it can merge into neither, it shows the preset's file the first time
  (`kept pyproject.toml [tool.ruff]`, exit 1), and a later version's change to it, for a person to fold in by hand, in
  the section's own syntax.
- It records the version it took in `.assay-preset.json` at the root, `{"<language>": <version>}`, written with jq
  (so oxfmt accepts it as is) and tracked. The version is recorded whatever the outcome, so that a conflict once
  resolved, or a kept file once extended, is not merged again. A record newer than the pinned preset, or naming a
  version assay lacks, is exit 2; languages it records that assay does not know are kept.
- Output, on stdout: one line per file or section, `wrote`, `merged`, `conflict` or `kept` and its path; one per
  setting (`set pyproject.toml [tool.uv] exclude-newer = "7 days"`, or `kept` and where); one per
  dependency (`added dependency <spec>`, `upgraded dependency <spec>` or `removed dependency <name>`); and one for
  the record when it changed (a language with nothing to do says `<language>'s preset <version>: up to date`); then the kept
  files' differences and what is left to do.
- Exit codes: `0` everything applied, `1` a conflict, a kept file that differs from the preset, a kept section or a
  setting left to set by hand, `2` it could not run.

```sh
$ assay preset
wrote .shellcheckrc
wrote .assay-preset.json
```

When the record holds a language whose version is behind the pinned preset, `assay check`'s header says so on every
run, as it lists loosenings and skipped checks; a version behind fails nothing:

```
assay check · base origin/main@ab03c18 (fork-point)
  preset behind: bash 1 → 2 (assay preset bash)
```

## Built-in checks

Every repo that imports the module runs these, whatever its languages, and all of them but `findings` are fast. The
tools they run (actionlint, ast-grep, gitleaks and oxfmt from the repo's nixpkgs; qlty, and radarlint for Python and
Scala, from assay's own packages) join the repo's devenv, so the fix commands run there too. They are default checks:
turning one off or redefining its `exec` is a loosening. Two more built-in checks are opt-in: `tla`, off until a repo
turns it on, and `lean`, off until a repo enables Lean or turns it on
([properties, and the `tla` and `lean` checks](#properties-and-the-tla-and-lean-checks)).

- `actionlint`: the GitHub workflows, skipped without `.github/workflows/*`: their syntax, their expressions, and
  shellcheck over each `run:` block. zizmor is not run: its default audits would rewrite every workflow, and its
  online audits need the network.
- `agents-md`: `AGENTS.md` and `CLAUDE.md` exist at the root; `CLAUDE.md` is the single line `@AGENTS.md`, or either
  file is a symlink to the other (`AGENTS.md` or `./AGENTS.md`, and the same for `CLAUDE.md`); a copy fails, even an
  identical one. The file that holds the instructions has a "Related repos" heading, of any level; whether what it
  says is right stays prose. `assay builtin agents-md <commit>` reads a commit's tree instead of the working tree,
  with the same answers.
- `ast-grep`: the repo's [code rules](#code-rules) and the rule packs it turns on, skipped without `sgconfig.yml` at
  the root unless a pack is on: writing that configuration is the repo's opt-in, and an existing one is respected,
  whatever directories it names. Three steps, in order, each run whatever the one before found, so that one run shows
  every failure; only a placeholder ends the check after the first:
  1. a plain text search of the files git sees, which fails on any `ast-grep-ignore` outside the rule directories (the
     `ruleDirs`, `utilDirs` and test directories `sgconfig.yml` names): a bare `ast-grep-ignore` on a line also
     silences a rule written to forbid it, so exceptions live in the rule's own file. It also fails on any placeholder
     `assay rule new` left in the rule directories, `<fill in: …>`: the rule is not written yet, and ast-grep would
     take its placeholder pattern for code;
  2. `ast-grep test --skip-snapshot-tests`, for the repo and for each pack: snapshots only restate the message, and
     without them `ast-grep test` exits 4;
  3. `ast-grep scan`, for the repo and for each pack, which fails on a finding of an `error` rule. A pack's fix runs
     with the command the failure prints, `ast-grep scan -c <pack>/sgconfig.yml -U`.
- `commit-trailers`: no commit in `base..HEAD` has a line that starts with `Co-Authored-By:`, in any case. In CI it
  catches what slipped past local hooks (`--no-verify`, commits made on GitHub).
- `findings`, in the full run only: no new finding among those [`assay findings`](#assay-findings) shows.
- `gitleaks`: gitleaks over the files git sees in the working tree, tracked or untracked but not ignored (a local
  `.env` or `.devenv/` is not read); history is not scanned. A secret is fixed by removing it, and rotating it if it
  ever left the machine. A false positive's fingerprint, printed with each finding, goes in `.gitleaksignore`; the
  repo's `.gitleaks.toml` applies as usual.
- `oxfmt`: oxfmt's defaults over Markdown and YAML in every repo, plus a JavaScript project's own files when
  `languages.javascript.enable` is set, under `languages.javascript.directory`. The command, run from the root:

  ```sh
  oxfmt --check --no-error-on-unmatched-pattern '**/*.{md,mdx,yml,yaml}' \
    '<dir>/**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts,json,jsonc,json5,css,scss,less,html,vue}'
  ```

  The second pattern only for JavaScript, with no `<dir>/` at the root. TOML is never checked (cargo and uv write
  it), JSON only in a JavaScript project, and nothing to check is a pass. The fix is the same command without
  `--check`, which `assay check` prints with the failure; a bare `oxfmt` would format more. A tool-written file of a
  checked type (a sops file, say) goes in the repo's `.oxfmtrc.json` under `ignorePatterns`, which is no loosening.

- `preset`: every language the repo's devenv enables whose preset applies is in `.assay-preset.json`. It fails with
  the command that fixes it, `assay preset <language>`; without shfmt, which tells shell scripts apart, it exits 127.
- `suppressions`: a suppression (a comment or attribute that silences a finding at its place, or a marker that skips
  a test) added on new code names the rule it silences and gives a reason, and no focus marker, which runs some tests
  and silently drops the rest of the suite, is added. Old suppressions never block a change: one on a line the change
  leaves alone is not read, and one the change also removes from the same file, with the same marker and rules (a
  modified or moved line, in a file git sees as the same or renamed), is not new.

The markers `suppressions` knows, by language (by a file's extension, and by its shebang for a shell script without
one), each in a form that passes:

| Language                                         | Marker                                                                     | Passes as                                                        |
| ------------------------------------------------ | -------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| JavaScript, TypeScript (`js` `ts` `vue` and kin) | `eslint-disable`, `-line`, `-next-line`                                    | `// eslint-disable-next-line no-console -- <why>`                |
|                                                  | `oxlint-disable`, `-line`, `-next-line`                                    | `// oxlint-disable-next-line no-console -- <why>`                |
|                                                  | `@ts-expect-error`                                                         | `// @ts-expect-error TS2345: <why>`                              |
|                                                  | `@ts-ignore`, `@ts-nocheck`                                                | never                                                            |
|                                                  | `Stryker disable`                                                          | `// Stryker disable next-line EqualityOperator: <why>`           |
|                                                  | `it.skip`, `test.skip`, `describe.skip`, `xit`, `xdescribe`, `it.todo`     | `it.skip("…", …) // <why>`                                       |
|                                                  | `.only` (`it.only`, `describe.only` and kin), `fit`, `fdescribe`           | never                                                            |
| Python (`py` `pyi`)                              | `noqa`, `ruff: noqa`, `flake8: noqa`                                       | `# noqa: E501  # <why>`                                          |
|                                                  | `type: ignore`                                                             | `# type: ignore[attr-defined]  # <why>`                          |
|                                                  | `pyright: ignore`                                                          | `# pyright: ignore[reportAttributeAccessIssue]  # <why>`         |
|                                                  | `pragma: no cover`, `pragma: no branch`                                    | `# pragma: no cover  # <why>`                                    |
|                                                  | `@pytest.mark.skip`, `@pytest.mark.skipif`, `@pytest.mark.xfail`           | `@pytest.mark.skip(reason="<why>")`                              |
|                                                  | `pytest.skip(`, `pytest.xfail(`                                            | `pytest.skip("<why>")`                                           |
|                                                  | `@unittest.skip`, `@unittest.skipIf`, `@unittest.skipUnless`, `.skipTest(` | `@unittest.skip("<why>")`                                        |
|                                                  | `@unittest.expectedFailure`                                                | `@unittest.expectedFailure  # <why>`                             |
| Rust (`rs`)                                      | `#[allow]`, `#[expect]`, `#![allow]`, `#![expect]`                         | `#[allow(clippy::too_many_lines, reason = "<why>")]`             |
|                                                  | `#[mutants::skip]`                                                         | `#[mutants::skip] // <why>`                                      |
|                                                  | `#[ignore]`, `#[cfg_attr(…, ignore)]`                                      | `#[ignore = "<why>"]`                                            |
| Scala (`scala` `sc` `sbt`)                       | `@nowarn`                                                                  | `@nowarn("cat=deprecation") // <why>`                            |
|                                                  | `@SuppressWarnings`                                                        | `@SuppressWarnings(Array("org.wartremover.warts.Var")) // <why>` |
|                                                  | `scalafix:off`, `scalafix:ok`                                              | `// scalafix:ok DisableSyntax.var; <why>`                        |
|                                                  | munit `"…".ignore`, ScalaTest `ignore` and `@Ignore`                       | `test("…".ignore) // <why>`                                      |
|                                                  | munit `"…".only`                                                           | never                                                            |
| shell (`sh` `bash` `bats`)                       | `shellcheck disable`                                                       | `# shellcheck disable=SC2086 # <why>`                            |
| bats (`bats`, or a `bats` shebang)               | `skip`                                                                     | `skip "<why>"`                                                   |
| all but shell                                    | `qlty-ignore`                                                              | `// qlty-ignore(eslint:camelcase): <why>`                        |

- A marker with a reason field gives the reason there: ESLint's and oxlint's `--`, Rust's `reason = "…"` and
  `#[ignore = "…"]`, Stryker's `:`, scalafix's `;`, `qlty-ignore`'s long form, `@ts-expect-error`'s description,
  pytest's `reason=` (or the first argument of `pytest.skip`, `pytest.xfail` and `@pytest.mark.skip`), unittest's
  `reason` (the first argument of `skip` and `skipTest`, the second of `skipIf` and `skipUnless`), bats' argument. One
  without (`noqa`, `type: ignore`, `pyright: ignore`, `pragma`, `shellcheck disable`, `@nowarn`,
  `@SuppressWarnings`, `#[mutants::skip]`, the JavaScript and Scala skips, `@unittest.expectedFailure`) takes a
  comment on the same line or a comment line just above; Playwright's `test.skip(<condition>, "<why>")` gives it as
  its description.
- Naming the rule: a blanket form fails (`# noqa`, `# type: ignore`, `/* eslint-disable */`, `shellcheck disable=all`,
  `Stryker disable all`, `qlty-ignore: eslint`). `@ts-expect-error` names the TypeScript error's code, and `pragma`
  and `#[mutants::skip]` have no rule to name.
- The JavaScript skips include their kin: `.skipIf`, `.todo` and `.fixme` anywhere in a chain of `it`, `test`,
  `describe`, `suite`, `context` or `specify`, and `xtest`, `xcontext`, `xspecify`; and the focus markers `.only` anywhere in such
  a chain (`describe.only.each`, `test.describe.only`).
- Scala's include ScalaTest's `ignore("…")`, `ignore should …` (and `must`, `can`, `in`) and `"…" ignore { … }`, and
  munit's options after others (`"…".tag(Slow).ignore`, `"…".tag(Slow).only`) or of `new TestOptions("…")`.
- Skips and focus markers are code: one in a string or a comment is not read, nor is a name that only looks like one
  (ZIO's `.ignore`, `model.fit(`, a custom `@pytest.mark.skip_slow`); a call of `fit`, `xit` or kin (also through
  `.each` or `.failing`) is a marker even where the file declares a function of that name, so such a helper takes
  another name; another use of the name (`fit.width`) is none. In JavaScript and TypeScript
  (`js` `jsx` `mjs` `cjs` `ts` `tsx` `mts` `cts`), ast-grep's parser finds them, so strings, comments, regex literals,
  templates and JSX are told from code as the language does, and a chain split over lines (`it` / `.only(`) is one
  marker; the check runs ast-grep from outside the repo, so the repo's own `sgconfig.yml` does not apply, and exits 127
  without ast-grep, which every repo's devenv has. Elsewhere, and in `vue` and `svelte` files, a lexer reads them: it follows
  block comments, triple-quoted strings and templates over several lines (not heredocs), and code written to look
  like an open comment or string to it hides what follows, in plain sight of a reviewer. A reason given as an argument
  is any argument with text but `None`, a constant included (`skip "$TOOL_MISSING"`). The arguments of a Python call
  over several lines are read whole; the call is new when the line of its marker is. `pytest.importorskip` is no
  marker: the module it names is its reason. A skip has no rule to name. A focus marker never passes on new code, with
  a comment or without.
- Limits of the test markers, beside a test deleted outright or rewritten to assert less (below):
  - ast-grep takes only UTF-8 files with UTF-8 names free of tabs, newlines and backslashes (as `C.UTF-8` tells);
    other JavaScript and TypeScript files keep the lexer.
  - A marker already at the base is recognised on the change's removed lines, one line at a time, by the lexer: a
    removed line that only mentions a marker (in a comment, a string or a template over several lines) excuses a new
    marker of the same name in the same file, and a chain split over lines (`it` / `.only(`) is new only when the line
    it starts on is.
  - Optional chaining (`it?.only`) and aliases (`import { it as t }`, then `t.only`) are not read as markers, nor
    `from unittest import skip` then `@skip(…)`.
- A test deleted outright, or rewritten to assert less, leaves no marker: that stays with the critic, and with a
  mutation testing check where a repo has one.
- `ast-grep-ignore` is not this check's: the `ast-grep` check bans it outright.

### New code

**New code** is the lines a change adds or modifies, compared with its base: the base's tree against the working
tree, untracked files included (ignored ones not), following renames. Binary files and submodules add none.
`suppressions` and the `findings` check read it. `assay new-code` prints it:

```sh
$ assay new-code
{"src/app.py":[[3,5],[12,12]],"src/new.py":[[1,40]]}
```

When the change edits or removes the statement of a theorem in `lean/` that exists at the base, the object also has the
key `statements_changed`, the list of those theorems, `<Module>.<name>`, in name order
([the `lean` check](#lean-proofs-and-the-lean-check)); with none, the key is absent.

### `assay builtin` and `assay new-code`

```
assay builtin agents-md [<commit>]                  the AGENTS.md / CLAUDE.md shape, of the working tree or a commit
assay builtin ast-grep                              the repo's ast-grep rules and the rule packs it turns on
assay builtin commit-trailers [--base <rev>]        no Co-Authored-By in base..HEAD
assay builtin gitleaks                              secrets in the files git sees
assay builtin preset                                the enabled languages' presets are recorded
assay builtin suppressions [--base <rev>]           new suppressions name their rule and give a reason
assay builtin findings [--base <rev>]               no new finding on the change
assay builtin tla                                   TLC over the repo's TLA+ models
assay builtin lean                                  the repo's Lean proofs: build, axioms, vectors and links
assay builtin osv-scanner [--base <rev>] <lockfile>...
                                                    no advisory on a dependency version the change adds or changes
assay builtin cargo-deny-advisories [--base <rev>]  no RustSec advisory on a crate version the change adds or changes
assay builtin mutation [--base <rev>] <language>... no mutant on new code survives: rust, typescript
assay new-code [--base <rev>]                       the change's new code, as JSON
```

The built-in checks that are assay's own code run as `assay builtin <check>`, which is their `exec`; an agent can run
one alone. The language checks share [`assay builtin osv-scanner`](#advisories-on-the-change) for advisory
comparisons. The base is `assay check`'s, from `ASSAY_BASE` when `assay check` runs them. Exit codes: `0` passed,
`1` failed, `2` could not run, `127` the tool (gitleaks, ast-grep, qlty, radarlint, tlc, lake, osv-scanner,
cargo-deny, cargo-mutants, stryker) is missing. Outside the repo's devenv they re-execute themselves through it, as `assay check` does.

## `assay findings`

```
assay findings [--base <rev>] [--sarif]             the analyzer's findings on the change
```

The **analyzer** an agent consults about its own change while it works: the qlty CLI, run in the repo itself, with no
server. It runs `qlty check --upstream <base>` (lint findings, on changed lines only) and
`qlty smells --upstream <base>` (every smell of a changed file). The base is `assay check`'s. Outside the repo's
devenv it re-executes itself through it, as `assay check` does.

qlty runs only what no other check runs, so that a finding fails one check only:

- radarlint's plugins (SonarSource's analyzers) for Python and Scala, in a repo that sets `languages.python.enable` or
  `languages.scala.enable`, with Sonar's cognitive complexity (`S3776`) off: complexity has one source, the smells;
- smells, for TypeScript, Rust, Python and Scala: function and file complexity, nested control flow, parameters,
  return statements, boolean logic, and identical or similar code, a clone naming each of its places. Nix and bash
  have none: qlty's smells do not parse them.
- Not qlty's shellcheck, shfmt, ESLint, clippy, ruff or Nix plugins: those tools are checks of their own.

Output, on stdout: the findings by file, the lint findings first, then the smells, each as
`<path>:<line>: <tool>/<rule>: <message>`, and a count. A finding that does not fail the `findings` check ends in
`(not on new code)` (a linter's) or `(at the base too)` (a smell's):

```
$ assay findings
src/app.py:23: radarlint-python/python:S1481: Remove the unused local variable "w".
src/app.py:1: qlty/function-complexity: Function with high complexity (count = 28): tangled (at the base too)
src/app.py:7: qlty/nested-control-flow: Deeply nested control flow (level = 5) (at the base too)

3 findings on the change, 1 of them new: the findings check fails on those
```

`--sarif` prints one SARIF 2.1.0 log with two runs, the lint findings and the smells, each result's `baselineState`
`new` or `unchanged`. Exit codes: `0` whenever it ran, with findings or without, since consulting the analyzer stops
nobody; `2` when it could not run (qlty missing or failing included).

A **new finding** is one the change introduces, and the `findings` check fails on each new one, whatever its level:

- A linter's finding (radarlint's) is about a place: it is new when any of its lines is new code.
- A smell is about a piece of code (a function, a file, a nested block, an expression, a clone): it is new when the
  base has no counterpart, the same rule in the same file (following renames) and, for one about a function, the same
  function; a clone's place, when the base has no clone's place in the same file between the same files. So a smell
  that existed at the base and grew does not fail. A nested block or a boolean expression, which has no function to
  tell it from another of its file, is also new when the line it starts on is new code, an edited one included.

qlty refuses to run without `.qlty/qlty.toml`, which holds store paths: assay writes `.qlty/` on every run, from
`assay.findings`, and keeps it out of git with a `.qlty/` line in `.git/info/exclude`. A repo that tracks
`.qlty/qlty.toml` is exit 2. qlty runs with `QLTY_TELEMETRY=off` (its package sets it on every run), and its plugins
run the tools of the repo's devenv: qlty downloads nothing. qlty is packaged for `x86_64-linux` only; elsewhere the
`findings` check exits 127.

### `assay.findings`

qlty's defaults hold: function complexity 18, file complexity 50, nested control flow 5, function parameters 6,
return statements 6, boolean logic 4, identical and similar code 15 lines, duplication's `nodes_threshold` 64, for
every language (it replaces qlty's own 50 for Rust: values are per repo, not per language). A repo changes them in its
`devenv.nix`:

```nix
{
  assay.findings.smells.function_complexity = {
    threshold = 25;
    reason = "the parser in src/grammar.py is one big match; see #12";
  };
  assay.findings.rules."python:S1192" = {
    enable = false;
    reason = "string constants repeat in the generated schema";
  };
}
```

- `smells.<kind>`, one of `boolean_logic`, `file_complexity`, `function_complexity`, `function_parameters`,
  `identical_code`, `nested_control_flow`, `return_statements`, `similar_code`: `enable` (default `true`) and
  `threshold`. `smells.duplication.nodes_threshold`.
- `rules.<key>.enable`: a radarlint rule, by Sonar's key; `python:S3776` and `scala:S3776` are off by default. There is
  no warning tier: a rule nobody wants is turned off, not downgraded.
- Raising a threshold, turning a smell off or turning a rule off is a loosening: evaluation fails until its `reason`
  is set, and `assay check` lists it in its header
  (`loosening: findings smells.function_complexity.threshold is 25, above qlty's 18: <reason>`). Lowering a threshold
  or turning a rule on is free.

## Each language's checks

Each language's checks are on when the repo enables the language in devenv (`languages.<language>.enable`), are named
after their tool, and bring their tools into the devenv. They are default checks: turning one off, redefining its
`exec` or changing its `coverage` is a loosening. Nix's and bash's run over the files git sees (tracked, or untracked
and not ignored), though `bats` runs only the tracked `.bats` files as tests; none runs over `.`, so `.devenv/` and
other ignored files are never read. Python's tools walk the tree from the root, each kept out of `.devenv/` and the
venvs (below). With nothing to check, a check passes.

| Language                                  | `--fast`                                                                   | full run only                                                                 |
| ----------------------------------------- | -------------------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| Nix, `languages.nix.enable`               | `nixfmt`, `statix`, `deadnix`, `nixf-tidy`                                 | `nix-flake-check` (`nix flake check`), requires `flake.nix`                   |
| bash, `languages.shell.enable`            | `shellcheck`, `shfmt`                                                      | `bats`, with `coverage`                                                       |
| Python, `languages.python.enable`         | `ruff-check`, `ruff-format`, `vulture`, `deptry`; `import-linter`, when on | `pyright`, `pytest` with `coverage`, `osv-scanner`                            |
| Scala, `languages.scala.enable`           | `scalafmt`                                                                 | `scala-compile`, `scalafix`, `scala-test` with `coverage`                     |
| TypeScript, `languages.javascript.enable` | `oxlint`, `knip`; `dependency-cruiser`, when on                            | `oxlint-type-aware`, `vitest` with `coverage`, `osv-scanner-typescript`       |
| Rust, `languages.rust.enable`             | `cargo-fmt`, `cargo-shear`                                                 | `clippy`, `cargo-deny`, `cargo-deny-advisories`, `cargo-test` with `coverage` |

Rust and TypeScript share one more, [`mutation`](#mutation-testing-on-the-change), off by default.

- Nix's checks run over the `.nix` files; `nixf-tidy` runs with `--variable-lookup` on each file, and any diagnostic
  fails it, whatever its severity. Nix has no coverage tool, so a Nix repo has no coverage check.
- bash's checks run over the shell files `shfmt -f` finds (by extension or shebang, `.bats` files included). shfmt
  keeps its defaults (tabs). bash's preset is `.shellcheckrc`, which turns on shellcheck's optional checks that find
  defects rather than set style: `check-extra-masked-returns`, `check-set-e-suppressed` and
  `check-unassigned-uppercase`. `bats` runs the tracked `.bats` files under kcov, whose Cobertura report,
  `$ASSAY_DIR/kcov/bats/cobertura.xml`, lists every shell script, those no test runs included, and nothing else.
  bash traces one line of a command, so each line of a multi-line string (an embedded jq or awk program) that kcov
  lists gets the most hits kcov gave any line of the string or of the first line of the statement that holds it, and
  each line of a heredoc's body and delimiter the most hits of those lines and of the line of its `<<` operator: an
  edit inside an embedded program counts as covered when a test runs its command, and as uncovered when none does.
  Other multi-line commands keep kcov's lines, those bash never traces included: the first line of `[[ a &&⏎ b ]]`.
  Where bash traces a command at a line outside its string's group, every line of the string or heredoc can keep 0
  hits even when a test runs the command, and an edit there counts as uncovered, as it did before: inside a
  multi-line `$( )` (bash traces at the substitution's last line, for instance), and a heredoc whose `<<` sits on a
  continuation line (bash traces at the statement's first line).
  nixpkgs has kcov for Linux only: elsewhere `bats` fails on the missing tool until the repo turns it off with a
  reason.
- Python's checks each require `pyproject.toml` at the root, and run from it. The standalone CLIs come from nixpkgs:
  - `ruff-check`: `ruff check --no-fix --extend-select RUF100`. RUF100 fails a `noqa` that no longer silences
    anything; `--no-fix` keeps a repo's `fix = true` from editing the tree.
  - `ruff-format`: `ruff format --check`.
  - `vulture`: `vulture . --exclude .venv,.devenv`, since vulture ignores `.gitignore`. A public function nothing in
    the repo uses is dead code to it, a library's own API included, until a test uses it: `uv init --lib`'s `hello()`
    fails it until it has a test.
  - `pyright`: `pyright --warnings`, strict through the preset's `pyrightconfig.json`, since pyright takes no flag for
    its mode or a rule; warnings fail too.
  - `osv-scanner`: `assay builtin osv-scanner uv.lock`, [on the change](#advisories-on-the-change).
- What loads the project's code runs from its venv, which the project's lockfile fills and Python's preset adds to:
  `deptry`, `pytest` and `import-linter`. In a uv project, the repo or template enables `languages.python.venv.enable`
  to put the venv on `PATH`, and `languages.python.uv.enable` and `languages.python.uv.sync.enable` to install the
  locked dependencies. Assay does not set these options. Initialize the project before enabling sync.
  - `deptry`: `assay-deptry`, deptry over the project with pytest's `conftest.py` files left out, since they import
    development dependencies (deptry leaves `tests/` out by itself), on top of the repo's own
    `[tool.deptry] extend_exclude`, which deptry's command line would otherwise replace.
  - `pytest`: `assay-pytest "$ASSAY_DIR/pytest"` runs pytest under coverage.py (`--source=.`) with
    `--hypothesis-profile=ci` (derandomized, no example database, no deadline) and
    writes coverage.py's Cobertura report, `$ASSAY_DIR/pytest/coverage.xml`, its data beside it. pytest's exit 5, no
    test collected, passes, while the new lines of the sources stay uncovered. With the preset's `.coveragerc`, the
    report lists every Python file under the root but the venvs', those no test loads at 0%, a `src/` layout's
    included. With no Python file at all coverage.py writes no report: an empty one stands for it.
  - `import-linter`: `lint-imports`, off until the repo turns it on with its contracts (`.importlinter`, or
    `[tool.importlinter]` in `pyproject.toml`), which is a tightening. Then `assay preset python` adds `import-linter`
    to the project's development dependencies; until it has, the check fails saying so.
- Scala checks require `build.sbt`. Without it, `assay check --list` still lists all four by name; running `assay check`
  reports `skip <name> (no build.sbt)`. `scalafmt` passes every file git sees to `scalafmt --test
  --respect-project-filters`, so `.scalafmt.conf`'s `project.includePaths` and `project.excludePaths` choose which
  are checked, extensions it adds included; none matching is a pass. `assay preset scala` supplies the
  [sbt plugins and linter settings](preset/README.md#scala). There is no on-change advisory check for sbt: osv-scanner
  does not read sbt's build. It does read a CycloneDX SBOM with Maven package URLs (osv-scanner 2.7.0), which
  sbt-sbom (`com.github.sbt`, published for sbt 2 as 0.7.0) writes, so such a check could be added later.
- TypeScript's checks turn on with `languages.javascript.enable`, the module that puts `node_modules/.bin` first on the
  PATH (`languages.typescript` only adds nixpkgs' `tsc`, which a local install shadows). Each requires `package.json`
  in `languages.javascript.directory` (`frontend/package.json` for `directory = "frontend"`), runs from there, and
  without it is skipped. oxlint and osv-scanner come from nixpkgs; what loads the project's code or is loaded by its
  configuration runs from its `node_modules`, which pnpm fills from the lockfile (the `node` template turns on
  `languages.javascript.pnpm.install.enable`) and TypeScript's preset adds to. Formatting is the built-in `oxfmt`
  check. With nothing to check, each passes.
  - `oxlint`: `oxlint --deny-warnings --no-error-on-unmatched-pattern`, the rules that need no types, with the preset's
    `.oxlintrc.json`; warnings fail too.
  - `knip`: `knip --no-progress`, with no configuration of its own: an unused file, export or dependency fails it.
  - `dependency-cruiser`: `assay-depcruise`, `depcruise --validate -- .`, off until the repo turns it on with its
    rules (`.dependency-cruiser.cjs`, say), which is a tightening. Then `assay preset typescript` adds
    `dependency-cruiser` to the project's development dependencies; until it has, the check fails saying so.
    dependency-cruiser 18 reads TypeScript through TypeScript's own API from 7.1 on, not 7.0's, and then reads no
    TypeScript source at all; where it says so, the check fails rather than pass. Until the project's TypeScript is
    one it reads, its configuration sets `options.parser: "swc"` and the project adds `@swc/core`, with
    `"@swc/core": false` under `allowBuilds` in `pnpm-workspace.yaml` (its build script is not needed).
  - `oxlint-type-aware`: `oxlint --type-aware --type-check --deny-warnings
    --report-unused-disable-directives-severity=error --no-error-on-unmatched-pattern`. One TypeScript program gives
    the type-aware rules and, through `--type-check`, the compiler's own diagnostics, so `tsc --noEmit` and ESLint
    do not run. It runs the tsgolint that nixpkgs builds oxlint with (a project's own `oxlint-tsgolint` in
    `node_modules/.bin`, when it has one), which embeds TypeScript 7's compiler; a nixpkgs whose oxlint predates
    tsgolint 7 cannot run it. An unused `oxlint-disable` fails, and so does an unused `@ts-expect-error` (TS2578), so
    suppressions expire. No fix is applied: oxlint fixes only with `--fix`. A tree with no source passes: oxlint checks
    the files it lints, the preset's `vitest.config.ts` and `vitest.setup.ts` among them, and never reports
    TypeScript's TS18003 ("No inputs were found"), which `tsc` would.
  - `vitest`: `assay-vitest "$ASSAY_DIR/vitest"` runs `vitest run --passWithNoTests` with V8 coverage
    (`@vitest/coverage-v8`) over every source, `--coverage.include='**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}'`, so that a
    file no test imports is in the report at 0%; Vitest leaves the tests, its configuration and its setup files out.
    Its LCOV report, `$ASSAY_DIR/vitest/lcov.info`, names each file from the repo root. `--coverage.include` replaces
    a `coverage.include` of the repo's configuration; its `coverage.exclude` still applies. With no source at all the
    report is empty, and new code has no line to cover. The preset's `vitest.setup.ts` gives fast-check the fixed seed
    (below).
  - `osv-scanner-typescript`: `assay builtin osv-scanner pnpm-lock.yaml` (`<dir>/pnpm-lock.yaml`), from the root,
    [on the change](#advisories-on-the-change); named apart from Python's `osv-scanner`, which a repo with both runs
    too.
- Rust's checks each require `Cargo.toml` at the root, and run from it. cargo, rustfmt and clippy are the repo's
  toolchain, which `languages.rust` brings (the `rust` template's `rust-toolchain.toml`); cargo-shear, cargo-deny and
  cargo-llvm-cov come from nixpkgs. Every cargo command takes the whole workspace (`--workspace`, `cargo fmt --all`):
  at a workspace root whose `Cargo.toml` sets `default-members`, cargo would check only those. A `Cargo.toml` with no
  target is a broken project, not an empty one: cargo fails on it, and so do the checks.
  - `cargo-fmt`: `cargo fmt --all --check`, rustfmt's defaults (the preset has no `rustfmt.toml`); the fix is the same
    command without `--check`.
  - `cargo-shear`: `cargo shear`, a dependency the code never uses.
  - `clippy`: `cargo clippy --workspace --all-targets -- -D warnings -F clippy::allow_attributes
    -F clippy::allow_attributes_without_reason -A clippy::too_many_arguments`. Warnings fail. The two lints are
    forbidden, not denied: a crate-level `#![allow(clippy::allow_attributes, clippy::allow_attributes_without_reason)]`
    lifts a `-D`, while under `-F` it is a compile error (E0453). So every suppression is an `#[expect(<lint>, reason
    = "<why>")]`, which `-D warnings` fails once it silences nothing ("this lint expectation is unfulfilled"):
    suppressions expire. The `#[allow]` that a derive or another crate's macro emits is not the repo's, and clippy leaves
    it alone. `too_many_arguments` is off because complexity has one source, qlty's smells. Every other lint's level
    belongs to `Cargo.toml`'s `[lints]`, which the repo tightens when a correction asks; these flags override `[lints]`
    in both directions.
  - `cargo-deny`: `cargo deny check --allow license-not-encountered licenses bans sources`, which holds on the whole
    tree through the preset's `deny.toml`: a license it does not allow, a banned crate, a crate from an unknown
    registry or git repository. An allowed license no dependency uses is no defect.
  - `cargo-deny-advisories`: `assay builtin cargo-deny-advisories`, [on the change](#advisories-on-the-change).
  - `cargo-test`: `PROPTEST_RNG_SEED=$ASSAY_SEED assay-cargo-test "$ASSAY_DIR/cargo-test"` runs the workspace's tests
    once under cargo-llvm-cov (`cargo llvm-cov --workspace --lcov`), whose LCOV report,
    `$ASSAY_DIR/cargo-test/lcov.info`, lists every file compiled into a target, those no test calls at 0 hits.
    cargo-llvm-cov needs the toolchain's `llvm-tools` component, which the repo's `rust-toolchain.toml` lists (the
    `rust` template's does); nixpkgs' own Rust toolchain has none. proptest reads its seed from `PROPTEST_RNG_SEED`
    from 1.7.0 on; a `Cargo.lock` that locks an older proptest fails the check before any test runs, naming it, since
    its property tests would take a new seed on every run.
- The commands call helpers the module puts on the PATH (`devenv/bin`): `assay-files [<glob>...]` (the files git sees
  that exist, NUL-terminated), `assay-nixf-tidy <file>...`, `assay-bats <dir>`, `assay-deptry`,
  `assay-pytest <dir>`, `assay-vitest <dir>`, `assay-depcruise` and `assay-cargo-test <dir>`.

### Mutation testing on the change

```
assay builtin mutation [--base <rev>] <language>...
```

Coverage of new code counts the lines a test runs, not what it asserts: a test that calls a function and checks
nothing covers it. A **mutant** is the code with one small change (`*` for `+`, a return value replaced); a test
**catches** it when it fails on it. The `mutation` check, defined for Rust and TypeScript, mutates the change's new
code and fails when a mutant **survives**: no test fails on it. No threshold.

It is off by default: its cost scales with the size of the change times the test suite, and each equivalent mutant (a
change no test could tell apart) needs an exception. Turning it on is a tightening, which an agent may do, and a repo
whose owner accepts the cost does:

```nix
{ assay.checks.mutation.enable = true; }
```

- Each language runs its own command; its `exec` names the languages the repo enables (`assay builtin mutation rust
  typescript`). A language whose project is missing (`Cargo.toml`, `package.json`) is skipped; with one language, the
  check requires its file.
- Rust: `cargo mutants --workspace --in-diff <the change's diff>`, the diff being the change's (untracked files
  included), its output in `<git-dir>/assay/mutation/rust`. cargo-mutants comes from nixpkgs once the check is on. It
  follows `default-members` without `--workspace`.
- TypeScript: StrykerJS with its Vitest runner over the change's line ranges of the project's sources (tests, `*.d.ts`
  and configuration files left out), from `languages.javascript.directory`, with a configuration, reports and sandbox
  in `<git-dir>/assay/mutation/typescript`: the run writes nothing into the project. StrykerJS copies the project into
  that sandbox, all but what git ignores (`.devenv/`, build output). StrykerJS is not in nixpkgs:
  once the check is on, `assay preset typescript` adds `@stryker-mutator/core` and `@stryker-mutator/vitest-runner` to
  the project's development dependencies; until it has, the check fails saying so (exit 127).
- A mutant that times out counts as caught (it most likely made a loop endless); one that does not build
  (cargo-mutants' unviable, StrykerJS's compile and runtime errors) does not count. A StrykerJS mutant no test runs
  (`NoCoverage`) survives.
- Output: each surviving mutant, then each language's count: `rust: 4 mutants on new code: 3 caught, 0 timed out
  (caught), 0 unviable (not counted), 1 survived`.
- An exception is a named, reasoned suppression in the code, which the [`suppressions`](#built-in-checks) check holds:
  `#[mutants::skip] // <why>` (the `mutants` crate as a dependency), `// Stryker disable next-line <mutator>: <why>`.
- A failing mutation check shows up as a hit in the metrics, as any check does.

### Advisories on the change

```
assay builtin osv-scanner [--base <rev>] <lockfile>...
```

The advisory database changes without the code, so an advisory check over the whole tree would fail a change that
passed yesterday, and block work that touches no dependency. So a language's `osv-scanner` check (Python's, on
`uv.lock`) holds on the change: it fails only on an advisory on a dependency version the change adds or changes, with
no severity threshold. TypeScript's, `osv-scanner-typescript`, does the same on `pnpm-lock.yaml`. Rust's,
`cargo-deny-advisories`, holds RustSec's advisories the same way, through cargo-deny (below).

- One osv-scanner run scans each lockfile as the working tree has it and its copy at the base. An advisory, with its
  aliases, is new when the base's copy has none of its ids on the same package version (ecosystem, name, version):
  the same version with the same advisory at the base is no new finding, while a version the change moves to is.
- A lockfile the working tree lacks has nothing to check; one the base lacks makes all of its advisories new.
- Advisories on untouched dependencies reach the user through GitHub's Dependabot, not assay.
- Output: one line per new advisory, then their count. Each line gives the lockfile, package, version, ecosystem,
  advisory IDs, summary and fixed versions (when known). Move to a fixed version or leave the dependency out of the change; an
  advisory that does not apply goes in the repo's `osv-scanner.toml`, with its reason.
- It needs the network (the OSV API), so the check runs in the full run only; osv-scanner failing is exit 2.
- Rust's `assay builtin cargo-deny-advisories [--base <rev>]` runs `cargo-deny --format json check advisories` from the
  root, with cargo-deny's own defaults, and fails on each advisory at severity error whose crate version `Cargo.lock`
  did not lock at the base (without `Cargo.lock` at the base, every locked version is new). An error that carries no
  advisory fails it too, shown as cargo-deny gives it. Each line gives the crate, its version, the advisory's id and
  title, and cargo-deny's solution; an advisory that does not apply goes in `deny.toml`'s `[advisories] ignore`, with
  its reason. It needs the network (RustSec's database); cargo-deny failing otherwise is exit 2.

### Python and uv's release-age cooldown

Python's preset sets a release-age cooldown in `pyproject.toml`: uv resolves no version published less than seven days
ago. The advisory check catches known vulnerabilities; the cooldown keeps out a release too new to have any, such as a
malicious one, or a package registered under a name agents tend to invent, which agents add by name. Eight of ten well-known
attacks had windows shorter than a week ([Nesbitt](https://nesbitt.io/2026/03/04/package-managers-need-to-cool-down)).

```toml
[tool.uv]
exclude-newer = "7 days"
```

- uv 0.9.17 or later reads a duration there; the devenv's uv does. `uv.lock` records it as a span
  (`exclude-newer-span = "P7D"`), with no date, so the lockfile holds from one day to the next.
- When the cooldown filters out a version a requirement needs, uv fails and says so, naming the cutoff and
  `exclude-newer-package`.
- A package that must come in sooner gets its own cutoff, or `false` for none: the repo's own internal packages, and an
  urgent security fix, until it is seven days old:

  ```toml
  [tool.uv]
  exclude-newer = "7 days"
  exclude-newer-package = { our-internal-package = false, urllib3 = "1 day" }
  ```

- A repo that sets another cooldown keeps it: `assay preset` shows the preset's next to it once (exit 1), and the
  record keeps it from asking again.

### TypeScript and pnpm's release-age cooldown

TypeScript's preset writes `pnpm-workspace.yaml` with `minimumReleaseAge: 10080` and an empty `allowBuilds`: pnpm
resolves no version published less than seven days ago, and runs no dependency's build script the repo has not
allowed. The advisory check catches known vulnerabilities; the cooldown keeps out a release too new to have any, such
as a malicious one or one squatting a name an agent invents. pnpm 11 and later read both from `pnpm-workspace.yaml`
(`pnpm config get minimumReleaseAge`); their own defaults are one day and no build scripts.

- `assay preset` writes the file before it runs `pnpm add -D`, so that the preset's own dependencies resolve under
  the cooldown: a dependency whose newest version is younger resolves to an older one.
- A version the cooldown holds back fails pnpm with `ERR_PNPM_NO_MATURE_MATCHING_VERSION`, naming the cutoff. A repo's
  own packages and an urgent security fix go in `minimumReleaseAgeExclude`.
- The cooldown holds pnpm itself back too: see [a project fresh from `pnpm init`](#a-project-fresh-from-pnpm-init).

#### A project fresh from `pnpm init`

pnpm 12's `pnpm init` pins the newest pnpm in `package.json`, twice:

```json
"packageManager": "pnpm@12.26.0",
"devEngines": { "packageManager": { "name": "pnpm", "version": "12.26.0", "onFail": "download" } }
```

With `onFail: download`, every pnpm command that runs at another version first downloads the pinned one, and resolves
it like any other package: under the cooldown. While that release is younger than seven days, nothing resolves it, so
every pnpm command fails before doing its own work: the preset's `pnpm add -D` (`assay preset` exits 2 and removes the
files it wrote) and the devenv's `pnpm install` on entering the shell. pnpm's message names pnpm itself (abridged):

```text
Error: ERR_PNPM_NO_MATURE_MATCHING_VERSION
  × adding a new package
  ╰─▶ 17 versions do not meet the minimumReleaseAge constraint:
        pnpm@12.26.0 was published at 2026-12-02T00:39:58.908Z, within the
      minimumReleaseAge cutoff (2026-11-27T18:55:10.218Z)
```

The preset leaves the pin alone: it is the project's, and one a repo means must keep holding. Either way out works,
then retry `assay preset`:

- Drop both keys, and let the devenv's pnpm, which `devenv.lock` pins, be the one:
  `jq 'del(.packageManager, .devEngines)' package.json > package.json.new && mv package.json.new package.json`. The
  adopting repos have neither key, and the fixture of `test/devenv/typescript.bats` drops them.
- Or pin, in both keys, a pnpm at least seven days old, such as the devenv's (`pnpm --version`).

`pmOnFail: ignore` in `pnpm-workspace.yaml` would get past it too, but it ignores every pin, a meant one included; and
`pnpm` in `minimumReleaseAgeExclude`, as pnpm's message suggests, takes each new pnpm the day it is published, which
is what the cooldown keeps out.

### Rust and cargo's release-age cooldown

Rust's preset writes `.cargo/config.toml` with a release-age cooldown: cargo resolves no crate version published less
than seven days ago, unless `Cargo.lock` already holds it.

```toml
[registry]
global-min-publish-age = "7 days"
```

- Cargo 1.100 and later read it (the `rust` template's `stable` channel does); an older cargo warns that it ignores the
  key without `-Zmin-publish-age` and resolves as before. Locked versions stay: the cooldown holds back what a
  resolution adds (`cargo add`, `cargo update`, a new lockfile), and `cargo update` says so ("as of 7 days ago").
- When nothing older fits a requirement, cargo fails and suggests a lower requirement. A crate that must come in sooner,
  such as an urgent security fix, goes through `CARGO_RESOLVER_INCOMPATIBLE_PUBLISH_AGE=allow cargo update -p <crate>
  --precise <version>`; a private registry gets its own `[registries.<name>] min-publish-age`.
- cargo-deny has no cooldown of its own; cargo's is the one.

## Properties, and the `tla` and `lean` checks

A **property** is a statement that holds for every input or every behaviour: a property-based test tries it on
generated inputs, TLC checks it on every state of a bounded TLA+ model, and Lean proves it. The
[`assay-property` skill](skills/assay-property/SKILL.md) tells an agent which of them pays off, from an example test up
to a Lean proof, and how to keep it next to the code. Property-based tests are ordinary tests, run by the repo's test
check with the fixed seed `ASSAY_SEED` and counted in its coverage of new code; they have no check of their own.
TypeScript's preset gives fast-check the seed in `vitest.setup.ts`, which its `vitest.config.ts` names in `setupFiles`:
`fc.configureGlobal` takes `seed` from `ASSAY_SEED` and `numRuns` from `ASSAY_CASES` when they are set, for many more
cases than a run of `assay check` tries: `ASSAY_CASES=10000 pnpm vitest run`. Rust's test check passes the seed to
proptest as `PROPTEST_RNG_SEED`, which proptest 1.7.0 and later read; the `assay-property` skill adds proptest with a
repo's first property, since an unused one would fail cargo-shear.

A TLA+ model lives in `tla/<Name>.tla` with its configuration `tla/<Name>.cfg`, at the root; a second configuration of a
spec is an `MC<Name>` module that extends it. The `tla` check is an **opt-in check**: the module defines it, off, and a
repo turns it on in its `devenv.nix`, which brings `tlaplus18` (TLC 1.8.0, Java 21) into its devenv:

```nix
{ assay.checks.tla.enable = true; }
```

On by default, it would bring Java 21 into every repo's devenv for a tool few repos use. Once on, it runs in the full
run only, and is skipped without a `tla/*.cfg`.

- It checks each `tla/<Name>.cfg` git sees (tracked, or untracked and not ignored) against `tla/<Name>.tla`, in name
  order, every one run so that one run shows every failure:
  `tlc -workers 1 -fp 0 -noGenerateSpecTE -metadir <git-dir>/assay/tla -config tla/<Name>.cfg tla/<Name>.tla`, with
  Java's temporary directory in `<git-dir>/assay/tla/tmp`. One worker and a pinned fingerprint keep the result and a
  violation's trace the same from run to run, and nothing is written into the tree; `<git-dir>/assay/tla` is emptied
  at the start of each run.
- Any non-zero exit of TLC fails it (12 an invariant violated, 11 a deadlock, 150 and 151 parse and configuration
  errors), and so does a `.cfg` without its `.tla`. The trace is in the check's log, and its last lines name each
  failing configuration with TLC's exit code.
- Each configuration finishes in under a minute: a model shrinks its constants rather than grow the budget.

### Lean proofs and the `lean` check

A Lean proof verifies code written in any of the repo's languages, when the skill's ladder says it pays off. The proof
covers a **reference**, a small executable Lean definition of the algorithm with the theorems about it; the repo's code
is tied to the reference by **conformance vectors**, input and output pairs the reference computes, which an ordinary
test in the host language replays against the real code, with no Lean in the host's test run.

- **Layout**: `lean/` at the root is a Lake package: `lean/lakefile.toml` (or `lakefile.lean`),
  `lean/lake-manifest.json`, the proof modules under `lean/<Package>/<Name>.lean`, the vectors under `lean/vectors/`,
  and `lean/.gitignore` with `/.lake`. No `require` (Mathlib and Batteries need elan and the network), and no
  `lean-toolchain`: the version is the devenv's. The package declares a `lean_exe` named `vectors`, whose `main`
  takes a directory and writes each reference's `<Name>.jsonl` into it.
- **Vectors**: `lean/vectors/<Name>.jsonl`, one compact JSON object per line, `{"input": …, "output": …}`, written by
  Lean's `Json.compress`, and committed.
- **Links, both ways**: the proof module carries one line per file it abstracts, `-- assay: abstracts <path>`
  (relative to the root); each of those files carries a comment holding `assay: proved in lean/<Module path>.lean`, in
  its own comment syntax. The host test names its vectors file by its path from the root (`lean/vectors/<Name>.jsonl`).

The `lean` check comes on with `languages.lean4.enable`, for a repo whose code is Lean, and a repo of another language
turns it on in its `devenv.nix`, without declaring Lean as one of its languages:

```nix
{ assay.checks.lean.enable = true; }
```

It brings the language's `languages.lean4.package` when Lean is on, nixpkgs' `lean4` (Lake included) otherwise, and
bubblewrap. It runs in the full run only, and is skipped without a `lean/lakefile.*`. It needs Lean 4.35.0 or later, for
`lake check`: an older one fails it, naming the version it found. `assay builtin lean` runs four steps from `lean/`,
every one run so that one run shows every failure:

1. `lake build --wfail`: a false theorem fails, and so does a `sorry`, a warning `--wfail` turns into a failure;
2. the axiom audit, `lake check`: Lean's own command, which builds and exports the package's default targets in a
   bubblewrap sandbox, replays them through the kernel, and fails on any axiom other than `propext`,
   `Classical.choice` and `Quot.sound`, naming the theorem and the axiom: an `axiom` of the package's own,
   `native_decide`, a `sorry` hidden from the build. Its sandbox needs unprivileged user namespaces; where they are
   not available, the step fails with bubblewrap's message. The replay takes a minute or more for any package (it
   replays Lean's core as well), so a pass is kept in `lean/.lake/assay-check`, keyed by Lean's version and the content
   of the files git sees under `lean/` but `lean/vectors/`; a run with the same key prints the kept output;
3. the vectors: `lake exe vectors <git-dir>/assay/lean/vectors`, compared byte for byte, and as a set of files, with
   `lean/vectors/`: a stale, missing or extra file fails, with the command that writes them again;
4. the links: an `abstracts` path that is not a file git sees, or does not name the module back; a `proved in`
   comment outside `lean/` that names a module that does not exist or does not abstract that file; a module with an
   `abstracts` line and no vectors file; a vectors file that no file git sees outside `lean/` names (no host test
   replays it).

Nothing is written into the tree but `lean/.lake/`, which git must ignore: when it does not, the check fails and skips
the three steps that write there. `<git-dir>/assay/lean` is emptied at the start of each run. Lake's progress and trace
lines are left out of the log, so that the same tree gives the same log; its last lines name each failing step with
what failed, then each failing module.

A theorem's statement is part of the contract: an agent that cannot prove a property can weaken the theorem and still
pass. A change that edits the statement of a theorem in `lean/` that exists at the base, or removes that theorem, is
listed in `assay check`'s header and in [`assay new-code`](#new-code)'s JSON; it fails nothing. Statements are compared
as text: `theorem <name>` (or `lemma`) up to its first `:=` or `where`, or, for an equation-style theorem (no `:=`
before the next declaration or command), up to its first line that starts with `|`, with comments left out and
whitespace collapsed, by `<Module>.<name>`, where the name is the one Lean gives it (the namespaces open around it, each
closed by its own `end`, as are `section` and `mutual` blocks; the module is not repeated when the name already starts
with it). A command such as `#eval` ends a statement only where it starts a line, after any indentation: elsewhere
`#time` is a term, a prefix notation `#` over a variable `time`. A new theorem, or a change to a proof alone, is not listed; in an equation-style
theorem whose alternatives hold a `:=` (`have h := …`), a change to the alternatives before it is.

```
assay check · base origin/main@ab03c18 (fork-point)
  statement changed: Proofs.Version.cmp_trans
```

## Code rules

A **code rule** is a check born from a correction, about a repo's contents and kept in that repo. Most are a line in a
tool's configuration (a lint turned on, a ban list, a boundary); a shape of the code is an ast-grep rule, which the
`ast-grep` check runs. The [`assay-rule` skill](skills/assay-rule/SKILL.md) holds the procedure an agent follows.

### `assay rule new`

```
assay rule new <kebab-name> [--lang <lang>] [--from <file>:<line>[-<line>]]
```

It scaffolds an ast-grep rule in ast-grep's own layout, and only that: a native rule is a line in its tool's
configuration, and a guard rule a Nix entry, both written by hand.

- `sgconfig.yml`, when the root has none, with relative paths (`ast-grep new project` writes absolute ones):
  `ruleDirs: [rules]` and `testConfigs: [{testDir: rule-tests}]`. An existing one is left as it is, and the files go
  into its first rule directory and its first test directory; one that names neither is exit 2.
- `rules/<name>.yml`, severity `error`, with the `message` and the `note` skeleton (Why, Fix, Not a fix, and the
  closing line), and comments saying what each field holds.
- `rule-tests/<name>-test.yml`, whose first `invalid` case is `--from`'s lines, dedented, and whose `valid` cases wait
  for the fix and a near miss.
- `--from`'s path is relative to the current directory. `--lang` defaults to the language of `--from`'s file, the one
  ast-grep parses it as (by its extension, or `sgconfig.yml`'s `languageGlobs`), or `bash` for a script with no
  extension whose shebang names a shell; else to the repo's single enabled language among `languages.javascript`,
  `typescript`, `python`, `rust`, `scala`, `nix` and `shell` (`bash`): ast-grep's languages by devenv's names, so a
  repo that enables JavaScript for TypeScript code passes `--lang typescript` or `--from` a `.ts` file. With neither,
  exit 2 asking for it.
- Every value left to fill in is a placeholder, `<fill in: …>`, and the `ast-grep` check fails while one is left, so a
  half-written rule cannot be committed. The scaffold passes `oxfmt`.
- It prints the paths it created on stdout, one per line, relative to the current directory (absolute outside the
  repo). Exit `1` when a rule of that name
  already exists (its file, its tests, or a rule file with that `id` in a directory `sgconfig.yml` names), writing
  nothing; `2` on usage, and when it cannot run.

### Rule packs

A **rule pack** is an opt-in set of ast-grep rules that assay ships in `packs/<name>/`, each an ast-grep project of
its own ([packs/README.md](packs/README.md)), for rules that hold for every repo of a language. A repo turns packs on
in its `devenv.nix`:

```nix
{
  assay.rulePacks = [ "<name>" ];
}
```

The `ast-grep` check then tests each pack and scans the repo with its rules, beside the repo's own, and runs even
without `sgconfig.yml`. A name assay does not ship fails evaluation. Turning a pack on adds rules: what they find is
cleaned up in the same change. A pack's rules take no exception from a repo, since they live in assay: a repo whose
existing occurrences cannot all be cleaned up keeps its own copy of the rule, with their files in its `ignores`, and
turns the pack on once they are gone. assay ships no pack yet.

## On a machine: the guard and the global git hooks

The machine-level half of assay: the **agent guard**, `assay guard`, which reads one harness hook event and allows,
denies, or keeps a turn going; and the **global git hooks**, `assay git-hook`, which check commits and pushes in every
repo on the machine and leave no trace in any of them. Both read one **rule list**, which a machine keeps in its own
home-manager configuration: assay ships the engine and no rules. The guard is a guardrail against habits, not a
security boundary: matching command text can be evaded (`bash -c`, variables), and that is accepted.

### The home-manager module

```nix
{
  inputs.assay.url = "github:eff3ct0/assay";
  # In a home-manager configuration:
  imports = [ inputs.assay.homeManagerModules.default ];
  programs.git.enable = true;
  programs.assay = {
    enable = true;
    rules = [
      {
        name = "no-clone";
        on = "command";
        match = {
          kind = "command";
          all = [
            { has = { field = "name"; regex = "^git$"; }; }
            { has = { kind = "word"; regex = "^(clone|worktree)$"; }; }
          ];
        };
        message = "Get repos and worktrees through the workspace tool, not git clone or git worktree.";
        note = "Why: …\nFix: …\nNot a fix: …";
        deny = [ "cd x && git clone y" "git -C r worktree add ../x" ];
        allow = [ "git commit -m \"explain git clone\"" ];
      }
    ];
  };
}
```

- `programs.assay.enable` puts `assay` (`programs.assay.package`) on the user's PATH.
- `programs.assay.rules`: the rule list, one Nix list; several definitions merge. It is rendered into one JSON file,
  `programs.assay.rulesFile` (read-only), which both entrypoints read with `--rules`. Its types validate it when the
  configuration evaluates: a rule without a one-line message or without a `deny` and an `allow` example, a `match` or
  an example its `on` cannot take, or two rules with one name fail evaluation. A broken list never reaches the
  machine.
- The global git hooks, as config-based hooks in home-manager's git configuration (`programs.git.settings`; git 2.54
  or later), which run in every repo beside the repo's own hooks and need no `core.hooksPath`:
  `hook.assay-commit-msg.event = commit-msg` with
  `hook.assay-commit-msg.command = <package>/bin/assay git-hook --rules <rulesFile> commit-msg`, and the same for
  `pre-push`. With `programs.git.enable` off they are not written, and evaluation warns.
- `ASSAY_HITS_LOG` set to `$XDG_STATE_HOME/assay/hits.jsonl` in the user's environment (`home.sessionVariables`), so
  only this machine records [hits](#the-hits-log).
- `programs.assay.hits.roots`: the directories whose repos record hits, by default `[ programs.assay.collect.root ]`
  (`~/git`), set beside it as `ASSAY_HITS_ROOTS`, joined with `:`. A throwaway repo elsewhere, such as one a critic
  builds in a temporary directory, writes nothing. Absolute paths without `:`; the empty list sets no
  `ASSAY_HITS_ROOTS`, and every repo records hits.
- assay's skills (`skills/<name>/SKILL.md`, today [`assay-rule`](skills/assay-rule/SKILL.md) and
  [`assay-property`](skills/assay-property/SKILL.md)), linked at
  `~/.claude/skills/<name>`, where Claude Code loads them and `/<name>` invokes one, and at
  `$XDG_CONFIG_HOME/opencode/skills/<name>`, where OpenCode does. OpenCode also reads `~/.claude/skills` and lists a
  skill found in both places once.
- The harness's hooks call `assay guard --rules <rulesFile>`: Claude Code's `PreToolUse` (Bash, Edit, Write,
  NotebookEdit) and `Stop` hooks, or an OpenCode plugin that builds the same JSON. Wiring them, and setting the agent
  marker `ASSAY_AGENT` to the harness's name in the agent's environment, is the machine's configuration.

### Rules

| Field           | What it holds                                                                                                                                        |
| --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `name`          | The rule's stable id, which the hits log records. `[A-Za-z0-9][A-Za-z0-9._-]*`, unique.                                                              |
| `on`            | `command`, `path`, `commit-msg`, `pre-push` or `stop`: what the rule judges, and which entrypoint.                                                   |
| `match`         | What breaks the rule, by `on` (below).                                                                                                               |
| `message`       | One line: what is wrong and what to do instead.                                                                                                      |
| `note`          | Why, Fix, Not a fix, and the closing line (default empty).                                                                                           |
| `who`           | `agents` (the default): the rule runs only when `ASSAY_AGENT` is non-empty. `everyone`: always.                                                      |
| `workspaceRoot` | Optional absolute directory for a `main-checkout` path match or command `cwd`. The physical checkout root must equal this directory or be inside it. |
| `cwd`           | A `command` rule only: a glob or `main-checkout`; the rule runs only when the event's cwd matches it.                                                |
| `fileContent`   | A `command` rule only: a regex over the file the match binds to `$FILE` (below).                                                                     |
| `timeout`       | A `checks-fast` stop rule only: how long `assay check --fast` may run, in whole seconds (default 30).                                                |
| `deny`          | Examples the rule must deny, at least one: the corrected command, path, message, push or state.                                                      |
| `allow`         | Examples the rule must let through, at least one: its fix, plus a near miss.                                                                         |

By `on`:

- `command`, by `assay guard` on the Bash tool's command: `match` is an ast-grep rule for bash, the value of a rule
  file's `rule:`, or, with a `rule` key, a rule file's body (`rule`, `constraints`, `utils`, `transform`). Every
  command rule runs at once, through `ast-grep scan --inline-rules <rules> --stdin`. It matches
  the command's structure, not its text: `cd x && git clone y`, `git -C r worktree add ../x`, `git -c x=y clone z`,
  `FOO=1 git clone z`, and a command inside `$(…)`, a pipeline, a subshell or an `if` match a `has` rule on the name
  `git` and the word `clone`; `git commit -m "explain git clone"` and `echo git clone` do not. A command handed as a
  string or as arguments to another program is not caught, and that is accepted: `bash -c "git clone x"`,
  `sudo git clone x`, `env git clone x`, `xargs git clone`.
  - With `cwd`, the rule runs only when the session's cwd matches it: `cwd = "main-checkout"` denies `git commit` in a
    main checkout and lets it through in a linked worktree.
  - With `fileContent`, a match that binds the metavariable `$FILE` counts only when the file it names holds text
    matching the regex: `{ has = { pattern = "$FILE"; follows.regex = "^(--body-file|-F)$"; }; }` reads the body of
    `gh pr create --body-file body.md`. The file is read relative to the cwd, with the quotes around it, a leading
    `--option=` and a leading `~/` resolved as the shell would; a file that cannot be read (`-`, a variable) holds
    nothing. A match that binds no `$FILE` counts as usual, so one rule covers `--body` and `--body-file` with `any`.
- `path`, by `assay guard` on the path an Edit, Write or NotebookEdit writes (relative to the cwd when it is not
  absolute): `match` is a glob or `main-checkout`, a path inside a main checkout: in its working tree, whose git dir
  is its common dir (a linked worktree's is not), or in the git dir of a repo that is not bare. A path that does not
  exist yet is judged by its nearest existing directory. In a glob, `*` and `?` stay
  within a path component and `**` crosses them, `[…]` is a class (`[!…]` negated) and `\` makes the next character
  plain. A glob with no `/` matches the file's name (`*.env`), one that starts with `/` the whole path (`/etc/**`),
  any other the path's end at a component boundary (`.ssh/*`).
- `commit-msg`, by `assay git-hook … commit-msg`: `match` is a regex in jq's syntax (Oniguruma, Perl-like) over the
  message as git stores it, with what follows `git commit --verbose`'s scissors line cut off and comments stripped.
  `^` and `$` match at the message's ends unless `(?m)` makes them match at each line; `(?i)` ignores case:
  `(?im)^co-authored-by:`.
- `pre-push`, by `assay git-hook … pre-push`: `match` names a check built into assay.
  - `agent-branch`: every pushed `refs/heads/*`, a deletion included, is `agent/*` or the remote's default branch
    (`refs/remotes/<remote>/HEAD`, else what `git ls-remote --symref` says; an empty remote takes any first branch).
    Tags and other refs pass.
  - `agents-md`: every pushed branch tip's tree has the `AGENTS.md` / `CLAUDE.md` shape of the
    [`agents-md`](#built-in-checks) check, read from the tree, in every repo.
- `stop`, by `assay guard` on a `Stop` event: `match` names what keeps the turn going.
  - `unsaved-work`: the session's cwd is in a worktree with uncommitted changes (untracked files included) or, when
    the repo has a remote, commits on no remote-tracking branch.
  - `checks-fast`: a fast check fails on the worktree's uncommitted edits. When the session's cwd is in a worktree
    that differs from `HEAD` (untracked files included), in a repo that has adopted assay, the guard runs
    `assay check --fast` from the worktree's top level through the repo's devenv (the `assay` it pins), with
    `ASSAY_CONFIG` unset whatever the agent's environment holds. Adopted, as the guard reads it without entering
    devenv: a `devenv.nix` beside a `devenv.yaml` whose `imports` list `assay/devenv`, or a local directory holding
    assay's module (`module.nix` and `defaults.nix`, as assay's own `./devenv`). A clean worktree, a repo that has
    not adopted assay and a cwd outside any repo run nothing. A failing check blocks, the detail lines naming the
    worktree and each failing check, then the command that reruns them (`rerun: assay check lint`). The run has
    `timeout` seconds, 30 unless the rule says otherwise: a warm devenv adds well under a second to the fast set's
    5-second budget, a cold `devenv shell` (the first in a new worktree) takes minutes, and a run over it passes with
    `assay: <rule>: assay check --fast in <worktree> ran over its <n>s timeout; the turn ends unchecked` on stderr.
    A run that cannot start (devenv fails, or its devenv sets no `ASSAY_CONFIG`) passes too, with
    `assay: <rule>: assay check --fast could not run in <worktree> (exit <n>): <its last line>`. The checks run once
    per event, however many `checks-fast` rules there are, under the first one's timeout; the commit hook already runs them at commit time, and this
    covers the turns that end with edits nobody committed.

Examples are strings or attribute sets. A string stands for a `command`'s command, a `path`'s path, a
`commit-msg`'s message or a `pre-push`'s pushed ref; an attribute set says more:

| `on`         | Fields                                                                                          |
| ------------ | ----------------------------------------------------------------------------------------------- |
| `command`    | `command`; `cwd` (default the fixture's root); `files`, written under the cwd before it runs    |
| `path`       | `path`; `cwd`                                                                                   |
| `commit-msg` | `message`                                                                                       |
| `pre-push`   | `ref` (default `refs/heads/agent/example`); `files`, the tip's files over a tree with the shape |
| `stop`       | `uncommitted`, `unpushed`, `remote` (default `true`), `adopted`, `failing`; no string form      |

In `files`, `null` removes a file. A `stop` example's fields are booleans that describe the session's worktree:
`uncommitted` leaves an uncommitted file, `unpushed` a commit on no remote, `remote = false` runs it in a repo with no
remote; `adopted` commits a `devenv.yaml` importing `assay/devenv` and a `devenv.nix`, and `failing` leaves an
uncommitted `failing.txt`, which the fixture's fast check rejects.

### `assay guard --rules <file>`

- One hook event on stdin, in Claude Code's hook JSON (`hook_event_name`, `tool_name`, `tool_input`, `cwd`,
  `stop_hook_active`). Claude Code's documented format is the canonical one: another harness's adapter builds the
  same JSON and reads the same answers.
- `PreToolUse`: Bash runs the `command` rules; Edit, Write and NotebookEdit run the `path` rules over `file_path` or
  `notebook_path`. Other tools and events pass.
- Allow: no output, exit 0. Deny: exit 0 and
  `{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "<reason>"}}`.
- `Stop`: when a `stop` rule finds unsaved work or a failing fast check, the guard keeps the turn going once with
  `{"decision": "block", "reason": "<reason>"}`; with `stop_hook_active` set, a Stop hook already did, and it answers
  nothing and runs nothing.
- The reason holds every violated rule: its message, its detail lines (the path; the worktree and what is unsaved; or
  the worktree, the failing checks and the command that reruns them), and its note after a blank line.
- It fails open: on its own error (a rules file it cannot read or use, an event that is not JSON, no ast-grep), exit 1
  with an `assay:` message on stderr, which Claude Code shows without blocking. Never exit 2, which would block. It
  sits in front of every tool call, including the ones that would repair it.

### `assay git-hook --rules <file> <hook> [<git's arguments>]`

- Git appends the hook's own arguments and gives it stdin: the message file for `commit-msg`; the remote's name and
  URL, plus `<local ref> <local oid> <remote ref> <remote oid>` lines on stdin, for `pre-push`.
- A hook with no rules exits 0. A violated rule makes it exit 1, with `assay: <name>: <message>`, its details and its
  note on stderr, for every violated rule.
- It fails closed: when it cannot evaluate its rules (a rules file it cannot read or use, a regex jq rejects, a hook
  other than `commit-msg` and `pre-push`, a remote whose default branch it cannot find), exit 1 with
  `assay: cannot evaluate rules: …`. It stands only in front of commits and pushes, and a person can still bypass it.

### Testing a rule list

assay's flake exports a check builder, `lib.rulesCheck`:

```nix
checks.${system}.agent-rules = inputs.assay.lib.rulesCheck {
  inherit pkgs;
  rules = self.homeConfigurations.<name>.config.programs.assay.rulesFile;
};
```

`assay` (by default the package the module installs by default) is the package whose entrypoints it runs: a
configuration that sets `programs.assay.package` passes the same one, since command rules depend on its ast-grep. It
builds `assay-rules-check`, which feeds every example to the real entrypoint its rule's `on` names, with that rule
alone and `ASSAY_AGENT` set or not as `who` asks: a `PreToolUse` or `Stop` event to `assay guard`, a message file or
a pushed ref to `assay git-hook`. It fails when a `deny` example passes, an `allow` example is denied, or an
entrypoint fails on one, naming the rule and the example; its output is the report. It takes seconds and needs no
KVM, so a configuration's CI can build it. Each example runs in a fresh fixture, under a root that is its default cwd
and is in no repository:

- `origin.git`: a bare remote whose default branch is `main`;
- `repo/`: its clone, a main checkout on `main`, pushed, whose files have the `AGENTS.md` / `CLAUDE.md` shape;
- `worktree/`: a linked worktree of `repo` on `agent/example`, pushed, its upstream set; `pre-push` examples push
  from it, and `stop` examples run in it;
- `local/`: a repo with one commit and no remote, where a `stop` example with `remote = false` runs;
- a stand-in for devenv on the PATH, since the sandbox has none: `devenv shell -- <command>` in a repo whose
  `devenv.yaml` imports `assay/devenv` runs the command with `ASSAY_CONFIG` naming a configuration of one fast check,
  `fixture`, which fails while `failing.txt` exists. A `stop` example with `adopted` and `failing` is the edit that
  fails it.

For rules with `workspaceRoot`, the harness substitutes its own `workspace/` for the configured root. Use
`workspace/repo` for the main checkout, `alias` for a symlink to it, `workspace/worktree` for its linked worktree,
and `outside` and `workspace-other` for unrelated main checkouts.

For an unscoped rule, a `main-checkout` path rule takes `repo/README.md` as a `deny` example and `worktree/README.md` as an `allow` one.

## The hits log

When `ASSAY_HITS_LOG` names a file, each `assay check` run appends one JSON line to it, passing or not, and so does
each denial and block of `assay guard` and each rejection of `assay git-hook`, one line per rule. Allowed calls,
accepted commits and accepted pushes write nothing. Append-only and best-effort: a failed write is ignored and never
changes an exit code or an answer. The run that executes the checks writes it, never the `assay` that delegates to the
repo's devenv.

- Every line: `v` (the line format's version, `1`), `time` (UTC, RFC 3339), `source` (`guard`, `git-hook` or
  `check`), `repo` (the absolute path of the main checkout, from `git rev-parse --git-common-dir`), `agent` (the value
  of `ASSAY_AGENT`, or `null`).
- `check`: `mode` (`fast` or `full`), `only` (the check names given, as given; empty for all), `seconds`, `failed`
  (the failing checks' names) and `exit`.
- `guard`: `event` (`PreToolUse` or `Stop`), `tool` (the tool's name; `null` for `Stop`), `rule` (its name) and
  `decision` (`deny` or `block`). `repo` is the event's cwd's.
- `git-hook`: `hook` (`commit-msg` or `pre-push`) and `rule`.

```jsonl
{"v":1,"time":"2026-11-18T21:04:05Z","source":"check","repo":"/path/to/repo","agent":null,"mode":"fast","only":[],"seconds":0.42,"failed":["lint"],"exit":1}
{"v":1,"time":"2026-11-18T21:05:10Z","source":"guard","repo":"/path/to/repo","agent":"claude-code","event":"PreToolUse","tool":"Bash","rule":"no-clone","decision":"deny"}
{"v":1,"time":"2026-11-18T21:06:00Z","source":"git-hook","repo":"/path/to/repo","agent":"claude-code","hook":"pre-push","rule":"agent-branch"}
```

When `ASSAY_HITS_ROOTS` is set as well, a colon-separated list of absolute directories, only a repo whose main
checkout is one of them or under one writes a line; outside any repo, the guard's working directory (the event's cwd)
stands for it. Both sides are compared with symlinks resolved, and an empty or relative entry is no root. Every source
follows it: a throwaway repo in a temporary directory writes nothing, whatever runs there. With `ASSAY_HITS_ROOTS`
unset or empty, every repo writes, as before it existed: a machine that sets only `ASSAY_HITS_LOG` keeps logging
everything. The home-manager module sets it from `programs.assay.hits.roots`. To keep one run inside a root out of the
log, run it with `ASSAY_HITS_LOG` unset.

## Nightly collection

Set `programs.assay.collect.database` to an absolute SQLite path and
`programs.assay.collect.owners` to the owners to collect. `collect.root` defaults
to `~/git`. Create the database's parent directory first: the collector needs
write access and the Grafana reader needs search access and a readable database.
The module supplies `assay-collect.service` and its nightly user timer only when
the database is configured. The service can also be started on demand.

For a manual run, `ASSAY_COLLECT_OWNERS` is a JSON array of owner names and
`ASSAY_COLLECT_ROOT` overrides the Grove root. `assay collect --db FILE` fetches
each origin and replaces its landed-change history. It measures changed tips in
temporary archives, sequentially, allowing 30 minutes per repository. Inspect
`snapshots.error` for failed measurements. An archive does not contain `.git`,
submodule contents or smudged LFS objects. The collector never backfills.

`ASSAY_HITS_LOG` selects the hits log; one collector/database consumes a log.
Writers open the log for append and hold `flock` on it while writing a line, so
lines never interleave, however long. The collector stores every complete line
(`hits.repo` is `<owner>/<repo>` for a collected main checkout, NULL otherwise),
commits the rows with a cursor, then takes the same lock and cuts the imported
bytes from the log in place: the database is the durable copy. A trailing partial
line stays for the next run. A crash between the commit and the cut resumes at the
cursor; one after the cut is recognised by the digest of the imported bytes. Lines
that are not version 1 hits go to `hit_rejects` with a warning. Batches an earlier
collector renamed to `<log>.pending-<id>` are imported once and removed.
Writers from assay versions before this lock (a repo whose `devenv.lock` pins an
older assay) still append unlocked: their long lines can interleave and land in
`hit_rejects`, and a line they append while the collector cuts the log can be
lost. Move such repos to a current assay with `devenv update assay`.
`ASSAY_RULES` optionally names the machine's rule list for the inactive-check table.
The module supplies both paths to the service.

Point a Grafana `frser-sqlite-datasource` at the database, import
`share/assay/dashboard.json` from the package, then select that datasource.
The database uses rollback journaling. The raw-count schema is installed at
`share/assay/schema/collect.sql`; dashboard queries compute the ratios.

## License

[MIT](LICENSE)
