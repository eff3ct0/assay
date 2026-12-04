# Task: eff3ct0/assay#38, Python's preset: a release-age cooldown for uv

Removed once the last critic passes.

## Request, verbatim

> Your job: implement eff3ct0/assay#38, "Python's preset: a release-age cooldown for uv". Read the issue and its
> comments in full: the issue is the spec (including its "To verify" section, which you check against uv's real
> behaviour before relying on it), and the last comment records the triage. Open a pull request that says
> `Closes #38` and leave it ready for p3rkins. Do not merge it.

What p3rkins was shown, verbatim:

> | **#38** Cooldown de 7 días para uv | Que uv no acepte versiones de paquetes publicadas hace menos de 7 días. Es la
> defensa habitual contra paquetes maliciosos recién subidos y contra nombres que se inventan los agentes. |
> **`ready-for-agent`, prioridad alta.** Es pequeño: una línea en el preset de Python y su documentación. |

p3rkins's answer, verbatim: «vale a todo, fusiona #102 y lanza #38».

p3rkins, verbatim: «si algun agente necesita preguntarme algo, que haga lo que recomiende».

## What uv 0.13.7 (the devenv's) does, checked by hand

- `uv.lock` records a relative `exclude-newer` as `exclude-newer-span = "P7D"` under `[options]`, beside a placeholder
  `exclude-newer = "0001-01-01T00:00:00Z"`: no date, so `uv lock --check` passes unchanged 60 days later (faketime).
- uv names the cutoff in its messages: "boto3>1.44.12 was published after the exclude newer time", and a hint naming
  `exclude-newer-package`.
- Adding the cooldown to a project whose requirement's lower bound is younger than seven days (what `uv add` writes)
  makes `uv lock` and `uv sync` fail until that release is seven days old.
- A local HTML index with `data-upload-time` (PEP 700) over `file://` shows the cooldown offline: 1.0 thirty days old
  and 2.0 one day old resolve to 1.0; `exclude-newer-package = { <name> = false }` (or `"0 days"`) lets 2.0 through.

## Decisions

- The key lives in a new versioned file beside the version's directory, `preset/python/2.manifest.toml`, a TOML
  fragment of the keys the version sets in the project's manifest (`pyproject.toml`), merged key by key three ways
  (base: the recorded version's fragment; theirs: the pinned one's; ours: the manifest). Ours equal to base: set;
  equal to theirs: nothing; otherwise kept, shown, exit 1. A key the new version drops stays.
- assay inserts the line after the table's header line (`[tool.uv]`), or appends the table; it checks with yq that
  the manifest reads as before plus that key, and otherwise restores it and leaves the key to add by hand (exit 1).
- A root `uv.toml` replaces `[tool.uv]` for uv: then nothing is written and the line is shown to add there (exit 1).
- Settings go before dependencies, followed by `uv lock`, so that `uv add --dev` resolves under the cooldown and the
  lockfile matches. `uv lock` failing restores the manifest and exits 2 with uv's output.
- The preset's version goes to 2: files and dependencies are version 1's.

- A `[tool.uv]` that only subtable headers declare (`[tool.uv.sources]`, `[[tool.uv.index]]`) gets its own header
  after them; yq accepts a table declared twice, which TOML forbids, so assay appends one only when every key of the
  table has a subtable header. A root `uv.toml` is read in place of `[tool.uv]`: a key it already holds is not shown.
- Scope: the issue's triage called it "one line in the preset"; the preset's version going up by one, as the acceptance
  criteria ask, needs a mechanism to merge a key into `pyproject.toml`, which assay did not have. Recorded in the PR.

## Remaining steps

1. Done: code, tests, docs, PR #61. First critic: Done and Differential failed (subtables-only `[tool.uv]`, `uv.toml`
   already holding the key, CRLF, `docs/adoption.md`, `UV_STUB_FAIL`'s old meaning; `nix flake check` unrun). Fixed.
2. Recheck critic on those failures and the fix's diff; then remove this file and report.
