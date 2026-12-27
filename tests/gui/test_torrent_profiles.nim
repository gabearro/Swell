## In-memory bridge tests, with synthetic clock steps and no network worker.
import std/importutils

# Count full-library timer passes without a timing-dependent assertion.
var timerScans: int
template torrentTimerScanFixture() = inc timerScans

include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

proc resetProfiles() =
  bridgeResetForTest()
  gEventLoopRunning = true
  gRuntime.shuttingDown = false
  gRuntime.workerError = ""
  gRuntime.portMappingEnabled = false
  gShutdownComplete.store(false)

proc profilePatch(operation, value: string, ids = ""): BridgeDispatchTestResult {.discardable.} =
  issue(tagLibraryCommand, [input(fldLibraryIds, ids), input(fldLibraryOperation, operation),
    input(fldLibraryValue, value)])

proc acknowledge(id: int) =
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
  discard processUiEvents()

proc addRow(id: int, paused = false) =
  doAssert registerTorrent("Profile " & $id, "", paused, @[],
      torrentPath = "profile-" & $id & ".torrent") == id

proc deadlines() =
  let clock = dateTime(2026, mDec, 31, 23, 55, 0, 0, utc())
  doAssert deadlineFor("15m", clock) == clock.toTime.toUnix + 900
  doAssert deadlineFor("1h", clock) == clock.toTime.toUnix + 3600
  doAssert deadlineFor("tomorrow", clock) == dateTime(2027, mJan, 1, zone = utc()).toTime.toUnix
  # Includes the US spring and autumn transitions when run under a US
  # timezone. The midnight boundary is local for every timezone.
  for (month, day) in [(mMar, 8), (mNov, 1)]:
    let start = dateTime(2026, month, day)
    doAssert deadlineFor("tomorrow", start) == dateTime(2026, month, day + 1).toTime.toUnix
  doAssertRaises(ValueError): discard deadlineFor("forever", clock)
  let current = getTime().toUnix.int
  let malformed = %*{"selected": "custom", "customDownload": -1, "customUpload": 8,
    "temporary": "unlimited", "limitUntil": current - 1, "pauseUntil": current + 200_000}
  doAssert loadChoices(malformed, current) == defaultChoices()
  let row = parsePolicy(%*{"temporaryLimitUntil": current + 100, "temporaryDownload": 40,
    "temporaryUpload": -1, "temporaryPauseUntil": current - 2, "downloadLimit": 71}, 0)
  doAssert row.temporaryPauseUntil == 0 and row.activeRates == (71, 0)
  echo "PASS: local tomorrow, fixed intervals, expired and invalid session timers"

proc globalProfiles() =
  resetProfiles()
  gDownloadBandwidth = "3"
  gDownloadBandwidthUnit = "MiB"
  gUploadBandwidth = "500"
  gUploadBandwidthUnit = "KiB"
  gBandwidthPercent = "50"
  let baseline = parseJson(bandwidthJson())
  doAssert baseline["downloadBps"].getInt == 3 * 524288
  doAssert baseline["uploadBps"].getInt == 250 * 1024
  for (key, down, up) in [("unlimited", 0, 0), ("balanced", 8192, 1024), ("background", 1024, 128)]:
    let reply = profilePatch("profile", $(%*{"key": key}))
    let snapshot = parseJson(reply.stringValue(fldBandwidthState))
    doAssert snapshot["current"].getStr == key and snapshot["choices"].len == 4
    let cmd = gCommandQueue.drainAll()
    doAssert cmd.len == 1 and cmd[0].kind == cmdSaveSettings
    doAssert cmd[0].config.downloadBandwidth == down * 1024
    doAssert cmd[0].config.uploadBandwidth == up * 1024
    doAssert cmd[0].config.bandwidthPercent == 100
  library("", "profile", """{"key":"custom","download":444,"upload":11,"saveOnly":true}""")
  doAssert gRuntime.bandwidthChoices.currentKey == "background"
  library("", "profile", """{"key":"custom"}""")
  let snapshot = settingsJson()
  doAssert snapshot["bandwidthProfiles"]["selected"].getStr == "custom"
  doAssert snapshot["downloadBandwidth"].getStr == "3" and snapshot["bandwidthPercent"].getStr == "50"
  library("", "temporaryAll", """{"action":"limit","duration":"15m","key":"background"}""")
  let deadline = gRuntime.bandwidthChoices.limitUntil
  doAssert deadline > getTime().toUnix.int
  doAssert configSnapshot().downloadBandwidth == 1024 * 1024
  let saved = parseJson(buildSessionJson())
  resetProfiles()
  doAssert restoreSessionFromJson(saved) == 0
  doAssert gRuntime.bandwidthChoices.currentKey == "background"
  discard serviceTemporary(fromUnix(deadline.int64 - 1).local)
  doAssert configSnapshot().downloadBandwidth == 1024 * 1024
  discard serviceTemporary(fromUnix(deadline.int64).local)
  doAssert configSnapshot().downloadBandwidth == 444 * 1024
  doAssert configSnapshot().uploadBandwidth == 11 * 1024
  library("", "temporaryAll", """{"action":"limit","duration":"1h","key":"unlimited"}""")
  library("", "profile", """{"key":"automatic"}""")
  doAssert gRuntime.bandwidthChoices.limitUntil == 0
  doAssert configSnapshot().downloadBandwidth == 3 * 1024 * 1024
  doAssert configSnapshot().bandwidthPercent == 50
  library("", "profile", """{"key":"custom"}""")
  issue(tagSaveSettings, [input(fldMaxConcurrent, "2")])
  doAssert gRuntime.bandwidthChoices.currentKey == "custom"
  issue(tagSaveSettings, [input(fldMaxDownloadRate, "5")])
  doAssert gRuntime.bandwidthChoices.currentKey == "automatic"
  doAssert configSnapshot().downloadBandwidth == 5 * 1024 * 1024
  echo "PASS: global choices, custom persistence, sleep, explicit profile and Settings overrides"

