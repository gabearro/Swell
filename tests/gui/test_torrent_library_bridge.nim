## In-memory command, queue, schedule and UI bridge coverage. No listeners.
import std/[importutils, tempfiles]
include ../../examples/gui/torrent/bridge
when declared(MagnetLink): import ./v2_fixture
include "bridge_actions.nim.inc"

proc reset() =
  bridgeResetForTest()
  gEventLoopRunning = true
  gRuntime.shuttingDown = false
  gRuntime.portMappingEnabled = false
  gRuntime.workerError = ""
  gRuntime.scheduleMinute = -1
  gShutdownComplete.store(false)

proc delivery(event: sink UiEvent) =
  doAssert injectEvent(gRuntime, move event)
  discard processUiEvents()

proc serviceSeeding(nowSeconds: float): bool =
  var rows: seq[int]
  serviceSeeding(nowSeconds, rows)

proc desktopFeedback() =
  reset()
  let home = createTempDir("cps-finder-", "")
  defer: removeDir(home)
  let threadPool = initMtRuntime(numWorkers = 1, numBlockingThreads = 1)
  defer: shutdownMtRuntime(threadPool)
  let key = repeat("cd", 20)
  let magnet = "magnet:?xt=urn:btih:" & key & "&tr=https%3A%2F%2Ftracker.invalid%2Fprivate-token"
  let name = "Test 'Archive' $1"
  let id = registerTorrent(name, "", true, @[], magnetUri = magnet, infoHash = key, downloadDir = home)
  let fields = [input(fldActionTorrentId, id)]

  proc queued(tag: uint32): BridgeCommand =
    let reply = issue(tag, fields)
    doAssert reply.stringValue(fldStatusText).len == 0
    let work = gCommandQueue.drainAll()
    doAssert work.len == 1 and work[0].kind == cmdExecuteEffect
    work[0]

  proc finish(cmd: BridgeCommand, runner: DesktopRunner): string =
    let task = executeEffectTask(BridgeEffectKind(cmd.intParam), cmd.text, runner)
    runCps(task)
    task.read()
    result = issue(tagPoll).stringValue(fldStatusText)
    doAssert result.len > 0 and result == gStatusText
    doAssert "private-token" notin result and key notin result and home notin result and name notin result

  proc mock(program: string, args: seq[string], stdin = "", status = 0): DesktopRunner =
    result = proc(exe: string, argv: seq[string], data: string): int {.gcsafe.} =
      doAssert exe == program and argv == args and data == stdin
      if status < 0: raise newException(IOError, data & $argv)
      status

  let copy = queued(tagCopyMagnetLink)
  doAssert copy.text == magnet and copy.intParam == effCopyText.ord
  doAssert finish(copy, mock("/usr/bin/pbcopy", @[], magnet)) == "Magnet link copied"
  for failure in [1, -1]:
    doAssert finish(queued(tagCopyMagnetLink), mock("/usr/bin/pbcopy", @[], magnet, failure)) ==
      effectFailure(effCopyText)
  gTorrents[0].protocol.isPrivate = true
  let privateCopy = queued(tagCopyMagnetLink)
  doAssert "private-token" notin privateCopy.text and "&tr=" notin privateCopy.text

  let folder = home / name
  let file = folder / name
  createDir(folder)
  writeFile(file, "fixture")
  let reveal = queued(tagOpenInFinder)
  doAssert reveal.intParam == effOpenPath.ord and reveal.text == folder
  doAssert finish(reveal, mock("/usr/bin/open", @["-R", file])) == "Revealed in Finder"
  gTorrents[0].seedSource = "folder"
  let original = queued(tagOpenInFinder)
  doAssert original.intParam == effRevealOriginal.ord
  doAssert finish(original, mock("/usr/bin/open", @["-R", folder])) == "Revealed in Finder"
  for failure in [2, -1]:
    doAssert finish(original, mock("/usr/bin/open", @["-R", folder], status = failure)) ==
      effectFailure(effRevealOriginal)
  removeDir(folder)
  doAssert "containing folder" in finish(reveal, mock("/usr/bin/open", @[home]))
  writeFile(folder, "original")
  gTorrents[0].seedSource = "file"
  let originalFile = queued(tagOpenInFinder)
  doAssert originalFile.intParam == effRevealOriginal.ord
  doAssert finish(originalFile, mock("/usr/bin/open", @["-R", folder])) == "Revealed in Finder"
  gTorrents[0].downloadDir = home / "absent"
  doAssert "Folder unavailable" in finish(queued(tagOpenInFinder), mock("", @[]))
  gTorrents[0].removalPending = true
  for tag in [tagCopyMagnetLink, tagOpenInFinder]:
    for stale in [-1, id, id + 1]:
      let reply = issue(tag, [input(fldActionTorrentId, stale)])
      doAssert "no longer available" in reply.stringValue(fldStatusText)
      doAssert gCommandQueue.drainAll().len == 0
  echo "PASS: asynchronous clipboard and Finder replies report real outcomes without disclosing payloads"

proc periodicCheckpoints() =
  reset()
  proc tick(expected: bool) =
    let revision = gNextRevision
    gLastSaveTime = getMonoTime().ticks.float / 1e9 - 31
    issue(tagPoll)
    doAssert gNextRevision == revision + expected.uint64
  for i in 0 ..< 20:
    let name = "idle-" & $i
    doAssert registerTorrent(name, "", true, @[], torrentPath = name & ".torrent") == i
  saveSession()
  for i in 0 ..< 5: tick(false)
  let id = registerTorrent("live", "", false, @[], torrentPath = "live.torrent")
  discard gCommandQueue.drainAll()
  delivery(UiEvent(kind: uiProgress, torrentId: id, totalPieces: 8, pieceLength: 4096,
                   floatParam6: 32768, wantedBytes: 32768, wantedRemaining: 32768))
  saveSession()
  tick(false)
  proc sample(sent: float, pieces: int, rate: float = 0) =
    delivery(UiEvent(kind: uiProgress, torrentId: id, totalPieces: 8, pieceLength: 4096,
      floatParam6: 32768, wantedBytes: 32768, intParam3: pieces, intParam2: 4,
      wantedRemaining: (8 - pieces).float * 4096, floatParam5: pieces.float / 8,
      floatParam2: rate, transfer: TransferSample(valid: true, sent: sent)))
  sample(0, 0, 100)
  tick(false)
  sample(1024, 0, 100)
  let activity = gTorrents[id].lastActivity
  doAssert activity > 0
  tick(true)
  sample(1024, 0, 20)
  doAssert gTorrents[id].lastActivity == activity
  tick(false)
  sample(1024, 1)
  tick(true)
  let saved = parseJson(gPendingSessionSave.drainAll()[0].data)["torrents"][id]
  doAssert saved["verifiedPieces"].getInt == 1 and saved["uploaded"].getFloat == 1024
  delivery(UiEvent(kind: uiAllocation, torrentId: id,
    downloadDir: gTorrents[id].downloadDir, intParam: 4096))
  tick(true)
  tick(false)
  delivery(UiEvent(kind: uiSessionWrite, text: "Disk full"))
  tick(true)
  delivery(UiEvent(kind: uiSessionWrite))
  tick(false)
  echo "PASS: unchanged libraries skip checkpoints, new counters, allocations and failed saves retry"

proc overviewTransitions() =
  reset()
  gRuntime.maxConcurrent = "1"
  for i in 0 .. 1:
    doAssert registerTorrent("item", "", false, @[], torrentPath = "item" & $i & ".torrent") == i
  doAssert gTorrents[1].status == tsQueued
  gTorrents[1].history = ActivityHistory()
  proc diagnosis(patch: BridgeDispatchTestResult): string =
    parseJson(patch.stringValue(fldTransferActivity))["diagnosis"].getStr
  proc selected(): string =
    issue(tagSelectTorrent, [input(fldSelectedTorrentId, 1)]).diagnosis
  proc edit(operation, value: string): string =
    issue(tagLibraryCommand, [input(fldLibraryIds, "1"), input(fldLibraryOperation, operation),
                              input(fldLibraryValue, value)]).diagnosis
  doAssert "slot" in selected()
  doAssert edit("pause", "") == "Paused."
  doAssert "slot" in edit("resume", "")
  doAssert issue(tagPauseTorrent, [input(fldActionTorrentId, 1)]).diagnosis == "Paused."
  gTorrents[1].policy.seedMinutes = 1
  gTorrents[1].policy.seedGoalMet = true
  doAssert "target reached" in selected()
  doAssert edit("limits", """{"seedMinutes":0}""") == "Paused."
  echo "PASS: selection, slot waits, synchronous pause and seed goals update Overview in the same patch"

proc quietSeeds() =
  reset()
  for i in 0 ..< 4:
    let name = "seed-" & $i
    doAssert registerTorrent(name, "", false, @[], torrentPath = name & ".torrent") == i
    gTorrents[i].status = tsSeeding
  discard gCommandQueue.drainAll()
  gRuntime.publishedCount = gTorrents.len
  gTorrents[1].policy.seedMinutes = 10
  gTorrents[1].policy.protectLastSeed = false
  gTorrents[1].policy.seededSeconds = 59
  gTorrents[1].lastSeedTick = 100
  gDirtyMask = 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiAllocation, torrentId: 3,
    downloadDir: gTorrents[3].downloadDir, intParam: 1024))
  doAssert processUiEvents(true, 101).changedRows == @[1, 3]
  doAssert gTorrents[1].policy.seededSeconds == 60 and (gDirtyMask and dmTorrents) != 0
  saveSession()
  doAssert not gRuntime.checkpointPending
  gDirtyMask = 0
  doAssert processUiEvents(true, 102).changedRows.len == 0
  doAssert gRuntime.checkpointPending
  doAssert (gDirtyMask and dmTorrents) == 0
  gTorrents[1].policy.seedGoalMet = true
  doAssert processUiEvents(true, 103).changedRows == @[1]
  doAssert not gTorrents[1].policy.seedGoalMet
  gDirtyMask = 0
  gTorrents[1].policy.seededSeconds = 599
  doAssert processUiEvents(true, 104).changedRows == @[1]
  doAssert gTorrents[1].pausePending and gTorrents[1].policy.seedGoalMet
  echo "PASS: quiet seed minutes, goal resets and automatic stops share indexed updates"

