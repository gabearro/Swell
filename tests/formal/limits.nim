## In-memory fixture for one queued row. Supply the clock to the policy
## loader and include the actual temporary control and expiry handlers.
import std/[atomics, os, sets]
import std/times as dates

var probeClock: Time
proc getTime(): Time = probeClock
include ../../examples/gui/torrent/transfer_policy

type
  Row = object
    id: int
    policy: TransferPolicy
    status: int
    paused, clientActive, pausePending, removalPending, queueAfterPause: bool
    location: pointer
  PolicyChange = tuple[index: int, policy: TransferPolicy]
  Edit = ref object
    kind: int
    pauseReset: bool
  Fixture = object
    bandwidthChoices: BandwidthChoices
    activeProfile: BandwidthProfile
    schedules: seq[BandwidthProfile]
    shuttingDown: bool
    edits: tuple[stack: seq[Edit]]
    workerError: string
    folderDraft: JsonNode
    deferredRateDeadline, nextTemporaryDeadline: int

var
  gRuntime: Fixture
  gTorrents: array[1, Row]
  gCommandQueue: tuple[count: Atomic[int]]
const
  tsPaused = 1
  tsError = 2
  editRemove = 1
  MailboxMaxCapacity = 1

# No reactor, UI, file writes, or bridge startup. Simulate an available
# mailbox and apply accepted changes to the queued row synchronously.
template ensureEventLoop() = discard
template enqueueCommand(cmd: untyped): bool = true
template markDirty(mask: untyped) = discard
template showNotice(text: untyped) = discard
template reconcileQueue() = discard
template saveSession() = discard
template queuePause(ids, forQueue: untyped): bool = true
proc configSnapshot(): auto = (bandwidthPercent: 100, downloadBandwidth: 0, uploadBandwidth: 0)
proc findTorrentIdx(id: int): int = id
proc findTorrentById(id: int): ptr Row = addr gTorrents[id]
proc temporaryPause(row: Row): int = row.policy.heldUntil(gRuntime.bandwidthChoices)
proc scheduleTick(clock: DateTime) =
  gRuntime.activeProfile = currentProfile(gRuntime.schedules, clock)
proc applyPolicies(updates: openArray[PolicyChange], deferWhenBusy = false): bool =
  for (i, policy) in updates: gTorrents[i].policy = policy
  true

include ../../examples/gui/torrent/temporary_profiles

proc reopen(seconds: int, resumed: bool) =
  # Serialized policy fields only. An explicit resume recorded during a
  # global pause is a fixture input, not a call to the UI resume command.
  let choices = %gRuntime.bandwidthChoices
  let row = %gTorrents[0].policy
  if resumed: row["resumedDuringPause"] = %gRuntime.bandwidthChoices.pauseUntil
  probeClock = probeClock + initDuration(seconds = seconds)
  gRuntime.bandwidthChoices = loadChoices(choices, probeClock.toUnix.int)
  gTorrents[0].policy = parsePolicy(row, 0)
  gRuntime.nextTemporaryDeadline = 0
  gRuntime.nextTemporaryDeadline.rememberDeadline(gTorrents[0].policy.temporaryPauseUntil)
  gRuntime.nextTemporaryDeadline.rememberDeadline(gTorrents[0].policy.temporaryLimitUntil)
  scheduleTick(probeClock.utc)

proc tzset() {.importc, header: "<time.h>".}

proc interval(words: seq[string]): string =
  # Process-local time zone only. Other traces use an explicit UTC clock.
  putEnv("TZ", words[1])
  tzset()
  let day = words[2].split('-')
  let time = parseInt(words[3])
  let start = dateTime(parseInt(day[0]), Month(parseInt(day[1])), parseInt(day[2]),
                       time div 3600, time div 60 mod 60, time mod 60)
  $(deadlineFor(words[4], start) - start.toTime.toUnix.int)

proc observe(trace: string): string =
  let words = trace.splitWhitespace()
  if words[0] == "deadline": return interval(words)
  gRuntime = Fixture(bandwidthChoices: defaultChoices())
  gTorrents[0] = Row(policy: TransferPolicy(downloadLimit: 35, uploadLimit: 17))
  let monday = dateTime(2026, mDec, 21, zone = utc())
  probeClock = monday.toTime + initDuration(minutes = parseInt(words[0]))
  let ids = toHashSet([0])
  for token in words[1 .. ^1]:
    let f = token.split(':')
    case f[0]
    of "rule":
      let rule = %*{"name": "Rule", "days": parseInt(f[1]), "start": parseInt(f[2]),
                    "end": parseInt(f[3]), "download": parseInt(f[4]), "upload": parseInt(f[5])}
      gRuntime.schedules.add(parseSchedules($(%*[rule])))
      scheduleTick(probeClock.utc)
    of "pick":
      handleProfileCommand("profile", $(%*{"key": f[1]}), ids, probeClock.utc)
    of "save":
      handleProfileCommand("profile", $(%*{"key": "custom", "saveOnly": true,
        "download": parseInt(f[1]), "upload": parseInt(f[2])}), ids, probeClock.utc)
    of "all", "row":
      let action = %*{"action": f[1]}
      if f.len > 2: action["duration"] = %f[2]
      if f.len > 3: action["key"] = %f[3]
      handleProfileCommand(if f[0] == "all": "temporaryAll" else: "temporary",
                           $action, ids, probeClock.utc)
    of "edit":
      let field = newJObject()
      field[f[1]] = %parseInt(f[2])
      gTorrents[0].policy = gTorrents[0].policy.withLimits(field)
    of "tick":
      probeClock = probeClock + initDuration(seconds = parseInt(f[1]))
      scheduleTick(probeClock.utc)
      discard serviceTemporary(probeClock.utc)
    of "reopen": reopen(parseInt(f[1]), false)
    of "resumed": reopen(0, true)
    else: raise newException(ValueError, "Unknown event " & token)
  let choices = gRuntime.bandwidthChoices
  let global = choices.effectiveProfile(gRuntime.activeProfile)
  let row = gTorrents[0].policy
  let rates = row.activeRates
  proc remaining(t: int): string =
    if t == 0: "-" else: $(t - probeClock.toUnix.int)
  let name = if global.name.len == 0: "Settings" else: global.name
  name & "=" & $global.download & "/" & $global.upload & "@" & remaining(choices.limitUntil) &
    " row=" & $rates.download & "/" & $rates.upload & "@" & remaining(row.temporaryLimitUntil) &
    " hold=" & remaining(row.heldUntil(choices))

for line in stdin.lines:
  echo observe(line)
