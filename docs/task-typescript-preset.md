# Task: TypeScript's default checks and preset (assay#8)

Remove this file once the last critic passes.

## The request, verbatim

> Your job: implement eff3ct0/assay#8, "TypeScript's default checks and preset". Read the issue and its comments in
> full: the issue is the spec (its checks, its preset table, its "To decide" and "To verify" sections, which you check
> against the tools' real behaviour before relying on them), and the last comment records the triage. Open a pull
> request that says `Closes #8` and leave it ready for p3rkins. Do not merge it.
>
> What p3rkins was shown, verbatim: «| **#8** Checks y preset de TypeScript | Los checks del lenguaje (oxlint con
> tipos, knip, Vitest con cobertura, osv-scanner) y su preset, con su propio cooldown (`minimumReleaseAge`). |
> **`ready-for-agent`, prioridad alta.** Es grande, pero es lo que permite adoptar assay en fixco, wedr y kitesg. |»
> p3rkins's answers, verbatim: «vale a todo, fusiona #102 y lanza #38», after which this ticket was to start as soon
> as one of the running agents finished.
>
> From `~/git/eff3ct0/assay`, `grove wt new agent/typescript-preset` and work in the worktree it prints. Read
> `AGENTS.md`, `README.md`, `GLOSSARY.md` and `preset/README.md` first, and the Python and Scala presets as the models
> this one follows (assay#49 and #50 made them). This is a large change: commit a task document to the branch as
> `~/git/CLAUDE.md`'s Resume test asks, and keep it current. Other agents work assay#36 (`suppressions`) and assay#38
> (Python's preset cooldown) in parallel on their own branches; if you touch the same files, rebase on whichever lands
> first. Prove it on a TypeScript fixture built from the preset, as the issue says; do not change eff3ct0/fixco or any
> other adopting repo.
>
> Rules that hold: follow `~/git/CLAUDE.md` and the repo's `AGENTS.md` in full, including "Finishing a change"
> (Resume test, Critic and After the critic); whatever the last critic round leaves failing stays open, recorded in a
> commit message on the branch and in a PR comment. p3rkins, verbatim: «si algun agente necesita preguntarme algo, que
> haga lo que recomiende»: take the recommended option, record it and why in the pull request, and carry on. Never
> merge; never push to main. No `Co-Authored-By` or agent attribution. Safety limits for scripts (p3rkins, verbatim):
> "scripts con set -euo pipefail; toda ruta que se borre o cambie de permisos usa ${VAR:?} y está dentro de un
> directorio creado con mktemp -d; nada de rm ni chmod -R sobre una ruta calculada sin comprobar antes que empieza por
> ese directorio." Throwaway repos run with `ASSAY_HITS_LOG` unset and `GIT_CONFIG_GLOBAL=/dev/null`. Heavy jobs go
> through `agent-slot run -l "assay#8: <what>" -- <cmd>`. Stay on this ticket.

Later, from the coordinator, verbatim:

> p3rkins respondió «vale a todo» a esta propuesta para #62: «Revisión corta de 05cb9e8 y explicar el pin de pnpm en
> el README (lo recomiendo)». Así que: 1) añade al README la explicación del pin de pnpm que recomendaste (por qué
> falla con el cooldown de 7 días un proyecto recién hecho con pnpm init, y cómo salir de ello), commit y push; 2)
> lanza un crítico nuevo, con todo lo que pide el item Critic de ~/git/CLAUDE.md, que revise solo 05cb9e8 y el commit
> del README; 3) si pasa, quita el documento de tarea de la rama; si algo falla, no hay más rondas: regístralo en un
> commit y repórtalo como decisión abierta. No fusiones. Informe final en español, con el veredicto del crítico tal
> cual.

Then p3rkins, verbatim, on the last critic's two failures: «arregla los fallos 1 y 2 como recomiendas». And from
the coordinator, verbatim:

> p3rkins respondió «vale a todo» a esta propuesta: «arreglar los fallos 1 y 2 … Después, un crítico que revise ese
> arreglo y la resolución del rebase». Si el crítico en marcha no cubre la resolución de conflictos del rebase sobre
> #61 (la que ningún crítico ha revisado), inclúyela en esta ronda. No fusiones; informe final en español con el
> veredicto tal cual.

The spec is issue #8 (`gh issue view 8 --comments`, and its body with `gh issue view 8`).

## Facts checked against the tools (2026-12-04)

devenv-nixpkgs rolling as `devenv.lock` pins it: Node 24.22.2, pnpm 12.9.0, oxlint 1.91.0 (its wrapper puts nixpkgs'
tsgolint 7.0.2006 on its PATH), oxfmt 0.75.0, osv-scanner 2.7.0. npm: typescript 7.0.2, oxlint-tsgolint 7.0.2009,
vitest 5.1.2, knip 6.48.0 (6.51.1 held back by the cooldown), fast-check 4.11.0, @types/node 26.