proc policyTests() =
  let rules = parseSchedules("""[
    {"name":"Evening","days":64,"start":1200,"end":120,"download":1024,"upload":0},
    {"name":"Day","days":1,"start":60,"end":180,"download":0,"upload":5},
    {"name":"All day","days":4,"start":120,"end":120,"download":2,"upload":10}
  ]""")
  doAssert rules[0].matches(6, 1200) and rules[0].matches(0, 119)
  doAssert not rules[0].matches(0, 120) and not rules[0].matches(0, 1200)
  doAssert rules[2].matches(2, 120) and rules[2].matches(3, 119)
  doAssert not rules[2].matches(3, 120)
  let fixed = dateTime(2026, mDec, 21, 1, 15, 0, 0, utc())
  doAssert currentProfile(rules, fixed).name == "Evening"
  for invalid in ["{}", "false", """[{"days":128,"name":"X"}]""",
      """[{"name":"Invalid","days":1,"start":0,"end":2,"download":1.5,"upload":0}]"""]:
    var rejected = false
    try: discard parseSchedules(invalid)
    except ValueError: rejected = true
    doAssert rejected
  reset()
  gRuntime.schedules = rules
  gDownloadBandwidth = "3"
  gDownloadBandwidthUnit = "MiB"
  scheduleTick(fixed)
  let start = gCommandQueue.drainAll()
  doAssert start.len == 1 and start[0].kind == cmdSaveSettings
  doAssert start[0].config.bandwidthPercent == 100
  doAssert start[0].config.downloadBandwidth == 1_048_576
  scheduleTick(fixed)
  doAssert gCommandQueue.drainAll().len == 0
  scheduleTick(fixed + initDuration(hours = 3))
  let endCommands = gCommandQueue.drainAll()
  doAssert endCommands.len == 1 and endCommands[0].config.downloadBandwidth == 3 * 1_048_576
  doAssert gRuntime.activeProfile.name.len == 0 and gDownloadBandwidth == "3"
  let originalLimit = downloadSlots()
  issue(tagSaveSettings, [input(fldMaxConcurrent, "-1"), input(fldScheduleRules, "[]")])
  doAssert gRuntime.settingsError.len > 0 and downloadSlots() == originalLimit
  issue(tagSaveSettings, [input(fldMaxConcurrent, "2"), input(fldScheduleRules, "[]")])
  doAssert gRuntime.settingsError.len == 0 and downloadSlots() == 2
  doAssert updateTags("Work,Été", "work,été,New") == "Work,Été,New"
  doAssert updateTags("Work,New", "WORK", true) == "New"
  var atLimit: seq[string]
  for i in 0..<128: atLimit.add("Tag" & $i)
  let full = atLimit.join(",")
  doAssert updateTags(full, "Absent", true) == full
  doAssert updateTags(full, "Absent,TAG127,tag127,Tag0", true) == atLimit[1..126].join(",")
  doAssertRaises(ValueError): discard updateTags(full, "Extra")
  echo "PASS: local schedules, midnight rollover, priority, validation and baseline restore"

proc queueTests() =
  reset()
  gRuntime.maxConcurrent = "2"
  for i in 0..3:
    doAssert registerTorrent("item " & $i, "", false, @[], torrentPath = "test" & $i & ".torrent") == i
  doAssert gTorrents[0].clientActive and gTorrents[1].clientActive
  doAssert gTorrents[2].status == tsQueued and gTorrents[3].status == tsQueued
  doAssert gCommandQueue.drainAll().len == 2
  library("3", "priority", "first")
  doAssert queueOrder() == @[3, 0, 1, 2]
  let pause = gCommandQueue.drainAll()
  doAssert pause.len == 1 and pause[0].pauseIds == @[1]
  doAssert not parseJson(buildSessionJson())["torrents"][1]["paused"].getBool
  doAssert gTorrents[3].status == tsQueued
  delivery(UiEvent(kind: uiTorrentPaused, torrentId: 1))
  let started = gCommandQueue.drainAll()
  doAssert started.len == 1 and started[0].intParam == 3
  doAssert started[0].policy.transferWeight == 12
  doAssert gTorrents[1].status == tsQueued and not gTorrents[1].paused
  library("0,2", "addTag", "Linux,Ubuntu")
  library("0,2", "removeTag", "LINUX")
  library("0", "limits", """{"downloadLimit":50,"uploadLimit":10}""")
  library("0,2", "limits", """{"seedRatio":1.25,"seedMinutes":10,"protectLastSeed":false}""")
  library("0,2", "limits", """{"seedRatio":-1,"uploadLimit":500}""")
  doAssert gTorrents[0].policy.uploadLimit == 10 and gTorrents[2].policy.uploadLimit == 0
  doAssert gTorrents[0].policy.seedMinutes == 10 and gTorrents[2].policy.seedRatio == 1.25
  doAssert gTorrents[2].policy.tags == "Ubuntu"
  doAssert gCommandQueue.drainAll().len == 1
  library("1,2", "pause")
  doAssert gTorrents[1].paused and gTorrents[2].paused
  library("2", "resume")
  doAssert not gTorrents[2].paused and gTorrents[2].status == tsQueued
  let saved = parseJson(buildSessionJson())
  reset()
  doAssert restoreSessionFromJson(saved) == 0
  doAssert queueOrder() == @[3, 0, 1, 2]
  let restored = gCommandQueue.drainAll()
  doAssert restored.len == 2 and restored[0].intParam == 3 and restored[1].intParam == 0
  doAssert gTorrents[1].status == tsPaused and gTorrents[2].status == tsQueued
  delivery(UiEvent(kind: uiCompleted, torrentId: 0))
  doAssert gTorrents[0].status == tsSeeding and gTorrents[2].clientActive
  doAssert gCommandQueue.drainAll()[0].intParam == 2
  library("2", "before", "3")
  doAssert queueOrder() == @[2, 3, 0, 1] and findTorrentIdx(2) == 2
  gTorrents[0].policy.seededSeconds = 599
  doAssert not serviceSeeding(100)
  doAssert not serviceSeeding(800)
  doAssert serviceSeeding(801)
  doAssert gCommandQueue.drainAll()[0].pauseIds == @[0]
  gTorrents[2].status = tsSelected
  gTorrents[2].uploaded = 125
  gTorrents[2].wantedBytes = 100
  gTorrents[2].wantedProgress = 1
  doAssert gTorrents[2].ratio == 1.25
  doAssert not serviceSeeding(802)
  let check = gCommandQueue.drainAll()[0].seedChecks[0]
  doAssert check.id == 2 and not check.full and not gTorrents[2].pausePending
  delivery(UiEvent(kind: uiSeedCheck, torrentId: 2, seedCheck: check, boolParam: true))
  doAssert gTorrents[2].pausePending and gTorrents[2].policy.seedGoalMet
  echo "PASS: stable queue preemption and restore, bulk edits, slot release, seeding goals and sleep gaps"

proc seedExistingFiles() =
  reset()
  discard registerTorrent("Existing", "", false, @[], torrentPath = "disk.torrent",
    policy = TransferPolicy(priority: "normal", seedRatio: 1.25, protectLastSeed: false))
  discard gCommandQueue.drainAll()
  gTorrents[0].totalSize = 100
  delivery(UiEvent(kind: uiCompleted, torrentId: 0,
    transfer: TransferSample(valid: true, sent: 125, stored: 100)))
  doAssert gTorrents[0].ratio == 1.25
  doAssert serviceSeeding(1000)
  doAssert gCommandQueue.drainAll()[0].pauseIds == @[0]
  delivery(UiEvent(kind: uiTorrentPaused, torrentId: 0))
  doAssert "Resume" in transferDiagnosis(gTorrents[0], ActivityMetrics())
  var pending = TorrentState(status: tsChecking, downloadDir: "/Volumes/Fixture/Torrents")
  doAssert "macOS" in transferDiagnosis(pending, ActivityMetrics())
  pending.scan = (0, 3)
  doAssert "Checking" in transferDiagnosis(pending, ActivityMetrics())
  var stoppedFlow = TorrentState(status: tsDownloading, peerCount: 2, downloadRate: 8388608)
  let noPieces = ActivityMetrics(available: true)
  doAssert "none of the remaining" in transferDiagnosis(stoppedFlow, noPieces)
  doAssert "Verifying" in transferDiagnosis(stoppedFlow, ActivityMetrics(available: true, queueDepth: 1))
  doAssert "upload slot" in transferDiagnosis(stoppedFlow,
    ActivityMetrics(available: true, interested: 2, choked: 2))
  stoppedFlow.peerCount = 0
  doAssert "Looking for peers" in transferDiagnosis(stoppedFlow, noPieces)
  stoppedFlow.pieceCount = 128
  doAssert "discovery are off" in transferDiagnosis(stoppedFlow, noPieces)
  stoppedFlow.protocol.dhtEnabled = true
  doAssert "through DHT" in transferDiagnosis(stoppedFlow, noPieces)
  stoppedFlow.protocol = ProtocolSnapshot(isPrivate: true)
  doAssert "private torrent has no trackers" in transferDiagnosis(stoppedFlow, noPieces)
  stoppedFlow.trackerCount = 1
  doAssert "Check this private torrent" in transferDiagnosis(stoppedFlow, noPieces)
  stoppedFlow.protocol.webSeedActiveUrl = "https://example.invalid/"
  doAssert "web seed" in transferDiagnosis(stoppedFlow, noPieces)
  let saved = parseJson(buildSessionJson())
  reset()
  doAssert restoreSessionFromJson(saved) == 0
  doAssert gTorrents[0].ratio == 1.25 and gTorrents[0].policy.seedGoalMet
  library("0", "resume")
  discard gCommandQueue.drainAll()
  delivery(UiEvent(kind: uiCompleted, torrentId: 0))
  library("0", "limits", """{"seedRatio":1.25,"uploadLimit":50}""")
  doAssert not serviceSeeding(1001)
  doAssert not gTorrents[0].pausePending and gTorrents[0].policy.seedGoalMet
  library("0", "limits", """{"seedRatio":1.5}""")
  doAssert not gTorrents[0].policy.seedGoalMet
  doAssert not serviceSeeding(1002)
  gTorrents[0].downloaded = 50
  doAssert gTorrents[0].ratio == 2.5
  doAssert serviceSeeding(1003)
  echo "PASS: existing-file ratio, auto-pause, saved manual override and goal edits"

