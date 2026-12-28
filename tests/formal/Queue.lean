import Std

/-! A queue is an ordered set of user intentions. First choose the transfers
entitled to payload slots. Model an outstanding worker operation separately:
a proposal does not free the old slot, yet must count against waiting demand.
Rows are numbered in the user's priority order throughout these scenarios. -/
namespace Swell.Queue

structure Plan where
  size : Nat
  limit : Nat
  paused : List Nat := []
  complete : List Nat := []
  cold : List Nat := []

def Plan.rows (p : Plan) : List Nat := List.range p.size

def Plan.available (p : Plan) (i : Nat) : Bool :=
  !p.paused.contains i && !p.complete.contains i

/-- A ready source has normal priority. Keep discovery-only sources behind
    fresh work, but admit them when no one else needs the slot. -/
def Plan.slate (p : Plan) : List Nat :=
  let work := p.rows.filter p.available
  work.filter (fun i => !p.cold.contains i) ++ work.filter p.cold.contains

def Plan.winners (p : Plan) : List Nat :=
  p.slate.take (if p.limit = 0 then p.size else p.limit)

theorem respects_user (p : Plan) :
    (p.limit ≠ 0 → p.winners.length ≤ p.limit) ∧
    (∀ i ∈ p.winners, i ∉ p.paused ∧ i ∉ p.complete) := by
  constructor
  · intro nonzero
    simp [Plan.winners, nonzero]
    exact Nat.min_le_left _ _
  · intro i chosen
    have mem : i ∈ p.slate := List.mem_of_mem_take chosen
    simp only [Plan.slate, List.mem_append, List.mem_filter] at mem
    have h : p.available i = true := by
      rcases mem with l | r
      · exact l.1.2
      · exact r.1.2
    simpa [Plan.available] using h

/-- One transfer waiting for payload requires at most one outstanding offer
    to release a slot, even if worker replies span several service periods. -/
def reserve (waiting : Nat) (offers candidates : List Nat) : List Nat :=
  offers ++ candidates.take (waiting - offers.length)

theorem delayed_replies (waiting : Nat) (rounds : List (List Nat))
    (offers : List Nat) (h : offers.length ≤ waiting) :
    (rounds.foldl (reserve waiting) offers).length ≤ waiting := by
  induction rounds generalizing offers with
  | nil => exact h
  | cons candidates rest ih =>
    apply ih
    simp only [reserve, List.length_append, List.length_take]
    omega

/-- Pausing a waiter cannot recall an already submitted operation. No new
    proposal is justified until outstanding demand is uncovered again. -/
theorem covered (waiting : Nat) (offers candidates : List Nat)
    (h : waiting ≤ offers.length) : reserve waiting offers candidates = offers := by
  simp [reserve, Nat.sub_eq_zero_of_le h]

abbrev Mark := Nat × Char
abbrev Case := String × String

def view (p : Plan) (pending : List Mark := []) : String :=
  let admitted := p.winners
  String.ofList (p.rows.map fun i =>
    match pending.lookup i with
    | some c => c
    | none =>
      if p.paused.contains i then 'p'
      else if p.complete.contains i then 's'
      else if admitted.contains i then 'd'
      else if p.cold.contains i then 'b'
      else 'q')

def poll (seconds : Nat) (peers : List Nat := []) : String :=
  "+" ++ toString seconds ++
    if peers.isEmpty then "" else "." ++ String.join (peers.map toString)

def sample (p : Plan) (ops : List String) (s : Plan) (pending : List Mark := []) : Case :=
  (String.intercalate " " (toString p.size :: toString p.limit :: ops), view s pending)

def basic (p : Plan) : List Case := Id.run do
  let mut out := [sample p [] p, sample p ["off", poll 180] p,
                  sample p [poll 89] p, sample p [poll 90 p.rows] p]
  if p.winners.length == p.size then out := sample p [poll 180] p :: out
  for i in p.rows do
    let pause := ["pause" ++ toString i]
    let held := { p with paused := [i] }
    if p.winners.contains i then
      out := sample p pause p [(i, 'P')] :: out
      out := sample p (pause ++ ["ack"]) held :: out
      let again := pause ++ ["ack", "resume" ++ toString i]
      if p.size > p.winners.length then
        let handoff := { p with cold := [i] }
        out := sample p again handoff [(i, 'q'), (p.limit, 'X')] :: out
        out := sample p (again ++ ["ack"]) p :: out
      else out := sample p again p :: out
      for action in ["seed", "subset"] do
        out := sample p [action ++ toString i] { p with complete := [i] } :: out
    else
      out := sample p pause held :: out
      out := sample p (pause ++ ["resume" ++ toString i]) p :: out
      if p.size == p.limit + 1 then out := sample p (pause ++ [poll 180]) held :: out
  return out

