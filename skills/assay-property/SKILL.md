---
name: assay-property
description: Chooses between an example test, a property-based test, a TLA+ model and a Lean proof, and keeps it next to the code where assay checks it. Use when writing or changing code whose correctness is a rule over all inputs (parsers, serializers, money and other arithmetic, data transformations, state machines), code whose correctness depends on the order in which processes, jobs or machines that share state act, or when a bug escaped the example tests.
---

# Properties: tests, models and proofs

A **property** is a statement that holds for every input or every behaviour, not for one example. A property-based
test tries it on generated inputs and shrinks a failure to a minimal **counterexample**; TLC checks it on every state of
a bounded TLA+ **model**; Lean proves it.

## Procedure

1. **Climb** [the ladder](#the-ladder) to the first step that answers the question.
2. **Write** the property, model or proof: [A good property](#a-good-property), [TLA+ models](#tla-models),
   [Lean proofs](#lean-proofs).
3. **Wire** the seed, with a repo's first property: [Under assay check](#under-assay-check).
4. **Explore** before the commit: [Exploration](#exploration).
5. **Keep** every counterexample: [Counterexamples](#counterexamples).
6. **Link** a model or proof to the code it abstracts: [Linking to the code](#linking-to-the-code).

Done when `assay check` passes with the property in it, exploration ran on every property you wrote or changed, each
counterexample it found is an explicit example committed with its fix, and every file a model or proof abstracts
names it; for a proof, `assay check lean` passes, and the host test replays every vectors file.

## The ladder

Climbing only to the first step that answers the question:

1. an example test, the default;
2. a property-based test: a property holds for every input and can be stated without restating the implementation,
   over a large or structured input space; not when the only property is "returns what the code computes";
3. a stateful property-based test: one program with an API the test can drive, commands against a model, with a
   scheduler where the library has one (fast-check `fc.commands` with `modelRun` or `scheduledModelRun`,
   `proptest-state-machine`, Hypothesis `RuleBasedStateMachine`, ScalaCheck `Commands` with its parallel `property`);
4. a TLA+ model: correctness depends on the interleaving of actors that are separate systems (processes, jobs,
   machines sharing a git ref, a database, a queue), on retries or crashes mid-step, or the design is not code yet; it
   pays off before writing a protocol, or after an incident caused by a race;
5. a Lean proof, when all of these hold:
   - a property must hold for every input, unbounded, and sampling it (step 2) is not enough evidence: the input space
     is too large or its rare cases are the dangerous ones;
   - a failure is costly: money and other arithmetic that must be exact, a parser or serializer whose output is
     persisted or crosses a trust boundary, a merge, ordering or comparison that other code relies on being total, an
     access decision;
   - the core is small, pure and deterministic: a function from data to data, a few hundred lines at most, which the
     host code exposes so a test can call it on one input;
   - its inputs and outputs have a JSON encoding, so that vectors can cross languages.

   The proof covers a reference, and conformance vectors tie the code to it ([Lean proofs](#lean-proofs)). Not a
   proof: code whose correctness depends on interleaving (step 4), I/O, glue, UI, or a property that only restates
   what the code computes. Climb to it on your own judgement, and name the proof, and why, in your report.

## A good property

**Forms**: round-trip (`decode (encode x) == x`), invariant, idempotence, oracle (a simple, slow version, or the old
implementation during a refactor), metamorphic relation (adding a filter never grows the result), stateful model
(commands against a model).

**Rules**:

- It does not restate the implementation: it states what must hold, however the code computes it.
- Generators are built from the library's combinators over the domain's types, not from filters, so that shrinking
  works, and they reach the edges (empty, boundaries, Unicode).
- One property per test, named by the test.
- Every counterexample found stays in the repo as an explicit example, in the same commit as the fix.
- It takes its seed and its number of cases from the run. A test's own seed escapes the fixed seed
  (`@settings(derandomize=False)`, fast-check's `seed`; munit-scalacheck's `.useSeed` makes every case the same
  input), and a test's own number of cases (`max_examples`, `numRuns`) wins over exploration's. A slow
  munit-scalacheck property sets its count per suite (`override def scalaCheckTestParameters`), which keeps the seed.
- In munit-scalacheck, a property's body is a `Prop`: `.check(...)` returns `Unit`, printing a failure while the test
  passes.

## Under assay check

Property-based tests are ordinary tests in the repo's suite, run by its test check and counted in its coverage of new
code; they get no check of their own. Every run assay makes uses the fixed seed `ASSAY_SEED` (`assay.seed` in the
repo's `devenv.nix`, exported in its devenv), so the same tree gives the same result; changing it in a commit is how a
repo deliberately explores new inputs.

Each language's default test check and preset in assay carry the wiring of the first column. A repo whose language has
none yet in assay (its test check is its own, or its preset predates the wiring) gets the same wiring with its first
property: the variable or flag in its test check's command, the file where the library reads it.

| Library          | Every run's seed                                  | With a repo's first property      |
| ---------------- | ------------------------------------------------- | --------------------------------- |
| proptest         | `PROPTEST_RNG_SEED=$ASSAY_SEED` in the test check | add proptest 1.7.0 or later (dev) |
| Hypothesis       | `--hypothesis-profile=ci` in the test check       | none, with Python's preset        |
| fast-check       | `fc.configureGlobal` in `vitest.setup.ts`         | none, with TypeScript's preset    |
| munit-scalacheck | a base trait every property suite extends         | write the trait below             |

- proptest before 1.7.0 ignores `PROPTEST_RNG_SEED`.
- Hypothesis's `ci` profile is derandomized, with no database and no deadline: its inputs follow from each test, so
  `ASSAY_SEED` does not change them. Python's preset adds `hypothesis` and registers the `explore` profile in
  `conftest.py`, `max_examples` from `ASSAY_CASES`.
- fast-check's `vitest.setup.ts`, named in `vitest.config.ts`'s `setupFiles`, sets `seed` from `ASSAY_SEED` and
  `numRuns` from `ASSAY_CASES`, each when it is set. TypeScript's preset adds `fast-check` and both files.

munit-scalacheck's base trait:

```scala
import munit.ScalaCheckSuite
import org.scalacheck.Test.Parameters
import org.scalacheck.rng.Seed

// The seed and the number of cases of every property suite: assay's ASSAY_SEED and ASSAY_CASES, when set.
trait PropertySuite extends ScalaCheckSuite {
  override def scalaCheckInitialSeed: String =
    sys.env.get("ASSAY_SEED") match {
      case Some(s) => Seed(s.toLong).toBase64
      case None    => super.scalaCheckInitialSeed
    }
  override def scalaCheckTestParameters: Parameters =
    sys.env.get("ASSAY_CASES") match {
      case Some(n) => super.scalaCheckTestParameters.withMinSuccessfulTests(n.toInt)
      case None    => super.scalaCheckTestParameters
    }
}
```

## Exploration

Outside `assay check`, before the commit, whenever you write or change a property: the library's random default with
many more cases, from the repo's devenv. The devenv exports `ASSAY_SEED`, so the libraries that read it explore with it
unset.

| Library          | Exploration                                                   |
| ---------------- | ------------------------------------------------------------- |
| proptest         | `PROPTEST_CASES=10000` and no `PROPTEST_RNG_SEED`             |
| Hypothesis       | `--hypothesis-profile=explore`, with `ASSAY_CASES=10000`      |
| fast-check       | `env -u ASSAY_SEED ASSAY_CASES=10000` before the test command |
| munit-scalacheck | `env -u ASSAY_SEED ASSAY_CASES=10000` before the test command |

Raise the count while a run takes a few minutes or less. No scheduled run explores later: this one is the only one.

## Counterexamples

Kept in the form the library replays first, in the same commit as the fix:

| Library          | Kept as                                                                          |
| ---------------- | -------------------------------------------------------------------------------- |
| proptest         | `proptest-regressions/`, committed                                               |
| Hypothesis       | `@example(...)` on the test; `.hypothesis/` stays ignored                        |
| fast-check       | the `examples` parameter of `fc.assert`                                          |
| munit-scalacheck | a test with the fixed input: a seed stops reproducing once the generators change |

## TLA+ models

- **Layout**: `tla/<Name>.tla` with `tla/<Name>.cfg`, at the repo root. A second configuration of a spec is an
  `MC<Name>` module that extends it, `tla/MC<Name>.tla` with `tla/MC<Name>.cfg`.
- **Before a model is committed**, write a throwaway model in a scratch directory and run it there with
  `nix shell nixpkgs#tlaplus18 -c tlc -config <Name>.cfg <Name>.tla`.
- **Budget**: each configuration finishes in under a minute. Shrink the constants rather than grow the budget.
- **A spec that terminates** ends in a step that stutters (`Done == ... /\ UNCHANGED vars` in `Next`), or TLC reports
  its end as a deadlock.
- **The `tla` check**: off by default; turning it on is the repo's choice, in its `devenv.nix`
  (`assay.checks.tla.enable = true;`), which brings TLC (`tlaplus18`) into its devenv. Then `assay check tla`, and
  every full run, checks each `tla/<Name>.cfg` against `tla/<Name>.tla`; a violation fails it, and its log holds the
  trace, the same on every run.

## Lean proofs

A proof verifies code written in any of the repo's languages (Python, TypeScript, Rust, Scala, bash, Nix…). It covers
a reference, and the repo's code is tied to the reference by conformance vectors:

- **The reference** is a Lean `def` of the algorithm, small and executable, written for clarity, not speed, with the
  theorems that state the property (`theorem cmp_trans : …`). It is the proven algorithm: the host code is not
  translated into Lean, nor generated from it.
- **Conformance vectors**: for each reference, the Lean package computes a deterministic list of cases, every input
  up to a small bound plus the edges (empty, zero, boundaries, the largest values the host type holds), and writes
  them as `lean/vectors/<Name>.jsonl`, one compact JSON object per line, `{"input": …, "output": …}`, from Lean's
  `ToJson`. They are committed. Choose the bound so that the cases reach the property's edges.
- **The host test**: an ordinary test in the repo's own suite, in the host language, reads
  `lean/vectors/<Name>.jsonl` and checks that the real code returns `output` for each `input`. The repo's test check
  runs it and counts it in its coverage of new code; it needs no Lean. A property-based test against the same
  property, in the host language, stays welcome (step 2), not in place of the vectors.

**Layout**: `lean/` at the repo root is a Lake package, as `lake new <Package> lib.toml` writes it, without its
`lean-toolchain` (without elan, Lake ignores it: the version is the devenv's) and its workflow:

- `lean/lakefile.toml`, declarative, below; the package's default target is its library, so that `lake check` audits
  the proofs. This skill's package is `Proofs`;
- `lean/lake-manifest.json`, which the first `lake build` writes, committed;
- `lean/.gitignore` with the line `/.lake`;
- `lean/Proofs.lean`, which imports each proof module, and the modules, `lean/Proofs/<Name>.lean`: the reference, its
  theorems and its cases, over Lean's core alone (`simp`, `omega`, `decide`, `grind`), with no `import Lean`, which
  would make `lake check` replay all of Lean;
- `lean/Vectors.lean`, the `vectors` executable, which encodes each reference's cases with `Lean.Json`;
- `lean/vectors/<Name>.jsonl`, the vectors.

```toml
name = "Proofs"
version = "0.1.0"
defaultTargets = ["Proofs"]

[[lean_lib]]
name = "Proofs"

[[lean_exe]]
name = "vectors"
root = "Vectors"
```

No `require`: Mathlib and Batteries need elan, a matching toolchain and a download over the network, and are decided
when a proof needs one. Not `native_decide`, which the `lean` check rejects: `decide` or a proof.

A proof module, `lean/Proofs/Version.lean`, abstracting a bash function:

```lean
-- assay: abstracts version.sh

namespace Proofs.Version

/-- The reference: two versions compared component by component as numbers; a prefix sorts first. -/
def cmp : List Nat → List Nat → Ordering
  | [], [] => .eq
  | [], _ :: _ => .lt
  | _ :: _, [] => .gt
  | a :: as, b :: bs => if a < b then .lt else if b < a then .gt else cmp as bs

theorem cmp_trans (a b c : List Nat) (hab : cmp a b = .lt) (hbc : cmp b c = .lt) : cmp a c = .lt := by
  …

/-- The cases the host test replays: every pair of versions up to a bound, and the edges. -/
def cases : List ((String × String) × Ordering) := …

end Proofs.Version
```

The `vectors` executable's template, `lean/Vectors.lean`, one entry per reference in `references`:

```lean
import Lean.Data.Json
import Proofs

open Lean (Json)

def ordering : Ordering → Json
  | .lt => "lt"
  | .eq => "eq"
  | .gt => "gt"

/-- Each reference's vectors, by the name of its file. -/
def references : List (String × List Json) :=
  [("Version", Proofs.Version.cases.map fun ((a, b), o) =>
      Json.mkObj [("input", Json.mkObj [("a", a), ("b", b)]), ("output", ordering o)])]

def main (args : List String) : IO UInt32 := do
  let [dir] := args | IO.eprintln "usage: vectors <dir>"; return 2
  IO.FS.createDirAll dir
  for (name, vectors) in references do
    IO.FS.writeFile (System.FilePath.mk dir / s!"{name}.jsonl") (String.join (vectors.map (·.compress ++ "\n")))
  return 0
```

Write the vectors, after any change to a reference or its cases, with
`cd lean && rm -rf vectors && lake exe vectors vectors`.

**The host test**, by language. In bash, a bats test with `jq` (a separator that is no whitespace keeps an empty
field):

```bash
source "${BATS_TEST_DIRNAME:?}/../version.sh"

@test "version_compare returns the reference's output for every vector" {
	local a b want got n=0
	jq -r '[.input.a, .input.b, .output] | join(",")' "$BATS_TEST_DIRNAME/../lean/vectors/Version.jsonl" \
		>"${BATS_TEST_TMPDIR:?}/vectors"
	while IFS=, read -r a b want; do
		got=$(version_compare "$a" "$b")
		if [ "$got" != "$want" ]; then
			echo "version_compare '$a' '$b': $got, the reference says $want"
			return 1
		fi
		n=$((n + 1))
	done <"${BATS_TEST_TMPDIR:?}/vectors"
	[ "$n" -gt 0 ]
}
```

- Python: a pytest test parametrized over the file's lines, `json.loads` each.
- TypeScript: a Vitest `test.each` over the file's lines, `JSON.parse` each.
- Rust: a `cargo test` that reads the file with `include_str!` and decodes each line with `serde_json`.
- Scala: a munit test that reads the file and decodes each line with the repo's JSON library.

Name the file by its path from the repo root (`lean/vectors/<Name>.jsonl`) in the test: the `lean` check looks for
that text.

**The `lean` check**: on with `languages.lean4.enable`; a repo of another language turns it on in its `devenv.nix`
(`assay.checks.lean.enable = true;`), without declaring Lean as one of its languages, which brings nixpkgs' `lean4`
(Lake included) into its devenv. It needs Lean 4.35.0 or later. Run `assay check lean` before each commit; every full
run checks too. It fails on:

- a theorem that does not hold, and a `sorry` (`lake build --wfail`);
- an axiom other than `propext`, `Classical.choice` and `Quot.sound`: an `axiom` of the package's own, `native_decide`,
  a hidden `sorry` (`lake check`, which replays the package through Lean's kernel in a sandbox);
- vectors that are stale, missing or extra against what `lake exe vectors` writes;
- a broken link (see below), and `lean/.lake` that git does not ignore.

**Statements**: an agent that cannot prove a property can weaken its theorem and still pass. A change that edits the
statement of a theorem that exists at the base, or removes it, is listed in `assay check`'s header
(`statement changed: <Module>.<theorem>`) and in `assay new-code`'s JSON. Never weaken a statement to make a proof go
through; when a statement must change, say so, and why, in your report.

**Out of reach**: a host change that keeps every vector's output but breaks the property elsewhere. The vectors' bound
covers the property's edges, and a property-based test in the host language narrows the gap.

**Budget**: the package builds in a few minutes at most from a cold `lean/.lake/`; a proof that takes longer is split.

## Linking to the code

A model's or proof's header lists the files it abstracts, and each of those files carries a comment naming the model
or proof.

- **TLA+ models**: the link is prose. Whoever changes a pointed-at file rereads the model and checks it again
  (`assay check tla`); no check catches a drift.
- **Lean proofs**: the proof module carries one line per file it abstracts, `-- assay: abstracts <path>` (relative to
  the repo root); each of those files carries a comment holding `assay: proved in lean/<Module path>.lean`, in its
  own comment syntax (`# assay: proved in lean/Proofs/Version.lean` in bash). The `lean` check holds both ways: it
  fails when an `abstracts` path is not a file git sees or does not name the module back, when a `proved in` comment
  names a module that does not exist or does not abstract that file, when a module with an `abstracts` line has no
  vectors file, and when no file outside `lean/` names a vectors file (no host test replays it).

## Not used

Quint (its `verify` downloads Apalache), Apalache (not in nixpkgs), trace validation and model-based test generation.
