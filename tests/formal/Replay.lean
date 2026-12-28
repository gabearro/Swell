import Lean

open Lean

-- Check private lemmas too. Include the generators and any acceptance
-- predicate so the executable part of a contract cannot use assumptions.
def audit (mod ns : Name) : CoreM Unit := do
  let env ← getEnv
  let some idx := env.getModuleIdx? mod | throwError "missing model {mod}"
  let mut found := false
  for ci in env.header.moduleData[idx.toNat]!.constants do
    if ci.isTheorem && ci.name.getPrefix == ns then found := true
    if ci.isTheorem || ci.name == ns ++ `cases || ci.name == ns ++ `accepts then
      for dep in ← collectAxioms ci.name do
        unless [`propext, `Classical.choice, `Quot.sound].contains dep do
          throwError "{ci.name} depends on unsupported axiom {dep}"
  unless found do throwError "no theorem in {ns}"

def replay (name : String) (rows : List (String × String)) (args : List String)
    (accepts : String → String → String → Bool := fun _ e o => e == o) : IO UInt32 := do
  let rows ← match args with
    | ["trace", selected] => pure (rows.filter fun row => row.1 == selected)
    | [] | ["emit"] => pure rows
    | _ => throw (IO.userError s!"unexpected replay arguments for {name}")
  if rows.isEmpty then throw (IO.userError s!"{name} has no cases")
  if args == ["emit"] then
    for (trace, expected) in rows do
      if trace.isEmpty || expected.isEmpty ||
          [trace, expected].any (fun s => s.contains '\n' || s.contains '\t') then
        throw (IO.userError "invalid trace or empty expectation")
      IO.println trace
    return 0
  let input ← IO.getStdin
  let mut errors := 0
  for (trace, expected) in rows do
    let reply ← input.getLine
    let observed := (reply.dropSuffix "\n").toString
    if observed.isEmpty then throw (IO.userError s!"missing observation for {trace}")
    unless accepts trace expected observed do
      errors := errors + 1
      IO.println s!"{trace}\t{expected}\t{observed}"
  unless (← input.getLine).isEmpty do throw (IO.userError "unexpected trailing output")
  IO.println s!"{name} {rows.length} cases, {errors} differences"
  return if errors == 0 then 0 else 1
