import Std

/-!
Swell seeding goals. Independent policy over histories of observations and
active service times. Bytes and durations are natural numbers. The executable
examples use exact quarter ratios, a 200-byte transfer and a 100-byte selection.
-/
namespace Swell.SeedGoals

structure Goal where
  full : Bool := true
  quarters : Nat := 0
  minutes : Nat := 0
  copies : Nat := 0
  protect : Bool := true
  resumed : Bool := false
  received : Nat := 100
  sent : Nat := 100
  credit : Nat := 0

def Goal.enabled (g : Goal) : Bool :=
  g.quarters + g.minutes + g.copies > 0

def Goal.reached (g : Goal) (seconds : Nat) : Bool :=
  let base := if g.received > 0 then g.received else if g.full then 200 else 100
  (g.quarters + g.minutes == 0) ||
    (g.quarters > 0 && g.quarters * base ≤ g.sent * 4) ||
    (g.minutes > 0 && 60 * g.minutes ≤ seconds)

structure Reading where
  stamp : Nat
  copies : Nat

-- Count only adjacent, sufficiently frequent reports with enough copies.
-- Histories are newest first. The clock alone cannot extend this interval.
def span (minimum latest : Nat) : List Reading → Nat
  | [] => 0
  | prior :: rest =>
    if prior.copies ≥ minimum ∧ prior.stamp ≤ latest ∧ latest ≤ prior.stamp + 8
    then latest - prior.stamp + span minimum prior.stamp rest
    else 0

def observed (now : Nat) : List Reading → Nat
  | [] => 0
  | r :: _ => if now ≤ r.stamp + 8 then r.copies else 0

def evidence (minimum now : Nat) : List Reading → Nat
  | [] => 0
  | r :: rest =>
    if now ≤ r.stamp + 8 ∧ minimum ≤ r.copies then span minimum r.stamp rest else 0

-- A worker refusal breaks the history of sustained health. Whatever reports
-- come next, the required 30 seconds must fit within that new history.
theorem span_bound (minimum latest start : Nat) (history : List Reading)
    (fresh : ∀ r ∈ history, start ≤ r.stamp) :
    span minimum latest history ≤ latest - start := by
  induction history generalizing latest with
  | nil => simp [span]
  | cons r rs ih =>
    have hr := fresh r (by simp)
    have h := ih r.stamp (fun x hx => fresh x (by simp [hx]))
    rw [span]
    split <;> omega

theorem requiresThirtySeconds (minimum now start : Nat) (history : List Reading)
    (fresh : ∀ r ∈ history, start ≤ r.stamp)
    (enough : evidence minimum now history ≥ 30) :
    ∃ r ∈ history, start + 30 ≤ r.stamp ∧ now ≤ r.stamp + 8 ∧ minimum ≤ r.copies := by
  cases history with
  | nil => simp [evidence] at enough
  | cons r rs =>
    have h := span_bound minimum r.stamp start rs (fun x hx => fresh x (by simp [hx]))
    refine ⟨r, by simp, ?_⟩
    rw [evidence] at enough
    split at enough <;> omega

inductive Decision where
  | share | guarded | keepSharing | verify (full : Bool) (minimum : Nat) | stop | manual
  deriving DecidableEq

def choose (g : Goal) (seconds now : Nat) (observations health : List Reading) : Decision :=
  if !g.enabled || !g.reached seconds then .share
  else if g.resumed then .keepSharing
  else if g.full && g.protect && observed now observations == 0 then .guarded
  else if g.copies > 0 && evidence g.copies now health < 30 then .share
  else if g.full && !g.protect && g.copies == 0 then .stop
  else .verify g.full (max g.copies (if g.full && g.protect then 1 else 0))

theorem lastSeedStays (g : Goal) (seconds now : Nat) (reports health : List Reading)
    (full : g.full = true) (guarded : g.protect = true) (alone : observed now reports = 0) :
    choose g seconds now reports health ∈ [.share, .guarded, .keepSharing] := by
  cases he : g.enabled <;> cases ht : g.reached seconds <;> cases hr : g.resumed <;>
    simp [choose, full, guarded, alone, he, ht, hr]

