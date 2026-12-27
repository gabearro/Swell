## Exercise the same multithreaded bridge and shutdown ABI used by Swift.
## Run with nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_bridge_shutdown.nim
import std/tempfiles
include ../../examples/gui/torrent/bridge

proc action(tag: uint32, torrentId = -1): BridgeDispatchTestResult {.discardable.} =
  var frame: seq[byte]
  appendLeU32(frame, tag)
  appendLeU16(frame, uint16(torrentId >= 0))
  appendLeU16(frame, 0)
  if torrentId >= 0:
    appendLeU16(frame, fldActionTorrentId)
    frame.add bridgeTypeInt64
    frame.add 0
    appendLeU32(frame, 8)
    frame.add encodeInt64Bytes(torrentId.int64)
  result = dispatchTest(gRuntime, frame)
  doAssert result.status == 0

const testMetadata = "d4:infod6:lengthi1e4:name4:test12:piece lengthi16384e6:pieces20:" &
  repeat('x', 20) & "7:privatei1eee"

proc holdReader(path: string): cint =
  # Opening the writer never blocks, including when a regression prevents the
  # command processor from reaching the queued file read.
  let deadline = getMonoTime() + initDuration(seconds = 5)
  while true:
    let fd = posix.open(path.cstring, O_WRONLY or O_NONBLOCK)
    if fd >= 0: return fd
    doAssert osLastError().int in [ENXIO.int, EINTR.int]
    doAssert getMonoTime() < deadline, "The bridge did not process the queued resume"
    sleep(5)

proc releaseReader(fd: cint, data: string) =
  defer: discard posix.close(fd)
  doAssert posix.write(fd, data.cstring, data.len) == data.len

proc awaitTransition(expected: UiEventKind, id: int) =
  let deadline = getMonoTime() + initDuration(seconds = 5)
  while true:
    var seen = false
    for evt in gEventQueue.drainAll():
      doAssert evt.kind notin {uiError, uiWorkerError}, evt.text
      if evt.kind in {uiClientReady, uiTorrentPaused, uiTorrentRemoved, uiClientError}:
        doAssert not seen and (evt.kind, evt.torrentId) == (expected, id),
          $evt.kind & " for " & $evt.torrentId & " " & evt.text
        if evt.kind == uiClientError: doAssert evt.text.len > 0
        seen = true
    if seen: return
    doAssert getMonoTime() < deadline, "A blocked read delayed " & $expected
    sleep(5)

proc privateInfo(id: int): TorrentInfo =
  result = TorrentInfo(name: "offline", totalLength: 4, pieceLength: 4,
    pieces: repeat('x', 20), files: @[FileEntry(path: "offline", length: 4)],
    isPrivate: true)
  result.infoHash[0] = byte(id)

proc finish(task: CpsVoidFuture) =
  let deadline = withTimeout(task, 2000)
  runCps(deadline)
  deadline.read()

proc testTerminalDuplicate() =
  bridgeResetForTest()
  # A magnet can resolve its second identity without ever publishing a
  # progress event. Discovery on cekStopped gets no further wakeup.
  let info = privateInfo(71)
  let tc = newMagnetClient(info.infoHash, @[], config = ClientConfig(maxPeers: 4))
  tc.state = csDownloading
  gClients[71] = tc
  gClientRuns[71] = completedVoidFuture()
  let free = gPeerBudget.peerSlots
  gPeerBudget.registerTransfer(tc)
  doAssert gPeerBudget.peerSlots < free
  let drain = drainClientEvents(71, tc)
  tc.metadataExchange = nil
  tc.metainfo.info = info
  tc.rawInfoDict = "resolved"
  tc.pieceMgr = newPieceManager(info)
  when declared(MagnetLink):
    tc.metainfo.info.metaVersion = 2
    tc.metainfo.info.infoHashV1 = info.infoHash
    tc.metainfo.info.infoHashV2[0] = 72
    doAssert claimHash(info.magnetCacheKey, 71) == 71
    doAssert claimHash(bytesToHex(tc.metainfo.info.infoHashV2), 70) == 70
  else:
    doAssert claimHash(info.magnetCacheKey, 70) == 70
  tc.state = csStopped
  doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
  finish(drain)
  let events = gEventQueue.drainAll()
  doAssert events.len == 1 and events[0].kind == uiDuplicate
  doAssert events[0].torrentId == 71 and events[0].intParam == 70
  doAssert 71 notin gClients and 71 notin gClientRuns and gPeerBudget.peerSlots == free
  let replacement = newMagnetClient(info.infoHash, @[], config = ClientConfig(maxPeers: 4))
  let run = completedVoidFuture()
  gClients[71] = replacement
  gClientRuns[71] = run
  gPeerBudget.registerTransfer(replacement)
  releaseStoppedClient(71, tc)
  doAssert gClients[71] == replacement and gClientRuns[71] == run
  doAssert gPeerBudget.peerSlots < free
  replacement.state = csStopped
  releaseStoppedClient(71, replacement)
  doAssert gPeerBudget.peerSlots == free

