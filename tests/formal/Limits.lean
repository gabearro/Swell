import Std

/-! Local bandwidth policy. A schedule is a set of weekly start instants
    with half-open durations. A timed control is a lease on one scope.
    Sleeping and reopening advance the same clock. Rates are in KiB/s. -/
namespace Swell.Limits

abbrev Rates := Nat × Nat

structure Rule where
  days : Nat
  start : Nat
  stop : Nat
  rates : Rates

def Rule.duration (r : Rule) :=
  let span := (r.stop + 1440 - r.start) % 1440
  if span = 0 then 1440 else span

def Rule.covers (r : Rule) (minute : Nat) : Bool :=
  (List.range 7).any fun day =>
    r.days.testBit day &&
    (minute + 10080 - (day * 1440 + r.start)) % 10080 < r.duration

theorem duration_bounds (r : Rule) :
    0 < r.duration ∧ r.duration ≤ 1440 ∧ (r.start = r.stop → r.duration = 1440) := by
  simp only [Rule.duration]
  split <;> omega

def keep (now deadline : Nat) := if now < deadline then deadline else 0

/-- For any two chronologically ordered wakeups, clearing expired timers
    after each one agrees with a single restore at the later instant. -/
theorem restore_later (first second stop : Nat) (ordered : first ≤ second) :
    keep second (keep first stop) = keep second stop := by
  by_cases live : first < stop
  · simp [keep, live]
  · have expired : ¬ second < stop := by omega
    simp [keep, live, expired]

inductive Span where
  | short | hour | midnight | off

def Span.key : Span → String
  | .short => "15m"
  | .hour => "1h"
  | .midnight => "tomorrow"
  | .off => ""

def Span.stop (s : Span) (now : Nat) : Nat :=
  match s with
  | .short => now + 900
  | .hour => now + 3600
  | .midnight => (now / 86400 + 1) * 86400
  | .off => 0

structure Plan where
  now : Nat
  selected : String := "automatic"
  custom : Rates := (4096, 512)
  base : Rates := (35, 17)
  appCap : Nat := 0
  appKey : String := ""
  rowCap : Nat := 0
  rowRates : Rates := (0, 0)
  appPause : Nat := 0
  rowPause : Nat := 0
  resumed : Bool := false

def Plan.hold (p : Plan) := if p.resumed then p.rowPause else max p.rowPause p.appPause

/-- An exception for the current global pause cannot bypass a row's
    independent hold. Without an exception either live hold suffices. -/
theorem hold_sources (p : Plan) (t : Nat) :
    t < p.hold ↔ t < p.rowPause ∨ (p.resumed = false ∧ t < p.appPause) := by
  unfold Plan.hold
  cases p.resumed <;> simp <;> omega

def profile (p : Plan) (rules : List Rule) (key : String) : String × Rates :=
  match key with
  | "balanced" => ("Balanced", 8192, 1024)
  | "background" => ("Background", 1024, 128)
  | "unlimited" => ("Unlimited", 0, 0)
  | "custom" => ("Custom", p.custom)
  | _ => match rules.find? (·.covers (p.now / 60)) with
    | some rule => ("Rule", rule.rates)
    | none => ("Settings", 0, 0)

inductive Event where
  | pick (key : String)
  | save (rates : Rates)
  | cap (app : Bool) (span : Span) (key : String)
  | pause (app : Bool) (span : Span)
  | resumed
  | edit (field : String) (value : Nat)
  | after (reopen : Bool) (seconds : Nat)

def step (p : Plan) : Event → Plan
  | .pick key => { p with selected := key, appCap := 0 }
  | .save rates => { p with custom := rates }
  | .cap true span key => { p with appCap := span.stop p.now, appKey := key }
  | .cap false span key =>
    { p with rowCap := span.stop p.now, rowRates := (profile p [] key).2 }
  | .pause true span => { p with appPause := span.stop p.now, resumed := false }
  | .pause false span => { p with rowPause := span.stop p.now }
  | .resumed => { p with resumed := true }
  | .edit "uploadLimit" n => { p with base := (p.base.1, n), rowCap := 0 }
  | .edit "downloadLimit" n => { p with base := (n, p.base.2), rowCap := 0 }
  | .edit _ _ => p
  | .after _ elapsed =>
    let t := p.now + elapsed
    { p with now := t, rowCap := keep t p.rowCap, appCap := keep t p.appCap,
             appPause := keep t p.appPause, rowPause := keep t p.rowPause }

/-- Every combination of the four timed controls has the same outcome
    after intervening ticks as after sleeping through all of them. -/
theorem wake_and_reopen (p : Plan) (a b : Nat) :
    step (step p (.after false a)) (.after true b) =
    step p (.after true (a + b)) := by
  have later : p.now + a ≤ p.now + a + b := by omega
  simp only [step, ← Nat.add_assoc, restore_later _ _ _ later]

def scope (app : Bool) := if app then "all:" else "row:"