theorem manualResumeWins (g : Goal) (seconds now : Nat) (reports health : List Reading)
    (enabled : g.enabled = true) (reached : g.reached seconds = true)
    (resumed : g.resumed = true) : choose g seconds now reports health = .keepSharing := by
  simp [choose, enabled, reached, resumed]

theorem noEarlyRetry (g : Goal) (seconds now start : Nat) (reports health : List Reading)
    (required : g.copies > 0) (short : ∀ r ∈ health, start ≤ r.stamp ∧ r.stamp < start + 30) :
    choose g seconds now reports health ∈ [.share, .guarded, .keepSharing] := by
  have incomplete : evidence g.copies now health < 30 := by
    apply Nat.lt_of_not_ge
    intro h
    obtain ⟨r, hr, late, _⟩ :=
      requiresThirtySeconds g.copies now start health (fun r hr => (short r hr).1) h
    exact Nat.not_lt_of_ge late (short r hr).2
  unfold choose
  simp only [required, incomplete, decide_true, Bool.and_self, ite_true]
  split
  · simp
  split
  · simp
  split <;> simp

-- Compute active time from the tick history. A run of long sleep gaps cannot
-- pay off a time goal. An edit starts a new run with the previous credit.
def active : List Nat → Nat
  | t :: s :: older => (if t ≤ s + 30 then t - s else 0) + active (s :: older)
  | _ => 0

structure State where
  goal : Goal
  times : List Nat := []
  reports : List Reading := []
  health : List Reading := []
  decision : Decision := .share

def State.seconds (s : State) : Nat :=
  s.goal.credit + if s.goal.enabled then active s.times else 0

inductive Event where
  | sample (time copies : Nat)
  | unknown (time : Nat)
  | poll (time : Nat)
  | worker (copies : Option Nat)
  | manual
  | setRatio (quarters : Nat)

def pollAt (s : State) (now : Nat) (new : List Reading) : State :=
  let current := { s with
    times := now :: s.times, reports := new ++ s.reports, health := new ++ s.health }
  { current with decision := choose s.goal current.seconds now current.reports current.health }

def step (s : State) : Event → State
  | .sample t n => pollAt s t [⟨t, n⟩]
  | .unknown t => pollAt s t [⟨t, 0⟩]
  | .poll t => pollAt s t []
  | .manual => { s with decision := .manual }
  | .setRatio q =>
    if s.goal.quarters == q then s else
      { goal := { s.goal with quarters := q, resumed := false, credit := s.seconds },
        reports := s.reports }
  | .worker copies =>
    match s.decision with
    | .verify full n =>
      if full && copies.any (· ≥ n) then { s with decision := .stop }
      else { s with decision := .share, health := [] }
    | _ => s

def State.outcome (s : State) : String :=
  let label := match s.decision with
    | .share => "open"
    | .guarded => "protected"
    | .keepSharing => "override"
    | .verify full n => (if full then "full" else "selected") ++ toString n
    | .stop => "goal"
    | .manual => "manual"
  label ++ "@" ++ toString s.seconds

def Event.encode : Event → String
  | .sample t n => s!"{t}/{n}"
  | .unknown t => s!"{t}/?"
  | .poll t => s!"{t}/-"
  | .manual => "manual"
  | .setRatio q => s!"ratio/{q}"
  | .worker none => "check/expired"
  | .worker (some n) => s!"check/{n}"

def make (g : Goal) (events : List Event) : String × String := Id.run do
  let header := [if g.full then "full" else "selected", toString g.quarters,
    toString g.minutes, toString g.copies, toString g.protect.toNat, toString g.resumed.toNat,
    toString g.received, toString g.sent, toString g.credit]
  let mut s : State := { goal := g }
  let mut answers := []
  for event in events do
    s := step s event
    answers := s.outcome :: answers
  return (String.intercalate " " (header ++ events.map Event.encode),
          String.intercalate " " answers.reverse)

