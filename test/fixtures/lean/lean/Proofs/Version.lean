-- The order of dotted numeric versions, and that it is a total order.
-- assay: abstracts version.sh

namespace Proofs.Version

/-- The reference: two versions compared component by component as numbers; a prefix sorts first. -/
def cmp : List Nat → List Nat → Ordering
  | [], [] => .eq
  | [], _ :: _ => .lt
  | _ :: _, [] => .gt
  | a :: as, b :: bs => if a < b then .lt else if b < a then .gt else cmp as bs

/-- Two versions are the same exactly when they compare equal. -/
theorem cmp_eq_iff (a b : List Nat) : cmp a b = .eq ↔ a = b := by
  induction a generalizing b with
  | nil => cases b <;> simp [cmp]
  | cons x xs ih =>
    cases b with
    | nil => simp [cmp]
    | cons y ys =>
      simp only [cmp, List.cons.injEq]
      split <;> (try split) <;> simp_all <;> omega

/-- Swapping the arguments swaps the answer: one sorts before the other exactly when the other sorts after it. -/
theorem cmp_swap (a b : List Nat) : cmp b a = (cmp a b).swap := by
  induction a generalizing b with
  | nil => cases b <;> rfl
  | cons x xs ih =>
    cases b with
    | nil => rfl
    | cons y ys =>
      simp only [cmp]
      split <;> split <;> (try split) <;> (try split) <;> simp_all [Ordering.swap] <;> omega

/-- Sorting before is transitive. -/
theorem cmp_trans (a b c : List Nat) (hab : cmp a b = .lt) (hbc : cmp b c = .lt) : cmp a c = .lt := by
  induction a generalizing b c with
  | nil => cases b <;> cases c <;> simp_all [cmp]
  | cons x xs ih =>
    cases b with
    | nil => simp [cmp] at hab
    | cons y ys =>
      cases c with
      | nil => simp [cmp] at hbc
      | cons z zs =>
        simp only [cmp] at *
        have := ih ys zs
        split at hab <;> split at hbc <;> (try split at hab) <;> (try split at hbc) <;>
          (try split) <;> (try split) <;> simp_all <;> omega

/-- How the host spells a version: its components joined by dots. -/
def render (v : List Nat) : String := ".".intercalate (v.map toString)

/-- The cases the host test replays: every pair of versions of one or two components from 0, 9 and 10, and the
edges: no component, a long version, and the largest components a bash integer holds. -/
def cases : List ((String × String) × Ordering) :=
  let parts := [0, 9, 10]
  let small := parts.map ([·]) ++ parts.flatMap fun a => parts.map ([a, ·])
  let edges := [[], [1, 2, 3, 4], [9223372036854775806], [9223372036854775807]]
  let all := small ++ edges
  all.flatMap fun a => all.map fun b => ((render a, render b), cmp a b)

end Proofs.Version