proc scheduleOverrides() =
  resetProfiles()
  let clock = dateTime(2026, mDec, 21, 10, 55, 0, 0, utc())
  gRuntime.scheduleRules = """[
    {"name":"Morning","days":1,"start":540,"end":660,"download":10,"upload":5},
    {"name":"Day","days":1,"start":660,"end":720,"download":12,"upload":6}]"""
  gRuntime.schedules = parseSchedules(gRuntime.scheduleRules)
  scheduleTick(clock)
  doAssert configSnapshot().downloadBandwidth == 10 * 1024
  handleProfileCommand("temporaryAll", """{"action":"limit","duration":"15m","key":"balanced"}""",
                       initHashSet[int](), clock)
  scheduleTick(clock + initDuration(minutes = 10))
  doAssert configSnapshot().downloadBandwidth == 8192 * 1024
  discard serviceTemporary(clock + initDuration(minutes = 15))
  doAssert configSnapshot().downloadBandwidth == 12 * 1024
  doAssert parseSchedules(settingsJson()["scheduleRules"].getStr) == gRuntime.schedules
  echo "PASS: temporary caps restore the currently matching schedule across a rule boundary"

proc rowLimits() =
  resetProfiles()
  addRow(0)
  addRow(1, true)
  library("0,1", "limits", """{"downloadLimit":35,"uploadLimit":17}""")
  discard gCommandQueue.drainAll()
  let reply = profilePatch("temporary", """{"action":"limit","duration":"1h","key":"background"}""", "0,1")
  let rows = parseJson(reply.stringValue(fldTorrents))
  doAssert rows[0]["activeTimers"]["download"].getInt == 1024 and rows[0]["downloadLimit"].getInt == 35
  doAssert rows[1]["activeTimers"]["upload"].getInt == 128 and rows[1]["uploadLimit"].getInt == 17
  let commands = gCommandQueue.drainAll()
  var sample = gTorrents[0]
  sample.openingSource = false
  sample.downloadRate = 40 * 1024
  doAssert "download limit" notin transferDiagnosis(sample, ActivityMetrics())
  sample.downloadRate = 1024 * 1024
  doAssert "download limit" in transferDiagnosis(sample, ActivityMetrics())
  doAssert commands.len == 1 and commands[0].kind == cmdTransferPolicy
  doAssert commands[0].policies.len == 1 and commands[0].policies[0].id == 0
  when declared(newTransferLimiter):
    gSharedBandwidthLimiter = newBandwidthLimiter(uploadBps = 64 * 1024, percent = 100)
    let limiter = transferBandwidth(commands[0].policies[0].policy)
    doAssert limiter.effectiveRate(Download) == (1024 * 1024).float
    doAssert limiter.effectiveRate(Upload) == (64 * 1024).float
    gSharedBandwidthLimiter = nil
  library("0", "priority", "first")
  library("0", "limits", """{"seedMinutes":2}""")
  doAssert gTorrents[0].policy.activeRates == (1024, 128)
  let snapshot = parseJson(buildSessionJson())
  resetProfiles()
  doAssert restoreSessionFromJson(snapshot) == 0
  doAssert gTorrents[0].policy.activeRates == (1024, 128)
  doAssert gTorrents[1].paused and gTorrents[1].policy.activeRates == (1024, 128)
  library("1", "limits", """{"uploadLimit":21}""")
  doAssert gTorrents[1].policy.activeRates == (35, 21)
  discard gCommandQueue.drainAll()
  doAssert serviceTemporary(fromUnix(gTorrents[0].policy.temporaryLimitUntil.int64 + 3600).local)
  let expiry = gCommandQueue.drainAll()
  doAssert expiry.len == 1 and expiry[0].policies[0].policy.activeRates == (35, 17)
  doAssert gTorrents[1].paused and gTorrents[1].policy.activeRates == (35, 21)
  doAssert gRuntime.nextTemporaryDeadline == 0
  echo "PASS: selected speed overrides, real limiter hierarchy, policy edits, expiry and restart"

proc queuedPauses() =
  resetProfiles()
  gRuntime.maxConcurrent = "1"
  addRow(0)
  addRow(1)
  addRow(2, true)
  discard gCommandQueue.drainAll()
  library("0,2", "temporary", """{"action":"pause","duration":"15m"}""")
  doAssert gTorrents[0].pausePending and gTorrents[0].queueAfterPause
  doAssert not gTorrents[1].clientActive and gTorrents[2].temporaryPause == 0
  doAssert not parseJson(buildSessionJson())["torrents"][0]["paused"].getBool
  acknowledge(0)
  doAssert gTorrents[0].status == tsQueued and not gTorrents[0].clientActive
  doAssert gTorrents[1].clientActive
  let deadline = gTorrents[0].temporaryPause
  let data = parseJson(buildSessionJson())
  resetProfiles()
  doAssert restoreSessionFromJson(data) == 0
  doAssert gTorrents[0].temporaryPause == deadline and not gTorrents[0].clientActive
  doAssert gTorrents[1].clientActive and gTorrents[2].paused
  doAssert serviceTemporary(fromUnix(deadline.int64).local)
  doAssert gTorrents[1].pausePending and not gTorrents[0].clientActive
  acknowledge(1)
  doAssert gTorrents[0].clientActive and gTorrents[2].paused
  library("0", "temporary", """{"action":"pause","duration":"1h"}""")
  library("0", "pause")
  acknowledge(0)
  doAssert gTorrents[0].paused and gTorrents[0].temporaryPause == 0
  discard serviceTemporary(now() + initDuration(hours = 2))
  doAssert gTorrents[0].paused and gTorrents[1].clientActive
  echo "PASS: timed pauses yield queue slots, retain order on restore and respect manual pauses"

proc globalPauses() =
  resetProfiles()
  addRow(0)
  addRow(1, true)
  let payload = """{"action":"pause","duration":"tomorrow"}"""
  library("", "temporaryAll", payload)
  let deadline = gRuntime.bandwidthChoices.pauseUntil
  acknowledge(0)
  addRow(2)
  doAssert not gTorrents[2].clientActive and gTorrents[2].temporaryPause == deadline
  let rows = parseJson(profilePatch("temporaryAll", payload).stringValue(fldTorrents))
  doAssert rows[2]["state"].getStr == "paused" and rows[2]["activeTimers"]["pauseUntil"].getInt == deadline
  doAssert not rows[1].hasKey("activeTimers")
  issue(tagResumeTorrent, [input(fldActionTorrentId, 0)])
  doAssert gTorrents[0].clientActive and not gTorrents[2].clientActive
  let data = parseJson(buildSessionJson())
  resetProfiles()
  doAssert restoreSessionFromJson(data) == 0
  doAssert gTorrents[0].clientActive and not gTorrents[2].clientActive
  library("", "temporaryAll", payload)
  acknowledge(0)
  doAssert gTorrents[0].temporaryPause == deadline
  library("2", "temporary", """{"action":"pause","duration":"1h"}""")
  library("", "temporaryAll", """{"action":"endPause"}""")
  doAssert gTorrents[0].clientActive and gTorrents[1].paused and not gTorrents[2].clientActive
  library("2", "resume")
  doAssert gTorrents[2].clientActive
  library("", "temporaryAll", """{"action":"pause","duration":"15m"}""")
  acknowledge(0)
  acknowledge(2)
  doAssert serviceTemporary(now() + initDuration(hours = 1))
  doAssert gTorrents[0].clientActive and gTorrents[1].paused and gTorrents[2].clientActive
  echo "PASS: app-wide holds cover new additions, preserve independent holds and allow manual resume"

