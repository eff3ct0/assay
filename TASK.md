# Task: Rust's default checks and preset, and the `mutation` check (#9)

Removed once the last critic passes.

## Request, verbatim

The implementer role's ticket, from the orchestrator's tab:

> /mattpocock-skills:implement https://github.com/eff3ct0/assay/issues/9
>
> Before every heavy job (devenv test, nix flake check, nix build, bats/kcov, sbt, cargo, docker, each side of a
> critic's differential run) take a slot with `karakuri slot run -l "<ticket>: <what>" -- <cmd>` (it may wait: run it
> in the background), and put this rule in every critic or subagent brief that runs heavy commands.

The skill refuses model invocation. p3rkins chose the option "Desbloquear y arreglar (Recommended)", whose
description reads, verbatim: "Digo a las dos pestañas que implementen sin el skill, siguiendo los pasos del rol
(worktree, PR, crítico), y preparo un PR en karakuri para que fanout no mande un slash command". The other steps
(TDD where it fits, the closing comment, `karakuri done`) come from the implementer role.

The issue's body and comments are the specification: https://github.com/eff3ct0/assay/issues/9

Corrections from the orchestrator, verbatim:

- On TypeScript preset 1's `import fc from "fast-check"` (fast-check 5 has no default export), fixed in preset 2:
  "Noted, passed to p3rkins. Keep the fix in your TypeScript preset 2 as you describe and say it in the PR body; no
  other change outside #9."
- On two pre-existing red tests in `test/devenv/typescript.bats` ((1) the fast-check property fixture's same import;
  (2) the dependency-cruiser test expecting "dependency-cruiser read none of the TypeScript sources"): "(1) yes: fix
  that fixture's fast-check import in your branch, same cause as the preset 2 fix; say it in the PR body. (2) leave it:
  filed as https://github.com/eff3ct0/assay/issues/66; name it in the PR body as the known red bats test."

## Findings ("To verify")

- cargo-mutants 27.1 writes `mutants.out/outcomes.json`: `outcomes[].summary` is `Success` (baseline), `CaughtMutant`,
  `MissedMutant`, `Timeout`, `Unviable` or `Failure`; top-level counts `missed`, `caught`, `timeout`, `unviable`. Its exit
  code puts timeouts (3) before missed mutants (2), so the check reads the outcomes: `MissedMutant` fails, `Timeout`
  counts as caught, `Unviable` does not count. An empty `--in-diff` file exits 0 ("Diff file is empty").
- clippy 1.101: under `-F clippy::allow_attributes -F clippy::allow_attributes_without_reason`, a crate-level
  `#![allow(clippy::allow_attributes, ...)]` is E0453; the `#[allow]` that serde's derive and an external crate's
  `macro_rules!` emit are left alone; an unfulfilled `#[expect]` fails under `-D warnings`.
- proptest reads `PROPTEST_RNG_SEED` from 1.7.0 (absent from 1.6.0's source): the test check fails, naming the
  version, when `Cargo.lock` holds a proptest older than 1.7.0.
- Cargo 1.100 stabilized `registry.global-min-publish-age` (`.cargo/config.toml`, `"7 days"`); 1.101 holds a newer
  version back ("as of 7 days ago") and fails when nothing older fits; 1.99 (nixpkgs) warns "ignoring
  `registry.global-min-publish-age` without `-Zmin-publish-age`" and resolves as before. So Rust's preset 1 writes it.
- cargo-llvm-cov 0.9.1 writes absolute `SF:` paths, which diff-cover relativizes; an uncalled file shows at 0 hits.
- StrykerJS 10.3 runs with a configuration outside the project (`stryker run <file>`) once it names
  `@stryker-mutator/vitest-runner` in `plugins` (pnpm's layout hides it otherwise); `mutate` takes `file:first-last`;
  its JSON report's statuses are `Killed`, `Survived`, `NoCoverage`, `Timeout`, `CompileError`, `RuntimeError`,
  `Ignored`.
- A `Cargo.toml` with no target fails cargo fmt, cargo-shear (exit 2), clippy, cargo-llvm-cov and cargo-deny.

## Decisions

- Checks, each `requires = "Cargo.toml"`: `cargo-fmt` and `cargo-shear` fast; `clippy`, `cargo-deny` (licenses, bans,
  sources, with `--allow license-not-encountered`), `cargo-deny-advisories` (`assay builtin cargo-deny-advisories`) and
  `cargo-test` (`assay-cargo-test` under cargo-llvm-cov, LCOV at `$ASSAY_DIR/cargo-test/lcov.info`) full. Every cargo
  command passes `--workspace` (`cargo fmt --all`), so that `default-members` never leaves a crate unchecked.
- Advisories on the change: cargo-deny's JSON diagnostics that carry an advisory, at severity error, each failing
  unless its crate's name and version are in `Cargo.lock` at the base.
- `mutation`: defined in `devenv/defaults.nix` when Rust or JavaScript is on, off by default, `exec` =
  `assay builtin mutation <language>...` (rust, typescript), one function per language over `change_diff`. Rust:
  `cargo mutants --workspace --in-diff <diff> -o $ASSAY_DIR/mutation-rust`. TypeScript: StrykerJS with a generated
  configuration under `$ASSAY_DIR`, `mutate` = the change's line ranges of the project's sources (tests, `*.d.ts` and
  configuration files left out); `Survived` and `NoCoverage` fail, `Timeout` caught, errors do not count.
- StrykerJS reaches a TypeScript repo through TypeScript's preset version 2: version 1 plus
  `@stryker-mutator/core` and `@stryker-mutator/vitest-runner` "when mutation is on".
- Rust's preset 1: `deny.toml` (the issue's table) and `.cargo/config.toml` (`[registry] global-min-publish-age =
  "7 days"`). `preset_reads`: `deny.toml .deny.toml .cargo/deny.toml`; `.cargo/config .cargo/config.toml`.

## Remaining steps

Done: module (`devenv/languages/rust.nix`, `devenv/languages/mutation.nix`), `assay.sh` (Rust preset,
`builtin cargo-deny-advisories`, `builtin mutation`), `assay-cargo-test`, presets `rust/1` and `typescript/2` (with the
fast-check fix), stub bats tests, `test/devenv/rust.bats` (8/8), `test/devenv/typescript.bats` (10/11: only the
dependency-cruiser test, #66, stays red, as the orchestrator said; leave it), docs, `nix flake check`, 100% coverage of
new lines on kcov's report, pull request (its body names the fast-check fix and #66).

1. The first critic (critic-1798550166) failed Done (no pull request yet) and Resume (this file lacked the corrections
   above). Fixed; a recheck critic checks exactly those two failures and the fix's diff.
2. Git notes under refs/notes/critic for each verdict; closing comment on #9 with the verdicts as they came; remove
   this file; `karakuri done`.
