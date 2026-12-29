# Bandwidth schedules, pauses and deadlines

Run `nice -n 15 python3 tests/formal/check.py Limits` from the Swell root.
The standalone regression is `tests/gui/test_torrent_profile_dates.nim`.
Calendar cases use the installed time zone database. They set `TZ` only
in the test process.

## Contract

The [Swell bandwidth guide](../../docs/transfers.md#bandwidth-limits-and-schedules) gives the first matching
weekly schedule priority over ordinary settings. Windows begin on the
selected days, can cross midnight, and last a full day if their endpoints
coincide. A manual profile can replace that schedule. A timed limit must
yield to the current underlying choice when it ends, even if a rule changed
during sleep. Row caps and global caps are observed separately in KiB/s.

The existing [profile tests](../gui/test_torrent_profiles.nim) also specify
that a manual speed edit displaces a row's timer, while an unrelated edit
preserves it. Overlapping row and global pauses last until both have ended.
A recorded manual resume exempts a row from the current global pause only.
A subsequent pause applies again even if its deadline is identical.

Lean represents a weekly window by elapsed minutes since each selected
start. It proves positive duration bounded by one day, independent pause
sources, and that waking and reopening is equivalent to sleeping through
both intervals for every combination of deadlines and elapsed times.
The executable checks comprise 392 weekly schedule cases, 456 control
histories and 39 calendar cases. They run in both orders.

## Observations

In Swell `3e0b85a`, three calendar cases differed. For example,
`deadline America/Nuuk 2026-03-27 84600 tomorrow` starts at 23:30 local.
It returned 84,600 seconds to Sunday instead of 1,800 to Saturday.
Saturday skipped its last hour. Advancing Friday's date while preserving
23:30 landed inside that gap, which normalized to Sunday before truncation.
[`deadlineFor`](../../examples/gui/torrent/temporary_policy.nim) now advances
the date alone before resolving midnight in the original zone. The replay
then matched all 887 cases. The separate Nim regression also failed before
and passed after the change.

## Scope

The probe supplies a deterministic clock and one queued transfer to
[`transfer_policy.nim`](../../examples/gui/torrent/transfer_policy.nim) and
[`temporary_profiles.nim`](../../examples/gui/torrent/temporary_profiles.nim).
The first token of a history gives minutes since Monday 00:00 UTC. Each
`rule` gives day mask, start, end and two rates. A `tick` services timers
and a `reopen` reloads policy JSON after the indicated number of seconds.
`resumed` supplies an already recorded resume exception. It does not drive
the UI command. The reply gives the global profile and row rates, remaining
seconds on each limit and the effective hold. `Settings=0/0` means the
policy layer deferred to ordinary settings.

The fixture uses an available mailbox and in-memory policy fields. It
does not exercise the bridge's session file writer, live worker admission,
UI rendering, actual transfer rates or time zone changes during a hold.
