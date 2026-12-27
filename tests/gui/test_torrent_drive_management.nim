## Exercise the same drive operations as Swift, with a private loopback
## torrent and temporary library. No real mount, eject or existing files.
import std/tempfiles
import cps/bittorrent/sha1 as digests
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

template waitDrive(condition: untyped) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 15)
    while not (condition):
      doAssert getMonoTime() < deadline, astToStr(condition) & " " & gStatusText & " " & driveReportJson()
      sleep(10)
      issue(tagPoll)
      doAssert gRuntime.workerError == "", gRuntime.workerError

proc driveAction(operation, value: string): JsonNode =
  let reply = issue(tagLibraryCommand, [input(fldLibraryIds, ""), input(fldLibraryOperation, operation),
                                       input(fldLibraryValue, value)])
  let raw = reply.stringValue(fldDriveReport)
  if raw.len > 0: result = parseJson(raw)

proc driveEnd(path: string, ticket: int): string =
  $(%*{"path": path, "ticket": ticket})

proc testMountCommands(home: string) =
  bridgeResetForTest()
  gEventLoopRunning = true
  let root = "/Volumes/Travel"
  let target = "/Volumes/Travel 1"
  let id = repeat("AB", 16)
  let other = repeat("CD", 16)
  let barrier = DriveBarrier(root: root, volume: id)
  for path in ["", "/", root, root / "data", target, root & "-clone", "/Volumes//Travel/Jobs",
                root & "/../Other", target & "/../Travel/Jobs", "~/Downloads", root & "/.hidden"]:
    let resolved = path.expandTilde.normalizedPath
    for volume in ["", id, other, id.toLowerAscii, repeat("ab-", 15) & "ab",
                   id & "f", repeat("0", 32), "short"]:
      let expected = driveId(volume) == id or resolved == root or resolved.startsWith(root & "/")
      doAssert barrier.onDrive(path, volume) == expected
  doAssert driveRoot("/Volumes/../Other") == ""
  doAssert rebaseDrivePath(root / "Nested/jobs", root, target) == target / "Nested/jobs"
  doAssert rebaseDrivePath(target / "jobs", root, target) == ""
  doAssert rebaseDrivePath(root / "../Elsewhere", root, target) == ""
  for invalid in ["/", "", "/Volumes", "/Volumes/..", root / "jobs", root & "/"]:
    library("", "drive-prepare", $(%*{"path": invalid, "volume": id}))
    doAssert gDrives.barrier.root == ""
  let plan = $(%*{"path": root, "volume": id})
  let remount = $(%*{"path": root, "volume": id, "to": target})
  let original = root / "meta/alpha.torrent"
  gDownloadDir = root / "default"
  gRuntime.defaultVolumeId = id
  doAssert registerTorrent("alpha", "", true, @[], torrentPath = original,
    infoHash = repeat('a', 40), downloadDir = root / "nested/Library", volumeId = id) == 0
  doAssert registerTorrent("beta", "", true, @[], torrentPath = home / "second.torrent",
    infoHash = repeat('b', 40), downloadDir = target / "jobs", volumeId = other) == 1
  doAssert registerTorrent("other", "", true, @[], torrentPath = home / "third.torrent",
    infoHash = repeat('c', 40), downloadDir = home) == 2
  gTorrents[2].completion = CompletionMove(target: root / "finished", volumeId: id, due: true)
  gTorrents[2].paused = false
  gTorrents[2].status = tsQueued
  gTorrents[0].paused = false
  gTorrents[0].status = tsDownloading
  gTorrents[0].clientActive = true
  let state = driveAction("drive-prepare", plan)
  let ticket = state["ticket"].getInt
  library("", "drive-prepare", plan)
  library("", "drive-remount", remount)
  doAssert gDrives.ticket == ticket and gDrives.remountTo == ""
  doAssert state["phase"].getStr == "draining" and state["waiting"].getInt == 1
  doAssert gTorrents[0].pausePending and gTorrents[2].paused
  doAssert not gTorrents[2].completion.due
  doAssert driveBlocked(root / "sub") and driveBlocked(target / "elsewhere", id)
  doAssert not driveBlocked(target, other) and not driveBlocked(home)
  let pause = gCommandQueue.drainAll()
  doAssert pause.len == 1 and pause[0].kind == cmdPauseTorrent and pause[0].pauseIds == @[0]
  doAssert not addSource(home / "new.torrent", false, root / "sub", false)
  library("0,2", "resume")
  library("1", "move", root / "new")
  doAssert gCommandQueue.drainAll().len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: 0))
  issue(tagPoll)
  doAssert gDrives.phase == "saving" and gTorrents[0].paused and not gTorrents[0].pausePending
  let save = gCommandQueue.drainAll()
  doAssert save.len == 1 and save[0].driveTask.kind == dtPrepare
  doAssert parseJson(save[0].commit.data)["torrents"][0]["paused"].getBool
  # The worker result is injected to avoid accessing /Volumes in this test.
  finishDriveTask(UiEvent(metadataGeneration: save[0].metadataGeneration, downloadDir: root,
    volumeId: other))
  doAssert gDrives.phase == "failed" and driveBlocked(root)
  library("", "drive-release", driveEnd(target, ticket))
  doAssert driveBlocked(root)
  library("", "drive-release", driveEnd(root, ticket))
  doAssert not driveBlocked(root) and gTorrents[0].paused
  # A drive containing queued rows and no live clients needs exactly one
  # session snapshot, even when an automatic move has to be cancelled.
  gTorrents[2].status = tsQueued
  gTorrents[2].paused = false
  gTorrents[2].completion.due = true
  let before = gNextRevision
  startPreparation(barrier)
  let queued = gCommandQueue.drainAll()
  doAssert queued.len == 1 and queued[0].commit.revision == before + 1
  doAssert gTorrents[2].paused and not gTorrents[2].completion.due
  releaseDrive(root, gDrives.ticket)
  library("", "drive-prepare", plan)
  let again = gCommandQueue.drainAll()[0]
  library("", "drive-release", driveEnd(root, ticket))
  doAssert driveBlocked(root) and gDrives.phase == "saving" and gDrives.ticket != ticket
  finishDriveTask(UiEvent(metadataGeneration: again.metadataGeneration, downloadDir: root, volumeId: id))
  doAssert gDrives.phase == "failed" and "save" in gDrives.message
  library("", "drive-release", driveEnd(root, gDrives.ticket))
  library("", "drive-prepare", plan)
  let cancelled = gCommandQueue.drainAll()[0]
  library("", "drive-release", driveEnd(root, gDrives.ticket))
  finishDriveTask(UiEvent(metadataGeneration: cancelled.metadataGeneration, downloadDir: root, volumeId: id))
  finishDriveTask(UiEvent(metadataGeneration: again.metadataGeneration, downloadDir: root, volumeId: id))
  doAssert gDrives.phase == "" and not driveBlocked(root)
  echo "PASS: external drive barrier, pause acknowledgements, completion holds, release and stale replies"

  library("", "drive-remount", remount)
  let lost = gCommandQueue.drainAll()[0]
  library("", "drive-lost", driveEnd(target, lost.metadataGeneration))
  finishDriveTask(UiEvent(metadataGeneration: lost.metadataGeneration, downloadDir: target, volumeId: id))
  doAssert gDrives.remountTo.len == 0 and gTorrents[0].location == nil and gDownloadDir == root / "default"
  library("", "drive-remount", remount)
  let mismatch = gCommandQueue.drainAll()[0]
  library("", "drive-lost", driveEnd(target, lost.metadataGeneration))
  doAssert gDrives.remountTo == target
  finishDriveTask(UiEvent(metadataGeneration: mismatch.metadataGeneration,
    downloadDir: target, volumeId: other))
  doAssert gTorrents[0].location == nil and gDownloadDir == root / "default"
  library("", "drive-remount", remount)
  let editing = gCommandQueue.drainAll()[0]
  gShowSettings = true
  finishDriveTask(UiEvent(metadataGeneration: editing.metadataGeneration, downloadDir: target, volumeId: id))
  doAssert gTorrents[0].location == nil and gDownloadDir == root / "default"
  gShowSettings = false
  library("", "drive-remount", remount)
  let find = gCommandQueue.drainAll()[0]
  finishDriveTask(UiEvent(metadataGeneration: find.metadataGeneration, downloadDir: target, volumeId: id))
  let moves = gCommandQueue.drainAll()
  doAssert moves.len == 1 and moves[0].kind == cmdChangeLocation
  doAssert moves[0].text == target / "meta/alpha.torrent"
  doAssert moves[0].location.target == target / "nested/Library"
  doAssert moves[0].location.targetVolume == id and moves[0].location.relinkExisting
  doAssert not moves[0].location.moveData and not gTorrents[0].location.resume
  doAssert gTorrents[0].torrentFilePath == original
  doAssert findExistingTorrentIdx(target / "meta/alpha.torrent", "") == 0
  library("0,1", "drive-relink", home)
  doAssert gTorrents[1].location == nil
  doAssert gTorrents[1].location == nil and gTorrents[2].completion.target == target / "finished"
  doAssert gDownloadDir == target / "default"
  let wrong = inspectDriveTask(BridgeCommand(driveTask: DriveTask(kind: dtRemount,
    path: home, volume: id)))
  doAssert wrong.text.len > 0 and wrong.downloadDir.len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationFinished, torrentId: 0, text: "Disconnected"))
  issue(tagPoll)
  doAssert findExistingTorrentIdx(target / "meta/alpha.torrent", "") == -1
  doAssert findExistingTorrentIdx(original, "") == 0 and gTorrents[0].paused
  echo "PASS: unique remount identity, nested folder and metadata rebasing, independent completion routes"

