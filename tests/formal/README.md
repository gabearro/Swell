# Swell transfer policy checks

The [Nimble test suite](../../docs/development.md#tests-and-ci) exercises individual
features. These additional checks ask whether Swell makes the expected
decision over sequences of changes. Lean supplies input histories and
proves properties of the policy. Nim drives the production code and
reports the resulting decisions. The probes run with isolated home and
working directories. They never open the application or a real library.

## Run

Use the usual Swell development setup, Python 3 and the version in
[lean-toolchain](lean-toolchain). To install the latter with Elan, run
`elan toolchain install leanprover/lean4:v4.35.0`. From the Swell root
run any of the following commands.

```sh
nimble testContracts -y
python3 tests/formal/check.py Queue SeedGoals
python3 tests/formal/check.py PeerSlots --trace '256 0 6 6 6 20'
python3 tests/formal/check.py --against /path/to/another/configured/Swell
python3 tests/formal/check.py --json /tmp/swell-replay.json
```

The [runner](check.py) uses the models and probes from this tree even
when comparing an older checkout. It sends each probe only the inputs,
checks for missing or duplicate cases, and requires identical answers
in reverse order. [Replay.lean](Replay.lean) checks the imported
theorems, generators and acceptance predicates for unsupported axioms.
Status 0 means agreement, 1 indicates at least one differing observation,
and 2 indicates an incomplete or invalid run. The ordinary suite and app
build do not require Lean. The JSON report lists every difference. Each
model's `contract_sha256` identifies the Lean source, Nim probe and
ordered input histories for comparison across runs.
Copy an input from the report into `--trace` to print its result on one
checkout. Use `--limit N` to set the number of examples printed per model.

To reproduce the baseline without changing your working copy, use an
empty directory outside the CPS workspace so the old checkout loads
its pinned dependencies.

```sh
work=$(mktemp -d)
git archive 3e0b85a8c206799268a6083f797e075ad9495ab3 | tar -xf - -C "$work"
(cd "$work" && nimble install -d -y && nimble setup -y)
python3 tests/formal/check.py --against "$work" --json "$work/before.json"
```

The original checkout should return status 1. This compares the same
contracts and adapters without launching either version of Swell.

## Results

The baseline is Swell `3e0b85a`. Each input counts once. Several prefixes
and ordering variants can reveal the same defect.

| Model | What a user would notice | Cases | Baseline differences |
|---|---|---:|---:|
| [PeerSlots](PeerSlots.lean) | Unused capacity when other transfers hit their caps | 33,614 | 8 |
| [Queue](Queue.md) | Two stalled downloads yielding for one waiting transfer | 1,687 | 181 |
| [Limits](Limits.md) | “Until tomorrow” persisting through the next day | 887 | 3 |
| [SeedGoals](SeedGoals.md) | Stopping early after a failed healthy-swarm check | 528 | 24 |
| **Total** | **4 models** | **36,716** | **216** |

All 36,716 cases matched in both orders after the fixes. Each model
had the same fingerprint as its baseline. For example, with two active
downloads and one waiting, the bridge now waits for the first worker's
reply before asking another transfer to yield for that same waiter.

The source notes describe the individual comparisons and limitations.
These are bounded observations of the bridge and its policy modules.
They do not prove the entire application, its concurrent scheduling or
the behavior of a public swarm. The engine has its own independent
models under `cps-bittorrent/formal`.

### Peer allowances

The [probe](peer_slots.nim) registers four in-memory transfers. The model
varies the descriptor budget, all combinations of seven requested caps,
and whether the first transfer already owns connections and an outstanding
dial. Each observation contains the slot count followed by triples of
requested limit, held connections and assigned allowance.

Lean checks per-transfer caps and total usable allowance, charging occupied
slots even when the new limit is lower. With no existing peers, an unsatisfied
transfer may trail any other transfer by at most one slot. Ties can go either
way. The theorem `noIdleCapacity` applies to any list satisfying the contract.
The slot count is an input to that contract, so this does not verify operating
system descriptor accounting or time-based rotation.

With 26 slots and limits 6, 6, 6 and 9 or 20 in any order, only 25 were
assigned before the fix. The last transfer can now take both spare slots.
The [conventional regression](../gui/test_torrent_descriptors.nim) checks
release as a connection and then an outstanding dial retire.
