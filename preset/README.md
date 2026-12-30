# Presets

A language's **preset** is the configuration files and development dependencies its default checks need in a repo.
assay holds every version of each language's preset here; `assay preset` writes the pinned one into a repo, which owns
the files from then on, and merges later versions in ([README.md](../README.md#assay-preset)).

## Layout

- `preset/<language>/<version>/` holds every file of that version, at the path it takes in the repo, from the repo
  root. The language is assay's name for it, the one `.assay-preset.json` records (`bash`, enabled in devenv with
  `languages.shell.enable`).
- `preset/<language>/<version>.dependencies`, beside it, holds the version's development dependencies, when it has
  any: one per line, as the language's package manager adds it (`pytest`, `pytest>=9`, `typescript@7`), optionally
  followed by `when <check> is on` for one only that check needs; a line starting with `#` is a comment. `assay preset`
  adds them with the project's package manager (`preset_manager` in `assay.sh`: uv for Python, pnpm for TypeScript),
  never by editing a manifest itself.
- `preset/<language>/<version>.manifest.toml`, beside it, holds the keys the version sets in the project's manifest
  (`pyproject.toml` for Python), when it sets any: a TOML fragment, each value that is not a table one setting
  (`[tool.uv]` `exclude-newer = "7 days"`). `assay preset` merges each one three ways, the recorded version's value as
  the base: a key the manifest lacks, or holds at the base's value, is set, then the package manager locks the project
  with it (`uv lock`), before any dependency is added; one the repo holds at another value is kept and shown; one a
  later version drops stays. assay writes a key on its own line, in place of the key's line, under the table's header
  line, or in a new table at the manifest's end (also when only the headers of its subtables, such as
  `[tool.uv.sources]`, declare it), and checks that the manifest then reads as before with that key set; where it
  cannot (the table written with dotted keys, a value over several lines), it shows the key for a person to set. A
  root `uv.toml`, which uv reads in place of `[tool.uv]`, stands for that table: a key it lacks is shown, never
  written.
- The highest version is the pinned one: what a repo gets from the version of assay its `devenv.lock` pins.
- Every version stays, so that a repo at any of them merges the pinned one in three ways, with its recorded version
  as the base, without network.
- Nix has no preset: its tools need no configuration.

## What a preset holds

A preset holds what the tool checks (which rules, how strict, licenses, boundaries), while a default check's command
holds what makes the tool a check and assay's policy.

How strict: everything a tool offers that finds defects, and nothing that only enforces a style choice the formatter
or another check already makes. Where a language's strictness can only live in its project file, the preset keeps the
tool's defaults.

## When a preset applies, and where it writes

- `assay preset` with no language takes every language the repo's devenv enables whose preset applies; the `preset`
  check fails while such a language is missing from the record.
- bash's applies once the repo tracks a shell script, as `shfmt -f` finds them (by extension or shebang). Its files
  go at the repo root, since shellcheck reads `.shellcheckrc` from each script's directory upward.
- Python's applies once `pyproject.toml` is at the root. Its files go at the root, where the tools run from.
- Scala's applies once `build.sbt` is at the root (tracked, or untracked and not ignored, as its checks' `requires`
  finds it). Its files go at the root, where sbt and scalafmt read them.
- Rust's applies once `Cargo.toml` is at the root, the same way. Its files go at the root, where cargo-deny reads
  `deny.toml` and cargo `.cargo/config.toml`.
- TypeScript's is JavaScript's (`languages.javascript.enable`), and applies once `package.json` is in
  `languages.javascript.directory`, the same way. Its files go there, where the tools run from and pnpm, tsgolint,
  Vitest and oxfmt (through its nested lookup, from the root) read them; the module passes the directory to
  `assay preset` in the configuration's `presetDirectories`.