proc reconnectAndRetry() =
  resetProfiles()
  addRow(0)
  gTorrents[0].downloadDir = "/Volumes/ProfileTest"
  library("0", "unmount", "/Volumes/ProfileTest")
  acknowledge(0)
  doAssert gTorrents[0].status == tsWaiting
  library("0", "temporary", """{"action":"pause","duration":"15m"}""")
  let deadline = gTorrents[0].temporaryPause
  doAssert deadline > getTime().toUnix.int
  library("0", "mount", "/Volumes/ProfileTest")
  doAssert not gTorrents[0].clientActive and gTorrents[0].status == tsQueued
  doAssert serviceTemporary(fromUnix(deadline.int64).local)
  doAssert gTorrents[0].clientActive
  library("0", "temporary", """{"action":"pause","duration":"1h"}""")
  library("0", "resume")
  acknowledge(0)
  doAssert gTorrents[0].clientActive and gTorrents[0].temporaryPause == 0
  library("", "temporaryAll", """{"action":"limit","duration":"15m","key":"background"}""")
  library("0", "temporary", """{"action":"limit","duration":"15m","key":"balanced"}""")
  discard gCommandQueue.drainAll()
  gCommandQueue.count.store(MailboxMaxCapacity)
  let later = now() + initDuration(hours = 2)
  doAssert not serviceTemporary(later)
  doAssert gRuntime.bandwidthChoices.currentKey == "background"
  doAssert gTorrents[0].policy.activeRates == (8192, 1024)
  gCommandQueue.count.store(0)
  doAssert serviceTemporary(later)
  doAssert gRuntime.bandwidthChoices.currentKey == "automatic"
  doAssert gTorrents[0].policy.activeRates == (0, 0)
  echo "PASS: drive reconnection, early resume while draining and expiry retries under mailbox pressure"

proc deferredExpiries() =
  resetProfiles()
  gRuntime.maxConcurrent = "4"
  for i in 0..5: addRow(i, paused = i == 3)
  doAssert gTorrents[4].clientActive and not gTorrents[5].clientActive
  library("4", "limits", """{"downloadLimit":1024,"uploadLimit":128}""")
  let clock = now()
  let due = clock + initDuration(minutes = 15)
  let overdue = due.toTime.toUnix.int
  handleProfileCommand("temporary", """{"action":"limit","duration":"15m","key":"background"}""",
                       toHashSet([0, 1, 2, 3, 4]), clock)
  discard gCommandQueue.drainAll()
  gCommandQueue.count.store(MailboxMaxCapacity)
  # Inactive and already-matching limits can retire immediately. Only the
  # active limit changes wait for the mailbox. No ordinary timer remains due.
  doAssert serviceTemporary(due)
  doAssert gRuntime.nextTemporaryDeadline == 0 and gRuntime.deferredRateDeadline == overdue
  for i in 0..2: doAssert gTorrents[i].policy.temporaryLimitUntil == overdue
  for i in 3..4: doAssert gTorrents[i].policy.temporaryLimitUntil == 0
  let revision = gNextRevision
  let scanned = timerScans
  for i in 0..<256: doAssert not serviceTemporary(due)
  doAssert timerScans == scanned
  doAssert gNextRevision == revision and gDroppedCommandCount.load() == 0
  doAssert gCommandQueue.drainAll().len == 0

  # Extend a cap, edit another goal, and schedule a new queue pause while
  # the previous expiry still cannot send. A fresh timer must wake normally.
  handleProfileCommand("temporary", """{"action":"limit","duration":"1h","key":"background"}""",
                       toHashSet([1]), due)
  library("2", "limits", """{"seedMinutes":2}""")
  handleProfileCommand("temporary", """{"action":"pause","duration":"15m"}""", toHashSet([5]), due)
  doAssert gRuntime.nextTemporaryDeadline == overdue + 900
  doAssert not serviceTemporary(due + initDuration(seconds = 899))
  doAssert serviceTemporary(due + initDuration(minutes = 15))
  doAssert gTorrents[5].temporaryPause == 0 and timerScans == scanned + 1
  doAssert gRuntime.nextTemporaryDeadline == overdue + 3600
  doAssert gRuntime.deferredRateDeadline == overdue

  # An in-flight removal changes row indices. Retry must use the current
  # selection and limits, including a manual edit that needs no worker call.
  gTorrents[0].removalPending = true
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: 0))
  discard processUiEvents()
  doAssert gCommandQueue.drainAll().len == 0
  gCommandQueue.count.store(0)
  doAssert not serviceTemporary(clock)
  doAssert gRuntime.deferredRateDeadline == overdue
  doAssert serviceTemporary(due + initDuration(minutes = 15))
  doAssert timerScans == scanned + 2
  let recovered = gCommandQueue.drainAll()
  doAssert recovered.len == 1 and recovered[0].kind == cmdTransferPolicy
  doAssert recovered[0].policies.len == 1 and recovered[0].policies[0].id == 2
  doAssert recovered[0].policies[0].policy.seedMinutes == 2
  doAssert recovered[0].policies[0].policy.activeRates == (0, 0)
  doAssert gRuntime.deferredRateDeadline == 0
  doAssert gTorrents[0].id == 1 and gTorrents[0].policy.temporaryLimitUntil == overdue + 3600
  doAssert serviceTemporary(due + initDuration(hours = 1))
  let later = gCommandQueue.drainAll()
  doAssert later.len == 1 and later[0].policies[0].id == 1
  doAssert gRuntime.nextTemporaryDeadline == 0 and gRuntime.deferredRateDeadline == 0
  echo "PASS: blocked rate expiries stay dormant while pauses, edits, removals and clock changes advance"