proc testOverlaps(home: string) =
  bridgeResetForTest()
  gEventLoopRunning = true
  gDownloadDir = home
  let root = "/Volumes/Test"
  let plan = $(%*{"path": root, "volume": repeat("AA", 16)})
  for i in 0..3:
    doAssert registerTorrent("job" & $i, "", true, @["high"], torrentPath = home / ($i & ".torrent"),
      infoHash = repeat(char(ord('a') + i), 40), downloadDir = home) == i
  library("0,1", "drive-check")
  let first = gCommandQueue.drainAll()[0]
  let review = gDrives.reviewTicket
  library("0", "drive-check")
  doAssert gCommandQueue.drainAll().len == 0 and gDrives.reviewTicket == review
  gTorrents[0].filePriorities = @["skip"]
  finishDriveTask(UiEvent(metadataGeneration: first.metadataGeneration, text2: "checked"))
  serviceDrives()
  let second = gCommandQueue.drainAll()[0]
  doAssert gDrives.review.skipped == 1 and gDrives.review.checked == 0
  finishDriveTask(UiEvent(metadataGeneration: first.metadataGeneration, text2: "checked"))
  doAssert gDrives.task != nil and gDrives.review.current == 1
  forgetTorrent(1)
  serviceDrives()
  doAssert cancelReview() and not gDrives.review.cancelling
  finishDriveTask(UiEvent(metadataGeneration: second.metadataGeneration, text2: "checked"))
  serviceDrives()
  doAssert not gDrives.review.running and gDrives.review.skipped == 2
  library("0", "drive-check")
  let scan = gCommandQueue.drainAll()[0]
  doAssert not cancelReview()
  library("", "drive-cancel", $review)
  doAssert gDrives.review.running and not gDrives.review.cancelling
  library("", "drive-prepare", plan)
  doAssert gDrives.review.cancelling and gDrives.phase == "draining" and gCommandQueue.drainAll().len == 0
  finishDriveTask(UiEvent(metadataGeneration: scan.metadataGeneration, text2: "checked"))
  serviceDrives()
  let save = gCommandQueue.drainAll()[0]
  doAssert save.driveTask.kind == dtPrepare and not gDrives.review.running
  doAssert gDrives.review.checked == 0
  library("", "drive-clear", $review)
  doAssert gDrives.review.queue.len == 1
  library("", "drive-clear", $gDrives.reviewTicket)
  doAssert gDrives.review.queue.len == 0
  library("", "drive-release", driveEnd(root, gDrives.ticket))
  # Delay a copy until both worker slots are occupied. Preparation must
  # discard pending moves and wait for admitted moves, even after a stop.
  library("0,2,3", "drive-relink", root)
  let copying = gCommandQueue.drainAll()
  doAssert copying.len == 2 and gTorrents[2].location.pending != nil
  library("", "drive-prepare", plan)
  doAssert gTorrents[2].location == nil and gDrives.waiting == 2
  for cmd in copying:
    doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationFinished, torrentId: cmd.intParam,
                                           text: "Ejecting"))
  issue(tagPoll)
  let committed = gCommandQueue.drainAll()
  doAssert committed.len == 1 and committed[0].driveTask.kind == dtPrepare
  doAssert not gTorrents.anyIt(it.location != nil or not it.paused)
  gRuntime.shuttingDown = true
  finishDriveTask(UiEvent(metadataGeneration: committed[0].metadataGeneration,
    downloadDir: root, volumeId: repeat("AA", 16)))
  doAssert gDrives.phase != "ready"
  doAssert handleDriveAction("", "drive-check", "")
  doAssert not gDrives.review.running and gCommandQueue.drainAll().len == 0
  echo "PASS: overlapping checks, changed selections, row removal, cancelled moves and shutdown replies"