proc sessionFields() =
  reset()
  let title = "Multiple\nlines \"inside\" a name — ☁️"
  let path = "/Test/Folder\\name/One\tTwo.torrent"
  let policy = TransferPolicy(priority: "first", seedRatio: 1.75, seedMinutes: 45,
    seededSeconds: 127.625, tags: "Café,\"quotes\"", downloadLimit: 256, uploadLimit: 64)
  discard registerTorrent(title, "", true, @["high", "skip"], torrentPath = path, policy = policy)
  gTorrents[0].allocatedBytes = 9_007_199_254_740_993'i64
  gTorrents[0].lastActivity = Inf
  let saved = parseJson(buildSessionJson())
  let row = saved["torrents"][0]
  doAssert row["lastActivity"].getFloat == 0
  doAssert row["allocatedBytes"].getBiggestInt == gTorrents[0].allocatedBytes
  doAssert row["name"].getStr == title and row["path"].getStr == path
  reset()
  doAssert restoreSessionFromJson(saved) == 0
  doAssert gTorrents[0].filePriorities == @["high", "skip"] and gTorrents[0].policy == policy
  doAssert gTorrents[0].allocatedBytes == 9_007_199_254_740_993'i64
  echo "PASS: session snapshots round-trip large integers, Unicode, escaped paths and full transfer policy"

proc originalSeeds() =
  reset()
  let path = "/Test/seed.torrent"
  let fields = [input(fldAddTorrentPath, path), input(fldAddPaused, true),
                input(fldAddDownloadDir, "/Test"), input(fldAddSeedSource, "file")]
  issue(tagAddTorrentFromFile, fields)
  doAssert gTorrents.len == 0 and gRuntime.addError.len > 0
  gRuntime.addPreviewSource = path
  gRuntime.previewHash = repeat("3a", 32)
  let reply = issue(tagAddTorrentFromFile, fields)
  when declared(SeedSourceKind):
    doAssert gTorrents.len == 1 and gTorrents[0].seedSource == "file"
    doAssert parseJson(reply.stringValue(fldTorrents))[0]["seedSource"].getStr == "file"
    library("0", "move", "/Test/Target")
    doAssert gTorrents[0].location == nil and "read-only" in gStatusText
    doAssert registerTorrent("original", "", true, @["skip"], torrentPath = "folder.torrent",
      infoHash = repeat("17", 20), downloadDir = "/Test", seedSource = "folder") == 1
    let saved = parseJson(buildSessionJson())
    let seed = saved["torrents"][0]
    doAssert seed["seedTorrentPath"].getStr == path and not seed.hasKey("path")
    reset()
    doAssert restoreSessionFromJson(saved) == 0
    doAssert gTorrents.len == 2 and gTorrents[1].filePriorities.len == 0
    doAssert startCommand(gTorrents[0], true).config.seedSource == sskFile
    doAssert startCommand(gTorrents[1]).config.seedSource == sskFolder
    gTorrents[0].status = tsQueued
    doAssert not needsDownloadSlot(gTorrents[0])
    let opening = issue(tagLibraryCommand, [input(fldLibraryIds, "0,1"),
        input(fldLibraryOperation, "resume")])
    let display = parseJson(opening.stringValue(fldTorrents))
    for row in display:
      doAssert row["state"].getStr == "checking" and row["openingSource"].getBool
    doAssert display.len == 2
    var restored = TorrentState(status: tsDownloading, pieceCount: 8, progress: 1, openingSource: true)
    doAssert restored.displayedState(0) == "checking"
    restored.progress = 0.75
    doAssert restored.displayedState(0) == "downloading"
    restored.wantedBytes = 1024
    restored.wantedProgress = 1
    doAssert restored.displayedState(0) == "checking"
    reset()
    seed.delete("seedSource")
    doAssert not restoreTorrentEntry(seed)
    seed["seedSource"] = %"broken"
    doAssert not restoreTorrentEntry(seed)
    seed["seedSource"] = %"file"
    seed["path"] = %path
    doAssert not restoreTorrentEntry(seed)
    doAssert gTorrents.len == 0
  else:
    doAssert reply.status == 0 and gTorrents.len == 0
  echo "PASS: reviewed originals remain read-only across admission, location changes and restart"

proc restoredAliases() =
  let v1 = "af".repeat(20)
  let v2 = "b9".repeat(32)
  let primary = %*{"path": "dual.torrent", "infoHash": v1, "paused": true,
    "hashV1": v1, "hashV2": v2, "format": "Hybrid"}
  let alias = %*{"magnetUri": "magnet:?xt=urn:btmh:1220" & v2, "paused": true}
  when declared(MagnetLink):
    for order in [@[primary, alias], @[alias, primary]]:
      reset()
      doAssert restoreSessionFromJson(%*{"torrents": order}) == 1
      doAssert gTorrents.len == 1 and gNextTorrentId == 1
      doAssert findExistingTorrentIdx("", v2.toUpperAscii) == 0
      if order[0] == primary:
        doAssert findExistingTorrentIdx("dual.torrent", "") == 0
        doAssert findExistingTorrentIdx("", v1) == 0
      else:
        # A failed claim must never reserve its other identity or path.
        doAssert findExistingTorrentIdx("dual.torrent", v1) == -1
      forgetTorrent(0)
      doAssert findExistingTorrentIdx("dual.torrent", v2) == -1
      doAssert gHashOwners.len == 0 and gOwnerKeys.len == 0
      doAssert restoreTorrentEntry(primary)
      doAssert findExistingTorrentIdx("", v1) == 0 and findExistingTorrentIdx("", v2) == 0
    echo "PASS: atomic hybrid aliases, duplicate restoration, name and ID reuse"

proc restoredSeeds() =
  reset()
  gRuntime.maxConcurrent = "1"
  for i in 0 .. 4:
    discard registerTorrent("job " & $i, "", i == 4, @[], torrentPath = "x" & $i)
    let ts = addr gTorrents[i]
    ts.pieceCount = 10
    ts.totalSize = 100
    ts.progress = if i < 2: 0.1 elif i == 3: 0.5 else: 1.0
    ts.wantedBytes = if i == 3: 50 else: 100
    ts.wantedProgress = if i < 2: 0.1 else: 1.0
    ts.wantedRemaining = if i < 2: 90 else: 0
  let saved = parseJson(buildSessionJson())
  reset()
  doAssert restoreSessionFromJson(saved) == 0
  let starts = gCommandQueue.drainAll()
  doAssert starts.len == 3
  doAssert gTorrents[0].clientActive and gTorrents[1].status == tsQueued
  doAssert gTorrents[2].clientActive and gTorrents[3].clientActive and gTorrents[4].paused
  delivery(UiEvent(kind: uiProgress, torrentId: 3, totalPieces: 10, floatParam5: 0.5,
    wantedBytes: 50, wantedProgress: 1))
  doAssert gTorrents[3].status == tsSelected and gCommandQueue.drainAll().len == 0
  # File changes while the app was closed can invalidate a seed's checkpoint.
  delivery(UiEvent(kind: uiProgress, torrentId: 2, totalPieces: 10, floatParam5: 0.9,
    wantedBytes: 100, wantedRemaining: 10, wantedProgress: 0.9))
  doAssert gCommandQueue.drainAll()[0].pauseIds == @[2]
  # Lifting the cap while a stop is pending must not strand that job.
  gRuntime.maxConcurrent = "0"
  reconcileQueue()
  doAssert gCommandQueue.drainAll()[0].intParam == 1
  delivery(UiEvent(kind: uiTorrentPaused, torrentId: 2))
  doAssert gCommandQueue.drainAll()[0].intParam == 2
  doAssert gTorrents[2].clientActive and gTorrents[4].paused
  echo "PASS: seed and selection startup, changed storage and pending stop with limit lifted"

proc drivesAndSources() =
  reset()
  for i in 0..1:
    discard registerTorrent("drive", "", i == 1, @[], torrentPath = "drive" & $i,
      downloadDir = "/Volumes/One/Files", volumeId = "AAAA")
  discard gCommandQueue.drainAll()
  library("0,1", "unmount", "/Volumes/One")
  doAssert gCommandQueue.drainAll()[0].pauseIds == @[0]
  delivery(UiEvent(kind: uiTorrentPaused, torrentId: 0))
  doAssert gTorrents[0].status == tsWaiting and not gTorrents[0].paused
  library("0,1", "mount", "/Volumes/Other")
  doAssert gCommandQueue.drainAll().len == 0
  library("0,1", "mount", "/Volumes/One")
  let starts = gCommandQueue.drainAll()
  doAssert starts.len == 1 and starts[0].intParam == 0 and gTorrents[1].paused
  when declared(storageVolumeId): doAssert starts[0].config.expectedVolumeId == "AAAA"
  library("0,1", "unmount", "/Volumes/One")
  doAssert gCommandQueue.drainAll()[0].pauseIds == @[0]
  library("0,1", "mount", "/Volumes/One")
  doAssert gCommandQueue.drainAll().len == 0
  delivery(UiEvent(kind: uiTorrentPaused, torrentId: 0))
  let replugged = gCommandQueue.drainAll()
  doAssert replugged.len == 1 and replugged[0].intParam == 0 and gTorrents[1].paused
  when declared(storageVolumeId): doAssert replugged[0].config.expectedVolumeId == "AAAA"
  # A cached read can fail before the notification reaches the GUI.
  delivery(UiEvent(kind: uiError, torrentId: 0,
    text: "Could not read verified piece 0 — No drive is mounted at /Volumes/One. Reconnect it and retry."))
  delivery(UiEvent(kind: uiStopped, torrentId: 0))
  doAssert gTorrents[0].status == tsWaiting and not gTorrents[0].paused
  library("0,1", "mount", "/Volumes/One")
  let recovered = gCommandQueue.drainAll()
  doAssert recovered.len == 1 and recovered[0].intParam == 0 and gTorrents[1].paused
  when declared(storageVolumeId): doAssert recovered[0].config.expectedVolumeId == "AAAA"
  doAssert not gTorrents[0].mountFailure("short read at piece 0 offset 128")
  doAssert not gTorrents[0].mountFailure("flush failed for piece 128")
  delivery(UiEvent(kind: uiClientError, torrentId: 0, text: "Cannot confirm the original drive."))
  doAssert gTorrents[0].status == tsWaiting
  library("0", "pause")
  library("0", "mount", "/Volumes/One")
  doAssert gCommandQueue.drainAll().len == 0 and gTorrents[0].paused
  gSelectedTorrentId = 1
  gDetailTab = 3
  let source = "magnet:?xt=urn:btih:" & repeat("ab", 20)
  let fields = [input(fldImportFolder, getTempDir()), input(fldImportSources, $(%*[source, source])),
                input(fldImportPolicy, """{"tags":"ISO,Testing","paused":true}""")]
  let reply = parseJson(issue(tagImportTransfers, fields).stringValue(fldImportResult))
  doAssert reply["outcomes"] == %*["accepted", "duplicate"]
  doAssert gSelectedTorrentId == 1 and gDetailTab == 3
  doAssert gTorrents[^1].paused and gTorrents[^1].policy.tags == "ISO,Testing"
  issue(tagSelectTorrent, [input(fldSelectedTorrentId, 2)])
  doAssert gDetailTab == 3
  issue(tagSelectTorrent, [input(fldSelectedTorrentId, -1)])
  doAssert gDetailTab == 0
  echo "PASS: mount path, original UUID, manual pause, background imports and detail continuity"