- A tool may read its configuration from elsewhere than the preset's file: another file first (shellcheck reads
  `shellcheckrc` where a directory has no `.shellcheckrc`; ruff reads `.ruff.toml` before `ruff.toml`), or a section of a
  file of another format (`[tool.ruff]`, `[tool.pyright]` or `[tool.coverage]` in `pyproject.toml`, `[coverage:*]` in
  `setup.cfg` or `tox.ini`). When the repo has one, it is the tool's: the preset writes no file of its own beside it,
  which would silently replace it. Another file of the same format is merged into and shown as the preset's own would
  be; a section, which neither can take, is shown the preset's file, or its change between two versions, to fold in by
  hand. `preset_reads` in `assay.sh` lists them, in each tool's order.

## Raising a version

1. Copy `preset/<language>/<N>/` to `<N + 1>/`, and `<N>.dependencies` and `<N>.manifest.toml` to
   `<N + 1>.dependencies` and `<N + 1>.manifest.toml` when there are, and make the change there. Never edit a version that has shipped: repos recorded at it merge from it.
2. A file the new version drops stays in the repos that have it, which own it.
3. The fixtures of `test/devenv/defaults.bats`, `test/devenv/python.bats`, `test/devenv/scala.bats` and
   `test/devenv/typescript.bats` and `test/devenv/rust.bats` are built from the pinned version by `assay preset`, so
   assay's own tests prove what
   repos receive; adjust them with the change.
4. A dependency the new version drops is removed from the projects that have it; one whose spec it changes is
   upgraded. For uv, direct version clauses are intersected and the project's extras kept. Where the change cannot
   safely update the existing requirement (such as marker variants), resolve it in `pyproject.toml` and rerun.
5. Repos take it with `assay preset`, which the weekly update runs. Until then, `assay check`'s header lists the
   language as behind; a version behind fails nothing.

## bash

Version 1:

- `.shellcheckrc`: `enable=check-extra-masked-returns,check-set-e-suppressed,check-unassigned-uppercase`, the
  optional checks that find defects rather than set style.
- No `.editorconfig`: shfmt keeps its defaults (tabs).

## Python

Version 1:

- `ruff.toml`: `select = ["ALL"]` under `[lint]`, every rule ruff has; `ignore`: `D` (docstrings), `C90` and `PLR09`
  (pylint's PLR0904 to PLR0917: complexity's one source is qlty's smells), `COM812`, `ISC001` and `E501` (what the
  formatter decides), `CPY` and `TD`. In tests (`test_*.py`, `*_test.py`, `tests/`, `conftest.py`), `S101` and
  `PLR2004` are allowed. A `tests/` directory needs an `__init__.py`: ruff's `INP001` fails a file of an implicit
  namespace package.
- `pyrightconfig.json`: `typeCheckingMode: "strict"`, and `reportUnnecessaryTypeIgnoreComment: "error"`, which strict
  leaves off and no flag sets.
- `.coveragerc`: `[run] omit` of `.venv/*` and `.devenv/*`, and `[report] include_namespace_packages = true`, without
  which a `src/` layout (`uv init --lib`) leaves the files no test loads out of the report. (It is a `[report]`
  option: under `[run]`, coverage.py warns that it does not know it.)
- `conftest.py`, at the root: registers Hypothesis's `explore` profile, for many more cases than a run of
  `assay check` tries, `ASSAY_CASES` of them when it is set: `ASSAY_CASES=10000 pytest --hypothesis-profile=explore`.
  The test check passes `--hypothesis-profile=ci`, Hypothesis's own.
- Development dependencies (`1.dependencies`), through `uv add --dev` into `[dependency-groups] dev`: `pytest`,
  `coverage`, `hypothesis`, `deptry`; and `import-linter` while the `import-linter` check is on.

Version 2 is version 1 with a release-age cooldown for uv:

- `pyproject.toml`'s `[tool.uv]` gains `exclude-newer = "7 days"` (`2.manifest.toml`): uv resolves no version published
  less than seven days ago, which keeps a fresh malicious release, or a package registered under a name agents tend to
  invent, out of the lockfile the day it appears. uv 0.9.17 or later reads a duration there. `uv.lock` records it as a
  span, `exclude-newer-span = "P7D"` under `[options]`, with no date, so `uv lock --check` passes from one day to the
  next. The [README](../README.md#python-and-uvs-release-age-cooldown) shows the per-package override.
- A requirement whose lower bound is a release younger than seven days (what `uv add` writes the day a package is
  released) cannot lock under the cooldown: `assay preset` then puts `pyproject.toml` back and exits 2 with uv's
  message, which names the cutoff. Lower the bound, let the package through with `exclude-newer-package`, or retry once
  the release is seven days old.
- Files and dependencies are version 1's.

## Scala

Version 1 applies with `languages.scala.enable` and a root `build.sbt`. The project keeps its own sbt pin and test
framework. `project/plugins.sbt` pins the four sbt 2 plugins; `lint.sbt` enables SemanticDB and WartRemover's unsafe
set. DisableSyntax also rejects `finalize` overrides and `final val` definitions (inlined constants can leave
downstream bytecode stale). It does not repeat the compiler's unused checks.

`assay preset scala` fills `.scalafmt.conf` from `scalafmt --version`, and exits 2 before writing any file when scalafmt
is not on the PATH. Its `# assay preset base:` comment records the version assay last filled in. A merge keeps both
version lines out of the text merge: it merges the two templates as they are against the project's file with those
lines turned back into the template's placeholder, so an edit next to them never conflicts, then writes today's CLI
on the stamp and, on `version`, today's CLI when the project's `version` is still the stamp's, else the project's own.
When only the CLI changes, update `version` as the fast check directs. A mismatch stops at scalafmt's version check,
before it can invoke the downloading runner.

`test/devenv/scala.bats` prints timings. On the Scala 3.10.1 fixture (sbt 2.0.12, scalafmt 3.11.5, warm dependencies),
scalafmt took 0.50 s, within the fast set's 5 s budget. Compilation took 4.63 s, scalafix 3.05 s, and tests with
coverage 5.89 s (5.88 s on repeat). A later run on a machine shared with other heavy jobs, after scalafmt began
receiving every file git sees in one argument file, measured scalafmt at 0.65 to 1.24 s, still within budget,
compilation at 7.17 s, scalafix at 3.47 s and tests with coverage at 6.09 to 10.10 s. The coverage run uses an in-memory task cache: after `clean`, restoring instrumented
classes alone cannot restore their scoverage metadata. It runs `testFull` and maps each Cobertura class through the
report's real source roots before diff-cover measures it.

## TypeScript

Version 1 applies with `languages.javascript.enable` and `package.json` in `languages.javascript.directory`, and
writes there.

- `tsconfig.json`: `strict`, `noUncheckedIndexedAccess`, `exactOptionalPropertyTypes`, `noImplicitOverride`,
  `noImplicitReturns`, `noFallthroughCasesInSwitch`, `allowUnreachableCode: false`, `isolatedModules`,
  `verbatimModuleSyntax`, `forceConsistentCasingInFileNames`, `skipLibCheck`, `module: nodenext`, and
  `types: ["node"]`: TypeScript 7 includes no `@types` package by itself, and `vitest.setup.ts` reads `process.env`.
  It uses none of the options TypeScript 7 dropped (`baseUrl`).
- `.oxlintrc.json`: Oxlint's `correctness` and `suspicious` categories at `error` on every file, in place of
  eslint-plugin-sonarjs's rules (complexity is qlty's smells), without `no-underscore-dangle`, a naming rule that
  would fail the `_` of an unused parameter; and on TypeScript files the rules of typescript-eslint's
  `strictTypeChecked` (8.74) that Oxlint has, all but `no-unsafe-class-instance-assignment`, with its options, and the
  four that its `eslint-recommended` turns on for TypeScript (`no-var`, `prefer-const`, `prefer-rest-params`,
  `prefer-spread`). The type-aware ones run only in the `oxlint-type-aware` check. No stylistic rule.