proc testLateRelink(home: string) =
  bridgeResetForTest()
  gEventLoopRunning = true
  let target = home / "relink"
  createDir(target)
  let hash = repeat('a', 40)
  doAssert registerTorrent("a", "", true, @["high"], torrentPath = home / "a.torrent",
    infoHash = hash, downloadDir = home) == 0
  template row: untyped = gTorrents[0]
  row.clientActive = true
  row.paused = false
  row.status = tsDownloading
  row.pieceCount = 2
  row.verifiedPieces = 1
  row.pieceMapData = "30"
  row.totalSize = 32768
  row.pieceLength = 16384
  library("0", "drive-relink", target)
  let first = gCommandQueue.drainAll()[0]
  doAssert first.metadataGeneration > 0 and first.location.expectedPieces == 1
  let old = first.metadataGeneration
  let prepared = UiEvent(kind: uiLocationPrepared, torrentId: 0, metadataGeneration: old,
    text2: "a", totalPieces: 2, intParam3: 1, pieceLength: 16384, pieceMapData: "30",
    downloadDir: target, floatParam: 0.5, floatParam6: 32768)
  # A final write lands as the worker closes the original location.
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: 0, text3: hash,
    totalPieces: 2, intParam3: 2, pieceLength: 16384, floatParam6: 32768, floatParam: 1,
    pieceMapData: "33", pieceStrip: "33"))
  doAssert injectEvent(gRuntime, prepared)
  doAssert injectEvent(gRuntime, prepared)
  issue(tagPoll)
  let discardCandidate = gCommandQueue.drainAll()
  doAssert discardCandidate.len == 1 and discardCandidate[0].kind == cmdCommitLocation
  doAssert discardCandidate[0].metadataGeneration == old and discardCandidate[0].commit.revision == 0
  doAssert row.location.relinkIssue.len > 0 and row.location.candidate == nil
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationProgress, torrentId: 0,
    metadataGeneration: old, text: "checking", floatParam: 0.3))
  issue(tagPoll)
  doAssert row.location.phase == "saving" and row.location.relinkIssue.len > 0
  let failed = UiEvent(kind: uiLocationFinished, torrentId: 0, metadataGeneration: old, text: "Rejected")
  doAssert injectEvent(gRuntime, failed)
  issue(tagPoll)
  doAssert row.paused and not row.clientActive and row.downloadDir == home and row.verifiedPieces == 2
  doAssert "changed while stopping" in row.errorText and gCommandQueue.drainAll().len == 0
  library("0", "drive-relink", target)
  let retry = gCommandQueue.drainAll()[0]
  doAssert retry.metadataGeneration > old and retry.location.expectedPieces == 2
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationProgress, torrentId: 0,
    metadataGeneration: old, text: "copying", floatParam: 0.7))
  doAssert injectEvent(gRuntime, prepared)
  doAssert injectEvent(gRuntime, failed)
  issue(tagPoll)
  doAssert row.location != nil and row.location.ticket == retry.metadataGeneration
  doAssert row.location.phase == "preparing" and row.location.candidate == nil
  doAssert gCommandQueue.drainAll().len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationFinished, torrentId: 0,
    metadataGeneration: retry.metadataGeneration, text: "Checked"))
  issue(tagPoll)
  doAssert row.location == nil and row.paused and row.downloadDir == home
  echo "PASS: late final writes, duplicate check replies and stale relocation events cannot switch a new transfer"

