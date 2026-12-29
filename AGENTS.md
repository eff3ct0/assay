# assay

A repo's named checks, run the same way from pre-commit, `devenv test` and an agent's shell, and a machine's agent guard
and global git hooks: a bash CLI, with jq, awk and yq (`assay.sh`: `assay check`, `assay preset`, the built-in checks
that are its own code as `assay builtin <check>` (with the advisory comparison the languages' `osv-scanner` checks run,
`assay builtin osv-scanner`, Rust's advisories on the change, `assay builtin cargo-deny-advisories`, and the `mutation`
check Rust and TypeScript share, `assay builtin mutation`), `assay findings` over qlty, `assay new-code`, `assay rule new`, which
scaffolds an ast-grep rule, and the machine-level `assay guard` and `assay git-hook`, which read a rule list and match
command rules with ast-grep, and `assay collect`, the nightly collector, in Python under `collector/`, which fills the
SQLite database of `schema/collect.sql` that `dashboard.json`, a Grafana dashboard, charts), each language's preset,
every version of it (`preset/<language>/<version>/` and its development dependencies, `<version>.dependencies`, which
`preset/README.md` explains; today bash's, Python's, Scala's, TypeScript's and Rust's), the devenv module repos import
(`devenv/`, the
built-in checks in `devenv/defaults.nix`), the opt-in rule packs of ast-grep rules (`packs/`, none yet), the skills
agents load (`skills/`, `assay-rule` and `assay-property`), and a Nix flake (`nix/`) with the CLI's package, the
`findings` check's tools, qlty and radarlint, each pinned on purpose, the home-manager module that holds a machine's
rule list and installs the skills (`nix/home-manager.nix`) and the check builder that tests a rule list
(`nix/rules-check.nix`, running `nix/rules-check.sh`). `README.md` says how a repo and a machine use it,
`docs/adoption.md` how an existing repo adopts it, and `GLOSSARY.md` holds the vocabulary. assay adopts itself: its
`devenv.yaml` imports its own module by path (`imports: [ ./devenv ]`), so each change is checked by the version it
ships, and it carries bash's preset (`.shellcheckrc`, `.assay-preset.json`). Each change implements one of this repo's
GitHub issues: read it, and the specifications it links, before changing behaviour.

## Related repos

- Depends on: none.
- Used by, named generically on purpose (assay is public, and the repos that use it may be private):
  - the repos that import its devenv module through a devenv input `assay` (`imports: [ assay/devenv ]`). They rely
    on the module's options (`assay.checks.<name>`, `assay.coverage`, `assay.findings`, `assay.seed`, `assay.rulePacks`
    and the packs' names), the `ASSAY_CONFIG`, `ASSAY_SEED` and `ASSAY_DIR` variables, the pre-commit hook and
    `enterTest` it adds, the built-in checks and the checks it turns on for the languages they enable, with the tools
    they bring into the devenv (actionlint, ast-grep, gitleaks, oxfmt, qlty, radarlint; nixfmt, statix, deadnix, nixf;
    shellcheck, shfmt, bats, kcov, diff-cover; ruff, pyright, vulture, osv-scanner; scalafmt and sbt for Scala's checks,
    which require `build.sbt`; oxlint, with the tsgolint nixpkgs builds it with, for TypeScript's, on with
    `languages.javascript.enable`, which require `package.json` in `languages.javascript.directory` and run from it;
    cargo-shear, cargo-deny and cargo-llvm-cov for Rust's, which require `Cargo.toml` and the toolchain's `llvm-tools`
    component), the opt-in `mutation` check (`assay.checks.mutation.enable`, defined with Rust or JavaScript on, which
    brings cargo-mutants with Rust) and its output, Rust's test check's helper (`assay-cargo-test`, which fails on a
    proptest older than 1.7.0), Python's checks' reliance on the
    project's venv (pytest, coverage.py, Hypothesis, deptry, import-linter) and the helpers they run (`assay-pytest`,
    `assay-deptry`), TypeScript's checks' reliance on the project's `node_modules` (TypeScript 7, Vitest with
    `@vitest/coverage-v8`, fast-check, knip, dependency-cruiser) and the helpers they run (`assay-vitest`,
    `assay-depcruise`) and StrykerJS for TypeScript's `mutation`, the opt-in
    `tla` check (`assay.checks.tla.enable`, which brings tlaplus18) and its
    `tla/<Name>.cfg` layout, the `lean` check (`assay.checks.lean`, on with `languages.lean4.enable` or
    `assay.checks.lean.enable`, which brings Lean and bubblewrap), its `lean/` layout (a Lake package with
    `lakefile.*`, `lake-manifest.json`, `.gitignore` ignoring `/.lake`, a `vectors` executable), the link comments
    (`-- assay: abstracts <path>` in a proof module, `assay: proved in lean/<Module path>.lean` in each file it
    abstracts) and the vectors' format (`lean/vectors/<Name>.jsonl`, one compact `{"input": …, "output": …}` per line),
    the `statement changed:` lines of `assay check`'s header and the `statements_changed` key of `assay new-code`'s
    JSON, the `ast-grep` check's opt-in (`sgconfig.yml`) and its placeholder marker, the `.qlty/` that
    `assay findings` writes and excludes through `.git/info/exclude`, the presets `assay preset` writes into them and
    merges later versions of (TypeScript's into `languages.javascript.directory`), the development dependencies it adds
    with the project's package manager (uv, pnpm), the settings it sets in their manifest (Python's `[tool.uv]`
    `exclude-newer` cooldown, then `uv lock`), Rust's preset's `deny.toml` and `.cargo/config.toml` cooldown, the record
    `.assay-preset.json`, and the output and exit codes of `assay check` (`--list` marking fast and off checks),
    `assay preset`, `assay builtin`, `assay findings` and `assay rule new` (the paths it creates, the layout it writes).
    The snapshot metrics command `assay measure` uses the same check configuration and the devenv's analyzer tools
    (qlty, jscpd and scc; xmlstarlet reads Cobertura coverage);
  - Grafana readers, through `schema/collect.sql` and `dashboard.json` (SQLite datasource); the machine-level
    `assay collect` reads Grove checkouts and moves the hits log's lines into the database, cutting them from the log
    under the `flock` its writers hold. Home Manager configures its nightly user timer with
    `programs.assay.collect.{database,root,owners}`;
  - snapshot metrics consumers, through the JSON and exit codes of `assay measure` and its versioned contract,
    `schema/measure.json` (installed as `share/assay/schema/measure.json` in the Nix package);
  - home-manager configurations, through the package, `homeManagerModules.default` and `lib.rulesCheck`. They rely on
    the module's options (`programs.assay.enable`, `package`, `rules` with its rule format, `hits.roots`, the
    read-only `rulesFile`), the global git hooks it registers in `programs.git.settings`, the `ASSAY_HITS_LOG` and
    `ASSAY_HITS_ROOTS` it sets and the skills it links into `~/.claude/skills` and OpenCode's skills directory
    (`/assay-rule`, `/assay-property`); on
    `assay guard`'s answers in Claude Code's hook JSON (an adapter, such as an OpenCode plugin, builds the same JSON),
    and its exit 1 that fails open; on a `checks-fast` stop rule running `assay check --fast` through each adopted
    repo's devenv, under the rule's `timeout`, and reading that output's `FAIL` lines and rerun command; on
    `assay git-hook`'s exit codes and messages; on
    `lib.rulesCheck { pkgs, rules, assay }` and its examples' fixture; on `assay` re-executing itself through the
    repo's `devenv shell` when `ASSAY_CONFIG` is unset, and its exit 2 naming `docs/adoption.md` in a repo that has not
    adopted assay; and on the hits log's lines (`ASSAY_HITS_LOG`, `ASSAY_HITS_ROOTS`, `ASSAY_AGENT`).

