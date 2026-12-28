# Seeding goals

[Swell's seeding policy](../../README.md#limits-sources-and-background-operation)
allows the first enabled ratio or time goal to trigger a pause. A healthy
swarm goal can stand alone or add a requirement for 30 seconds of observed
complete copies. Last-seed protection applies to full seeds. A tracker count
cannot satisfy either safeguard. Manual pause remains available, and resuming
after a goal stop lets the user keep sharing.

Run `python3 tests/formal/check.py SeedGoals` from the Swell root.
[SeedGoals.lean](SeedGoals.lean) uses integer cross multiplication for ratios
and measures health over adjacent reports at most eight seconds apart.
`noEarlyRetry` proves that any history shorter than 30 seconds after a
refusal cannot authorize another healthy stop, even if the retained peer
display or the active time suggests otherwise. Separate theorems cover
protected last seeds and manual resume.

[The probe](seed_goals.nim) passes synthetic readings to `applyPeerRead` and
`serviceSeeding`. It drains the real mailbox, checks stops with an in-memory
full seed through `claimSeedStop`, and delivers replies to `finishSeedCheck`.
It also exercises `queuePause` and goal edits. Each result shows the decision
and active seconds after every event. The trace header gives the transfer
type, ratio in quarters, minutes, healthy copies, protection, resume override,
received and sent bytes, and prior active seconds. A tick such as `130/1`
observes one copy, `131/-` has no new report and `132/?` reports unknown
availability. The fixture always supplies an optimistic tracker estimate.

## Reproduced early retry

On Swell `3e0b85a`, 24 of 528 cases differed. For example, try this trace.

```text
full 0 0 1 1 0 100 100 0 100/1 108/1 116/1 124/1 130/1 check/0 131/- 136/1 144/1 152/1 160/1
```

The worker saw no other complete copy at the final check. The next poll
reused the report from 130, so another check was issued at 160. Only 24
seconds had elapsed since the first fresh report at 136. A positive worker
check could then pause the transfer early.

On refusal, [the bridge](../../examples/gui/torrent/bridge.nim) now remembers
the latest report timestamp. [The queue](../../examples/gui/torrent/queue_bridge.nim)
requires a newer report to start another healthy interval. The peer display
is unchanged. After the fix, all 528 cases matched in both replay orders.
[The regression](../gui/test_torrent_seed_goals.nim) also checks duplicate
reports, delayed refusals and successful approval after the full interval.

The proofs cover the model. The replay samples whole-second ticks, quarter
ratios, a 200-byte payload and a 100-byte selection. It injects live or
expired tickets explicitly and models the two phases of a stop separately.
It does not measure scheduler timing, test physical peer independence or
open a real library, socket or GUI.