proc lastMailboxSlot() =
  resetProfiles()
  addRow(0)
  let clock = now()
  let due = clock + initDuration(hours = 1)
  let value = """{"action":"limit","duration":"1h","key":"background"}"""
  handleProfileCommand("temporary", value, toHashSet([0]), clock)
  handleProfileCommand("temporaryAll", value, initHashSet[int](), clock)
  discard gCommandQueue.drainAll()
  gCommandQueue.count.store(MailboxMaxCapacity - 1)
  # Global expiry consumes the final free slot in this very poll.
  doAssert not serviceTemporary(due)
  doAssert gRuntime.deferredRateDeadline == due.toTime.toUnix.int
  doAssert gRuntime.nextTemporaryDeadline == 0
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdSaveSettings
  doAssert gDroppedCommandCount.load() == 0
  gCommandQueue.count.store(MailboxMaxCapacity)
  reportWorkerFailure("profile fixture")
  doAssert serviceTemporary(due)
  doAssert gTorrents[0].policy.activeRates == (0, 0)
  doAssert gRuntime.deferredRateDeadline == 0 and gCommandQueue.drainAll().len == 0
  gCommandQueue.count.store(0)
  echo "PASS: a global expiry can take the last slot and worker shutdown releases deferred row timers"

proc invalidCommands() =
  resetProfiles()
  addRow(0)
  discard gCommandQueue.drainAll()
  let previous = buildSessionJson()
  library("", "profile", """{"key":"custom","download":123,"upload":-1}""")
  library("0", "temporary", """{"action":"limit","duration":"15m","key":"invalid"}""")
  for ids in ["0,1", "0,0"]:
    library(ids, "temporary", """{"action":"limit","duration":"15m","key":"background"}""")
  library("", "temporaryAll", """{"action":"pause","duration":"invalid"}""")
  library("0", "temporaryAll", """{"action":"pause","duration":"15m"}""")
  doAssert buildSessionJson() == previous and gCommandQueue.drainAll().len == 0
  gRuntime.workerError = "Service unavailable"
  library("", "profile", """{"key":"unlimited"}""")
  library("0", "temporary", """{"action":"pause","duration":"15m"}""")
  library("0", "temporary", """{"action":"limit","duration":"1h","key":"balanced"}""")
  doAssert buildSessionJson() == previous and gCommandQueue.drainAll().len == 0
  echo "PASS: invalid requests and failed mailbox delivery leave settings and transfers unchanged"


proc rapidControls() =
  resetProfiles()
  addRow(0)
  addRow(1)
  discard gCommandQueue.drainAll()
  let clock = now()
  let ids = toHashSet([0])
  for duration in ["15m", "15m", "1h"]:
    handleProfileCommand("temporary", $(%*{"action":"pause","duration":duration}), ids, clock)
    handleProfileCommand("temporary", $(%*{"action":"limit","duration":duration,"key":"balanced"}), ids, clock)
    handleProfileCommand("temporaryAll", $(%*{"action":"limit","duration":duration,"key":"background"}),
                         initHashSet[int](), clock)
  let pending = gCommandQueue.drainAll()
  doAssert pending.len == 2 and pending[0].pauseIds == @[0] and pending[1].kind == cmdSaveSettings
  doAssert not serviceTemporary(clock - initDuration(hours = 1))
  doAssert not serviceTemporary(clock + initDuration(minutes = 15))
  let deadline = deadlineFor("1h", clock)
  doAssert gRuntime.nextTemporaryDeadline == deadline and gTorrents[0].temporaryPause == deadline
  doAssert gRuntime.bandwidthChoices.limitUntil == deadline
  gTorrents[0].probeRetiredAt = 10
  for i in 0..1: library("0", "resume")
  doAssert gTorrents[0].probeRetiredAt == 0
  doAssert gTorrents[0].pausePending and gTorrents[0].temporaryPause == 0
  doAssert gCommandQueue.drainAll().len == 0
  acknowledge(0)
  let start = gCommandQueue.drainAll()
  doAssert start.len == 1 and start[0].policy.activeRates == (8192, 1024)
  for i in 0..1:
    library("0", "temporary", """{"action":"endLimit"}""")
    library("", "temporaryAll", """{"action":"endLimit"}""")
  let reset = gCommandQueue.drainAll()
  doAssert reset.len == 2 and reset[0].policies[0].policy.activeRates == (0, 0)
  doAssert reset[1].kind == cmdSaveSettings and not serviceTemporary(fromUnix(deadline.int64).local)
  library("", "temporaryAll", """{"action":"pause","duration":"1h"}""")
  acknowledge(0)
  acknowledge(1)
  library("1", "resume")
  discard gCommandQueue.drainAll()
  let before = buildSessionJson()
  gCommandQueue.count.store(MailboxMaxCapacity)
  issue(tagPauseAll)
  doAssert buildSessionJson() == before
  doAssert gTorrents[0].temporaryPause > 0 and not gTorrents[1].pausePending
  gCommandQueue.count.store(0)
  issue(tagPauseAll)
  doAssert gRuntime.bandwidthChoices.pauseUntil == 0
  doAssert gTorrents[0].paused and gTorrents[1].pausePending
  acknowledge(1)
  discard serviceTemporary(clock + initDuration(hours = 2))
  doAssert gTorrents[0].paused and gTorrents[1].paused
  echo "PASS: repeated clicks, replaced deadlines, delayed stop and atomic Pause All under pressure"