- `vitest.config.ts`: names `vitest.setup.ts` in `setupFiles`.
- `vitest.setup.ts`: `fc.configureGlobal` with `seed` from `ASSAY_SEED` and `numRuns` from `ASSAY_CASES`, each when it
  is set.
- `.oxfmtrc.json`: `{ "sortPackageJson": false }` only: oxfmt sorts `package.json`'s keys by default, while pnpm,
  `npm pkg` and `assay preset` append sections at the end.
- `pnpm-workspace.yaml`: `minimumReleaseAge: 10080` and an empty `allowBuilds`
  ([the cooldown](../README.md#typescript-and-pnpms-release-age-cooldown)).
- Development dependencies (`1.dependencies`), through `pnpm add -D` into `devDependencies`: `typescript@7`,
  `vitest`, `@vitest/coverage-v8`, `knip`, `fast-check`, `@types/node`; and `dependency-cruiser` while the
  `dependency-cruiser` check is on. `oxlint-tsgolint` is not one: nixpkgs' oxlint brings the tsgolint it is built with,
  and knip, which knows oxlint only as a dependency, would report it unused. No knip configuration.

Every file is formatted as oxfmt formats it, and the `oxfmt` check passes over them in the fixture.

`test/devenv/typescript.bats` builds the fixture from `pnpm init` and the preset. Measured once on the fixture with its
module and test (hyperfine, 10 runs, warm), the type-aware check took 0.11 s (oxlint 1.91, tsgolint 7.0.2006), where
ESLint 10.15 with typescript-eslint 8.74's `strictTypeChecked` and `projectService` took 0.92 s and `tsc --noEmit`
(TypeScript 6.0.3, the newest typescript-eslint takes) 0.48 s: 1.40 s for the two checks it replaces.

Version 2 is version 1 with StrykerJS for the `mutation` check: `2.dependencies` adds `@stryker-mutator/core` and
`@stryker-mutator/vitest-runner` while that check is on ([README](../README.md#mutation-testing-on-the-change)). Its
`vitest.setup.ts` imports fast-check as a namespace (`import * as fc`): fast-check 5 has no default export, so version
1's `import fc from "fast-check"` fails every test file once pnpm resolves fast-check 5. The other files and
dependencies are version 1's; a repo at version 1 takes version 2 by merging that one line.

## Rust

Version 1 applies with `languages.rust.enable` and a root `Cargo.toml`.

- `deny.toml`: cargo-deny's `[licenses] allow` of MIT, Apache-2.0, Apache-2.0 WITH LLVM-exception, BSD-2-Clause,
  BSD-3-Clause, ISC, Unicode-3.0 and Zlib; `[licenses.private] ignore = true`, so that an unpublished crate
  (`publish = false`) with no `license` passes; `[sources] unknown-registry` and `unknown-git` `deny`. Bans keep
  cargo-deny's defaults. Advisories are the command's business: the `cargo-deny-advisories` check holds them on the
  change.
- `.cargo/config.toml`: `[registry] global-min-publish-age = "7 days"`, cargo's release-age cooldown (cargo 1.100 or
  later; [README](../README.md#rust-and-cargos-release-age-cooldown)).
- Nothing else: no `clippy.toml` (its `disallowed-*` lists come from corrections), no `rustfmt.toml` (rustfmt's
  defaults), no `[lints]` in `Cargo.toml`, which the repo tightens when a correction asks.
- No development dependency: an unused proptest would fail cargo-shear. The `assay-property` skill adds proptest with a
  repo's first property.

`test/devenv/rust.bats` builds the fixture from `cargo init --lib` (unpublished) and the preset, on the `rust`
template's toolchain file at a fixed version, and proves each check failing on its defect and passing on its fix.
