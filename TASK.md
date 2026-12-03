# Task: Lean proofs of code in any language, and the `lean` check (#33)

## Request, verbatim

Work https://github.com/eff3ct0/assay/issues/33, a sub-issue of the map https://github.com/eff3ct0/nixos-config/issues/70,
until it has a pull request ready for p3rkins.

p3rkins's request, verbatim: «vale pues despliega agentes en herdr para que terminen de trabajar todas las tareas que
faltan.»

1. Read the issue with its comments (decisions p3rkins took are in its latest comments and bind you), the specs it
   links, and the repo's AGENTS.md.
2. Worktree: `grove wt new agent/<topic>` from the repo's main checkout.
3. Any decision not already taken by p3rkins: take it yourself with your recommendation, without waiting, and record
   it in the commit message and the PR.
4. Follow ~/git/CLAUDE.md to the end, including "Finishing a change" (critic, then one recheck). Commit and push. Open
   a pull request whose body says "Closes https://github.com/eff3ct0/assay/issues/33"; never merge it. If a failure
   stays open after the recheck, record it in a commit on the branch and in the PR as an open decision.
5. Note from the orchestrator, verbatim, for every critic or subagent that runs scripts: «Nota del orquestador, por un
   incidente de hoy (un crítico borró /run/user/1000): cuando lances un crítico o cualquier subagente que ejecute
   scripts, pon en su brief estos límites: scripts con set -euo pipefail; toda ruta que se borre o cambie de permisos
   usa ${VAR:?} y está dentro de un directorio creado con mktemp -d; nada de rm ni chmod -R sobre una ruta calculada
   sin comprobar antes que empieza por ese directorio. Tú también, y sigue con lo tuyo.»