proc testQuitDuringPause() =
  bridgeResetForTest()
  let queue = newTransferCommands()
  let id = 19
  let client = newTorrentClient(TorrentMetainfo(info: privateInfo(id)), ClientConfig(maxPeers: 4))
  client.state = csDownloading
  let owner = newCpsVoidFuture()
  gClients[id] = client
  gClientRuns[id] = owner
  gPeerBudget.registerTransfer(client)
  queue.scheduleStop(id, false, "")
  let paused = queue.stops[id]
  doAssert id notin gClients and queue.stoppingClients[id] == client
  queue.expediteStops()
  doAssert queue.stoppingClients.len == 0 and not paused.finished and not owner.finished
  doAssert gEventQueue.drainAll().len == 0
  client.state = csStopped
  owner.complete()
  finish(paused)
  let events = gEventQueue.drainAll()
  doAssert events.len == 1 and events[0].kind == uiTorrentPaused and events[0].torrentId == id

proc testFinalTransfers(home, path: string) =
  bridgeResetForTest()
  gDownloadDir = home
  gRuntime.portMappingEnabled = false
  gSharedListener = tcpListen("127.0.0.1", 0)
  # Real client counters, with a controlled owner future instead of network
  # activity. One new start has not reached the UI yet. Another is a seed
  # whose last progress event has already contributed 6 uploaded bytes.
  for id in 1 .. 7:
    let info = privateInfo(id)
    gTorrents.add TorrentState(id: id, torrentFilePath: home / ($id & ".torrent"),
      downloadDir: home, infoHash: info.magnetCacheKey, status: tsDownloading,
      clientActive: id != 6, openingSource: id == 1, paused: id == 6,
      removalPending: id == 5, pausePending: id in [3, 4], queueAfterPause: id == 4,
      downloaded: 100, uploaded: 80, uploadedAtStart: 74)
    when declared(payloadBytesReceived): gTorrents[^1].downloadedAtStart = 100
    if id > 2: continue
    var config = ClientConfig(maxPeers: 4, downloadDir: home)
    if id == 2:
      gTorrents[^1].status = tsSeeding
      gTorrents[^1].seedSource = "file"
      gTorrents[^1].progress = 1
      gTorrents[^1].totalSize = 4
      gTorrents[^1].downloaded = 0
      gTorrents[^1].downloadedAtStart = 0
      gTorrents[^1].policy.seedRatio = 21
      # This case isolates the final byte crossing an explicit ratio goal.
      gTorrents[^1].policy.protectLastSeed = false
      when declared(SeedSourceKind): config.seedSource = sskFile
    let tc = newTorrentClient(TorrentMetainfo(info: info), config)
    tc.state = if id == 2: csSeeding else: csDownloading
    when compiles(tc.initialCheckComplete): tc.initialCheckComplete = true
    # Startup found a complete file. Quit before the first progress poll
    # publishes its verified count, just as a restored seed can do.
    when declared(restoreVerifiedPiece):
      tc.pieceMgr.restoreVerifiedPiece(0)
    else:
      tc.pieceMgr.verifiedCount = 1
      tc.pieceMgr.downloaded = 4
    tc.pieceMgr.uploaded = 11
    gClients[id] = tc
    gClientRuns[id] = completedVoidFuture()
  let active = gClients[1]
  let identity = active.metainfo.info.magnetCacheKey
  doAssert pauseSnapshot(1, active).text3 == identity
  gTorrents[0].infoHash = ""
  let join = newCpsVoidFuture()
  gClientRuns[1] = join
  # A separate network job must stay joined without withholding the
  # counters of a client that has already finished its own disk I/O.
  let background = newCpsVoidFuture()
  trackNetwork(background)
  action(tagAppShutdown)
  let initial = gNextRevision
  doAssert gSavedRevision.load(moAcquire) < initial
  doAssert enqueueCommand(BridgeCommand(kind: cmdShutdown))
  let closing = commandProcessor(default(NetworkOptions))
  doAssert not closing.finished and gClients.len == 0 and gClientRuns.len == 0

  # A timed wait can drain just this prefix. Ignore the previous run's late
  # progress, mismatched terminal identities, removed and already paused rows.
  let stale = TransferSample(valid: true, received: 999, sent: 999)
  for id in [1, 5, 6, 99]:
    pushEvent(UiEvent(kind: uiProgress, torrentId: id, transfer: stale))
  pushEvent(UiEvent(kind: uiClientReady, torrentId: 1, text3: identity))
  for _ in 1 .. 2:
    pushEvent(UiEvent(kind: uiProgress, torrentId: 2,
      transfer: TransferSample(valid: true, sent: 8)))
  pushEvent(UiEvent(kind: uiCompleted, torrentId: 1,
    transfer: TransferSample(valid: true, received: 9, sent: 7)))
  pushEvent(UiEvent(kind: uiStopped, torrentId: 1, text3: "other", transfer: stale))
  pushEvent(UiEvent(kind: uiTorrentPaused, torrentId: 3, text3: "other",
    pieceMapData: "3", transfer: stale))
  pushEvent(UiEvent(kind: uiAutoPausing, torrentId: 4))
  for id in [3, 4]:
    pushEvent(UiEvent(kind: uiTorrentPaused, torrentId: id, pieceMapData: "3",
      transfer: TransferSample(valid: true, received: 3, sent: 8)))
  # A natural stop removed this client from the worker table before quit.
  pushEvent(UiEvent(kind: uiStopped, torrentId: 7,
    transfer: TransferSample(valid: true, received: 3, sent: 10)))
  saveFinalPauses()
  let interim = gNextRevision
  doAssert interim > initial and gSavedRevision.load(moAcquire) < interim
  doAssert gTorrents[0].uploaded == 87 and gTorrents[0].clientActive
  doAssert gTorrents[0].lastActivity > 0 and gTorrents[1].lastActivity > 0
  doAssert gTorrents[1].uploaded == 85 and not gTorrents[1].clientActive
  doAssert gTorrents[4].uploaded == 80 and gTorrents[5].uploaded == 80
  doAssert gTorrents[2].paused and not gTorrents[3].paused and gTorrents[3].status == tsQueued
  doAssert flushSessionSave() == "" and gSavedRevision.load(moAcquire) == interim
  let partial = parseFile(path)["torrents"]
  doAssert partial[0]["uploaded"].getFloat == 87
  doAssert partial[1]["uploaded"].getFloat == 85 and partial[1]["verifiedPieces"].getInt == 1

  # The final sample must follow the owner join, without rebasing a second
  # time on counters the first drain already reflected.
  pushEvent(UiEvent(kind: uiClientReady, torrentId: 1, text3: gTorrents[0].infoHash))
  when declared(payloadBytesReceived): active.webSeedBytes = 15
  active.pieceMgr.uploaded = 13
  active.state = csStopped
  join.complete()
  finish(cpsYield())
  doAssert not closing.finished and not background.finished
  checkpointShutdown()
  doAssert parseFile(path)["torrents"][0]["uploaded"].getFloat == 93
  let savedBeforeJoin = gSavedRevision.load(moAcquire)
  background.complete()
  finish(closing)
  doAssert bridgeWaitShutdown(0) == 0
  let committed = gSavedRevision.load(moAcquire)
  doAssert committed > interim and committed == savedBeforeJoin and committed == gNextRevision
  let saved = parseFile(path)["torrents"]
  doAssert saved.len == 6 and not saved[0]["paused"].getBool
  doAssert saved[0]["uploaded"].getFloat == 93 and saved[0]["infoHash"].getStr == identity
  for i in 0 .. 1:
    doAssert saved[i]["pieceCount"].getInt == 1 and saved[i]["verifiedPieces"].getInt == 1
    doAssert saved[i]["progress"].getFloat == 1 and saved[i]["wantedProgress"].getFloat == 1
    doAssert saved[i]["wantedBytes"].getFloat == 4 and saved[i]["wantedRemaining"].getFloat == 0
  when declared(payloadBytesReceived):
    doAssert saved[0]["downloaded"].getFloat == 115
    doAssert saved[1]["downloaded"].getFloat == 0
  doAssert saved[1]["uploaded"].getFloat == 85
  doAssert saved[1]["seedSource"].getStr == "file" and not saved[1]["paused"].getBool
  doAssert saved[2]["paused"].getBool and saved[2]["uploaded"].getFloat == 82
  doAssert not saved[3]["paused"].getBool and saved[3]["uploaded"].getFloat == 82
  doAssert saved[4]["paused"].getBool and saved[4]["uploaded"].getFloat == 80
  doAssert not saved[5]["paused"].getBool and saved[5]["uploaded"].getFloat == 84
  pushEvent(UiEvent(kind: uiStopped, torrentId: 1, transfer: stale))
  doAssert bridgeWaitShutdown(0) == 0 and gNextRevision == committed
  doAssert parseFile(path)["torrents"] == saved

  when declared(SeedSourceKind):
    # Only the last upload crossed the seed target. Restoring that row and
    # resuming sharing should let the scheduler recognize it immediately.
    bridgeResetForTest()
    doAssert restoreTorrentEntry(saved[1], restoring = true)
    doAssert gTorrents[0].ratio == 21.25 and gTorrents[0].policy.seedRatio == 21
    gTorrents[0].clientActive = true
    gTorrents[0].status = tsSeeding
    var changed: seq[int]
    doAssert serviceSeeding(42, changed)
    doAssert gTorrents[0].pausePending and gTorrents[0].policy.seedGoalMet
    doAssert gCommandQueue.drainAll()[^1].kind == cmdPauseTorrent

