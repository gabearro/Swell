## No public trackers, discovery or user directories. Exercise the generated
## request fields and real stop/copy/check/session-commit path with private files.
import std/tempfiles
import cps/bittorrent/sha1 as digests
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

proc replay(cmd: BridgeCommand): BridgeDispatchTestResult {.discardable.} =
  var reply = inspectVolume(cmd)
  reply.metadataGeneration = cmd.metadataGeneration
  doAssert injectEvent(gRuntime, move reply)
  issue(tagPoll)

proc testSettings(home, incoming, done: string) =
  bridgeResetForTest()
  gEventLoopRunning = true  # manually drain the command mailbox
  gDownloadDir = home
  let separate = [input(fldCompletedDir, done), input(fldIncompleteDir, incoming)]
  template first: untyped = gTorrents[0]
  doAssert addSource("unchanged.torrent", false, home, true)
  doAssert first.downloadDir == home and first.completion == nil
  issue(tagShowSettings)
  issue(tagSaveSettings, [input(fldCompletedDir, home / ".")])
  doAssert "different" in gRuntime.settingsError and not automaticFolders()
  issue(tagSaveSettings, [input(fldCompletedDir, "relative")])
  replay(gCommandQueue.drainAll()[0])
  doAssert gRuntime.settingsError.len > 0 and not automaticFolders()

  let alias = home / "alias"
  createSymlink(incoming, alias)
  issue(tagSaveSettings, [input(fldCompletedDir, alias), input(fldIncompleteDir, incoming)])
  replay(gCommandQueue.drainAll()[0])
  doAssert "different" in gRuntime.settingsError and not automaticFolders()

  issue(tagSaveSettings, separate)
  let obsolete = gCommandQueue.drainAll()[0]
  issue(tagHideSettings, separate)
  issue(tagShowSettings)
  issue(tagSaveSettings, separate)
  let current = gCommandQueue.drainAll()[0]
  doAssert current.metadataGeneration != obsolete.metadataGeneration
  replay(obsolete)
  doAssert gShowSettings and not automaticFolders()
  let patch = replay(current)
  doAssert not gShowSettings and gRuntime.settingsError == ""
  doAssert patch.stringValue(84) == incoming and patch.stringValue(85) == done
  doAssert gCommandQueue.drainAll()[0].kind == cmdSaveSettings
  doAssert first.downloadDir == home and first.completion == nil
  doAssert addSource("auto.torrent", false, home / ".", true)
  doAssert gTorrents[1].downloadDir == incoming and gTorrents[1].completion.target == done
  doAssert addSource("explicit.torrent", false, home / "custom", true)
  doAssert gTorrents[2].downloadDir == home / "custom" and gTorrents[2].completion == nil
  when declared(SeedSourceKind):
    doAssert addSource("seed.torrent", false, home, true, expected = repeat('a', 40), seedSource = "folder")
    doAssert gTorrents[^1].downloadDir == home and gTorrents[^1].completion == nil
  let settings = settingsJson()
  let snapshot = parseJson(buildSessionJson())
  bridgeResetForTest()
  gEventLoopRunning = true
  doAssert restoreSessionFromJson(snapshot) == 0
  doAssert settings == settingsJson()
  doAssert first.downloadDir == home and first.completion == nil
  doAssert gTorrents[1].completion.target == done and gTorrents[1].downloadDir == incoming
  doAssert gRuntime.completionQueue.len == 0
  let magnet = "magnet:?xt=urn:btih:" & repeat("cd", 20)
  issue(tagImportTransfers, [input(fldImportSources, $(%* [magnet])),
    input(fldImportPolicy, """{"paused":true}""")])
  doAssert gTorrents[^1].magnetUri == magnet and gTorrents[^1].paused
  doAssert gTorrents[^1].completion.target == done and gTorrents[^1].downloadDir == incoming
  issue(tagDropTorrents, [input(fldImportSources, $(%* ["a.torrent", "b.torrent"]))])
  doAssert gTorrents[^2].completion.target == done and gTorrents[^1].downloadDir == incoming
  discard gCommandQueue.drainAll()

  # No unrelated action commits draft edits. A network-only edit can be
  # saved even while a previously accepted destination is disconnected.
  issue(tagShowSettings, [input(fldIncompleteDir, ""), input(fldCompletedDir, "")])
  doAssert gRuntime.incompleteDir == incoming and gRuntime.completedDir == done
  moveDir(done, done & "-gone")
  issue(tagSaveSettings, [input(fldMaxConcurrent, "3")])
  doAssert gRuntime.settingsError == "" and gRuntime.maxConcurrent == "3"
  doAssert gCommandQueue.drainAll()[0].kind == cmdSaveSettings
  moveDir(done & "-gone", done)

  issue(tagSaveSettings, [input(fldCompletedDir, "")])
  replay(gCommandQueue.drainAll()[0])
  discard gCommandQueue.drainAll()
  doAssert downloadRoute(home, "").working == incoming
  doAssert downloadRoute(home, "").completion.target == home
  issue(tagSaveSettings, [input(fldCompletedDir, done), input(fldIncompleteDir, "")])
  replay(gCommandQueue.drainAll()[0])
  discard gCommandQueue.drainAll()
  doAssert downloadRoute(home, "").working == home
  doAssert downloadRoute(home, "").completion.target == done
  issue(tagSaveSettings, [input(fldCompletedDir, "")])
  doAssert not automaticFolders() and downloadRoute(home, "").completion == nil
  doAssert gTorrents[1].completion.target == done  # never retarget an existing row
  echo "PASS: opt-in folder drafts, cancel, aliases, independent routes, custom folders, seeds and restoration"