proc peerReachabilityChecks() =
  reset()
  var listeners = ListenerBindings(ports: [7100'u16, 7101'u16], localV6: "2600:1:2:3::1")
  for family in ListenerFamily:
    for proto in MappingProto: listeners.paths[family][proto] = lpListening
  var evidence: ListenerEvidence
  evidence.configure(listeners, 1000)
  let unverified = evidence.reachability(1001)
  for family in ListenerFamily:
    doAssert unverified[family] == [prUnverified, prUnverified]
  proc incoming(ip: string, transport: TransportKind, t = 1001.0): PeerConn =
    PeerConn(ip: ip, transport: transport, source: srcIncoming, inbound: true,
      handshakeComplete: true, connectedAt: t, handshakeAt: t + 0.1)
  for ip in ["127.0.0.1", "10.0.0.2", "100.69.0.2", "192.168.3.8", "192.0.2.3",
             "::ffff:ac10:0002", "fe80::a", "2001:db8::1", "2600:1:2:3::f", "incoming"]:
    evidence.observe(incoming(ip, ptTcp), 1060)
  let ip = "8.8.8.8" # Synthetic objects only. No sockets or external probes.
  evidence.observe(incoming(ip, ptWebRtc), 1060)
  evidence.observe(incoming(ip, ptTcp, 999), 1060)
  for i in 0..8:
    let p = incoming(ip, ptUtp)
    case i
    of 0: p.inbound = false
    of 1: p.source = srcHolepunch
    of 2: p.reconnectedAt = 1004
    of 3: p.requireIntroduction = true
    of 4: p.duringRendezvous = true
    of 5: p.introducedBy = "relay"
    of 6: p.handshakeComplete = false
    of 7: p.incomingSynAt = 999
    else: p.pendingIntroductions.setLen(1)
    evidence.observe(p, 1060)
  let udp = incoming("2600:1:2:4::6", ptUtp, 1050)
  evidence.observe(udp, 1060)
  doAssert evidence.reachability(1060) == unverified
  evidence.observe(udp, 1081)
  evidence.observe(incoming("::ffff:808:808", ptTcp), 1081)
  doAssert evidence.reachability(1081)[ipv4Peers] == [prConfirmed, prUnverified]
  doAssert evidence.reachability(1081)[ipv6Peers] == [prUnverified, prConfirmed]
  evidence.setWanAddress(ip, 1082)
  evidence.observe(incoming(ip, ptTcp, 1083), 1084)
  doAssert evidence.reachability(1084)[ipv4Peers][mpTcp] == prUnverified
  evidence.observe(udp, 1050 + ReachWindow)
  doAssert evidence.reachability(1050 + ReachWindow) == unverified
  listeners.paths[ipv4Peers][mpTcp] = lpMissing
  listeners.paths[ipv6Peers][mpTcp] = lpOff
  listeners.paths[ipv6Peers][mpUdp] = lpUnknown
  listeners.ports[mpUdp] = 7200
  evidence.configure(listeners, 1800)
  evidence.observe(incoming("9.9.9.9", ptUtp, 1799), 1850)
  doAssert evidence.reachability(1850)[ipv4Peers] == [prUnreachable, prUnverified]
  doAssert evidence.reachability(1850)[ipv6Peers] == [prOff, prUnverified]

  # A grant and an actual peer establish separate facts, even when mapping
  # is turned off. Verify the mailbox and generated patch contract too.
  gListenerEvidence = ListenerEvidence()
  gListenerEvidence.configure(listeners, epochTime() - 60)
  publishMapping(MappingStatus(protocol: "PCP", udp: "7200 → 7200", active: 1,
    forwarded: true, ipv6Firewall: "Pinholes prohibited"))
  let first = issue(tagPoll)
  doAssert first.stringValue(fldNatIpv6Firewall) == "Pinholes prohibited"
  doAssert "UDP unverified" in first.stringValue(fldNatInbound4)
  doAssert first.stringValue(fldNatInbound6) == "TCP off · UDP unverified"
  publishMapping(MappingStatus(protocol: "Disabled"))
  discard issue(tagPoll)
  let now = epochTime()
  gListenerEvidence.observe(incoming("9.9.9.9", ptUtp, now + 1), now + 32)
  doAssert gListenerEvidence.reachability(now + 32)[ipv4Peers][mpUdp] == prConfirmed
  doAssert gListenerEvidence.reachability(now)[ipv4Peers][mpUdp] == prUnverified
  # A background torrent, with no peer table open, updates the actual
  # mailbox once. Its endpoint never appears in the reachability fields.
  privateAccess(TorrentClient)
  let torrent = TorrentClient()
  let direct = incoming("9.9.9.9", ptUtp, now - 40)
  direct.connGeneration = 1
  direct.state = psActive
  # activePeers walks the same cached key list the engine fills at admission.
  const key = "9.9.9.9:6881"
  torrent.peers[key] = direct
  torrent.peerKeysCached.add(key)
  gListenerEvidence.invalidate(ipv4Peers, mpUdp, now - 60)
  var rates: PeerRates
  var metrics: ActivityMetrics
  let background = readPeerCounters(rates, torrent, 1, false, true, metrics, peerSampleTime())
  doAssert background.utp == 1 and background.rows.len == 0
  publishReachability()
  let observed = issue(tagPoll)
  doAssert observed.stringValue(fldNatProtocol) == "Disabled"
  doAssert observed.stringValue(fldNatInbound4) == "TCP unreachable (no listener) · UDP confirmed"
  publishReachability()
  doAssert gEventQueue.count.load(moAcquire) == 0
  gListenerEvidence = ListenerEvidence()
  gLastMapping = MappingStatus()
  gLastReach = default(PeerReachability)
  echo "PASS: passive listener evidence, address families, direct handshakes, clock rollback and expiry"

proc historySelection() =
  reset()
  for i in 0..2:
    doAssert registerTorrent("item " & $i, "", true, @[]) == i
  for i in 0..<150:
    let id = (i * 2) mod 3
    let tab = i mod 5
    let reply = issue(tagNavigateTransfer, [input(fldSelectedTorrentId, id), input(fldDetailTab, tab)])
    doAssert gSelectedTorrentId == id and gSelectedTorrentIdAtomic.load(moAcquire) == id
    doAssert gDetailTab == tab and gVisibleDetails.load(moAcquire) == detailMask(tab)
    doAssert decodeInt64Bytes(bytesFromString(reply.stringValue(fldSelectedTorrentId)), -2) == id
    doAssert decodeInt64Bytes(bytesFromString(reply.stringValue(fldDetailTab)), -2) == tab
  issue(tagNavigateTransfer, [input(fldSelectedTorrentId, 900), input(fldDetailTab, 2)])
  doAssert gSelectedTorrentId == -1 and gSelectedTorrentIdAtomic.load(moAcquire) == -1
  doAssert gDetailTab == 0
  issue(tagNavigateTransfer, [input(fldSelectedTorrentId, 0), input(fldDetailTab, -2)])
  doAssert gSelectedTorrentId == 0 and gDetailTab == 0
  issue(tagReadPieceLayout, [input(fldSelectedTorrentId, 2), input(fldDetailTab, 4)])
  doAssert gSelectedTorrentId == 0 and gDetailTab == 0
  doAssert gSelectedTorrentIdAtomic.load(moAcquire) == 0
  issue(tagNavigateTransfer, [input(fldSelectedTorrentId, 1), input(fldDetailTab, 4)])
  let stale = issue(tagReadPieceLayout, [input(fldSelectedTorrentId, 0), input(fldDetailTab, 4)])
  doAssert gSelectedTorrentId == 1 and gDetailTab == 4 and stale.statePatch.len == 0
  gFiles.add((0, "another file", 32.0, 0.25, "normal", 0.0))
  let empty = issue(tagSelectTorrent, [input(fldSelectedTorrentId, -1), input(fldDetailTab, 0)])
  doAssert gFiles.len == 0 and gSelectedTorrentId == -1
  for id in [fldFiles, fldPeers, fldTrackers]:
    doAssert empty.stringValue(id) == "[]"
  echo "PASS: navigation restores the transfer and tab in one patch, rejects missing targets"

proc suspendedDisplay() =
  reset()
  for i in 0..1: doAssert registerTorrent("test " & $i, "", true, @[]) == i
  for tab in [0, 2, 1, 4, 3]:
    issue(tagNavigateTransfer, [input(fldSelectedTorrentId, 0), input(fldDetailTab, tab)])
    gTorrents[0].availability = "counts"
    gTorrents[0].requests = "requests"
    issue(tagSuspendLibraryDisplay)
    issue(tagSuspendLibraryDisplay)
    doAssert libraryCovered and gVisibleDetails.load(moAcquire) == 0
    doAssert gTorrents[0].availability.len == 0 and gTorrents[0].requests.len == 0
    doAssert gDetailTab == tab and gSelectedTorrentId == 0
    # Commands outside the main window cannot restart sampling a hidden tab.
    markDirty(dmDetails or dmActivity or dmSeedingReport)
    let command = issue(tagHideRemoveConfirm)
    for field in [fldFiles, fldPeers, fldTrackers, fldTransferActivity, fldSeedingReport]:
      doAssert command.stringValue(field).len == 0
    doAssert gVisibleDetails.load(moAcquire) == 0
    markDirty(dmTorrents or dmDetails or dmActivity or dmSeedingReport or dmPlayback)
    gRuntime.previewResult = "active playback"
    let hidden = issue(tagPoll)
    doAssert hidden.stringValue(fldPreviewResult) == "active playback"
    doAssert parseJson(hidden.stringValue(fldTorrents)).len == 2
    for field in [fldFiles, fldPeers, fldTrackers, fldTransferActivity, fldSeedingReport]:
      doAssert hidden.stringValue(field).len == 0
    let visible = issue(tagResumeLibraryDisplay)
    doAssert not libraryCovered and gVisibleDetails.load(moAcquire) == detailMask(tab)
    doAssert gDetailTab == tab and gSelectedTorrentId == 0
    let field = [fldTransferActivity, fldFiles, fldPeers, fldTrackers, fldFiles][tab]
    doAssert visible.stringValue(field).len != 0
  issue(tagSuspendLibraryDisplay)
  issue(tagNavigateTransfer, [input(fldSelectedTorrentId, 1), input(fldDetailTab, 2)])
  doAssert gVisibleDetails.load(moAcquire) == 0
  let restored = issue(tagResumeLibraryDisplay)
  doAssert gSelectedTorrentId == 1 and gVisibleDetails.load(moAcquire) == dmPeers
  doAssert restored.stringValue(fldPeers) == "[]"
  echo "PASS: hidden windows stop display samples while playback and background state remain live"