def token : Event → String
  | .pick key => "pick:" ++ key
  | .save (d,u) => s!"save:{d}:{u}"
  | .cap app .off _ => scope app ++ "endLimit"
  | .cap app span key => scope app ++ s!"limit:{span.key}:{key}"
  | .pause app .off => scope app ++ "endPause"
  | .pause app span => scope app ++ "pause:" ++ span.key
  | .resumed => "resumed"
  | .edit field n => s!"edit:{field}:{n}"
  | .after restart elapsed => (if restart then "reopen:" else "tick:") ++ toString elapsed

def answer (rules : List Rule) (p : Plan) : String :=
  let remaining := fun (t : Nat) => if t ≤ p.now then "-" else toString (t - p.now)
  let key := if p.now < p.appCap then p.appKey else p.selected
  let (name, d, u) := profile p rules key
  let (rd, ru) := if p.now < p.rowCap then p.rowRates else p.base
  s!"{name}={d}/{u}@{remaining p.appCap} row={rd}/{ru}@{remaining p.rowCap} hold={remaining p.hold}"

def sample (rules : List Rule) (minute : Nat) (events : List Event) : String × String :=
  let windows := rules.map fun r => s!"rule:{r.days}:{r.start}:{r.stop}:{r.rates.1}:{r.rates.2}"
  (String.intercalate " " (toString minute :: windows ++ events.map token),
   answer rules (events.foldl step { now := minute * 60 }))

def morning : Rule := ⟨1, 540, 660, 10, 5⟩
def noon : Rule := ⟨1, 660, 720, 12, 6⟩
def scheduleCases : List (String × String) :=
  let night : Rule := ⟨64, 1380, 30, 20, 0⟩
  let full : Rule := ⟨42, 360, 360, 0, 11⟩
  let fallback : Rule := ⟨127, 0, 0, 100, 50⟩
  [[morning, noon], [full, night], [morning, night, fallback], [fallback, morning, night]].flatMap
    fun rules => (List.range 7).flatMap fun day =>
      [0,29,30,359,360,539,540,659,660,719,720,1379,1380,1439].map fun minute =>
        sample rules (day * 1440 + minute) []

open Event Span

def controls : List (String × String) :=
  [655, 1435].flatMap fun start =>
    let run := sample [morning, noon] start
    let rows := [cap false hour "background", cap true short "balanced"]
    let holds := [pause true hour, pause false short]
    let examples := [rows, rows ++ [edit "uploadLimit" 21], rows ++ [edit "downloadLimit" 0],
      rows ++ [edit "seedMinutes" 5], rows ++ [cap false off ""], rows ++ [cap true off ""],
      rows ++ [pick "automatic"], rows ++ [pick "unlimited"], holds,
      holds ++ [pause true off], holds ++ [pause false off], holds.reverse,
      [pause true short, pause false hour], [pause false hour, pause true short, pause true off],
      [pause true midnight, resumed], [pause true midnight, resumed, pause false short],
      [pause true midnight, resumed, after false 60, pause true midnight],
      [save (444,11), pick "custom", cap true short "balanced", save (777,22)],
      [save (444,0), cap false hour "custom", cap true short "unlimited"],
      [pick "balanced", cap false short "unlimited", pause true short, pause false hour],
      [pick "background", save (333,99)], [pick "unlimited", cap true short "custom"],
      [cap true short "balanced", cap true hour "unlimited"], rows ++ holds]
    let transitions := examples.flatMap fun events =>
      [false,true].flatMap fun restart =>
        [0,899,900,3600].map fun elapsed => run (events ++ [after restart elapsed])
    let boundaries := [short, hour, midnight].flatMap fun span =>
      let duration := span.stop (start * 60) - start * 60
      [false,true].flatMap fun app =>
        let events := [pick "custom", cap app span "background", pause (!app) span]
        [false,true].flatMap fun restart =>
          [duration - 1, duration, duration + 1].map fun elapsed =>
            run (events ++ [after restart elapsed])
    transitions ++ boundaries

-- Local calendar dates with known day lengths. Samples are taken before
-- any offset change on that day. A gap on a later day has no effect.
def calendar : List (String × String) :=
  let dates := [("UTC", "2026-12-31", 86400, [0, 86399]),
    ("UTC", "2028-02-29", 86400, [43200]),
    ("America/New_York", "2026-03-08", 82800, [0, 5400]),
    ("America/New_York", "2026-11-01", 90000, [0]),
    ("America/Nuuk", "2026-03-27", 86400, [82799, 82800, 84600, 86399]),
    ("America/Nuuk", "2026-03-28", 82800, [0, 81000]),
    ("America/Santiago", "2026-09-05", 86400, [84600])]
  dates.flatMap fun (zone, day, length, times) =>
    times.flatMap fun start =>
      [short, hour, midnight].map fun span =>
        let stop := if span.key == "tomorrow" then length else span.stop start
        (s!"deadline {zone} {day} {start} {span.key}", toString (stop - start))

def cases : List (String × String) := scheduleCases ++ controls ++ calendar

end Swell.Limits