proc testIntent(home, incoming, done: string) =
  bridgeResetForTest()
  gEventLoopRunning = true
  gDownloadDir = home
  gRuntime.incompleteDir = incoming
  gRuntime.completedDir = done
  let hash = repeat("ab", 20)
  doAssert addSource("fixture.torrent", false, home, false, expected = hash)
  template row: untyped = gTorrents[0]
  doAssert gCommandQueue.drainAll()[0].config.downloadDir == incoming
  row.openingSource = false
  row.pieceCount = 2
  row.pieceLength = 100
  row.totalSize = 200
  row.name = "fixture"
  row.fileInfo = @[(path: "one", length: 100'i64), (path: "two", length: 100'i64)]
  template progress(wanted, remaining, verified: untyped): untyped =
    UiEvent(kind: uiProgress, torrentId: row.id, totalPieces: 2, intParam3: verified,
      floatParam5: verified.float / 2, wantedBytes: wanted, wantedRemaining: remaining,
      wantedProgress: if wanted > 0: 1 - remaining.float / max(1.0, wanted.float) else: 0.0)
  doAssert injectEvent(gRuntime, progress(0, 0, 0))
  doAssert injectEvent(gRuntime, progress(200, 100, 1))
  discard processUiEvents()
  doAssert row.location == nil and not row.completion.due
  row.filePriorities = @["normal", "skip"]
  doAssert injectEvent(gRuntime, progress(100, 0, 1))
  doAssert injectEvent(gRuntime, UiEvent(kind: uiAutoPausing, torrentId: row.id))
  discard processUiEvents()
  doAssert row.pausePending and row.location == nil and row.completion.due
  doAssert gCommandQueue.drainAll().len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: row.id,
      pieceMapData: "30", floatParam: 0.5, intParam3: 1, totalPieces: 2, floatParam6: 200,
      pieceLength: 100, wantedBytes: 100, wantedRemaining: 0, wantedProgress: 1))
  discard processUiEvents()
  doAssert row.paused and row.location != nil and row.location.automatic and not row.location.resume
  let cmd = gCommandQueue.drainAll()
  doAssert cmd.len == 1 and cmd[0].kind == cmdChangeLocation and cmd[0].location.target == done
  let interrupted = parseJson(buildSessionJson())
  doAssert interrupted["torrents"][0]["completionDue"].getBool
  bridgeResetForTest()
  gEventLoopRunning = true
  restoreSessionFromJson(interrupted)
  discard processUiEvents()
  doAssert row.location != nil and not row.location.resume
  doAssert gCommandQueue.drainAll()[0].kind == cmdChangeLocation
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationFinished, torrentId: row.id, text: "Offline."))
  discard processUiEvents()
  doAssert row.completion.issue.contains("Offline") and row.downloadDir == incoming
  let failed = parseJson(buildSessionJson())
  bridgeResetForTest()
  gEventLoopRunning = true
  restoreSessionFromJson(failed)
  discard processUiEvents()
  doAssert row.location == nil and row.completion.issue.contains("Offline")
  doAssert gCommandQueue.drainAll().len == 0
  # Swift may already have stopped polling when an automatic pause is
  # acknowledged. Even a partial shutdown drain must preserve the move.
  bridgeResetForTest()
  gEventLoopRunning = true
  gDownloadDir = home
  gRuntime.incompleteDir = incoming
  gRuntime.completedDir = done
  doAssert addSource("late.torrent", false, home, false, expected = hash)
  discard gCommandQueue.drainAll()
  row.openingSource = false
  row.name = "late"
  row.progress = 0.5
  row.pieceCount = 2
  row.verifiedPieces = 1
  gRuntime.shuttingDown = true
  doAssert injectEvent(gRuntime, UiEvent(kind: uiAutoPausing, torrentId: row.id))
  saveFinalPauses()
  let stopped = parseJson(buildSessionJson())
  doAssert stopped["torrents"][0]["paused"].getBool
  doAssert stopped["torrents"][0]["completionDue"].getBool
  bridgeResetForTest()
  gEventLoopRunning = true
  restoreSessionFromJson(stopped)
  discard processUiEvents()
  doAssert row.paused and row.location != nil and row.location.automatic
  doAssert gCommandQueue.drainAll()[0].kind == cmdChangeLocation
  echo "PASS: selected-file completion, pause ordering, interrupted moves and persisted errors without retry loops"