proc workerHandoff() =
  resetProfiles()
  gRuntime.protocols.trackerExchangeDefault = true
  for i in 0..2: addRow(i)
  let starts = gCommandQueue.drainAll()
  doAssert starts.len == 3
  gTorrents[1].protocol.isPrivate = true
  let queue = newTransferCommands()
  queue.starts[0] = PendingStart(command: starts[0])
  queue.starts[1] = PendingStart(command: startCommand(gTorrents[1]))
  when declared(newTransferLimiter):
    gSharedBandwidthLimiter = newBandwidthLimiter(percent = 100)
    let client = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "profile",
      pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
    client.bandwidthLimiter = transferBandwidth(gTorrents[2].policy)
    gClients[2] = client
    defer:
      gClients.del(2)
      gSharedBandwidthLimiter = nil
  proc deliver() =
    for cmd in gCommandQueue.drainAll():
      case cmd.kind
      of cmdTransferPolicy: queue.scheduleTransfer(cmd)
      of cmdSaveSettings: queue.applyRuntimeLimits(cmd)
      else: doAssert false, $cmd.kind
  library("0,1,2", "limits", """{"downloadLimit":55,"uploadLimit":12}""")
  library("0,1,2", "temporary", """{"action":"limit","duration":"1h","key":"balanced"}""")
  library("", "profile", """{"key":"background"}""")
  deliver()
  for i in 0..1:
    let cmd = queue.starts[i].command
    doAssert cmd.policy.activeRates == (8192, 1024)
    doAssert cmd.policy.trackerExchange == (i == 0)
    doAssert cmd.config.uploadBandwidth == 128 * 1024
  when declared(newTransferLimiter):
    doAssert client.bandwidthLimiter.effectiveRate(Download) == (1024 * 1024).float
    doAssert client.bandwidthLimiter.effectiveRate(Upload) == (128 * 1024).float
  library("", "profile", """{"key":"unlimited"}""")
  deliver()
  when declared(newTransferLimiter):
    doAssert client.bandwidthLimiter.effectiveRate(Download) == (8192 * 1024).float
  doAssert serviceTemporary(now() + initDuration(hours = 2))
  deliver()
  doAssert queue.starts[0].command.policy.activeRates == (55, 12)
  when declared(newTransferLimiter):
    doAssert client.bandwidthLimiter.effectiveRate(Download) == (55 * 1024).float
    doAssert client.bandwidthLimiter.effectiveRate(Upload) == (12 * 1024).float
  echo "PASS: worker handoff updates pending starts and live limiters, preserving private protocol policy"

proc delayedSettings() =
  resetProfiles()
  library("", "profile", """{"key":"background"}""")
  issue(tagSaveSettings, [input(fldScheduleRules, "[]")])
  doAssert gRuntime.bandwidthChoices.currentKey == "background"
  gRuntime.folderDraft = settingsJson()
  gRuntime.folderDraft["downloadBandwidth"] = %"11"
  inc gRuntime.folderGeneration
  library("", "profile", """{"key":"custom"}""")
  library("", "automaticQueue", "off")
  gRuntime.indexChecksPerMinute = 4
  let checked = FolderCheck(working: gDownloadDir, completed: gDownloadDir)
  finishFolderSettings(UiEvent(metadataGeneration: gRuntime.folderGeneration - 1, folders: checked))
  doAssert gRuntime.folderDraft != nil
  finishFolderSettings(UiEvent(metadataGeneration: gRuntime.folderGeneration, folders: checked))
  doAssert gRuntime.folderDraft == nil and gDownloadBandwidth == "11"
  doAssert not gRuntime.automaticQueue and gRuntime.indexChecksPerMinute == 4
  doAssert configSnapshot().downloadBandwidth == 4096 * 1024
  # The limit was accepted, but wall time crossed its deadline before the
  # next poll. Rejecting a new Save cannot drop its overdue worker update.
  handleProfileCommand("temporaryAll", """{"action":"limit","duration":"15m","key":"balanced"}""",
                       initHashSet[int](), now() - initDuration(minutes = 16))
  discard gCommandQueue.drainAll()
  gCommandQueue.count.store(MailboxMaxCapacity)
  issue(tagSaveSettings, [input(fldMaxDownloadRate, "22")])
  gCommandQueue.count.store(0)
  doAssert gDownloadBandwidth == "11" and gRuntime.bandwidthChoices.currentKey == "balanced"
  issue(tagSaveSettings, [input(fldMaxConcurrent, "-1")])
  doAssert gRuntime.bandwidthChoices.currentKey == "balanced"
  discard serviceTemporary(now())
  let worker = gCommandQueue.drainAll()
  doAssert worker.len == 1 and worker[0].config.downloadBandwidth == 4096 * 1024
  echo "PASS: stale folder checks and rejected saves cannot overwrite newer controls or strand expired caps"

proc clockAndRestart() =
  resetProfiles()
  let clock = dateTime(2026, mDec, 21, 10, 55, 0, 0, utc())
  gRuntime.schedules = parseSchedules("""[
    {"name":"Moment","days":127,"start":655,"end":656,"download":30,"upload":5}]""")
  scheduleTick(clock)
  doAssert gRuntime.activeProfile.name == "Moment"
  let localClock = clock.toTime.local
  scheduleTick(localClock)
  if localClock.utcOffset != 0: doAssert gRuntime.activeProfile.name.len == 0
  resetProfiles()
  addRow(0)
  addRow(1, true)
  library("0", "limits", """{"downloadLimit":8,"uploadLimit":3}""")
  library("", "profile", """{"key":"custom"}""")
  let earlier = now() - initDuration(hours = 2)
  handleProfileCommand("temporaryAll", """{"action":"limit","duration":"1h","key":"balanced"}""",
                       initHashSet[int](), earlier)
  handleProfileCommand("temporary", """{"action":"limit","duration":"15m","key":"background"}""",
                       toHashSet([0]), earlier)
  handleProfileCommand("temporary", """{"action":"pause","duration":"1h"}""", toHashSet([0]), earlier)
  let saved = parseJson(buildSessionJson())
  discard gCommandQueue.drainAll()
  reportWorkerFailure("profile fixture")
  gCommandQueue.count.store(MailboxMaxCapacity)
  doAssert serviceTemporary(now())
  gCommandQueue.count.store(0)
  doAssert gRuntime.nextTemporaryDeadline == 0
  doAssert gTorrents[0].policy.activeRates == (8, 3) and gTorrents[0].temporaryPause == 0
  doAssert gRuntime.bandwidthChoices.currentKey == "custom"
  doAssert gCommandQueue.drainAll().len == 0
  resetProfiles()
  doAssert restoreSessionFromJson(saved) == 0
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].policy.activeRates == (8, 3)
  doAssert commands[0].config.downloadBandwidth == 4096 * 1024
  doAssert gTorrents[0].clientActive and gTorrents[1].paused
  doAssert not serviceTemporary(earlier)
  doAssert gRuntime.nextTemporaryDeadline == 0 and gRuntime.bandwidthChoices.currentKey == "custom"
  echo "PASS: timezone change, worker failure, expired-on-restart timers and backwards clock"