## Run

- In this repo, or one that imports the module: `assay check [--fast] [--base <rev>] [<check>...]` or
  `assay check --list`, and `assay preset [<language>...]`, from the devenv (`devenv shell -- assay check`) or from
  outside it (plain `assay check`, or `nix run . -- check` here), which re-executes itself through `devenv shell`
  from the repo root.
- From this checkout without devenv: `ASSAY_CONFIG=<file> ./assay.sh check`, with git, jq and awk on the PATH;
  diff-cover for a check with `coverage`, and ast-grep and yq for the `ast-grep` check and `assay rule new`;
  python3 with jsonschema for `assay collect`, and flock for the hits log's lock.
  Python's `assay preset` also uses yq for TOML and uv when dependencies change; TypeScript's, pnpm. The config has the
  shape
  `devenv/module.nix` writes; `test/helpers.bash` builds one by hand.
- One built-in check alone: `assay builtin <check>` (its `exec`), and the advisories on the change in lockfiles:
  `assay builtin osv-scanner [--base <rev>] <lockfile>...` (osv-scanner on the PATH), and in `Cargo.lock`:
  `assay builtin cargo-deny-advisories [--base <rev>]` (cargo-deny); mutation testing on the change:
  `assay builtin mutation [--base <rev>] <language>...` (cargo-mutants for `rust`, the project's `stryker` for
  `typescript`); a change's new code as JSON:
  `assay new-code`; the analyzer's findings on the change: `assay findings [--base <rev>] [--sarif]`;
  an ast-grep rule's scaffold:
  `assay rule new <kebab-name> [--lang <lang>] [--from <file>:<line>[-<line>]]`.