proc testShutdown() =
  let home = createTempDir("cps-torrent-shutdown-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  let path = sessionFile.expandTilde.normalizedPath
  doAssert path.startsWith(home & DirSep), "Refusing to use a non-test session"
  createDir(path.parentDir)
  let source = home / "pending.torrent"
  doAssert mkfifo(source.cstring, Mode(0o600)) == 0
  # A separate private transfer must remain usable while this reader waits.
  writeFile(home / "remove.torrent", testMetadata)
  let session = %*{
    "settings": {
      "downloadDir": home, "portMappingEnabled": false, "utpEnabled": false,
      "dhtEnabled": false, "pexEnabled": false, "lsdEnabled": false,
      "webSeedEnabled": false, "trackerScrapeEnabled": false, "holepunchEnabled": false
    },
    "torrents": [
      {"path": source, "paused": true, "filePriorities": ["high"]},
      {"path": home / "remove.torrent", "paused": true}
    ]
  }
  writeFile(path, $session)
  gLogFile = open(home / "bridge.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()

  # Keep startup local even if a future regression skips the session load.
  ensureInit()
  gRuntime.portMappingEnabled = false
  gUtpEnabled = false
  gSharedListener = tcpListen("127.0.0.1", 0)
  let listener = gSharedListener
  action(tagStartPoll)
  doAssert gEventLoopRunning and gSessionLoaded and gTorrents.len == 2
  doAssert not gRuntime.portMappingEnabled and not gUtpEnabled
  doAssert not (gDhtEnabled or gPexEnabled or gLsdEnabled or gWebSeedEnabled or
                gTrackerScrapeEnabled or gHolepunchEnabled)
  let keep = gTorrents[0].id
  let remove = gTorrents[1].id
  action(tagResumeTorrent, keep)
  let writer = holdReader(source)
  let bad = home / "malformed.torrent"
  doAssert mkfifo(bad.cstring, Mode(0o600)) == 0
  # With one preparation slot already occupied, cancelling another read
  # must discard its late parse error and return the slot to the queue.
  var request = BridgeCommand(kind: cmdAddTorrentFile, intParam: 100,
    text: bad, config: configSnapshot())
  doAssert enqueueCommand(request)
  let lateWriter = holdReader(bad)
  doAssert enqueueCommand(BridgeCommand(kind: cmdPauseTorrent, intParam: 100))
  awaitTransition(uiTorrentPaused, 100)
  removeFile(bad)
  writeFile(bad, "invalid metainfo")
  releaseReader(lateWriter, "late error")
  for index in 101 .. 104:
    request.intParam = index
    doAssert enqueueCommand(request)
    awaitTransition(uiClientError, index)
  action(tagResumeTorrent, remove)
  awaitTransition(uiClientReady, remove)
  action(tagPauseTorrent, remove)
  awaitTransition(uiTorrentPaused, remove)
  action(tagRemoveTorrent, remove)
  awaitTransition(uiTorrentRemoved, remove)
  action(tagPauseTorrent, keep)
  awaitTransition(uiTorrentPaused, keep)
  action(tagAppShutdown)

  # The FIFO holds the resume in the real blocking pool. Shutdown must time
  # out without losing the join handle, even if the worker has barely started.
  let waitShutdown = gui_bridge_get_table().waitShutdown
  doAssert waitShutdown(0) == 1
  # The worker is still blocked. A Swift timeout may end the process here.
  let interrupted = parseFile(path)
  doAssert interrupted["torrents"].len == 1
  doAssert interrupted["torrents"][0]["paused"].getBool
  doAssert interrupted["torrents"][0]["path"].getStr == source
  doAssert gEventLoopRunning and not gShutdownComplete.load(moAcquire)
  doAssert action(tagPoll) == default(BridgeDispatchTestResult)
  releaseReader(writer, testMetadata)
  doAssert waitShutdown(10_000) == 0
  doAssert not gEventLoopRunning and gShutdownComplete.load(moAcquire)
  doAssert listener.closed and gSharedListener == nil and gSharedUtpMgr == nil
  doAssert gIncomingPeers == nil
  doAssert gClients.len == 0 and gClientRuns.len == 0
  doAssert gCommandQueue.drainAll().len == 0
  for evt in gEventQueue.drainAll():
    doAssert evt.kind notin {uiClientError, uiError, uiWorkerError, uiClientReady,
                             uiTorrentPaused, uiTorrentRemoved}, $evt.kind & " " & evt.text

  # With no poll to consume acknowledgements, the committed session must
  # already include both the pause and the removal.
  let saved = parseFile(path)
  doAssert saved["settings"]["downloadDir"].getStr == home
  doAssert saved["settings"]["portMappingEnabled"] == %false
  doAssert saved["torrents"].len == 1
  let item = saved["torrents"][0]
  doAssert item["path"].getStr == source and item["paused"] == %true
  doAssert item["filePriorities"] == %*["high"]
  for tag in [tagPoll, tagStartPoll, tagAppShutdown]:
    doAssert action(tag) == default(BridgeDispatchTestResult)
  doAssert not gEventLoopRunning and waitShutdown(0) == 0
  doAssert parseFile(path) == saved
  testTerminalDuplicate()
  testQuitDuringPause()
  testFinalTransfers(home, path)
  echo "PASS: terminal magnet ownership and durable final transfer totals"

testShutdown()
echo "PASS: independent transfers, cancelled reads, repeated errors, shutdown and session durability"

# Nodes and their nested values have to survive the producing worker's
# teardown, even if the consumer uses a different, newly created thread.
var exitedProducerInbox: Mailbox[UiEvent]
proc publishSnapshots() {.thread.} =
  for id in 0 ..< 2048:
    doAssert exitedProducerInbox.send(UiEvent(kind: uiProgress, torrentId: id,
      filePriorities: @[repeat('a', 100), $id]))
proc readSnapshots() {.thread.} =
  let batch = exitedProducerInbox.drainAll()
  doAssert batch.len == 2048
  for i, item in batch:
    doAssert item.torrentId == i and item.filePriorities == @[repeat('a', 100), $i]
for _ in 1 .. 4:
  initMailbox(exitedProducerInbox)
  var worker: Thread[void]
  createThread(worker, publishSnapshots)
  joinThread(worker)
  createThread(worker, readSnapshots)
  joinThread(worker)
echo "PASS: mailbox payloads survive the producer thread"