proc appendPatches() =
  reset()
  for i in 0..2:
    doAssert registerTorrent("base " & $i, "", true, @[], torrentPath = "item" & $i & ".torrent") == i
  markDirty(dmTorrents)
  let initial = issue(tagPoll, capabilities = 3)
  doAssert parseJson(initial.stringValue(fldTorrents, bridgeTypeJson)).len == 3
  gRuntime.maxConcurrent = "2"
  let folder = getTempDir()
  rememberImports(ImportBatch(token: "abc", items: @[
    ImportItem(source: "one.torrent", expectedHash: repeat("ab", 20)),
    ImportItem(source: "two.torrent", expectedHash: repeat("cd", 20)),
    ImportItem(source: "one.torrent", expectedHash: repeat("ab", 20))]))
  let fields = [input(fldImportFolder, folder),
    input(fldImportSources, """{"token":"abc"}"""),
    input(fldImportPolicy, """{"tags":"New","paused":true}""")]
  let appended = issue(tagImportTransfers, fields, 3)
  let delta = parseJson(appended.stringValue(fldTorrents, bridgeTypeArrayUpdate))
  doAssert delta["previousCount"].getInt == 3 and delta["removeFirst"].getInt == 0
  doAssert delta["items"].len == 2 and delta["items"][0]["id"].getInt == 3
  doAssert delta["items"][1]["id"].getInt == 4 and gRuntime.publishedCount == 5
  let metadata = UiEvent(kind: uiPausedMetadata, torrentId: 3, text2: "Contents",
    text3: repeat("ab", 20), intParam: 1, totalPieces: 1, pieceLength: 16384, floatParam: 123.0)
  doAssert injectEvent(gRuntime, metadata)
  let refreshed = issue(tagPoll, capabilities = 3)
  let single = parseJson(refreshed.stringValue(fldTorrents, bridgeTypeIndexedUpdate))
  doAssert single["indices"] == %*[3] and single["items"][0]["name"].getStr == "Contents"
  let edited = issue(tagLibraryCommand, [input(fldLibraryIds, "4,1"),
    input(fldLibraryOperation, "addTag"), input(fldLibraryValue, "Reviewed")], 3)
  let tags = parseJson(edited.stringValue(fldTorrents, bridgeTypeIndexedUpdate))
  doAssert tags["indices"] == %*[1,4] and tags["previousCount"].getInt == 5
  doAssert tags["items"][0]["tags"].getStr == "Reviewed"
  proc addPaused(name: string, flags: uint16): BridgeDispatchTestResult =
    issue(tagAddTorrentFromFile, [input(fldAddTorrentPath, name), input(fldAddPaused, true),
        input(fldAddDownloadDir, folder)], flags)
  doAssert parseJson(addPaused("three.torrent", 1).stringValue(fldTorrents,
    bridgeTypeArrayUpdate))["previousCount"].getInt == 5
  doAssert parseJson(addPaused("four.torrent", 2).stringValue(fldTorrents, bridgeTypeJson)).len == 7
  markDirty(dmTorrents)
  doAssert parseJson(addPaused("five.torrent", 3).stringValue(fldTorrents, bridgeTypeJson)).len == 8
  # Ordinary queue reconciliation can change other rows and requires a full publish.
  let active = issue(tagAddTorrentFromFile, [input(fldAddTorrentPath, "six.torrent"),
    input(fldAddPaused, false), input(fldAddDownloadDir, folder)], 3)
  doAssert parseJson(active.stringValue(fldTorrents, bridgeTypeJson)).len == 9
  echo "PASS: negotiated single and batch appends, metadata updates, sorted edits and full fallbacks"

proc dropBatch() =
  reset()
  gRuntime.maxConcurrent = "1"
  gDownloadDir = getTempDir()
  discard registerTorrent("active", "", false, @[], torrentPath = "busy.torrent")
  doAssert gCommandQueue.drainAll().len == 1
  markDirty(dmTorrents)
  issue(tagPoll, capabilities = 3)
  let first = gNextRevision
  let queue = gRuntime.queueRevision
  let magnet = "magnet:?xt=urn:btih:" & repeat("ee", 20)
  let items = %*["one.torrent", magnet, "bad.txt", "two.torrent", "one.torrent"]
  let update = issue(tagDropTorrents, [input(fldImportSources, $items)], 3)
  let patch = parseJson(update.stringValue(fldTorrents, bridgeTypeArrayUpdate))
  doAssert patch["previousCount"].getInt == 1 and patch["items"].len == 3
  doAssert gTorrents.len == 4 and gSelectedTorrentId == 1
  doAssert gNextRevision == first + 1 and gRuntime.queueRevision == queue
  doAssert gStatusText.contains("1 already in library") and gStatusText.contains("1 skipped")
  for i in 1 .. 3:
    doAssert gTorrents[i].status == tsQueued and not gTorrents[i].paused
    doAssert gTorrents[i].policy.position == i
  let reads = gCommandQueue.drainAll()
  doAssert reads.len == 1 and reads[0].kind == cmdReadMetadata and reads[0].intParam == 1
  gRuntime.maxConcurrent = "3"
  discard issue(tagDropTorrents, [input(fldImportSources, $(%*["three.torrent", "four.torrent"]))], 3)
  doAssert gTorrents.len == 6 and gRuntime.queueRevision == queue + 1
  doAssert gNextRevision == first + 2 and gTorrents[1].clientActive and gTorrents[2].clientActive
  doAssert gTorrents[^1].status == tsQueued
  gTorrents[2].removalPending = true
  discard issue(tagDropTorrents, [input(fldImportSources, $(%*[magnet]))], 3)
  doAssert "being removed" in gStatusText and "1 skipped" in gStatusText
  issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, magnet)])
  doAssert gShowAddTorrent and "being removed" in gRuntime.addError
  delivery(UiEvent(kind: uiTorrentRemoved, torrentId: 2))
  issue(tagDropTorrents, [input(fldImportSources, $(%*[magnet]))], 3)
  doAssert gTorrents.len == 6 and gTorrents[^1].magnetUri == magnet
  echo "PASS: batched drops persist once, preserve queue order and append waiting transfers"

proc batchPressure() =
  reset()
  gRuntime.maxConcurrent = "2"
  for i in 0..3:
    let name = "pressure-" & $i
    doAssert registerTorrent(name, "", false, @[], torrentPath = name & ".torrent") == i
  discard gCommandQueue.drainAll()
  for _ in 1..<MailboxMaxCapacity:
    doAssert gCommandQueue.send(BridgeCommand(kind: cmdReadMetadata))
  library("0,1,2", "limits", """{"downloadLimit":50,"uploadLimit":10}""")
  doAssert gCommandQueue.count.load() == MailboxMaxCapacity
  for i in 0..2: doAssert gTorrents[i].policy.downloadLimit == 50
  let saved = gNextRevision
  library("0,1,2", "limits", """{"downloadLimit":22,"uploadLimit":8}""")
  library("1,2", "priority", "first")
  doAssert gNextRevision == saved and queueOrder() == @[0, 1, 2, 3]
  for i in 0..2:
    doAssert gTorrents[i].policy.uploadLimit == 10 and gTorrents[i].policy.priority != "first"
  let commands = gCommandQueue.drainAll()
  doAssert commands[^1].kind == cmdTransferPolicy and commands[^1].policies.len == 2
  for i in 0..1:
    let update = commands[^1].policies[i]
    doAssert update.id == i and update.policy.downloadLimit == 50
  for _ in 1..<MailboxMaxCapacity:
    doAssert gCommandQueue.send(BridgeCommand(kind: cmdReadMetadata))
  library("1,2", "priority", "first")
  doAssert queueOrder() == @[1, 2, 0, 3] and gRuntime.queueRetry
  doAssert not gTorrents[0].pausePending
  doAssert gCommandQueue.drainAll()[^1].policies.len == 1
  discard processUiEvents()
  doAssert not gRuntime.queueRetry and gTorrents[0].pausePending
  doAssert gCommandQueue.drainAll()[0].pauseIds == @[0]
  delivery(UiEvent(kind: uiTorrentPaused, torrentId: 0))
  let starts = gCommandQueue.drainAll()
  doAssert starts.len == 1 and starts[0].intParam == 2
  doAssert starts[0].policy.priority == "first" and starts[0].policy.uploadLimit == 10
  echo "PASS: atomic live limit and priority batches, preemption retries after mailbox pressure"

proc unlimitedPressure() =
  reset()
  gRuntime.maxConcurrent = "0"
  doAssert downloadSlots() == 0
  for _ in 1 ..< MailboxMaxCapacity:
    doAssert gCommandQueue.send(BridgeCommand(kind: cmdReadMetadata))
  let saved = %*{"torrents": [
    {"path":"late.torrent", "policy":{"position":1}},
    {"path":"first.torrent", "policy":{"position":0}},
    {"path":"manual.torrent", "paused":true}]}
  doAssert restoreSessionFromJson(saved) == 0
  doAssert gRuntime.queueRetry and gTorrents[1].clientActive
  doAssert gTorrents[0].status == tsQueued and not gTorrents[0].clientActive
  doAssert registerTorrent("direct", "", false, @[], torrentPath = "direct.torrent") == 3
  doAssert gTorrents[3].status == tsQueued and not gTorrents[3].paused
  doAssert gCommandQueue.drainAll()[^1].intParam == 1
  discard processUiEvents()
  let launched = gCommandQueue.drainAll()
  doAssert launched.len == 2 and launched[0].intParam == 0 and launched[1].intParam == 3
  doAssert gTorrents[0].clientActive and gTorrents[3].clientActive
  doAssert gTorrents[2].paused and not gTorrents[2].clientActive and not gRuntime.queueRetry
  discard processUiEvents()
  doAssert gCommandQueue.drainAll().len == 0
  echo "PASS: unlimited restore and direct adds retain their start intent under mailbox pressure"