proc automaticAdmission() =
  resetProfiles()
  gRuntime.maxConcurrent = "1"
  addRow(0)
  addRow(1)
  gTorrents[0].openingSource = false
  discard gCommandQueue.drainAll()
  doAssert gTorrents[0].requestStandby(true)
  let request = gCommandQueue.drainAll()[0]
  doAssert request.kind == cmdStandby
  library("0", "temporary", """{"action":"pause","duration":"1h"}""")
  doAssert gTorrents[0].pausePending and not gTorrents[1].clientActive
  let reply = UiEvent(kind: uiStandby, torrentId: 0, intParam: request.intParam2,
                      intParam2: 1, boolParam: true)
  doAssert injectEvent(gRuntime, reply)
  discard processUiEvents()
  acknowledge(0)
  doAssert gTorrents[0].status == tsQueued and gTorrents[1].clientActive
  gTorrents[0].probeRetiredAt = 10
  doAssert not gTorrents[0].resumeTransfer(standby = true)
  discard serviceDownloadQueue(120)
  doAssert not gTorrents[0].clientActive and not gTorrents[1].pausePending
  library("0", "resume")
  doAssert gTorrents[0].probeRetiredAt == 0 and gTorrents[1].pausePending
  acknowledge(1)
  doAssert gTorrents[0].clientActive and not gTorrents[1].clientActive
  doAssert injectEvent(gRuntime, reply)
  discard processUiEvents()
  doAssert not gTorrents[0].standby.yielded and not gTorrents[1].clientActive
  echo "PASS: stale standby replies, retired probes, temporary holds and manual queue precedence"

proc preparingDrive() =
  resetProfiles()
  let root = "/Volumes/ProfileTest"
  let volume = repeat("AB", 16)
  addRow(0)
  addRow(1)
  gTorrents[0].downloadDir = root / "files"
  gTorrents[0].volumeId = volume
  gTorrents[1].completion = CompletionMove(target: root / "done", volumeId: volume)
  discard gCommandQueue.drainAll()
  library("0,1", "temporary", """{"action":"pause","duration":"15m"}""")
  let deadline = gTorrents[0].temporaryPause
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].pauseIds == @[0, 1]
  library("", "drive-prepare", $(%*{"path":root,"volume":volume}))
  doAssert gDrives.phase == "draining" and driveBlocked(gTorrents[0]) and driveBlocked(gTorrents[1])
  library("0,1", "resume")
  for i in 0..1:
    doAssert not gTorrents[i].queueAfterPause
    doAssert gTorrents[i].policy.temporaryPauseUntil == deadline
    acknowledge(i)
  serviceDrives()
  doAssert gDrives.phase == "saving", gDrives.message
  let saved = gCommandQueue.drainAll()
  doAssert saved.len == 1 and saved[0].driveTask.kind == dtPrepare
  doAssert serviceTemporary(fromUnix(deadline.int64).local)
  library("0,1", "resume")
  for i in 0..1:
    doAssert gTorrents[i].paused and not gTorrents[i].resumeTransfer(standby = true)
    doAssert parseJson(saved[0].commit.data)["torrents"][i]["paused"].getBool
  doAssert gCommandQueue.drainAll().len == 0
  library("", "drive-release", $(%*{"path":root,"ticket":gDrives.ticket}))
  finishDriveTask(UiEvent(metadataGeneration: saved[0].metadataGeneration, downloadDir: root, volumeId: volume))
  doAssert gDrives.phase == "" and not driveBlocked(gTorrents[0])
  doAssert gTorrents[0].paused and gTorrents[1].paused
  library("0,1", "resume")
  doAssert gTorrents[0].clientActive and gTorrents[1].clientActive
  echo "PASS: drive preparation overrides timed pauses for both working and completion volumes"

proc networkRestart() =
  resetProfiles()
  addRow(0)
  addRow(1)
  discard gCommandQueue.drainAll()
  let first = ConnectionTask(operation: "apply-protocols")
  let second = ConnectionTask(operation: "apply-protocols")
  doAssert enqueueNetworkChange(first)
  library("0", "temporary", """{"action":"pause","duration":"1h"}""")
  doAssert gTorrents[0].pausePending and gTorrents[0].temporaryPause > 0
  doAssert enqueueNetworkChange(second)
  library("1", "temporary", """{"action":"limit","duration":"15m","key":"background"}""")
  let pending = gCommandQueue.drainAll()
  doAssert pending.len == 2 and pending[0].pauseIds == @[0, 1] and pending[1].pauseIds.len == 0
  for i in 0..1:
    doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: i, boolParam: true))
  discard processUiEvents()
  finishNetworkSetup(first, "")
  doAssert gRuntime.networkChanging and not reconcileQueue()
  finishNetworkSetup(second, "Pending network test")
  doAssert not reconcileQueue() and gCommandQueue.drainAll().len == 0
  finishNetworkSetup(ConnectionTask(operation: "startup"), "")
  doAssert reconcileQueue()
  let open = gCommandQueue.drainAll()
  doAssert open.len == 1 and open[0].intParam == 1 and open[0].policy.activeRates == (1024, 128)
  doAssert not gTorrents[0].clientActive and gTorrents[1].clientActive
  doAssert serviceTemporary(now() + initDuration(hours = 2))
  doAssert gTorrents[0].clientActive and gTorrents[1].policy.activeRates == (0, 0)
  echo "PASS: pending and failed network replacements block admission without losing timed policies"