proc testCompletionEdits(home, incoming, done: string) =
  template row: untyped = gTorrents[0]
  proc setup(paused: bool) =
    bridgeResetForTest()
    gEventLoopRunning = true
    gDownloadDir = home
    gRuntime.incompleteDir = incoming
    gRuntime.completedDir = done
    doAssert addSource("edits.torrent", false, home, paused, expected = repeat("ef", 20))
    discard gCommandQueue.drainAll()
    row.name = "edits"
    row.openingSource = false
    row.pieceCount = 2
    row.pieceLength = 100
    row.totalSize = 200
    row.fileInfo = @[(path: "a", length: 100'i64), (path: "b", length: 100'i64)]
    row.filePriorities = @["normal", if paused: "normal" else: "skip"]
    row.progress = 0.5
    row.verifiedPieces = 1
    row.pieceMapData = "30"
    row.refreshPausedSelection()
    if not paused: row.status = tsDownloading
  template completeA(kindOf: UiEventKind): untyped =
    UiEvent(kind: kindOf, torrentId: row.id, totalPieces: 2, intParam3: 1,
      floatParam5: 0.5, floatParam: 0.5, floatParam6: 200, pieceLength: 100,
      wantedBytes: 100, wantedRemaining: 0, wantedProgress: 1, pieceMapData: "30")
  template only(index: int) = issue(tagDownloadOnlyFile, [input(fldActionTorrentId, index)])
  setup(true)
  only(0)
  doAssert row.wantedProgress == 1 and row.completion.due
  only(1)
  discard processUiEvents()
  doAssert row.wantedRemaining == 100 and not row.completion.due and row.location == nil
  doAssert gCommandQueue.drainAll().len == 0
  only(0)
  discard processUiEvents()
  doAssert row.location != nil and row.location.automatic and not row.location.resume
  doAssert gCommandQueue.drainAll()[0].priorities == @["normal", "skip"]

  # A skipped file sharing a verified piece may exist only as a boundary
  # fragment. Its promotion must wait for an active worker.
  setup(true)
  row.fileInfo = @[(path: "a", length: 60'i64), (path: "b", length: 40'i64),
                   (path: "c", length: 100'i64)]
  row.filePriorities = @["normal", "skip", "normal"]
  only(1)
  discard processUiEvents()
  doAssert row.wantedProgress == 1 and not row.completion.due and row.location == nil

  # A and B have identical byte counts. A terminal sample already in the
  # mailbox for A must not complete B, even across several pending edits.
  setup(false)
  doAssert injectEvent(gRuntime, completeA(uiProgress))
  only(1)
  only(0)
  only(1)
  let edits = gCommandQueue.drainAll()
  doAssert edits.len == 3
  for i, edit in edits:
    doAssert edit.kind == cmdSetFilePriority and edit.boolParam
    doAssert injectEvent(gRuntime, UiEvent(kind: uiSelectionApplied, torrentId: row.id,
                                         intParam: edit.metadataGeneration))
    if i < edits.high: doAssert injectEvent(gRuntime, completeA(uiProgress))
  discard processUiEvents()
  doAssert row.location == nil and not row.completion.due
  var current = completeA(uiProgress)
  current.pieceMapData = "03"
  doAssert injectEvent(gRuntime, move current)
  discard processUiEvents()
  doAssert row.location != nil and row.location.resume
  doAssert gCommandQueue.drainAll()[0].priorities == @["skip", "normal"]

  setup(false)
  only(1)
  gRuntime.networkChanging = true
  doAssert injectEvent(gRuntime, UiEvent(kind: uiAutoPausing, torrentId: row.id))
  discard processUiEvents()
  doAssert row.pausePending and row.queueAfterPause and not row.completion.due
  doAssert injectEvent(gRuntime, completeA(uiTorrentPaused))
  discard processUiEvents()
  doAssert row.status == tsQueued and row.wantedRemaining == 100
  doAssert row.location == nil and not row.completion.due

  setup(false)
  issue(tagPauseTorrent, [input(fldActionTorrentId, row.id)])
  only(1)
  gRuntime.shuttingDown = true
  doAssert injectEvent(gRuntime, completeA(uiTorrentPaused))
  saveFinalPauses()
  doAssert row.paused and not row.completion.due and row.wantedRemaining == 100

  # A network profile change queues the final completion, even if the new
  # route is offline. The move is local and must preserve the resume intent.
  setup(false)
  gRuntime.networkChanging = true
  row.pausePending = true
  row.queueAfterPause = true
  doAssert injectEvent(gRuntime, completeA(uiTorrentPaused))
  discard processUiEvents()
  doAssert row.location != nil and row.location.automatic and row.location.resume
  doAssert gCommandQueue.drainAll()[0].kind == cmdChangeLocation
  var prepared = completeA(uiLocationPrepared)
  prepared.downloadDir = done
  doAssert injectEvent(gRuntime, move prepared)
  discard processUiEvents()
  doAssert gCommandQueue.drainAll()[0].kind == cmdCommitLocation
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationFinished, torrentId: row.id, boolParam: true))
  discard processUiEvents()
  doAssert row.location == nil and row.completion == nil and row.status == tsQueued
  doAssert not row.paused and not row.clientActive and row.downloadDir == done
  doAssert gCommandQueue.drainAll().len == 0
  echo "PASS: active and paused selection edits ignore stale completion, shutdown and network changes preserve intent"

  for approved in [false, true]:
    setup(false)
    row.status = tsSelected
    row.noteCompletion()
    doAssert row.completion.due
    let check = SeedCheck(id: row.id, full: false, expires: peerSampleTime() + 30)
    row.goalCheck = check
    check.claimed.store(approved, moRelease)
    # Force both outcomes of a check issued just before the move planner.
    doAssert scheduleCompletedMoves() == not approved
    doAssert row.completion.issue.len == 0 and row.completion.due
    if approved:
      doAssert row.location == nil and gCommandQueue.drainAll().len == 0
      doAssert row.goalCheck == check
    else:
      doAssert row.goalCheck == nil and check.claimed.load(moAcquire)
    doAssert injectEvent(gRuntime, UiEvent(kind: uiSeedCheck, torrentId: row.id,
                                         seedCheck: check, boolParam: approved))
    if approved: doAssert injectEvent(gRuntime, completeA(uiTorrentPaused))
    discard processUiEvents()
    let commands = gCommandQueue.drainAll()
    doAssert commands.len == 1 and commands[0].kind == cmdChangeLocation
    doAssert row.location.automatic and row.location.resume != approved
    doAssert row.completion.issue.len == 0 and row.policy.seedGoalMet == approved
  echo "PASS: a completed selection moves once whether the seeding check or the move wins"

  for published in [false, true]:
    setup(false)
    row.status = tsSelected
    row.noteCompletion()
    doAssert scheduleCompletedMoves()
    doAssert gCommandQueue.drainAll()[0].kind == cmdChangeLocation
    if published:
      doAssert injectEvent(gRuntime, completeA(uiTorrentPaused))
      var ready = completeA(uiLocationPrepared)
      ready.downloadDir = done
      doAssert injectEvent(gRuntime, move ready)
      discard processUiEvents()
      doAssert gCommandQueue.drainAll()[0].kind == cmdCommitLocation
    doAssert row.location.resume
    let deadline = epochTime().int + 900
    doAssert setTemporaryPause(initHashSet[int](), true, deadline)
    doAssert addSource("other.torrent", false, home, false, expected = repeat("da", 20))
    let other = gTorrents[1].id
    requestActivity(toHashSet([other]), "resume")
    doAssert gTorrents[1].clientActive
    discard gCommandQueue.drainAll()
    gCommandQueue.count.store(MailboxMaxCapacity)
    issue(tagPauseAll)
    gCommandQueue.count.store(0)
    doAssert row.location.resume and gRuntime.bandwidthChoices.pauseUntil == deadline
    issue(tagPauseAll)
    doAssert not row.location.resume and gRuntime.bandwidthChoices.pauseUntil == 0
    let stops = gCommandQueue.drainAll()
    doAssert stops.len == 1 and stops[0].pauseIds == @[other]
    doAssert parseJson(buildSessionJson())["torrents"][0]["paused"].getBool
    doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: other))
    if not published: doAssert injectEvent(gRuntime, completeA(uiTorrentPaused))
    doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationFinished, torrentId: row.id,
                                         boolParam: published, text: if published: "" else: "Offline."))
    discard processUiEvents()
    doAssert row.location == nil and row.paused and not row.clientActive
    doAssert row.downloadDir == (if published: done else: incoming)
    doAssert gTorrents[1].paused and gCommandQueue.drainAll().len == 0
  echo "PASS: Pause All is atomic and durable while completed moves are copying or saving"

