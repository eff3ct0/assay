# Task: eff3ct0/assay#39, a `stop` rule that runs the fast checks

Removed once the last critic passes.

## Request, verbatim

> Your job: implement eff3ct0/assay#39, "A `stop` rule that runs the fast checks before an agent ends its turn". Read
> the issue and its comments in full: the issue is the spec, and the last comment records the triage. Open a pull
> request that says `Closes #39` and leave it ready for p3rkins. Do not merge it.
>
> What p3rkins was shown, verbatim:
> «| **#39** Regla `stop` que ejecuta los checks rápidos | Antes de que un agente termine su turno con cambios sin
> guardar, ejecuta `assay check --fast` y, si algo falla, le obliga a seguir una vez más. | **`ready-for-agent`,
> prioridad alta.** Evita que un agente se dé por terminado con algo roto. nixos-config#97 lo activa en hefesto
> después. |»
> p3rkins's answer, verbatim: «vale a todo, sigue con la última tanda».
>
> Do not turn the rule on for hefesto: that is eff3ct0/nixos-config#97, a separate ticket.
> p3rkins, verbatim: «si algun agente necesita preguntarme algo, que haga lo que recomiende».

## Decisions

- Timeout: a rule field `timeout` (whole seconds, default 30), only on a `checks-fast` stop rule. A short timeout that
  passes on a cold devenv shell, not Claude Code's `asyncRewake`: the guard's answer stays harness-neutral (Codex).
  Measured: a warm `devenv shell -- assay check --fast` in assay itself takes about 8 s, the shell's own part well
  under a second.
- Adopted repo, as the guard sees it without entering devenv: `devenv.nix` at the worktree's top level and a
  `devenv.yaml` whose `imports` list `assay/devenv`, or a local directory holding assay's module (`module.nix` and
  `defaults.nix`, assay's own `./devenv`).
- The run: the guard's own script, `check --fast`, from the worktree's top level, ASSAY_CONFIG unset so it delegates
  through the repo's devenv, under coreutils `timeout`. Exit 1 blocks; 124/137 passes with a stderr line; any other
  exit passes with a stderr line (fails open). One run per event, whatever the number of checks-fast rules.
- Examples: stop examples gain `adopted` and `failing` (bools); the check builder's fixture gains a stand-in devenv
  with one fast check, `fixture`, that fails while `failing.txt` exists.

## Remaining steps

Done: the change, its tests, `nix flake check` and `devenv test`, PR #60. The first critic failed Done on two points,
fixed in the following commit: the rerun command kept the over-budget note of the run's last line, and a run killed
after its timeout added bash's "Killed" line to stderr. Left: the recheck critic on those two failures and the diff of
the fix, then remove this file.