proc magnetHosts() =
  reset()
  let uri = "magnet:?xt=urn:btih:" & "12".repeat(20) &
    "&tr=https%3A%2F%2Ftracker.Example.org%2Fannounce"
  doAssert addSource(uri, true, getTempDir(), paused = true, background = true)
  doAssert gTorrents[0].trackerHosts == "tracker.example.org"
  doAssert gTorrents[0].trackerCount == 1 and gCommandQueue.drainAll().len == 0
  let session = parseJson(buildSessionJson())
  session["torrents"][0].delete("trackerHosts")
  reset()
  doAssert restoreSessionFromJson(session) == 0
  doAssert gTorrents[0].trackerHosts == "tracker.example.org"
  doAssert gTorrents[0].trackerCount == 1 and gTorrents[0].paused
  doAssert gCommandQueue.drainAll().len == 0
  echo "PASS: paused magnet tracker rules work before metadata and after restoring older sessions"

proc sourceValidation() =
  reset()
  let home = createTempDir("cps-source-checks-", "")
  defer: removeDir(home)
  let path = home / "enclosure.torrent"
  writeFile(path, "d4:infodee")
  let magnet = "magnet:?xt=urn:btih:" & repeat("12", 20)
  proc begin(token: string): ImportBatch =
    issue(tagValidateImports, [input(fldImportSources, $(%*[path, magnet])),
                              input(fldImportPolicy, token)])
    let start = gCommandQueue.drainAll()
    doAssert start.len == 1 and start[0].kind == cmdValidateImports
    result = start[0].imports
    doAssert result.token == token and result.items.len == 2
  proc consume(token: string): JsonNode =
    let request = $(%*{"token":token})
    let response = issue(tagImportTransfers, [input(fldImportSources, request),
      input(fldImportFolder, home), input(fldImportPolicy, """{"paused":true}""")])
    parseJson(response.stringValue(fldImportResult))
  let broken = inspectImports(begin("abe1"))
  doAssert broken.imports.items[0].error.len > 0
  doAssert broken.imports.items[1].error.len == 0
  writeFile(path, "d4:infod6:lengthi1e4:name1:x12:piece lengthi16384e6:pieces20:" & repeat("a", 20) & "ee")
  let checked = inspectImports(begin("abe2"))
  let hash = checked.imports.items[0].expectedHash
  doAssert hash.len == 40
  # Out of order completions may share a single poll.
  doAssert injectEvent(gRuntime, checked)
  doAssert injectEvent(gRuntime, broken)
  let tokens = issue(tagPoll).stringValue(fldCheckedImports).split(",")
  doAssert tokens.len == 2 and "abe1" in tokens and "abe2" in tokens and gTorrents.len == 0
  let first = consume("abe1")
  doAssert "invalid" in first["outcomes"][0].getStr and first["outcomes"][1].getStr == "accepted"
  doAssert gTorrents.len == 1 and gTorrents[0].magnetUri == magnet
  doAssert consume("abe1").hasKey("error")
  let second = consume("abe2")
  doAssert second["outcomes"] == %*["accepted", "duplicate"]
  doAssert gTorrents.len == 2 and gTorrents[1].infoHash == hash
  let opened = gCommandQueue.drainAll()
  doAssert opened.len == 1 and opened[0].expectedHash == hash
  for i in 1..16: rememberImports(ImportBatch(token: $i))
  doAssert gRuntime.checkedImports.len == 8
  doAssert consume("1").hasKey("error")
  echo "PASS: invalid feed files stay retryable and checked batches are bounded, ordered and single use"

when declared(MagnetLink):
  proc hybridSource() =
    reset()
    let home = createTempDir("cps-hybrid-source-", "")
    defer: removeDir(home)
    let path = home / "release.torrent"
    let meta = v2Fixture(true)
    writeFile(path, "d4:info" & meta.rawInfoDict & "12:piece layers" & meta.rawPieceLayers & "e")
    let v1 = bytesToHex(meta.info.infoHashV1)
    let v2 = bytesToHex(meta.info.infoHashV2)
    let magnet = "magnet:?xt=urn:btmh:1220" & v2
    let batch = ImportBatch(token: "abc", items: sourceItems(%*[path, magnet]))
    let checked = inspectImports(batch)
    doAssert checked.imports.items[0].aliases == (v1, v2)
    delivery(checked)
    let response = issue(tagImportTransfers, [input(fldImportSources, """{"token":"abc"}"""),
      input(fldImportFolder, home), input(fldImportPolicy, """{"paused":true}""")])
    doAssert parseJson(response.stringValue(fldImportResult))["outcomes"] == %*["accepted", "duplicate"]
    doAssert gTorrents.len == 1 and gTorrents[0].torrentFilePath == path
    doAssert gTorrents[0].hashV1 == v1 and gTorrents[0].hashV2 == v2
    doAssert findExistingTorrentIdx("", v1) == 0 and findExistingTorrentIdx("", v2) == 0
    doAssert gCommandQueue.drainAll().len == 1
    let prior = parseJson(buildSessionJson())
    reset()
    doAssert restoreSessionFromJson(prior) == 0 and findExistingTorrentIdx("", v2) == 0
    reset()
    let other = "magnet:?xt=urn:btih:" & repeat("4e", 20)
    let reversed = inspectImports(ImportBatch(token: "fed",
      items: sourceItems(%*[magnet, other, path, "magnet:?xt=urn:btih:" & v1])))
    doAssert importOrder(reversed.imports.items) == @[2, 0, 1, 3]
    delivery(reversed)
    let paired = issue(tagImportTransfers, [input(fldImportSources, """{"token":"fed"}"""),
      input(fldImportFolder, home), input(fldImportPolicy, """{"paused":true}""")])
    doAssert parseJson(paired.stringValue(fldImportResult))["outcomes"] ==
      %*["duplicate", "accepted", "accepted", "duplicate"]
    doAssert gTorrents.len == 2 and gTorrents[0].torrentFilePath == path and gTorrents[1].magnetUri == other
    doAssert gTorrents[0].policy.position == 0 and gTorrents[1].policy.position == 1
    let selected = inspectImports(ImportBatch(items: sourceItems(%*[magnet & "&so=0", path])))
    doAssert importOrder(selected.imports.items) == @[0, 1]
    reset()
    gRuntime.previewGeneration = 3
    delivery(UiEvent(kind: uiPreview, metadataGeneration: 3, text: path,
              expectedLayout: v1, hashV1: v1, hashV2: v2))
    issue(tagAddTorrentFromFile, [input(fldAddTorrentPath, path), input(fldAddPaused, true),
                                  input(fldAddDownloadDir, home)])
    issue(tagDropTorrents, [input(fldImportSources, $(%*[magnet]))])
    doAssert gTorrents.len == 1 and gTorrents[0].torrentFilePath == path
    doAssert findExistingTorrentIdx("", v2) == 0
    echo "PASS: checked and reviewed hybrids reserve both topics before paused file reads"

proc sourceReceipts() =
  reset()
  let oldHome = getEnv("HOME")
  let home = createTempDir("cps-imports-", "")
  putEnv("HOME", home)
  defer:
    putEnv("HOME", oldHome)
    removeDir(home)
  let path = sessionFile.expandTilde.normalizedPath
  doAssert path.startsWith(home & DirSep)
  var entries = newJArray()
  for i in 1..8:
    entries.add %("magnet:?xt=urn:btih:" & repeat($i, 40))
  let fields = [input(fldImportFolder, home), input(fldImportSources, $entries),
                input(fldImportPolicy, """{"paused":true}""")]
  let first = gNextRevision
  gRuntime.sessionWriteBlocked = true
  doAssert parseJson(issue(tagImportTransfers, fields).stringValue(fldImportResult)).hasKey("error")
  gRuntime.sessionWriteBlocked = false
  gRuntime.sessionSaveError = "save failed"
  doAssert parseJson(issue(tagImportTransfers, fields).stringValue(fldImportResult)).hasKey("error")
  doAssert gTorrents.len == 0 and gNextRevision == first
  gRuntime.sessionSaveError = ""
  let batch = issue(tagImportTransfers, fields)
  let receipt = parseJson(batch.stringValue(fldImportResult))
  let revision = receipt["revision"].getBiggestInt.uint64
  doAssert revision == first + 1 and gNextRevision == revision and gTorrents.len == 8
  doAssert receipt["outcomes"].len == 8
  for status in receipt["outcomes"]: doAssert status.getStr == "accepted"
  doAssert gRuntime.importRevision == revision and gSavedRevision.load() < revision
  doAssert batch.stringValue(fldTorrents).len > 0
  # A failed write cannot acknowledge the batch. Retrying in the same process
  # sees duplicates, which must still be included in the replacement snapshot.
  createDir(path.parentDir)
  createDir(path)
  doAssert flushSessionSave().len > 0 and gSavedRevision.load() < revision
  removeDir(path)
  let retry = parseJson(issue(tagImportTransfers, fields).stringValue(fldImportResult))
  for status in retry["outcomes"]: doAssert status.getStr == "duplicate"
  doAssert gTorrents.len == 8 and gNextRevision == first + 2
  let newer = queueSessionSave()
  doAssert flushSessionSave() == "" and parseFile(path)["torrents"].len == 8
  doAssert gRuntime.importRevision < newer.revision
  let ack = issue(tagPoll)
  let bytes = bytesFromString(ack.stringValue(fldImportSavedRevision, bridgeTypeInt64))
  doAssert decodeInt64Bytes(bytes).uint64 == newer.revision and gRuntime.importRevision == 0
  doAssert issue(tagPoll).stringValue(fldImportSavedRevision).len == 0
  let stable = parseJson(issue(tagImportTransfers, fields).stringValue(fldImportResult))
  doAssert stable["revision"].getBiggestInt.uint64 == newer.revision
  doAssert gNextRevision == newer.revision and gPendingSessionSave.count.load() == 0
  let key = repeat("ab", 32) & ".torrent"
  let cached = home / "Sources" / key
  doAssert registerTorrent("Cached", "", true, @[], torrentPath = cached) >= 0
  saveSession()
  doAssert flushSessionSave() == ""
  reset()
  loadSession()
  doAssert gRuntime.sessionWarning.len == 0
  let restored = issue(tagPoll)
  doAssert parseJson(restored.stringValue(fldSourceCacheKeys)) == %*[key]
  doAssert issue(tagPoll).stringValue(fldSourceCacheKeys).len == 0
  reset()
  writeFile(path, "incomplete")
  loadSession()
  doAssert gRuntime.sessionWarning.len > 0
  doAssert issue(tagPoll).stringValue(fldSourceCacheKeys).len == 0
  echo "PASS: one snapshot per import batch, failed save retry and durable coalesced receipts"