proc fixture(home, parent, name, data: string): JsonNode =
  var info = "d6:lengthi" & $data.len & "e4:name" & $name.len & ":" & name &
             "12:piece lengthi16384e6:pieces20:"
  for value in digests.sha1(data): info.add(char(value))
  info.add "7:privatei1ee"
  let path = home / name & ".torrent"
  writeFile(path, "d4:info" & info & "e")
  let hash = bytesToHex(digests.sha1(info))
  result = %*{"path": path, "infoHash": hash, "name": name, "downloadDir": parent,
    "paused": true, "filePriorities": ["high"], "downloaded": 45, "uploaded": 9,
    "totalSize": data.len, "verifiedPieces": 1, "pieceCount": 1, "pieceLength": 16384,
    "progress": 1.0, "completedDate": "2026-01-01", "private": true}

proc testWorker(home: string) =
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
  let session = sessionFile.expandTilde.normalizedPath
  doAssert session.startsWith(home & DirSep)
  createDir(session.parentDir)
  let source = home / "original"
  let moved = home / "known"
  let next = home / "chosen"
  let data = "local private test payload"
  let bad = repeat('?', data.len)
  gDownloadDir = moved
  for parent in [source, moved, next]: createDir(parent)
  for name in ["alpha", "beta", "gamma", "delta"]:
    doAssert restoreTorrentEntry(fixture(home, source, name, data), restoring = true)
    if name == "gamma": continue
    let base = if name == "delta": moved else: source
    createDir(base / name)
    writeFile(base / name / name, if name == "beta": bad else: data)
  template first: untyped = gTorrents[0]
  library("0", "resume")
  waitDrive(first.clientActive and first.status == tsSeeding)
  # Hold the real writer while a live seed drains. A temporary folder
  # substitutes for the mount root on this integration-only internal call.
  acquire(gSessionWriter)
  try:
    startPreparation(DriveBarrier(root: source))
    doAssert first.pausePending and gDrives.phase == "draining"
    waitDrive(not first.clientActive and first.paused and gDrives.phase == "saving")
    library("0", "resume")
    doAssert not first.clientActive and first.verifiedPieces == 1
    doAssert gDrives.phase == "saving"
  finally:
    release(gSessionWriter)
  waitDrive(gDrives.phase == "ready")
  let saved = parseFile(session)["torrents"][0]
  doAssert saved["paused"].getBool and saved["verifiedPieces"].getInt == 1
  doAssert saved["uploaded"].getFloat == 9 and first.pieceMapData == "3", $saved & first.pieceMapData
  doAssert gDrives.barrier.root == source and first.filePriorities == @["high"]
  library("", "drive-release", driveEnd(source, gDrives.ticket))
  doAssert not first.clientActive and first.paused
  echo "PASS: live private seed drains, saves resume state and waits for durable library publication"

  # A nonempty directory in the temporary session file's place prevents
  # the writer from renaming its snapshot. The barrier must survive failure.
  acquire(gSessionWriter)
  try:
    moveFile(session, session & ".backup")
    createDir(session)
    writeFile(session / "inaccessible", "untouched")
    startPreparation(DriveBarrier(root: source))
    doAssert gDrives.phase == "saving"
  finally:
    release(gSessionWriter)
  waitDrive(gDrives.phase == "failed")
  doAssert "save" in gDrives.message and driveBlocked(source)
  library("0", "resume")
  doAssert not first.clientActive and first.paused
  acquire(gSessionWriter)
  try:
    doAssert readFile(session / "inaccessible") == "untouched"
    removeDir(session)
    moveFile(session & ".backup", session)
  finally:
    release(gSessionWriter)
  library("", "drive-release", driveEnd(source, gDrives.ticket))
  startPreparation(DriveBarrier(root: source))
  waitDrive(gDrives.phase == "ready")
  doAssert parseFile(session)["torrents"][0] == saved
  library("", "drive-release", driveEnd(source, gDrives.ticket))
  echo "PASS: failed session publication retains the write barrier and a retry confirms a durable save"

  library("", "drive-check")
  waitDrive(not gDrives.review.running)
  let report = parseJson(driveReportJson())
  doAssert report["checked"].getInt == 1 and report["changed"].getInt == 1, $report
  doAssert report["missing"].getInt == 1 and report["moved"].getInt == 1, $report
  doAssert report["issues"][2]["parent"].getStr == moved
  doAssert readFile(source / "beta/beta") == bad and not dirExists(source / "gamma")
  doAssert not dirExists(source / "delta") and readFile(moved / "delta/delta") == data
  library("", "drive-check")
  library("", "drive-cancel", $gDrives.reviewTicket)
  waitDrive(not gDrives.review.running)
  doAssert gDrives.review.checked < gDrives.review.queue.len
  echo "PASS: read-only integrity check distinguishes valid, same-length edits, missing and moved files"

  for name in ["alpha", "beta", "delta"]: createDir(next / name)
  writeFile(next / "alpha/alpha", data)
  writeFile(next / "beta/beta", bad)
  createSymlink(moved / "delta/delta", next / "delta/delta")
  library("0,1,2,3", "drive-relink", next)
  waitDrive(not gTorrents.anyIt(it.location != nil))
  doAssert first.downloadDir == next and first.paused and first.verifiedPieces == 1
  for i in 1..3:
    doAssert gTorrents[i].downloadDir == source and gTorrents[i].errorText.len > 0
    doAssert gTorrents[i].filePriorities == @["high"] and gTorrents[i].paused
  doAssert readFile(source / "alpha/alpha") == data and readFile(next / "beta/beta") == bad
  doAssert not dirExists(next / "gamma") and symlinkExists(next / "delta/delta")
  library("3", "drive-relink", moved)
  waitDrive(gTorrents[3].location == nil)
  doAssert gTorrents[3].downloadDir == moved and gTorrents[3].progress == 1
  doAssert parseFile(session)["torrents"][3]["downloadDir"].getStr == moved
  echo "PASS: bulk relink commits verified copies individually and rejects missing, unrelated and linked files"

  library("0", "resume")
  waitDrive(first.clientActive and first.status == tsSeeding)
  library("0", "drive-check", "pause")
  waitDrive(not gDrives.review.running)
  doAssert first.paused and not first.clientActive and gDrives.review.checked == 1
  library("0", "resume")
  waitDrive(first.clientActive and first.status == tsSeeding)
  startPreparation(DriveBarrier(root: next))
  doAssert first.pausePending
  issue(tagAppShutdown)
  doAssert gui_bridge_get_table().waitShutdown(10_000) == 0
  doAssert gClients.len == 0 and gClientRuns.len == 0
  let stopped = parseFile(session)["torrents"][0]
  doAssert stopped["paused"].getBool and stopped["verifiedPieces"].getInt == 1
  doAssert stopped["downloadDir"].getStr == next
  echo "PASS: opt-in pause before verification, clean shutdown and no surviving clients"

proc main() =
  let home = createTempDir("swell-drive-", "").expandFilename
  defer: removeDir(home)
  putEnv("HOME", home)
  gLogFile = open(home / "bridge.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  testMountCommands(home)
  testOverlaps(home)
  testLateRelink(home)
  testWorker(home)

main()
