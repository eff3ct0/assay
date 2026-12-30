# assay

assay holds a repo's named checks and runs them the same way before a commit, in CI and in an agent's loop. These
are the words its specification uses.

## Checks

**Check**:
Deterministic, passes or fails, and stops the agent inside its loop (pre-commit, `assay check`, CI). Lint, types,
tests, dependency rules, coverage of new code.
_Avoid_: "coverage does not drop" (the check is coverage of new code)

**Fast check**:
A check that only reads source files, and so runs before every commit.

**Full run**:
Every check of a repo; what CI, the agent and the critic run.

**Skipped check**:
A check that did not run because the file it requires is missing from the tree; it counts as passing, and
`assay check` lists it.
_Avoid_: marker (for the required file; the agent marker is another thing)

**Loosening**:
An override that makes one of assay's default checks less strict than the default: turning it off, redefining its
command or its coverage report, lowering the coverage of new code it asks for, or, for the analyzer, raising a smell's
threshold or turning a smell or a rule off.

**Built-in check**:
One of assay's default checks that does not depend on the repo's languages: every repo importing its devenv module
runs it, unless it is an opt-in check.

**Opt-in check**:
A built-in check that is off until a repo turns it on in its `devenv.nix`, such as `tla` and `lean` (which also comes
on with the Lean language); its tools join the repo's devenv only then.

**Base**:
The commit a change is measured against; the change is everything between it and the working tree.

**New code**:
The lines a change adds or modifies, compared with its base.

**Preset**:
The configuration files, development dependencies and package manager settings a language's default checks need in a
repo, held by assay and written into the repo, where they become the repo's own.
_Avoid_: baseline (in linters, the accepted existing findings)

**Preset version**:
The number of a language's preset, raised when it changes; a repo records the version it last took.

## Analyzer and findings

**Analyzer**:
A tool the agent consults about its own change while it works. It returns findings (smells, duplication, complexity,
security); findings on new code can be turned into a check.

**Finding**:
What the analyzer returns about the code: a smell, duplication, complexity or a security issue, at a place.

**New finding**:
A finding the change introduces: on new code, or with no counterpart at the base.

**Suppression**:
A comment or attribute in the code that silences a finding at that place; a marker that skips a test, which silences
the test as a comment silences a lint, is one too.

## Verification

**Verification**:
Produces evidence that behaviour is right: running the app, property-based tests, TLA+ models or Lean proofs.

**Property**:
A statement about code that must hold for every input or every behaviour, not for one example.

**Property-based test**:
A test that checks a property on generated inputs and shrinks a failure to a minimal counterexample.

**Counterexample**:
An input or a sequence of steps for which a property fails.

**Mutant**:
The code with one small change, such as an operator swapped or a return value replaced. A test catches it when it
fails on it; a mutant no test catches survives. The `mutation` check fails on a surviving mutant on new code.
_Avoid_: mutation score (the check has no threshold)

**Model**:
A TLA+ specification of how a system behaves, which TLC checks exhaustively within bounds.

**Proof**:
A Lean theorem about an algorithm, checked by Lean's compiler and kernel; it covers a reference.

**Reference**:
A small executable Lean definition of an algorithm, written for clarity rather than speed, which a proof's theorems
are about. The repo's code, in any language, is not translated from it: conformance vectors tie the two.

**Conformance vectors**:
Input and output pairs a reference computes, every input up to a small bound plus the edges, committed as
`lean/vectors/<Name>.jsonl`; an ordinary test in the host language replays them against the real code.

## Rules

**Correction**:
The user telling an agent that something it did must not be done that way again; steering a single step is not one.

**Rule**:
A check born from a correction: it fails on the corrected case, passes on its fix, and its message says why and what
to do instead.

**Code rule**:
A rule about a repo's contents, kept in that repo.

**Rule pack**:
An opt-in set of ast-grep rules that assay ships, for rules that hold for every repo of a language; a repo turns one on
in its devenv.

**Guard rule**:
A rule about what an agent does, kept in the machine's rule list.

**Rule list**:
A machine's guard rules and global git hook rules, one list in its home-manager configuration, rendered into the file
that the agent guard and the global git hooks read.

**Example**:
A command, path, message, push or session state that a rule in the rule list must deny or allow; the check builder
feeds each one to the entrypoint that judges it.

**Check builder**:
`lib.rulesCheck` in assay's flake: a Nix derivation that feeds every example of a rule list to the entrypoint that
judges it, and fails when one is not judged as it says.
_Avoid_: rules check (a check, in this glossary, runs in a repo)

**Agent guard**:
`assay guard`: reads one harness hook event and allows a tool call, denies it, or keeps a turn going. A guardrail
against habits, not a security boundary.

**Global git hook**:
A git hook registered in the user's global git config, which runs in every repo beside the repo's own hooks and leaves
no trace in it.

**Agent marker**:
What tells assay's hooks that an agent, not a person, is acting.

## Metrics

**Metric**:
Measured and charted over time; it stops nobody. A metric stops an agent only once it is turned into a check.

**Snapshot**:
The code metrics of a repo's default branch tip, measured once a night when it moved.

**Landed change**:
A first-parent commit on a repo's default branch, made by a person rather than a bot.

**Hit**:
One time a check stopped someone (a guard denial, a git hook rejection, a failing check in `assay check`, a `Stop`
hook block), recorded when it happens, in a repo under the machine's hits roots (`ASSAY_HITS_ROOTS`) when it sets
them.

## Dependencies

**Advisory**:
A published record that a range of a package's versions is vulnerable, naming the versions that fix it.

**Release-age cooldown**:
The age a package version must reach before the package manager resolves it: seven days in Python's preset (uv's
`exclude-newer`) and in TypeScript's (pnpm's `minimumReleaseAge`), so that a release made yesterday, malicious or
squatting a name agents invent, is not locked.
_Avoid_: quarantine (a store of held-back files)

**Untouched dependency**:
A locked dependency version that a change neither adds nor changes.

**Security update**:
A pull request that moves a locked dependency to a version its advisories name as fixed.

## Adoption

**Adoption**:
The change that wires an existing repo into assay, landing green.

**Adopted repo**:
A repo whose default branch's devenv imports assay's module.
_Avoid_: mandatory (it names the target, not the state reached)
