import Lean.Data.Json
import Proofs

/-! The `vectors` executable: `lake exe vectors <dir>` writes each reference's conformance vectors to
`<dir>/<Name>.jsonl`, one compact JSON object per line, `{"input": …, "output": …}`. -/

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