proc fixture(home, name, bytes: string): tuple[path, hash: string] =
  var info = "d6:lengthi" & $bytes.len & "e4:name" & $name.len & ":" & name &
             "12:piece lengthi16384e6:pieces20:"
  for value in digests.sha1(bytes): info.add(char(value))
  info.add "7:privatei1ee"
  result.path = home / name & ".torrent"
  writeFile(result.path, "d4:info" & info & "e")
  result.hash = bytesToHex(digests.sha1(info))

template pollUntil(condition: untyped) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 15)
    while not (condition):
      doAssert getMonoTime() < deadline, "timed out waiting for " & astToStr(condition) & " " & gStatusText
      sleep(10)
      issue(tagPoll)
      doAssert gRuntime.workerError == "", gRuntime.workerError

proc testRealMoves(home, incoming, done: string) =
  bridgeResetForTest()
  gEventLoopRunning = false
  gRuntime.portMappingEnabled = false
  gDhtEnabled = false
  gPexEnabled = false
  gLsdEnabled = false
  gUtpEnabled = false
  gWebSeedEnabled = false
  gTrackerScrapeEnabled = false
  gHolepunchEnabled = false
  gSharedListener = tcpListen("127.0.0.1", 0)
  gDownloadDir = home
  let session = sessionFile.expandTilde.normalizedPath
  doAssert session.startsWith(home & DirSep)
  createDir(session.parentDir)
  issue(tagShowSettings)
  issue(tagSaveSettings, [input(fldIncompleteDir, incoming), input(fldCompletedDir, done)])
  pollUntil(gRuntime.folderDraft == nil)
  doAssert gRuntime.settingsError == "", gRuntime.settingsError
  doAssert gRuntime.incompleteDir == incoming and gRuntime.completedDir == done
  let bytes = "contents of the private one-piece fixture"
  let active = fixture(home, "live", bytes)
  let source = incoming / "live" / "live"
  let target = done / "live" / "live"
  createDir(source.parentDir)
  writeFile(source, bytes)
  writeFile(source.parentDir / "notes", "unrelated")
  acquire(gSessionWriter)
  doAssert addSource(active.path, false, home, false, expected = active.hash)
  template live: untyped = gTorrents[0]
  pollUntil(live.location != nil and live.location.candidate != nil)
  doAssert live.location.resume and live.location.candidate.completion == nil
  doAssert readFile(source) == bytes and readFile(target) == bytes
  let pending = parseJson(buildSessionJson())["torrents"][0]
  doAssert pending["downloadDir"].getStr == done and not pending.hasKey("completionDir")
  release(gSessionWriter)
  pollUntil(live.location == nil and live.clientActive and live.status == tsSeeding)
  doAssert live.downloadDir == done and live.completion == nil and live.progress == 1
  doAssert not fileExists(source) and readFile(target) == bytes
  doAssert readFile(source.parentDir / "notes") == "unrelated"
  doAssert parseFile(session)["torrents"][0]["downloadDir"].getStr == done
  echo "PASS: a live private transfer commits its new path before cleanup, then resumes as a seed"

  for scenario in ["collision", "changedDrive", "changedSource", "redirected", "offline",
                   "corrupt", "missing", "occupied"]:
    let fixtureData = fixture(home, scenario, bytes)
    let old = incoming / scenario / scenario
    let final = done / scenario / scenario
    let contents = if scenario == "corrupt": repeat('x', bytes.len) else: bytes
    if scenario != "missing":
      createDir(old.parentDir)
      writeFile(old, contents)
    if scenario == "collision":
      createDir(final.parentDir)
      writeFile(final, "existing")
    if scenario == "occupied":
      discard registerTorrent(scenario, "", true, @[], torrentPath = "other.torrent", downloadDir = done)
    let entry = %*{"path": fixtureData.path, "name": scenario, "infoHash": fixtureData.hash,
      "downloadDir": incoming, "totalSize": bytes.len, "verifiedPieces": 1, "pieceCount": 1,
      "progress": 1, "paused": true, "completionDir": done, "completionDue": true}
    if scenario == "offline": entry["completionDir"] = %(home / "absent")
    if scenario == "changedDrive": entry["completionVolumeId"] = %"original-drive"
    if scenario == "changedSource": entry["volumeId"] = %"original-drive"
    if scenario == "redirected":
      let redirect = home / "redirect"
      createSymlink(done, redirect)
      entry["completionDir"] = %redirect
    doAssert restoreTorrentEntry(entry, restoring = true)
    template item: untyped = gTorrents[^1]
    pollUntil(item.completion == nil or item.completion.issue.len > 0)
    doAssert item.completion != nil, scenario
    doAssert item.downloadDir == incoming and item.paused and not item.clientActive
    if scenario != "missing": doAssert readFile(old) == contents
    if scenario == "collision": doAssert readFile(final) == "existing"
    else: doAssert not dirExists(final.parentDir), scenario
    if scenario == "offline":
      let recover = home / "recovered"
      createDir(recover)
      issue(tagChangeTorrentLocation, [input(fldActionTorrentId, item.id),
        input(fldLocationPath, recover), input(fldLocationMove, true)])
      pollUntil(item.location == nil)
      doAssert item.completion == nil and item.paused and item.downloadDir == recover
      doAssert readFile(recover / scenario / scenario) == bytes
  for _, name in walkDir(done, relative = true): doAssert not name.startsWith(".cps-move-")
  echo "PASS: conflicts, wrong or missing drives, stale verification and missing source files retain originals"

  let payload = repeat('f', 16384)
  let skip = "skipped"
  var info = "d5:filesld6:lengthi16384e4:pathl1:aeed6:lengthi7e4:pathl1:beee4:name6:subset12:piece lengthi16384e6:pieces40:"
  for part in [payload, skip]:
    for value in digests.sha1(part): info.add(char(value))
  info.add "7:privatei1ee"
  let path = home / "subset.torrent"
  writeFile(path, "d4:info" & info & "e")
  createDir(incoming / "subset")
  writeFile(incoming / "subset" / "a", payload)
  writeFile(incoming / "subset" / "b", "foreign")
  let paused = %*{"path": path, "infoHash": bytesToHex(digests.sha1(info)), "name": "subset",
    "downloadDir": incoming, "paused": true, "filePriorities": ["high", "skip"],
    "totalSize": 16391, "pieceCount": 2, "verifiedPieces": 1, "progress": 0.5,
    "wantedBytes": 16384, "wantedRemaining": 0, "wantedProgress": 1,
    "completionDir": done, "completionDue": true}
  doAssert restoreTorrentEntry(paused, restoring = true)
  template subset: untyped = gTorrents[^1]
  pollUntil(subset.completion == nil or subset.completion.issue.len > 0)
  doAssert subset.completion == nil, subset.completion.issue
  doAssert subset.downloadDir == done and subset.paused and subset.wantedProgress == 1
  doAssert readFile(done / "subset" / "a") == payload and not fileExists(done / "subset" / "b")
  doAssert not fileExists(incoming / "subset" / "a") and readFile(incoming / "subset" / "b") == "foreign"
  # Apply the same narrowing through both paths: a running worker with
  # in-flight progress and an offline, restored verified bitmap.
  for offline in [false, true]:
    let name = if offline: "paused" else: "active"
    let edited = info.replace("4:name6:subset", "4:name6:" & name)
    let sourcePath = home / name & ".torrent"
    let hash = bytesToHex(digests.sha1(edited))
    writeFile(sourcePath, "d4:info" & edited & "e")
    createDir(incoming / name)
    writeFile(incoming / name / "a", payload)
    if offline:
      let entry = %*{"path": sourcePath, "infoHash": hash, "name": name,
        "downloadDir": incoming, "paused": true, "filePriorities": ["normal", "normal"],
        "totalSize": 16391, "pieceCount": 2, "verifiedPieces": 1, "progress": 0.5,
        "verifiedSnapshot": packVerifiedPieces("30"), "completionDir": done}
      doAssert restoreTorrentEntry(entry, restoring = true)
      gSelectedTorrentId = subset.id
      requestPausedMetadata()
    else:
      doAssert addSource(sourcePath, false, home, false, expected = hash)
    pollUntil(subset.fileInfo.len == 2 and subset.verifiedPieces == 1 and
      (offline or subset.status == tsDownloading))
    doAssert gSelectedTorrentId == subset.id
    issue(tagDownloadOnlyFile, [input(fldActionTorrentId, 0)])
    pollUntil(subset.completion == nil or subset.completion.issue.len > 0)
    doAssert subset.completion == nil, subset.completion.issue
    doAssert subset.downloadDir == done and subset.paused == offline
    doAssert subset.filePriorities == @["normal", "skip"]
    doAssert readFile(done / name / "a") == payload and not fileExists(done / name / "b")
    doAssert not fileExists(incoming / name / "a")
  echo "PASS: active and paused narrowing commit only selected data and preserve pause intent"
  # Both edges of a selected file can share bytes with skipped files.
  # Fresh downloads have compact fragments. A promoted or pre-existing
  # file can instead be backed by the intact skipped payload.
  for useParts in [true, false]:
    let name = if useParts: "parts" else: "preexisting"
    let prefix = repeat('x', 16384)
    var boundaryInfo = "d5:filesld6:lengthi16387e4:pathl6:beforeeed6:lengthi5e4:pathl1:aee" &
      "d6:lengthi4e4:pathl5:aftereee4:name" & $name.len & ":" & name &
      "12:piece lengthi16384e6:pieces40:"
    for part in [prefix, "abcHELLOlast"]:
      for value in digests.sha1(part): boundaryInfo.add(char(value))
    boundaryInfo.add "7:privatei1ee"
    let hash = bytesToHex(digests.sha1(boundaryInfo))
    let sourcePath = home / name & ".torrent"
    let parts = ".cps-parts-" & hash
    let old = incoming / name
    let final = done / name
    writeFile(sourcePath, "d4:info" & boundaryInfo & "e")
    createDir(old)
    writeFile(old / "a", "HELLO")
    if useParts:
      createDir(old / parts)
      writeFile(old / parts / "1-0.part", "abc")
      writeFile(old / parts / "1-2.part", "last")
    else:
      writeFile(old / "before", prefix & "abc")
      writeFile(old / "after", "last")
    let entry = %*{"path": sourcePath, "infoHash": hash, "name": name,
      "downloadDir": incoming, "paused": true, "filePriorities": ["skip", "normal", "skip"],
      "totalSize": 16396, "pieceCount": 2, "verifiedPieces": 1, "progress": 0.0007,
      "wantedBytes": 12, "wantedRemaining": 0, "wantedProgress": 1,
      "completionDir": done, "completionDue": true}
    doAssert restoreTorrentEntry(entry, restoring = true)
    pollUntil(subset.completion == nil or subset.completion.issue.len > 0)
    doAssert subset.completion == nil, name & ": " & subset.completion.issue
    doAssert readFile(final / "a") == "HELLO" and not fileExists(old / "a")
    doAssert not fileExists(final / "before") and not fileExists(final / "after")
    doAssert readFile(final / parts / "1-0.part") == "abc"
    doAssert readFile(final / parts / "1-2.part") == "last"
    if not useParts:
      doAssert readFile(old / "before") == prefix & "abc" and readFile(old / "after") == "last"
  echo "PASS: shared boundaries retain compact fragments without moving adjacent skipped files"
  issue(tagAppShutdown)
  doAssert gui_bridge_get_table().waitShutdown(10_000) == 0
  doAssert gClients.len == 0 and gClientRuns.len == 0
  echo "PASS: restored paused subsets stay paused, move only verified selections and leave skipped files in place"

proc testCompletionFolders() =
  let home = createTempDir("cps-finished-", "").expandFilename
  defer: removeDir(home)
  putEnv("HOME", home)
  let incoming = home / "incoming"
  let done = home / "finished"
  createDir(incoming)
  createDir(done)
  gLogFile = open(home / "bridge.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  testSettings(home, incoming, done)
  testIntent(home, incoming, done)
  testCompletionEdits(home, incoming, done)
  testRealMoves(home, incoming, done)

testCompletionFolders()