when declared(DownloadReservation):
  proc batchLocations() =
    reset()
    const count = 1000
    var ids: seq[string]
    for i in 0 ..< count:
      ids.add($i)
      let name = "torrent-" & $i
      discard registerTorrent(name, "", true, @[], torrentPath = name & ".torrent",
        downloadDir = "/tmp/before", infoHash = i.toHex(16) & repeat('0', 24))
    discard gCommandQueue.drainAll()
    library(ids.join(","), "move", "/tmp/after")
    let first = gCommandQueue.drainAll()
    doAssert first.len == LocationSlots and gRuntime.activeLocations.len == LocationSlots
    doAssert gRuntime.waitingLocations.len == count - LocationSlots
    for i, cmd in first:
      doAssert cmd.kind == cmdChangeLocation and cmd.intParam == i
      doAssert cmd.location.occupied.len >= count - 1
    for i in LocationSlots ..< count:
      let change = gTorrents[i].location
      doAssert change != nil and change.phase == "queued" and change.pending != nil
      doAssert change.pending.occupied.len == 0
    # A failure releases one slot. New owners, including pending locations,
    # must be checked when a queued transfer begins, not before.
    discard registerTorrent("late", "", true, @[], torrentPath = "late.torrent",
      downloadDir = "/tmp/late")
    discard gCommandQueue.drainAll()
    delivery(UiEvent(kind: uiLocationFinished, torrentId: 1, text: "unavailable"))
    let next = gCommandQueue.drainAll()
    doAssert next.len == 1 and next[0].intParam == LocationSlots
    doAssert "/tmp/late/late" in next[0].location.occupied
    doAssert "/tmp/after/torrent-0" in next[0].location.occupied
    doAssert gTorrents[1].location == nil and gTorrents[1].downloadDir == "/tmp/before"
    reportWorkerFailure("test shutdown")
    doAssert gRuntime.waitingLocations.len == 0 and gRuntime.activeLocations.len == 0
    for row in gTorrents: doAssert row.location == nil and row.paused
    reset()
    for i in 0..3:
      discard registerTorrent("batch-" & $i, "", false, @[], torrentPath = $i & ".torrent",
        downloadDir = "/tmp/before", infoHash = i.toHex(16) & repeat('b', 24))
    discard gCommandQueue.drainAll()
    library("0,1,2,3", "move", "/tmp/after")
    let jobs = gCommandQueue.drainAll()
    doAssert jobs.len == 3 and jobs[^1].kind == cmdPauseTorrent and jobs[^1].pauseIds == @[2, 3]
    delivery(UiEvent(kind: uiTorrentPaused, torrentId: 2))
    doAssert gTorrents[2].location.resume
    let saved = parseJson(buildSessionJson())["torrents"][2]
    doAssert not saved["paused"].getBool and saved["downloadDir"].getStr == "/tmp/before"
    echo "PASS: bounded batch moves, late conflicts, shutdown, queued stops and resume intent"

proc testProgressNotifications() =
  reset()
  var fds: array[2, cint]
  doAssert posix.pipe(fds) == 0
  let saved = gNotifyPipeWrite
  gNotifyPipeWrite = fds[1]
  defer:
    gNotifyPipeWrite = saved
    discard posix.close(fds[0])
    discard posix.close(fds[1])
  gNextProgressWake.store(0, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1))
  doAssert gNotifyPending.load(moAcquire) and not gProgressWakeScheduled
  gNotifyPending.store(false, moRelease)
  discard gEventQueue.drainAll()
  gNextProgressWake.store(getMonoTime().ticks + 100_000_000, moRelease)
  for i in 1 .. 50: pushEvent(UiEvent(kind: uiProgress, torrentId: i))
  doAssert not gNotifyPending.load(moAcquire) and gProgressWakeScheduled
  pushEvent(UiEvent(kind: uiTorrentPaused, torrentId: 4))
  doAssert gNotifyPending.load(moAcquire)
  doAssert gEventQueue.drainAll().len == 51
  gNotifyPending.store(false, moRelease)
  while gProgressWakeScheduled: getEventLoop().tick()
  doAssert not gNotifyPending.load(moAcquire)
  gNextProgressWake.store(getMonoTime().ticks + 100_000_000, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 2))
  while gProgressWakeScheduled: getEventLoop().tick()
  doAssert gNotifyPending.load(moAcquire)
  doAssert gEventQueue.drainAll().len == 1
  gNotifyPending.store(false, moRelease)
  gLibraryCovered.store(true, moRelease)
  gNextProgressWake.store(getMonoTime().ticks + 5_000_000_000, moRelease)
  for i in 1 ..< HiddenProgressBatch:
    pushEvent(UiEvent(kind: uiProgress, torrentId: i))
  doAssert not gNotifyPending.load(moAcquire) and not gProgressWakeScheduled
  pushEvent(UiEvent(kind: uiProgress, torrentId: HiddenProgressBatch))
  doAssert gNotifyPending.load(moAcquire)
  doAssert gEventQueue.drainAll().len == HiddenProgressBatch
  gNotifyPending.store(false, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1))
  doAssert not gNotifyPending.load(moAcquire)
  issue(tagPoll)
  doAssert gEventQueue.count.load(moAcquire) == 0
  pushEvent(UiEvent(kind: uiTorrentPaused, torrentId: 4))
  doAssert gNotifyPending.load(moAcquire)
  discard gEventQueue.drainAll()
  gLibraryCovered.store(false, moRelease)
  echo "PASS: one trailing progress wake, immediate pause, no redundant wake after a drain"