proc networkDuringGoalStop() =
  privateAccess(TorrentClient)
  resetProfiles()
  addRow(0)
  addRow(1)
  discard gCommandQueue.drainAll()
  let queue = newTransferCommands()
  let client = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "finished",
      pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  client.state = csSeeding
  client.pieceMgr.restoreVerifiedPiece(0)
  when compiles(client.initialCheckComplete): client.initialCheckComplete = true
  let peer = newPeerConn("127.0.0.1", 6881, client.metainfo.info.infoHash, client.peerId, client.peerEvents)
  peer.state = psActive
  peer.remotePeerId[0] = 4
  peer.peerBitfield = @[0x80'u8]
  peer.availabilityKnown = true
  peer.pieceInventory = (1, 1)
  client.peers[peer.cachedAddr] = peer
  client.peerKeysCached.add(peer.cachedAddr)
  let running = newCpsVoidFuture()
  gClients[0] = client
  gClientRuns[0] = running
  template seed: untyped = gTorrents[0]
  seed.openingSource = false
  seed.status = tsSeeding
  seed.progress = 1
  seed.downloaded = 25
  seed.uploaded = 100
  seed.policy.seedRatio = 2
  seed.seedSampleTime = 10
  seed.seed = SeedInsights(sampled: true, knownPeers: 1, connected: 1, observedCopies: 1)
  var rows: seq[int]
  discard serviceSeeding(10, rows)
  let goals = gCommandQueue.drainAll()
  doAssert goals.len == 1 and goals[0].seedChecks.len == 1
  let check = goals[0].seedChecks[0]
  doAssert check.minimum == 1 and check == seed.goalCheck
  queue.scheduleTransfer(goals[0])
  doAssert check.claimed.load(moAcquire) and not seed.pausePending
  let stopping = queue.stops[0]
  let task = ConnectionTask(operation: "apply-protocols")
  let unclaimed = SeedCheck(id: 1, full: true, minimum: 1, expires: peerSampleTime() + 30)
  gTorrents[1].goalCheck = unclaimed
  gCommandQueue.count.store(MailboxMaxCapacity)
  doAssert not enqueueNetworkChange(task)
  gCommandQueue.count.store(0)
  doAssert seed.goalCheck == check and not seed.pausePending and not seed.policy.seedGoalMet
  doAssert not unclaimed.claimed.load(moAcquire) and gTorrents[1].goalCheck == unclaimed
  doAssert not gRuntime.networkChanging

  # A still unclaimed check can yield to reconfiguration. The worker's
  # approved stop must stay final even before its first UI event is read.
  doAssert enqueueNetworkChange(task)
  doAssert seed.pausePending and not seed.queueAfterPause and seed.policy.seedGoalMet
  doAssert unclaimed.claimed.load(moAcquire) and gTorrents[1].goalCheck == nil
  let saved = parseJson(buildSessionJson())["torrents"]
  doAssert saved[0]["paused"].getBool and saved[0]["policy"]["seedGoalMet"].getBool
  doAssert not saved[1]["paused"].getBool
  let pending = gCommandQueue.drainAll()
  doAssert pending.len == 1 and pending[0].pauseIds == @[1]
  queue.scheduleTransfer(BridgeCommand(kind: cmdPauseTorrent, seedChecks: @[unclaimed]))
  queue.stopForNetworkChange(pending[0].pauseIds)
  queue.stopForNetworkChange(@[0])  # stale request must not attach a second stop
  doAssert queue.stops[0] == stopping
  discard processUiEvents()
  doAssert seed.pausePending and seed.policy.seedGoalMet and gTorrents[1].status == tsQueued
  running.complete()
  runCps(stopping)
  doAssert gEventQueue.count.load(moAcquire) == 1
  discard processUiEvents()
  finishNetworkSetup(task, "")
  doAssert reconcileQueue()
  let starts = gCommandQueue.drainAll()
  doAssert starts.len == 1 and starts[0].intParam == 1
  doAssert seed.paused and not seed.clientActive and seed.policy.seedGoalMet

  # A queued start behind a different stop still needs its own reply.
  let prior = newCpsVoidFuture()
  queue.trackStop(2, prior)
  queue.starts[2] = PendingStart()
  queue.stopForNetworkChange(@[2])
  doAssert 2 notin queue.starts and queue.stops[2] != prior
  let retiring = queue.stops[2]
  prior.complete()
  runCps(retiring)
  let replies = gEventQueue.drainAll()
  doAssert replies.len == 1 and replies[0].kind == uiTorrentPaused and replies[0].boolParam
  echo "PASS: network replacement preserves approved goals, cancels pending starts and acknowledges each stop once"

proc preferencesTransaction() =
  resetProfiles()
  let home = gDownloadDir
  let draft = %*{"automaticQueue": false, "profile": "custom",
    "custom": {"download": 2048, "upload": 768}, "indexEnabled": true, "indexChecks": 4,
    "seedingDefaults": {"protectLastSeed": false, "seedHealthyCopies": 2,
                        "seedRatio": 1.25, "seedMinutes": 60}}
  let loaded = parseJson(issue(tagShowSettings).stringValue(fldSettingsOptions))
  doAssert loaded["seedingDefaults"]["protectLastSeed"].getBool
  doAssert not loaded["indexEnabled"].getBool and loaded["indexChecks"].getInt == 0
  let initial = currentPreferences()
  # Neither an unrelated action nor a Cancel may commit a draft.
  issue(tagHideSettings, [input(fldSettingsEdits, $draft)])
  doAssert not gShowSettings and currentPreferences() == initial
  issue(tagShowSettings)
  let oldHash = repeat('a', 40)
  let newHash = repeat('b', 40)
  doAssert addSource("magnet:?xt=urn:btih:" & oldHash, true, home, true)
  let oldPolicy = gTorrents[0].policy
  discard gCommandQueue.drainAll()
  for field in [input(fldSettingsEdits, true), input(fldSettingsEdits, repeat('x', 2049)),
                input(fldSettingsEdits, "{"), input(fldSettingsEdits, """{"unknown":1}"""),
                input(fldSettingsEdits, """{"indexEnabled":1}"""),
                input(fldSettingsEdits, """{"automaticQueue":0}"""),
                input(fldSettingsEdits, """{"profile":"missing"}"""),
                input(fldSettingsEdits, """{"custom":{}}"""),
                input(fldSettingsEdits, """{"custom":{"download":1,"upload":-1}}"""),
                input(fldSettingsEdits, """{"indexChecks":3}""")]:
    issue(tagSaveSettings, [field])
    doAssert gShowSettings and gRuntime.settingsError.len > 0 and currentPreferences() == initial
  for key in ["seedHealthyCopies", "seedMinutes", "seedRatio", "protectLastSeed"]:
    let bad = draft.copy()
    bad["seedingDefaults"][key] = %(-1)
    issue(tagSaveSettings, [input(fldSettingsEdits, $bad)])
    doAssert gShowSettings and currentPreferences() == initial
  issue(tagSaveSettings, [input(fldDhtEnabled, false), input(fldSettingsEdits, $draft)])
  doAssert gShowSettings and gDhtEnabled and currentPreferences() == initial
  gRuntime.networkProfile.proxyKind = 1
  issue(tagSaveSettings, [input(fldSettingsEdits, $draft)])
  doAssert gShowSettings and currentPreferences() == initial
  gRuntime.networkProfile.proxyKind = 0
  doAssert gCommandQueue.drainAll().len == 0
  gCommandQueue.count.store(MailboxMaxCapacity)
  issue(tagSaveSettings, [input(fldSettingsEdits, $draft)])
  gCommandQueue.count.store(0)
  doAssert gShowSettings and currentPreferences() == initial
  let reply = issue(tagSaveSettings, [input(fldSettingsEdits, $draft)])
  doAssert not gShowSettings and gRuntime.settingsError.len == 0, gRuntime.settingsError
  let updated = parseJson(reply.stringValue(fldSettingsOptions))
  doAssert updated["seedingDefaults"] == draft["seedingDefaults"]
  doAssert updated["indexEnabled"].getBool and updated["indexChecks"].getInt == 4
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdSaveSettings
  doAssert commands[0].catalogEnabled and commands[0].catalogChecks == 4
  doAssert commands[0].config.uploadBandwidth == 768 * 1024
  doAssert gTorrents[0].policy == oldPolicy and not gRuntime.automaticQueue
  doAssert addSource("magnet:?xt=urn:btih:" & newHash, true, home, true, tags = "New")
  let newPolicy = gTorrents[1].policy
  doAssert not newPolicy.protectLastSeed and newPolicy.seedHealthyCopies == 2
  doAssert newPolicy.seedMinutes == 60 and newPolicy.seedRatio == 1.25 and newPolicy.tags == "New"
  let saved = parseJson(buildSessionJson())
  let expected = currentPreferences()
  resetProfiles()
  doAssert restoreSessionFromJson(saved) == 0 and gTorrents.len == 2
  doAssert currentPreferences() == expected
  doAssert gTorrents[0].policy == oldPolicy and gTorrents[1].policy == newPolicy
  let migrated = saved["settings"].copy()
  migrated["seedingDefaults"] = %*{"protectLastSeed": false}
  restoreSettings(migrated)
  doAssert gRuntime.seedingDefaults.protectLastSeed and gRuntime.seedingDefaults.seedMinutes == 0
  echo "PASS: atomic Settings updates, consent, invalid fields, full queue, new-only seeding goals and restart"

proc folderPreferences() =
  resetProfiles()
  let home = gDownloadDir
  let original = currentPreferences()
  let edits = """{"automaticQueue":false,"profile":"balanced","indexEnabled":true,"indexChecks":1}"""
  proc begin(): int =
    issue(tagShowSettings)
    issue(tagSaveSettings, [input(fldSettingsEdits, edits), input(fldIncompleteDir, home / "pending")])
    doAssert gRuntime.folderDraft != nil and currentPreferences() == original
    let requests = gCommandQueue.drainAll()
    doAssert requests.len == 1 and requests[0].kind == cmdReadVolume
    requests[0].metadataGeneration
  let stale = begin()
  issue(tagHideSettings)
  let rejected = begin()
  let folder = FolderCheck(working: home / "pending", completed: home)
  finishFolderSettings(UiEvent(metadataGeneration: stale, folders: folder))
  doAssert gRuntime.folderDraft != nil and currentPreferences() == original
  finishFolderSettings(UiEvent(metadataGeneration: rejected, text: "Drive unavailable"))
  doAssert gShowSettings and gRuntime.folderDraft == nil and currentPreferences() == original
  let accepted = begin()
  finishFolderSettings(UiEvent(metadataGeneration: accepted, folders: folder))
  doAssert not gShowSettings and gRuntime.folderDraft == nil
  doAssert not gRuntime.automaticQueue and gRuntime.indexEnabled and gRuntime.indexChecksPerMinute == 1
  doAssert gRuntime.bandwidthChoices.selected == "balanced"
  echo "PASS: a cancelled, stale or failed folder check cannot partially apply Settings"

proc newerPreferences() =
  resetProfiles()
  let home = gDownloadDir
  let folder = FolderCheck(working: home / "pending", completed: home)
  let edits = """{"automaticQueue":false,"profile":"custom","custom":{"download":500,"upload":50},"indexEnabled":true,"indexChecks":1}"""
  issue(tagShowSettings)
  issue(tagSaveSettings, [input(fldSettingsEdits, edits), input(fldIncompleteDir, folder.working)])
  doAssert gRuntime.folderDraft != nil
  let generation = gCommandQueue.drainAll()[0].metadataGeneration
  library("", "automaticQueue", "on")
  library("", "profile", """{"key":"custom","download":750,"upload":75,"saveOnly":true}""")
  let pause = issue(tagConnectionCommand, [input(fldConnectionRequest,
    """{"token":"p","operation":"index-pause"}""")])
  doAssert not parseJson(pause.stringValue(fldSettingsOptions))["indexEnabled"].getBool
  doAssert pause.stringValue(fldDownloadDir).len == 0
  let budget = issue(tagConnectionCommand, [input(fldConnectionRequest,
    """{"token":"r","operation":"index-budget","data":{"checksPerMinute":4}}""")])
  doAssert parseJson(budget.stringValue(fldSettingsOptions))["indexChecks"].getInt == 4
  doAssert budget.stringValue(fldIncompleteDir).len == 0 and gShowSettings
  finishFolderSettings(UiEvent(metadataGeneration: generation, folders: folder))
  doAssert not gShowSettings and gRuntime.automaticQueue
  doAssert not gRuntime.indexEnabled and gRuntime.indexChecksPerMinute == 4
  doAssert gRuntime.bandwidthChoices.selected == "custom"
  doAssert configSnapshot().uploadBandwidth == 75 * 1024
  doAssert gRuntime.incompleteDir == folder.working
  echo "PASS: newer profile rates, queue and index commands survive delayed folder checks without replacing text fields"

proc rejectedSchedule() =
  resetProfiles()
  gRuntime.scheduleRules = """[{"name":"Local","days":127,"start":655,"end":656,"download":37,"upload":5}]"""
  gRuntime.schedules = parseSchedules(gRuntime.scheduleRules)
  let clock = dateTime(2026, mDec, 21, 10, 55, 0, 0, utc())
  scheduleTick(clock)
  discard gCommandQueue.drainAll()
  gCommandQueue.count.store(MailboxMaxCapacity)
  issue(tagSaveSettings, [input(fldScheduleRules, "[]")])
  gCommandQueue.count.store(0)
  doAssert gRuntime.activeProfile.name == "Local"
  scheduleTick(clock + initDuration(minutes = 2))
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdSaveSettings
  doAssert gRuntime.activeProfile.name == ""
  echo "PASS: a rejected Save across a schedule boundary cannot strand the worker on an old limit"

ensureInit()
deadlines()
globalProfiles()
scheduleOverrides()
rowLimits()
queuedPauses()
globalPauses()
reconnectAndRetry()
deferredExpiries()
lastMailboxSlot()
invalidCommands()
rapidControls()
workerHandoff()
delayedSettings()
clockAndRestart()
automaticAdmission()
preparingDrive()
networkRestart()
networkDuringGoalStop()
preferencesTransaction()
folderPreferences()
newerPreferences()
rejectedSchedule()
gEventLoopRunning = false