- Collection: `assay collect --db FILE` runs outside devenv. See [nightly collection](README.md#nightly-collection)
  for owner selection, the hits log's retention and datasource setup.
- Snapshot metrics: `devenv shell -- assay measure` in an adopted repo or a directory extracted with `git archive`.
  It needs no base; see [the JSON contract and exit codes](README.md#assay-measure).
- The guard and the git hooks, from anywhere: `echo '<hook event>' | assay guard --rules <file>` and
  `assay git-hook --rules <file> <hook> [<git's arguments>]`, with ast-grep on the PATH too; `test/rules/example.json`
  is a rule list. `bash nix/rules-check.sh <file>` runs a rule list's examples, with `assay` on the PATH.
- A rule pack's tests: `ast-grep test -c packs/<name>/sgconfig.yml --skip-snapshot-tests` (`test/packs/demo` is the
  pack the tests turn on).
- `nix build .#assay` builds the CLI; `nix build .#qlty .#radarlint` the `findings` check's tools.

## Test

- `devenv test`: what CI runs (`.github/workflows/check.yml`): the pre-commit hooks over all files, then
  `assay check`: the built-in checks, and Nix's and bash's, which assay enables: nixfmt, statix, deadnix, nixf-tidy,
  shellcheck, shfmt, `nix flake check`, and `bats` over every tracked `.bats` file (`test/` and `test/devenv/`)
  under kcov, with coverage of the branch's new lines. It needs the network and takes about three minutes, plus a
  minute or more for each `lake check` that `test/lean.bats` runs on a tree it has not audited yet (two: the fixture's
  first run and the axiom audit's failures; its other tests that change `lean/` pass `lake check` through a stub).
  While working, `devenv shell -- assay check [--fast] [<check>...]`; `git commit` runs `assay check --fast`.
- `nix develop -c bats test`: the CLI against hand-written configurations in throwaway repos, with stubs for `devenv`,
  `uv`, `pnpm`, `osv-scanner`, `cargo-deny`, `cargo-mutants` and `stryker` (`test/stub/`); the base in `test/base.bats`, delegation in `test/delegate.bats`, the
  hits log
  in `test/hits.bats`, and `assay preset`, the `preset` check and the header line for a preset behind in `test/preset.bats`
  (with a synthetic later version of bash's preset), Python's preset, its development dependencies through the `uv`
  stub, the sections of other files that hold a tool's configuration and its settings in `pyproject.toml` (uv's
  cooldown) in `test/preset-python.bats`, TypeScript's preset, its directory and its development dependencies through
  the `pnpm` stub in `test/preset-typescript.bats`, Rust's preset in `test/preset-rust.bats`, Scala's preset
  and its `.scalafmt.conf` merges in `test/scala-preset.bats` (with a stub scalafmt), the advisory
  comparison in `test/osv-scanner.bats` (synthetic advisory records) and Rust's in `test/cargo-deny.bats`, the
  `mutation` check in `test/mutation.bats`, new code in `test/new-code.bats`, the guard in
  `test/guard.bats` (`checks-fast` through the `devenv` stub), the git hooks in `test/git-hook.bats`, and the check
  builder's script in `test/rules-check.bats`.
  The last three use `test/rules/example.json`, which `nix flake check` compares with the home-manager module's rendering
  of `test/rules/example.nix`; the check builder's script brings its own stand-in for devenv for `checks-fast`. Each
  built-in check that is assay's own code has a file of its own
  (`test/agents-md.bats`, `test/ast-grep.bats`, `test/commit-trailers.bats`, `test/gitleaks.bats`,
  `test/suppressions.bats`, `test/findings.bats`, with real qlty and radarlint over `test/fixtures/findings/`,
  `test/tla.bats`, with real TLC, and `test/lean.bats`, with real Lean over the bash fixture `test/fixtures/lean/`,
  skipped where Lean 4.35.0 or later, a C compiler or bubblewrap is missing, as in the dev shell), `assay rule new` in
  `test/rule-new.bats`, every rule pack's tests and shape in
  `test/packs.bats` (over `packs/` and `test/packs/`), the skills' text in `test/skills.bats`, the built-in checks as
  the module configures them in `test/builtin.bats`, from `test/defaults/*.json`, which `nix flake check` compares with
  the module's, coverage of new code in `test/coverage.bats` (real diff-cover), and the language checks' helpers
  (`devenv/bin`) in `test/defaults.bats` (real kcov, bats, shfmt, nixf, and pytest, coverage.py and Hypothesis; deptry,
  which the flake's nixpkgs lacks, and vitest, which no nixpkgs has, are fakes there). The tools it needs are
  `nix/test-tools.nix`, shared by the dev
  shell and the sandbox; the dev shell brings them from the flake's nixpkgs, older than the devenv's (oxfmt 0.45 against
  0.75, ast-grep 0.42 against 0.51): the suite passes with both. radarlint, which the module brings only to repos with
  Python or Scala, TLC, which it brings only to repos that turn the `tla` check on, and Lean with bubblewrap, only to
  repos that turn the `lean` check on, come from assay's own `devenv.nix` for the `bats` check. The fixture's own host
  test, `test/fixtures/lean/test/version.bats`, runs in the `bats` check like any other. New behaviour gets a test
  there.
- Collector regressions: `nix develop -c bats test/collect.bats test/hits.bats` uses disposable Grove checkouts,
  local remotes, a synthetic hits log and scratch SQLite databases.
- Snapshot metrics: `nix develop -c bats test/measure.bats` for the CLI and schema against synthetic archives, and
  `nix develop -c bats -f 'measure:' test/devenv/defaults.bats` for archived Nix and Bash fixtures in real devenv.
- `nix develop -c bats test/devenv`: the devenv module in throwaway repos that import a `git+file:` copy of this working
  tree, and assay's own adoption, through the `devenv` on the PATH (2.4.0 or later); the Nix and bash fixtures of the
  default checks in `test/devenv/defaults.bats`, bash's built by `assay preset bash`; Python's fixture in
  `test/devenv/python.bats`, built with `uv init --lib` and `assay preset python`, with the cooldown shown at work on a
  local index; the configured uv sync skipped
  until `pyproject.toml` exists in `test/devenv/uv-sync.bats`; a rule pack and `assay rule new` in
  `test/devenv/rules.bats`; the `tla` check off and turned on in `test/devenv/tla.bats`; the `lean` check off and
  turned on, the bash fixture passing `assay check` with `lean` and `bats`, and an older Lean, in
  `test/devenv/lean.bats`; and the Scala checks on a Scala 3 and sbt 2 fixture built by `assay preset scala`, each
  failing on its defect and printing its timings, in `test/devenv/scala.bats`; and TypeScript's fixture, built with
  `pnpm init` and `assay preset typescript` on the nixpkgs assay's `devenv.lock` pins (the flake's oxlint predates
  tsgolint 7), each check failing on its defect, at the root and in a `languages.javascript.directory`, with real pnpm,
  npm's registry and OSV, in `test/devenv/typescript.bats`, with its `mutation` on StrykerJS; and Rust's fixture,
  built with `cargo init --lib` and `assay preset rust` on a fixed rust-overlay toolchain with `llvm-tools`, each check
  failing on its defect, the advisory check on a RustSec advisory and `mutation` on a surviving mutant, with real
  crates.io and RustSec's database, in `test/devenv/rust.bats`. The Python fixture uses real uv, PyPI
  and OSV for the clean scan, so the suite needs the network and takes a few minutes.
- `nix develop -c shellcheck assay.sh nix/rules-check.sh test/*.bash test/devenv/*.bash test/stub/* devenv/bin/*`
- `nix flake check`: shellcheck, `bats test`, the CLI's build and installed schema, `qlty --version` with no network,
  the devenv module's
  evaluation against a stand-in for devenv's options (with `test/packs/` as its packs, and with the real
  `devenv/defaults.nix` and `packs/` too), and the home-manager module in a home built with the flake's `home-manager`
  input (its option checks, its git config driving a real commit, the skills it links, and `lib.rulesCheck` passing on
  the example list and failing on a broken one), in the sandbox. See `flake.nix` and `nix/checks.nix`. It does not
  run `test/devenv`.
- kcov is `nix/kcov.nix`: nixpkgs' kcov 43 with upstream's fix for ANSI-C quoted strings, without which bats 1.14
  loses all coverage after its first `run`. Drop the patch once nixpkgs' kcov has it.

Keep everything generic: no machine names, people, secrets backends or absolute paths outside test fixtures.