proc testLibraryProgressNotifications() =
  reset()
  var fds: array[2, cint]
  doAssert posix.pipe(fds) == 0
  let saved = gNotifyPipeWrite
  gNotifyPipeWrite = fds[1]
  doAssert gClients.len == 0
  defer:
    gClients.clear()
    gNextProgressWake.store(0, moRelease)
    gSelectedTorrentIdAtomic.store(-1, moRelease)
    gNotifyPipeWrite = saved
    discard posix.close(fds[0])
    discard posix.close(fds[1])

  # A single seeder and a downloader should share the same wake policy
  # as a large library even when their progress clocks are out of phase.
  gClients[1] = nil
  gClients[2] = nil
  gSelectedTorrentIdAtomic.store(1, moRelease)
  let first = getMonoTime().ticks
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1))
  doAssert gNotifyPending.load(moAcquire)
  doAssert gNextProgressWake.load(moAcquire) >= first + 500_000_000
  issue(tagPoll)
  gNextProgressWake.store(getMonoTime().ticks + 20_000_000, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 2))
  doAssert gProgressWakeScheduled and not gNotifyPending.load(moAcquire)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1))
  doAssert gNotifyPending.load(moAcquire) and gEventQueue.count.load(moAcquire) == 2
  issue(tagPoll)
  while gProgressWakeScheduled: getEventLoop().tick()
  doAssert not gNotifyPending.load(moAcquire) and gEventQueue.count.load(moAcquire) == 0
  for i in 3 .. 26: gClients[i] = nil
  gSelectedTorrentIdAtomic.store(7, moRelease)

  # All 26 clocks share one wake. A menu action neither drains the
  # queue nor turns a background sample into an unthrottled poll.
  gNextProgressWake.store(getMonoTime().ticks + 100_000_000, moRelease)
  for i in 1 .. 26:
    if i != 7: pushEvent(UiEvent(kind: uiProgress, torrentId: i))
  doAssert gProgressWakeScheduled and not gNotifyPending.load(moAcquire)
  # Keep the simulated deadline in the future even on a busy runner.
  # The first short timer is already scheduled on the test loop.
  gNextProgressWake.store(getMonoTime().ticks + 60_000_000_000, moRelease)
  issue(tagHideRemoveConfirm)
  doAssert not gNotifyPending.load(moAcquire)
  issue(tagPoll)  # timer-driven watchdog, no pipe signal
  doAssert gEventQueue.count.load(moAcquire) == 25
  # The visible row arrives before the timer. Its status and all other
  # rows can paint immediately, without a second wake for the same data.
  let start = getMonoTime().ticks
  pushEvent(UiEvent(kind: uiProgress, torrentId: 7))
  doAssert gNotifyPending.load(moAcquire)
  doAssert gNextProgressWake.load(moAcquire) >= start + 500_000_000
  issue(tagHideRemoveConfirm)
  doAssert gNotifyPending.load(moAcquire)
  issue(tagPoll)
  doAssert not gNotifyPending.load(moAcquire) and gEventQueue.count.load(moAcquire) == 0
  while gProgressWakeScheduled: getEventLoop().tick()
  doAssert not gNotifyPending.load(moAcquire)
  # A newer background sample can arrive after the visible tick drained
  # the batch, while the old timer is still armed. It must not be stranded.
  gNextProgressWake.store(getMonoTime().ticks + 20_000_000, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1))
  pushEvent(UiEvent(kind: uiProgress, torrentId: 7))
  issue(tagPoll)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 2))
  doAssert gProgressWakeScheduled and not gNotifyPending.load(moAcquire)
  while gProgressWakeScheduled: getEventLoop().tick()
  doAssert gNotifyPending.load(moAcquire) and gEventQueue.count.load(moAcquire) == 1
  issue(tagPoll)
  # No active selection. A bounded trailing wake still covers every row.
  gSelectedTorrentIdAtomic.store(-1, moRelease)
  gNextProgressWake.store(getMonoTime().ticks + 20_000_000, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1))
  while gProgressWakeScheduled: getEventLoop().tick()
  doAssert gNotifyPending.load(moAcquire)
  issue(tagPoll)
  doAssert not gNotifyPending.load(moAcquire)
  # The watchdog is also the fallback when the deadline has passed but
  # the worker has not run the timer callback yet.
  gNextProgressWake.store(getMonoTime().ticks + 20_000_000, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1))
  gNextProgressWake.store(0, moRelease)
  issue(tagPoll)
  doAssert gEventQueue.count.load(moAcquire) == 0
  while gProgressWakeScheduled: getEventLoop().tick()
  doAssert not gNotifyPending.load(moAcquire)
  # First layout goes straight through despite a pending deadline.
  gNextProgressWake.store(getMonoTime().ticks + 60_000_000_000, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 1, fileInfo: @[(path: "one", length: 1'i64)]))
  doAssert gNotifyPending.load(moAcquire)
  issue(tagPoll)
  doAssert not gNotifyPending.load(moAcquire)
  # A bridge without a pipe must still work entirely by polling.
  gNotifyPipeWrite = -1
  gSelectedTorrentIdAtomic.store(7, moRelease)
  pushEvent(UiEvent(kind: uiProgress, torrentId: 7))
  issue(tagPoll)
  doAssert gEventQueue.count.load(moAcquire) == 0
  echo "PASS: selected progress flushes independent seed clocks, bounded fallback and poll-only acknowledgement"

proc testBatchHistory() =
  reset()
  discard registerTorrent("demo", "", false, @[], torrentPath = "demo.torrent")
  gSelectedTorrentId = 0
  let start = peerSampleTime() - 18
  let wall = epochTime()
  proc reading(i: int): UiEvent =
    UiEvent(kind: uiProgress, torrentId: 0, totalPieces: 256, floatParam6: 256,
      intParam2: i, floatParam: i.float * 5, floatParam2: i.float * 10,
      floatParam5: i.float / 256, wantedBytes: 256, wantedRemaining: 256 - i.float,
      peerSnapshotTime: start + 18, sampledAt: start + i.float,
      queuedAt: start + i.float, transfer: TransferSample(valid: true, received: i.float,
        agreement: AgreementSample(pending: i)), metrics: ActivityMetrics(available: true))
  # A single poll after the window was busy still has every real measurement.
  var disabled: SamplingWindow
  doAssert disabled.reportTiming(10).len == 0
  gTorrents[0].clientActive = true
  gTorrents[0].openingSource = false
  gTorrents[0].status = tsDownloading
  gRuntime.sampling = SamplingWindow(deadline: 10, expires: 20)
  for i in 0 .. 18: doAssert injectEvent(gRuntime, reading(i))
  discard processUiEvents()
  let snapshot = parseJson(activityJSON(addr gTorrents[0]))
  let points = snapshot["samples"]
  doAssert points.len == 19 and snapshot["events"].len == 1
  doAssert "display" in snapshot["events"][0]["message"].getStr
  for i in 0 .. 18:
    doAssert abs(points[i]["clockTime"].getFloat - (wall - 18 + i.float)) < 1
    doAssert abs(points[i]["time"].getFloat - (start + i.float)) < 0.001
    doAssert points[i]["verifiedBytes"].getFloat == i.float
    doAssert points[i]["up"].getFloat == i.float * 10
    doAssert points[i]["down"].getFloat == i.float * 5
    doAssert points[i]["peers"].getInt == i and points[i]["pending"].getInt == i
  doAssert gTorrents[0].downloaded == 18 and gTorrents[0].peerCount == 18
  delivery(reading(17))
  doAssert gTorrents[0].history.samples.len == 19
  doAssert gRuntime.sampling.reportTiming(9).len == 0
  doAssert gRuntime.sampling.maxDelivery >= 18
  let report = gRuntime.sampling.reportTiming(10)
  doAssert "active=1 stale=0 readings=19 gaps=0 maxIntervalMs=1000" in report
  doAssert "intervals=18 within50Ms=18 within100Ms=18 interim=0" in report
  doAssert "demo" notin report and gRuntime.sampling.samples == 0
  # Absent measurements must remain absent. A late independent timer
  # reports an executor delay separately from a gap in one transfer.
  gTorrents[0].history = nil
  var early = reading(0)
  early.queuedAt = 0
  delivery(early)
  delivery(reading(18))
  delivery(UiEvent(kind: uiReactorLag, torrentId: -1, floatParam: 17.0))
  let gap = parseJson(activityJSON(addr gTorrents[0]))
  doAssert gap["samples"].len == 2 and gap["events"].len == 2
  doAssert "No transfer samples" in $gap and "Network timer ran" in $gap
  let last = gRuntime.sampling.reportTiming(start + 40)
  doAssert "active=1 stale=1 readings=2 gaps=1 maxIntervalMs=18000" in last
  doAssert "lateTimers=1" in last
  doAssert gRuntime.sampling.deadline == 0 and gRuntime.sampling.reportTiming(100).len == 0
  # When readings were captured on time but queued late, blaming the
  # display or the network timer would point users at the wrong thread.
  gTorrents[0].history = nil
  var delayed = reading(12)
  delayed.queuedAt = peerSampleTime()
  delivery(delayed)
  doAssert gTorrents[0].history.events.len == 1
  doAssert "Preparing a transfer update" in gTorrents[0].history.events[0]["message"].getStr
  # Resetting a stopped transfer keeps the historical gap without logging
  # it as a new scheduling delay on resume.
  gTorrents[0].history = nil
  delivery(early)
  clearActivity(gTorrents[0])
  delivery(reading(18))
  doAssert gTorrents[0].history.samples.len == 2
  doAssert gTorrents[0].history.events.len == 0
  echo "PASS: batched activity keeps per-sample values, wall time and genuine gaps"

proc testScheduledHistory() =
  reset()
  discard registerTorrent("demo", "", false, @[], torrentPath = "demo.torrent")
  gRuntime.sampling = SamplingWindow(deadline: 10, expires: 20)
  let start = peerSampleTime() - 5
  proc reading(offset, lateness, preparation: float, interim = false): UiEvent =
    let stamp = start + offset
    result = UiEvent(kind: uiProgress, torrentId: 0, sampledAt: stamp,
      queuedAt: stamp + preparation, interimProgress: interim,
      sampleDue: (if interim: 0.0 else: stamp - lateness),
      floatParam2: offset, intParam2: (if interim: 5 else: 3),
      metrics: ActivityMetrics(available: true))
  delivery(reading(0, 0, 0))
  # A late row refresh is still a valid peer change, even after 800 ms.
  # Accepting it as a graph point used to hide the next real heartbeat.
  var refresh = reading(0.9, 0, 0, true)
  refresh.trackerChanges.add(("tracker.example", "working"))
  delivery(refresh)
  doAssert gTorrents[0].peerCount == 5
  doAssert gTorrents[0].history.samples.len == 1
  doAssert "tracker.example" in $gTorrents[0].history.events
  delivery(reading(1, 0, 0.86))
  delivery(reading(2.354, 0.354, 0.13))
  delivery(reading(2.354, 0.354, 0.13))  # duplicate
  delivery(reading(2, 0, 0))           # old batch
  delivery(reading(3.355, 0.051, 0.01))
  let history = gTorrents[0].history
  doAssert history.samples.len == 4 and history.samples[1].up == 1
  let report = gRuntime.sampling.reportTiming(10)
  doAssert "readings=4 gaps=0 maxIntervalMs=1354 maxPreparationMs=860" in report
  doAssert "intervals=3 within50Ms=2 within100Ms=2 interim=1" in report
  doAssert "maxLatenessMs=354 longestLatenessMs=354 longestPreparationMs=130" in report
  echo "PASS: row updates preserve chart deadlines and interval-specific timing"

proc testActivity() =
  reset()
  discard registerTorrent("demo", "", false, @[], torrentPath = "demo.torrent")
  gSelectedTorrentId = 0
  for i in 0 ..< 135:
    delivery(UiEvent(kind: uiProgress, torrentId: 0, totalPieces: 256, floatParam6: 256,
      intParam2: 3, floatParam: 1024, floatParam5: i.float / 256, wantedBytes: 256,
      wantedRemaining: 256 - i.float, peerSnapshotTime: 1000.0 + i.float,
      transfer: TransferSample(valid: true, received: i.float),
      metrics: ActivityMetrics(available: true, requests: 4, queueLimit: 32768,
        resumeReason: "No stable drive ID. Files require verification.",
        queueBytes: 8192, readRate: 42, writeRate: 12, waitMs: 120, duplicateBytes: 5)))
  let json = parseJson(activityJSON(addr gTorrents[0]))
  doAssert json["resumeReason"].getStr == "No stable drive ID. Files require verification."
  doAssert json["samples"].len == 120
  doAssert json["samples"][0]["time"].getFloat == 1015
  doAssert json["samples"][119]["time"].getFloat == 1134
  doAssert json["samples"][119]["verified"].getFloat == 1
  doAssert json["samples"][0]["read"].getFloat == 42
  for i in 0 ..< 72: gTorrents[0].activityEvent("network", $i)
  let trace = parseJson(issue(tagSetDetailTab, [input(fldDetailTab, 0)]).stringValue(fldTransferActivity))
  doAssert trace["events"].len == EventLimit and trace["events"][0]["message"].getStr == "8"
  doAssert trackerDomains(@["https://a.example/secret", "http://a.example/token"]) == "a.example"
  delivery(UiEvent(kind: uiPreview, metadataGeneration: 3, text: "stale", text2: "old"))
  doAssert gRuntime.addPreviewSource.len == 0
  gTorrents[0].fileInfo = @[("one", 3'i64), ("two", 3'i64)]
  gTorrents[0].filePads = @[1'i64, 1'i64]
  gTorrents[0].pieceCount = 2
  gTorrents[0].pieceLength = 4
  gTorrents[0].totalSize = 6
  gTorrents[0].filePriorities = @["skip", "normal"]
  gTorrents[0].pieceMapData = "03"
  gTorrents[0].refreshPausedSelection()
  doAssert gTorrents[0].wantedBytes == 3 and gTorrents[0].wantedRemaining == 0
  let files = parseJson(issue(tagSetDetailTab, [input(fldDetailTab, 4)]).stringValue(fldFiles))
  doAssert files.len == 2 and files[0]["padLength"].getFloat == 1
  # A v1 alignment gap can be preceded by a piece spanning multiple files.
  gTorrents[0].fileInfo = @[("one", 1'i64), ("two", 2'i64), ("three", 17'i64), ("four", 1'i64)]
  gTorrents[0].filePads = @[0'i64, 1'i64, 0'i64, 0'i64]
  gTorrents[0].pieceCount = 6
  gTorrents[0].totalSize = 21
  gTorrents[0].filePriorities = @["normal", "skip", "skip", "high"]
  gTorrents[0].pieceMapData = "300000"
  gTorrents[0].refreshPausedSelection()
  doAssert gTorrents[0].wantedBytes == 5 and gTorrents[0].wantedRemaining == 2
  gTorrents[0].filePriorities = @["skip", "high", "high", "skip"]
  gTorrents[0].refreshPausedSelection()
  doAssert gTorrents[0].wantedBytes == 21 and gTorrents[0].wantedRemaining == 18
  echo "PASS: bounded graph and event history, verification deltas, stale preview and v2 file mapping"

ensureInit()
policyTests()
queueTests()
periodicCheckpoints()
overviewTransitions()
quietSeeds()
seedExistingFiles()
sessionFields()
originalSeeds()
restoredAliases()
restoredSeeds()
drivesAndSources()
peerReachabilityChecks()
historySelection()
suspendedDisplay()
appendPatches()
dropBatch()
batchPressure()
unlimitedPressure()
magnetHosts()
sourceValidation()
when declared(MagnetLink): hybridSource()
sourceReceipts()
when declared(DownloadReservation): batchLocations()
testProgressNotifications()
testLibraryProgressNotifications()
testBatchHistory()
testScheduledHistory()
testActivity()
desktopFeedback()
gEventLoopRunning = false