/-- One stalled incumbent among otherwise responsive sources. The replacement
    is the first row below the cutoff. Check before and after each reply. -/
def handoff (p : Plan) (i : Nat) : List Case := Id.run do
  let others := p.rows.erase i
  let down := [poll 90 others]
  let waiting := p.limit
  let inactive := { p with cold := [i] }
  let parked := down ++ ["ack"]
  let pause := "pause" ++ toString i
  let pauseNext := "pause" ++ toString waiting
  let held := { p with paused := [i] }
  let exempt := { p with complete := [waiting] }
  let unlimited := { p with limit := 0 }
  let mut out := [
    sample p down p [(i, 'Y')],
    sample p (down ++ ["no"]) p,
    sample p (down ++ ["no", poll 1 others]) p [(i, 'Y')],
    sample p parked inactive,
    sample p (down ++ [pause]) p [(i, 'P')],
    sample p (down ++ [pause, "ack"]) held [(i, 'P')],
    sample p (down ++ [pause, "ack", "ack"]) held,
    sample p (parked ++ [pause]) inactive [(i, 'P')],
    sample p (parked ++ [pause, "ack", poll 4 p.rows]) held,
    sample p (parked ++ ["cap0"]) unlimited [(i, 'W')],
    sample p (parked ++ ["cap0", "ack"]) unlimited,
    sample p (down ++ ["off", "ack"]) p [(i, 'W')],
    sample p (down ++ ["off", "ack", "ack"]) p]
  let reducing := parked ++ ["cap0", "ack", "cap" ++ toString p.limit]
  let stopping := p.rows.drop p.limit
  for k in List.range (stopping.length + 1) do
    let remaining := (stopping.drop k).map fun j => (j, 'X')
    out := sample p (reducing ++ List.replicate k "ack") p remaining :: out
  if p.size == p.limit + 1 then
    let pausedNext := { p with paused := [waiting] }
    out := sample p (down ++ [pauseNext, poll 1 others]) pausedNext [(i, 'Y')] :: out
    out := sample p (down ++ [pauseNext, poll 1 others, "ack"]) pausedNext [(i, 'W')] :: out
    out := sample p (down ++ [pauseNext, poll 1 others, "ack", "ack"]) pausedNext :: out
    for done in ["seed", "subset"] do
      let action := parked ++ [done ++ toString waiting]
      out := sample p action exempt [(i, 'W')] :: out
      out := sample p (action ++ ["ack"]) exempt :: out
  let returnPeer := parked ++ [poll 1 p.rows]
  for seconds in [1, 2, 3, 4] do
    let path := returnPeer ++ [poll seconds p.rows]
    if seconds < 3 then
      out := sample p path inactive :: out
    else
      -- A later stop and wake cost separate replies. A user pause during
      -- either operation still applies after those replies arrive.
      out := sample p path inactive [(waiting, 'X')] :: out
      out := sample p (path ++ ["ack"]) p [(i, 'W')] :: out
      out := sample p (path ++ ["ack", "ack"]) p :: out
      out := sample p (path ++ [poll 1 others, "ack"]) inactive :: out
      out := sample p (path ++ [pause, "ack", "ack"]) held :: out
      out := sample p (path ++ [pauseNext]) inactive [(waiting, 'P')] :: out
      out := sample p (path ++ [pauseNext, "ack", "ack"]) { p with paused := [waiting] } :: out
      out := sample p (path ++ ["ack", pause, "ack", "ack"]) held :: out
      if p.size == p.limit + 1 && p.limit ≥ 2 then
        -- A wake consumes a slot. It cannot cover a queued transfer's
        -- need for a different slot, even while the reply is outstanding.
        let j := (p.winners.erase i).headD 0
        let slowWake := path ++ ["ack", poll 90 (p.rows.erase j)]
        out := sample p slowWake p [(i, 'W'), (j, 'Y')] :: out
        out := sample p (slowWake ++ ["ack", "ack"]) { p with cold := [j] } :: out
  for interrupted in [[poll 2 others, poll 2 p.rows], [poll 9 p.rows]] do
    out := sample p (returnPeer ++ interrupted) inactive :: out
    out := sample p (returnPeer ++ interrupted ++ [poll 3 p.rows]) inactive [(waiting, 'X')] :: out
  return out