private def thresholds : List (String × String) := Id.run do
  let mut traces := []
  for full in [true, false] do
    for protect in [true, false] do
      for copies in [0, 2] do
        for (quarters, minutes, received, sent, credit) in
            [(0, 0, 100, 100, 0), (5, 0, 100, 124, 0), (5, 0, 100, 125, 0),
             (5, 0, 0, 125, 0), (5, 0, 0, 249, 0), (5, 0, 0, 250, 0),
             (0, 1, 100, 200, 59), (0, 1, 100, 0, 60), (5, 1, 100, 124, 60),
             (5, 1, 100, 125, 59), (5, 1, 100, 124, 59)] do
          let g : Goal := { full, protect, copies, quarters, minutes, received, sent, credit }
          for report in [Event.unknown 100, .sample 100 0, .sample 100 1, .sample 100 16] do
            traces := make g [report] :: traces
  return traces.reverse

private def streak (copies : Nat) (times : List Nat) : List Event :=
  times.map (fun t => .sample t copies)

private def continuity : List (String × String) := Id.run do
  let mut traces := []
  for copies in [1, 2, 16] do
    for full in [true, false] do
      for protect in [true, false] do
        let g : Goal := { full, copies, protect }
        let begin := streak copies [100, 108, 116, 124]
        for events in [streak copies [129, 130],
                      [.sample 129 copies, .poll 130, .sample 131 copies],
                      [.sample 129 (copies - 1)] ++ streak copies [130, 138, 146, 154, 160],
                      [.unknown 129] ++ streak copies [130, 138, 146, 154, 160],
                      [.poll 132] ++ streak copies [133, 141, 149, 157, 163]] do
          traces := make g (begin ++ events) :: traces
        for sent in [99, 100] do
          traces := make { g with quarters := 4, sent } (begin ++ [.sample 130 copies]) :: traces
    for protect in [true, false] do
      let g : Goal := { copies, protect }
      let first := streak copies [100, 108, 116, 124, 130]
      for reply in [some (copies - 1), some copies, none] do
        traces := make g (first ++ [.worker reply]) :: traces
      traces := make g (first ++ [.sample 131 (copies - 1), .worker (some copies)]) :: traces
      traces := make g (first ++ [.manual, .worker (some copies)]) :: traces
      -- A refusal, including one that arrives after more reports, always
      -- requires a new interval. Compare every poll around both boundaries.
      for delay in [0, 4] do
        let awaiting := if delay == 0 then first else first ++ [.sample 134 copies]
        let later := streak copies ([136, 144, 152, 160, 165, 166].map (· + delay))
        for refusal in [some (copies - 1), none] do
          traces := make g (awaiting ++ [.worker refusal, .poll (131 + delay)] ++ later) :: traces
  return traces.reverse

private def controls : List (String × String) := Id.run do
  let mut traces := []
  for full in [true, false] do
    for protect in [true, false] do
      let sharing : Goal := { full, protect, quarters := 4, resumed := true, sent := 125 }
      traces := make sharing [.sample 100 1, .setRatio 4, .sample 101 1,
                               .setRatio 5, .sample 102 1] :: traces
      for gap in [1, 30, 31, 600] do
        let timed : Goal := { full, protect, minutes := 1, credit := 30 }
        traces := make timed [.sample 100 1, .sample (100 + gap) 1] :: traces
      for gap in [7, 8, 9] do
        let timed : Goal := { full, protect, minutes := 1, credit := 60 - gap }
        traces := make timed [.sample 100 1, .poll (100 + gap)] :: traces
  let g : Goal := { quarters := 4 }
  for events in [[Event.sample 100 0, .manual], [.unknown 100, .manual],
                 [.sample 100 1, .worker (some 0)], [.sample 100 1, .worker (some 1)],
                 [.sample 100 1, .sample 101 0, .worker (some 1)],
                 [.sample 100 1, .setRatio 8, .worker (some 1), .sample 101 1]] do
    traces := make g events :: traces
  return traces.reverse

def cases : List (String × String) := thresholds ++ continuity ++ controls

end Swell.SeedGoals