6. Heavy jobs share the machine: before every heavy job (devenv test, nix flake check, nix build, lake build,
   bats/kcov, docker, and each side of a critic's differential run) take a slot with
   `~/.local/state/agent-slots/slot run -l "<ticket>: <what>" -- <cmd>` (it may wait; run it in the background), and
   put this rule in every critic or subagent brief that runs heavy commands.
7. Stay on this ticket: other agents work the other tickets of the map in parallel. Talk to p3rkins in Spanish.

The issue's body is the spec (`gh issue view 33 --repo eff3ct0/assay`).

## Decisions taken (not in the issue)

- **`lake check`'s pass is kept** in `lean/.lake/assay-check`, keyed by Lean's version and the content of the files
  git sees under `lean/` but `lean/vectors/`: its kernel replay takes a minute or more for any package (it replays
  Lean's core: `leanchecker` alone, ~60-80 s of one CPU), so without it the "under a minute warm" criterion cannot
  hold. A run with the same key prints the kept output, so a cold and a warm run give the same log.
- **Statements are compared as text** (the issue's first cut): `theorem`/`lemma` `<name>` up to the first `:=`,
  comments out, whitespace collapsed, keyed `<Module>.<name>`. Not `lake comparator`, which needs a challenge module
  and a sandboxed build of the base.
- **Changed statements report only** (the issue's default, under "To decide"), and `lake check` runs without
  `--paranoid` (the external kernels add time and are not all in nixpkgs' lean4).
- **`assay new-code`'s JSON** gains a top-level `statements_changed` key only when a statement changed, so its output
  is unchanged otherwise.
- **The vectors executable is not a default target**: `lake check` audits the library alone, and the module of a
  reference imports no `Lean` (the `vectors` executable does, for `Lean.Json`), so the audit replays only `Init`.
- **The vectors are compared byte for byte**, as the issue says; Lean's `Json.compress` changing between releases
  shows as stale files, fixed by regenerating.
- Lake's progress and trace lines are left out of the check's log (they say "Built" on one run, "Replayed" on the
  next, with timings); `lake check`'s "Uses axioms:" list is sorted (its order varies).
- CI: Ubuntu runners restrict unprivileged user namespaces through AppArmor, which bubblewrap needs; the workflow
  lifts the restriction before `devenv test`.

## Remaining steps

- [x] `assay builtin lean`, the statements report, the module's `lean` check, the fixture `test/fixtures/lean/`.
- [x] `test/lean.bats` green with the real Lean (devenv); `test/devenv/lean.bats`; `--list` expectations
      (`test/builtin.bats`, `test/devenv/module.bats`); `test/skills.bats`.
- [x] Docs: README (properties section, built-in checks, `assay builtin`), GLOSSARY (Reference, Conformance vectors),
      AGENTS.md (Related repos, Test), the skill.
- [x] CI workflow: the AppArmor sysctl.
- [x] `devenv test`, `nix flake check`; critic; recheck; PR (#51).
- [x] Open decision for p3rkins, from the recheck (the statements parser). p3rkins decided; see below.

## Second round: p3rkins's decision on the open findings

What p3rkins was told, verbatim:

```text
«- **A, assay#51.** La comparación de enunciados no detecta algunos cambios: una línea que empieza por `|` corta el enunciado, y el `end` de un bloque `mutual` se toma por el final del namespace.
  - Recomiendo endurecer ahora esa comparación de texto y dejar `lake comparator` para un issue aparte.
  - Además, el CI tarda unos 32 minutos (el check `bats`, 25). Dime si quieres recortar los tests de `lake check`.»
```

p3rkins's answer, verbatim: «ok a tus recomendaciones, mergea las cuatro y lanza los agentes».

The orchestrator's brief for this round (the PR is not merged by this round):

1. Tighten the text comparison as commit 1605967 proposes: end a statement at a `|` only when the header has no `:=`
   before the next declaration; count `mutual`, `section` and `namespace` blocks apart. Add tests that fail without
   each fix (a multi-line `match` in a statement, a line starting with `|a|`, a theorem after a `mutual … end` inside
   a namespace).
2. Open a separate issue in eff3ct0/assay for moving the comparison to `lake comparator`, linking #33 and #51,
   labelled `needs-triage`, and not added to map nixos-config#70.
3. Do not touch the `lake check` tests or CI time: p3rkins has not decided that; keep it in the PR as an open question.
4. Critic and one recheck as the rules say; update the PR body with the verdict as it came; remove TASK.md once the
   last critic passes. Do not merge the PR.

Steps:

- [x] The parser (`statements_awk` in `assay.sh`) and its tests in `test/lean.bats`; the docs that describe it.
- [x] Merge `origin/main` (conflicts in AGENTS.md, README.md, assay.sh, test/defaults/python.json).
- [x] The `lake comparator` issue: https://github.com/eff3ct0/assay/issues/55.
- [x] Critic (at 92ebc7d): pass on all four checks, two minor over-reports; fixed in 0a082e3.
- [x] Recheck (at 0a082e3): fail. Both findings fixed, but the fix's stop on `#[a-z_]+` cuts a statement at a prefix
      `#` notation (Mathlib's `#s` for `Finset.card`): `: #s ≤ #t` reads as `:`, so a change after the `#` goes
      unreported. Open decision for p3rkins (recorded in the branch's last commit and in the PR); TASK.md stays until
      it is settled.
- [x] p3rkins's decision on the `#` stop, see the third round.

## Third round

p3rkins, verbatim: «ok, limita la parada de # a los comandos y fusiona main»

The PR is still not merged by this round (the orchestrator's brief: "Do not merge it").

- [x] Stop at `#` only on Lean's command names (`#eval`, `#check`, `#print`, …), with a test: a statement with a prefix
      `#` notation (`#s ≤ #t`) changed is listed; an equation-style theorem before `#eval let x := …` is not.
- [x] Merge `origin/main` (#52 and #50 landed after ee6b56d; AGENTS.md conflicts; Scala's `--list` expectations
      likely need `lean (off)`).
- [ ] Critic, recheck, PR body, TASK.md removed if the last critic passes.
