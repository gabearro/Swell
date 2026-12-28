import Std

/- Swell peer budget contract. Limits, live occupancy and returned allowances
   are observations from the app. No assumptions about its allocation order. -/
namespace Swell.PeerSlots

structure Grant where
  limit : Nat
  held : Nat
  allowed : Nat

def Grant.charge (g : Grant) := max g.held g.allowed
def Grant.demand (g : Grant) := max g.held g.limit
def total (f : Grant → Nat) (xs : List Grant) := (xs.map f).sum

-- A socket is still charged while closing. Never admit new sockets against
-- that space. In an idle session use integer max-min fairness, allowing ties.
def Contract (slots : Nat) (xs : List Grant) : Prop :=
  (∀ g ∈ xs, g.allowed ≤ g.limit) ∧
  total Grant.charge xs = min (total Grant.demand xs) (max slots (total Grant.held xs)) ∧
  (total Grant.held xs = 0 →
    ∀ g ∈ xs, g.allowed < g.limit → ∀ other ∈ xs, other.allowed ≤ g.allowed + 1)

instance (slots : Nat) (xs : List Grant) : Decidable (Contract slots xs) := by
  unfold Contract
  infer_instance

private theorem demandBound (xs : List Grant) (h : ∀ g ∈ xs, g.allowed ≤ g.limit) :
    total Grant.charge xs ≤ total Grant.demand xs ∧
    (total Grant.charge xs = total Grant.demand xs → ∀ g ∈ xs, g.limit ≤ g.charge) := by
  induction xs with
  | nil => simp [total]
  | cons g xs ih =>
    simp only [List.forall_mem_cons] at h ⊢
    obtain ⟨le, eq⟩ := ih h.2
    have hg := h.1
    simp only [total, List.map_cons, List.sum_cons] at le eq ⊢
    unfold Grant.charge Grant.demand at *
    refine ⟨by omega, fun _ => ⟨by omega, eq ?_⟩⟩
    omega

-- For arbitrary library sizes and distributions of existing peers, if
-- even one torrent could take more, every usable slot is accounted for.
theorem noIdleCapacity {slots : Nat} {xs : List Grant} (ok : Contract slots xs)
    {g : Grant} (member : g ∈ xs) (wants : g.charge < g.limit) :
    slots ≤ total Grant.charge xs := by
  have ne : total Grant.charge xs ≠ total Grant.demand xs := fun h =>
    (Nat.not_le_of_lt wants) ((demandBound xs ok.1).2 h g member)
  have := ok.2.1
  omega

def parse : List Nat → Option (List Grant)
  | [] => some []
  | l :: h :: a :: rest => (parse rest).map (⟨l, h, a⟩ :: ·)
  | _ => none

-- Input generation lives here so the probe cannot silently skip a budget.
def cases : List (String × String) := Id.run do
  let caps : List Nat := [1, 2, 3, 6, 7, 9, 20]
  let mut rows := []
  for descriptors in [16, 32, 64, 96, 128, 256, 512] do
    for a in caps do
      for b in caps do
        for c in caps do
          for d in caps do
            for busy in [0, 1] do
              let k := String.intercalate " " ([descriptors, busy, a, b, c, d].map toString)
              rows := (k, "fair use of available slots") :: rows
  return rows.reverse

-- Ties may go either way. Check the observed grants as a relation rather
-- than requiring the same registration order or one preferred recipient.
def accepts (key _expected observed : String) : Bool := Id.run do
  let some (_ :: busy :: limits) := (key.splitOn " ").mapM String.toNat? | return false
  let some (slots :: raw) := (observed.splitOn " ").mapM String.toNat? | return false
  let some grants := parse raw | return false
  if grants.map Grant.limit != limits then return false
  if (grants.drop 1).any (·.held != 0) then return false
  if busy == 0 && grants.any (·.held != 0) then return false
  return decide (Contract slots grants)

end Swell.PeerSlots