- oxlint finds tsgolint in `node_modules/.bin` relative to its working directory first, else on its PATH (nixpkgs'
  wrapper's). Type-aware lint and `--type-check` work with nixpkgs' oxlint and nixpkgs' tsgolint alone.
- `--type-check` reports TS diagnostics (TS2322, TS2578 for an unused `@ts-expect-error`); an unused
  `oxlint-disable-next-line` fails with `--report-unused-disable-directives-severity=error`. Type-aware rules default
  to warnings: `--deny-warnings` makes them fail.
- A tree with nothing to lint: "No files found to lint", exit 1, unless `--no-error-on-unmatched-pattern`. TS18003 is
  never reported.
- knip, with `oxlint-tsgolint` a development dependency and oxlint not one, reports `oxlint-tsgolint` as an unused
  devDependency (exit 1) on the preset's own tree.
- TypeScript 7 defaults `types` to `[]`: `process` in `vitest.setup.ts` needs `@types/node` and `"types": ["node"]`.
  Vitest maps `import.meta.env` to `process.env` at run time, but without types for it.
- Vitest with `--coverage.include='**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}'` lists a file no test imports; its default
  exclude leaves out test files, `vitest.config.ts` and the setup file, not `knip.config.ts`. LCOV paths are relative
  to Vitest's root.
- pnpm 12 reads `minimumReleaseAge` and `allowBuilds` from `pnpm-workspace.yaml` (`pnpm config list`). `pnpm init`
  pins the newest pnpm in `packageManager` and `devEngines.packageManager` (`onFail: download`); with the cooldown,
  every pnpm command then fails while that pnpm is younger than seven days (`ERR_PNPM_NO_MATURE_MATCHING_VERSION`).
  `pmOnFail: ignore` would avoid it.
- oxfmt's nested lookup gives `frontend/.oxfmtrc.json` to `frontend/package.json` when run from the root.

## Decisions (each goes in the PR)

1. `oxlint-tsgolint` is not a development dependency: nixpkgs' oxlint brings the tsgolint it was built with, and as a
   dependency knip fails the preset's own tree on it. `@types/node` takes its place (six dependencies still), with
   `"types": ["node"]` in `tsconfig.json`.
2. "To decide", what replaces eslint-plugin-sonarjs: Oxlint's `correctness` and `suspicious` categories at `error`
   (without `no-underscore-dangle`); complexity stays qlty's smells.
3. `.oxlintrc.json`: the categories above, and on TypeScript files the rules of typescript-eslint 8.74's
   `strictTypeChecked` that Oxlint has (all but `no-unsafe-class-instance-assignment`), with its options, plus
   eslint-recommended's TypeScript overrides (`no-var`, `prefer-const`, `prefer-rest-params`, `prefer-spread`).
4. The checks follow `languages.javascript.directory`: each requires `<dir>/package.json` and runs from `<dir>`
   (osv from the root on `<dir>/pnpm-lock.yaml`), and `assay preset typescript` writes there; the module passes the
   directory in the config's `presetDirectories`. The preset applies with `languages.javascript.enable` (the config's
   language `javascript` takes the preset `typescript`; `typescript` alone takes none).
5. Names: `oxlint`, `knip`, `dependency-cruiser` (off) fast; `oxlint-type-aware`, `vitest` (coverage),
   `osv-scanner-typescript` full (Python's is `osv-scanner`: one attrset).
6. `assay preset` writes a language's files before its dependencies, so that `pnpm-workspace.yaml`'s cooldown holds
   for the preset's own `pnpm add -D`; a package manager failure removes the files the run wrote for that language.
7. The preset's `pnpm-workspace.yaml` keeps the issue's two keys; `pnpm init`'s pin of the newest pnpm is documented
   (README), and the fixture drops it, as the adopting repos have none.
8. pnpm upgrades: a preset spec `<name>@<major>` leaves a `devDependencies` range within that major alone, upgrades
   one outside it, and is refused for a package in the project's own `dependencies` or `optionalDependencies` (or
   only in `peerDependencies`); a `peerDependencies` range beside a `devDependencies` one is left alone. `pnpm remove`
   deletes a package from every list, so it runs only on a package `devDependencies` alone holds.
9. The fixture uses the nixpkgs of assay's `devenv.lock` (devenv-nixpkgs), not the flake's, whose oxlint 1.65 has
   tsgolint 0.23.

Timing, once (hyperfine, 10 runs, the fixture with one module and one test): `oxlint-type-aware` 0.113 s; ESLint 10.15
with typescript-eslint 8.74 `strictTypeChecked` 0.917 s plus `tsc --noEmit` (TypeScript 6.0.3) 0.478 s = 1.401 s.

## Remaining steps

- [x] Implementation, tests, docs; `nix flake check` and `bats test/devenv/typescript.bats` green.
- [x] Critic (Done failed: dev-plus-peer refused; `pnpm init`'s pin), fix `4161a67`, recheck (the last round): the
      first fixed, the pin kept open with its reason, and the fix found to drop a package also in `dependencies`.
- [x] That regression fixed after the last round (refused again, test added): not checked by a critic.
- [x] p3rkins, through the coordinator, answered «vale a todo» to «Revisión corta de 05cb9e8 y explicar el pin de
      pnpm en el README (lo recomiendo)»: README's "A project fresh from `pnpm init`" explains the pin (decision 7
      stands).
- [x] Rebased on main after #61 (assay#38, Python's uv cooldown) landed: `assay preset` now runs a language's
      settings, then its files, then its dependencies. 05cb9e8 is `2bd9dcb` after the rebase.
- [x] One critic on `2bd9dcb` and the README commit `6edf917` (the last round): `6edf917` passes; `2bd9dcb` fails
      Done (Resume, Verbatim and Differential pass). Open for p3rkins, unfixed, as the rules leave no more rounds.
- [x] p3rkins, verbatim: «arregla los fallos 1 y 2 como recomiendas». Both fixed: a package in `peerDependencies` is
      never removed (test added), and README's two sentences corrected, checked against pnpm 12.9.0.
- [ ] One critic on that fix (`a741e82`) and on the rebase's conflict resolution (`git range-diff 44ee074..05cb9e8
      b1098d1..2bd9dcb`). It passes: remove this file. It fails: record it in a commit and report it to p3rkins.