/-- Two stalled incumbents offer to release slots in priority order, one
    service opportunity at a time. The first reply can be slow or refused. -/
def overlapping (p : Plan) (first second : Nat) : List Case := Id.run do
  let ready := (p.rows.erase first).erase second
  let demand := p.size - p.limit
  let start := [poll 90 ready]
  let single := reserve demand [] [first]
  let pending := reserve demand single [second]
  let markers := fun (offers : List Nat) => offers.map fun i => (i, 'Y')
  let mut out := [sample p start p (markers single),
                  sample p (start ++ ["no", poll 1 ready]) p [(second, 'Y')]]
  for withdrawing in p.rows.drop p.limit do
    let intent := { p with paused := [withdrawing] }
    let path := start ++ ["pause" ++ toString withdrawing, poll 1 ready]
    let retained := reserve (demand - 1) single [second]
    out := sample p path intent (markers retained) :: out
    if demand > 1 then
      out := sample p (path ++ ["ack"]) { intent with cold := [first] }
        (markers (retained.drop 1)) :: out
  for delay in [1, 3, 9] do
    let path := start ++ [poll delay ready]
    out := sample p path p (markers pending) :: out
    out := sample p (path ++ [poll 1 ready]) p (markers pending) :: out
    let one := { p with cold := [first] }
    out := sample p (path ++ ["ack"]) one (markers (pending.drop 1)) :: out
    if pending.length == 2 then
      let both := { p with cold := [first, second] }
      out := sample p (path ++ ["ack", "ack"]) both :: out
      out := sample p (path ++ ["ack", "ack", poll 1 p.rows, poll 3 p.rows]) both
        [(p.limit, 'X'), (p.limit + 1, 'X')] :: out
      out := sample p (path ++ ["ack", "ack", poll 1 p.rows, poll 3 p.rows,
                               "ack", "ack", "ack", "ack"]) p :: out
    else
      out := sample p (path ++ ["no", poll 1 ready]) p [(second, 'Y')] :: out
  return out

/-- A discovery-only row already occupies a probe. No rotation is due.
    A second in-flight offer covers the last waiter, including when that
    waiter or the releasing transfer is manually paused in the meantime. -/
def warm (p : Plan) (i : Nat) : List Case := Id.run do
  let j := p.limit
  let waiter := j + 1
  let other := (p.winners.erase i).headD 0
  let others := ((p.rows.erase i).erase j).erase other
  let prior := [poll 90 (p.winners.erase i), "ack", poll 1 others]
  let path := prior ++ [poll 90 others]
  let active := { p with cold := [i] }
  let after := { p with cold := [i, j] }
  let paused := { active with paused := [waiter] }
  let mut out := [sample p prior active, sample p path active [(j, 'Y')]]
  for n in [1, 2, 5] do
    let later := path ++ [poll n others]
    out := sample p later active [(j, 'Y')] :: out
    out := sample p (later ++ ["ack"]) after :: out
    out := sample p (later ++ ["ack", poll 1 others]) after :: out
    let withdrew := path ++ ["pause" ++ toString waiter, poll n others]
    out := sample p withdrew paused [(j, 'Y')] :: out
    -- Both idle sources can claim the newly free slot. The earlier, more
    -- important row gets it. The manually paused row remains excluded.
    out := sample p (withdrew ++ ["ack"]) { after with paused := [waiter] } [(i, 'W')] :: out
    out := sample p (withdrew ++ ["ack", "ack"]) { after with paused := [waiter] } :: out
  return out

def cases : List Case := Id.run do
  let mut rows : List Case := []
  for size in List.range' 1 5 do
    for limit in List.range 5 do
      let plan : Plan := { size, limit }
      rows := basic plan ++ rows
      if limit > 0 && size > limit then
        for i in plan.winners do rows := handoff plan i ++ rows
        if limit ≥ 2 then
          for i in plan.winners do
            for j in List.range i do rows := overlapping plan i j ++ rows
            if size == limit + 2 then rows := warm plan i ++ rows
  return rows.reverse.eraseDups

end Swell.Queue
