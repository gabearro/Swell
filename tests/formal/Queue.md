# Download queue handoffs

Swell `3e0b85a` differed on **181 of 1,687** histories. The repaired queue
matched all 1,687 in forward and reverse order.

| Before the fix | Histories |
| --- | ---: |
| A slow reply led to a second offer for the same waiting slot | 120 |
| A user had paused one waiter, but Swell still requested the extra offer | 16 |
| Swell started stopping a discovery-only transfer for already covered demand | 45 |

These are overlapping histories and prefixes of one defect. They do not
measure how often worker replies take more than one poll in live use. No
payload oversubscription or restart of a manually paused row was observed.

## Reproduce

From the repository root, run `CPS_WEBTORRENT=0 python3 tests/formal/check.py Queue`.
The [Nim regression](../gui/test_torrent_queue_handoffs.nim) can also run alone
with `CPS_WEBTORRENT=0 nim c -r --mm:atomicArc --threads:on tests/gui/test_torrent_queue_handoffs.nim`.
It failed at the second service tick after the first proposal on the original
release and passed after the repair. The existing
[lifecycle suite](../gui/test_torrent_lifecycle.nim) also passed, including
12,288 delayed queue polls.

| Input | Original | Corrected |
| --- | --- | --- |
| `3 2 +90.2 +1.2` | YYq | dYq |
| `4 2 +90.23 pause2 +1.23` | YYpq | dYpq |
| `4 2 +90.1 ack +1.3 +90.3 +1.3` | XdYq | bdYq |
| `4 2 +90.23 +1.23` | YYqq | YYqq |
| `3 2 +90.2 no +1.2` | Ydq | Ydq |

The first numbers give the row count and slot limit. `+90.2` advances the
clock by 90 seconds and supplies a fresh observation for each connected
client. Only connected rows named after the dot have a ready peer. Rows
start at zero. `ack` accepts the oldest pending change and `no` refuses a
standby change. `pause2` and `resume2` are user commands. `off` disables
automatic yielding, `cap0` allows unlimited downloads and `seed` or `subset`
marks a full or selected download complete.

Results give one character per row. Lowercase `d/q/b/p/s` mean downloading,
queued, discovery-only standby, manually paused and sharing. Uppercase
`Y/W/X/P` mean outstanding worker requests for yield, wake, automatic stop
and manual stop, respectively.

In the first history both active downloads are stalled. Row 1 offers its
slot to row 2. A second tick arrives before the worker replies. Previously
row 0 offered a second slot to the same waiter. In the third history row 0
is already connected for discovery. While row 2 is handing its slot to
row 3, the same double counting causes Swell to disconnect row 0 well
before its five-minute rotation. The last two controls show why a global
ban on concurrent offers would be wrong. Two waiters can use two slots,
and a refusal gives another stalled download a turn.

## Contract and scope

The [queue policy](../../README.md#limits-sources-and-background-operation)
sets the stall grace, priority and slot rules. One outstanding handoff per
waiting transfer is a scheduling consequence of using standby only to
make room for another download. The [queue](../../examples/gui/torrent/queue_bridge.nim)
now subtracts proposed yields from waiting demand while continuing to
charge the occupied slots until the worker replies. A wake or cancellation
of a silent-peer drain does not supply a slot.

Lean computes eligible rows independently from user order, pauses,
completion and discovery state. It proves that the model respects finite
caps and manual pauses, and that arbitrarily many service periods cannot
create excess reservations for fixed demand. If demand falls, existing
requests may finish, but covered demand cannot justify another offer.
The bounded replay also checks interrupted and sustained peer readiness,
priority restoration, manual pauses during preemption, limit changes,
refused requests and wake reservations.

The probe includes the real bridge, uses its in-memory test reset, synthetic
clock, peer snapshots and command mailboxes, and injects worker replies.
It uses one to five transfers, limits zero to four and a temporary home.
The baseline used the released Swell sources and locked dependencies.
The probe starts no worker, GUI, live transfer or network session. It does
not measure real peer behavior, throughput, wall-clock scheduling or the
worker's decision to accept or reject a proposed yield.
