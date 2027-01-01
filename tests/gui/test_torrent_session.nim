## In-memory session and UI checks. Never start discovery or load a real session.
import std/[importutils, tempfiles]
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

block progressAtFileBoundaries:
  let info = TorrentInfo(pieceLength: 4, files: @[
    FileEntry(path: "a", length: 3), FileEntry(path: "empty", length: 0),
    FileEntry(path: "b", length: 4), FileEntry(path: "c", length: 3)])
  doAssert verifiedFileProgress(info, "320") == @[1.0, 1.0, 0.25, 0.0]
  doAssert verifiedFileProgress(info, "033") == @[0.0, 1.0, 0.75, 1.0]

block compactFileProgress:
  # Compare every bit offset, short/zero files and whole machine words against
  # an independent byte-by-byte oracle. Wire bits are MSB first.
  let count = 859
  var wire = newSeq[byte]((count + 7) shr 3)
  var cells = repeat('0', count)
  for i in 0..<count:
    if (i * 13 + i div 11) mod 7 < 3:
      cells[i] = if (i and 1) == 1: '6' else: '3'
      wire[i shr 3] = wire[i shr 3] or (128'u8 shr (i and 7))
    else:
      cells[i] = if (i and 1) == 1: '5' else: '1'
  for size in [1, 4, 17]:
    for start in 0 ..< size * 9:
      for pieces in [0, 1, 2, 7, 8, 9, 63, 64, 65, 143, 849]:
        let length = pieces * size + (start mod size)
        var good = 0
        for i in start ..< start + length:
          if cells[i div size] in {'3', '6'}: inc good
        let expected = if length == 0: 1.0 else: good.float / length.float
        doAssert verifiedFileFraction(wire, size, start, length) == expected
        doAssert verifiedFileFraction(cells, size, start, length) == expected
  when compiles(default(FileEntry).padLength):
    let padded = TorrentInfo(pieceLength: 4, files: @[
      FileEntry(path: "a", length: 3, padLength: 1), FileEntry(path: "b", length: 4)])
    doAssert verifiedFileProgress(padded, @[0x80'u8]) == @[1.0, 0.0]
  when declared(restoreVerifiedPiece):
    let info = TorrentInfo(name: "swap", totalLength: 6, pieceLength: 4,
      pieces: repeat('x', 40), files: @[FileEntry(path: "a", length: 3),
                                       FileEntry(path: "b", length: 3)])
    let pm = newPieceManager(info)
    var cache: FileProgressCache
    pm.restoreVerifiedPiece(0)
    cache.captureFiles(pm)
    pm.resetPiece(0)
    pm.restoreVerifiedPiece(1)
    # The published sample is independent of later commits and its consumer.
    var sample = cache.fileFractions(info)
    doAssert sample == @[1.0, 1.0 / 3.0]
    cache.captureFiles(pm)
    sample = cache.fileFractions(info)
    doAssert sample == @[0.0, 2.0 / 3.0]
    sample[0] = 9
    cache.captureFiles(pm)
    doAssert cache.fileFractions(info) == @[0.0, 2.0 / 3.0]

echo "PASS: exact verified file samples, compact cross-word ranges and cache invalidation"

block pausedMagnet:
  bridgeResetForTest()
  let uri = "magnet:?xt=urn:btih:0123456789012345678901234567890123456789"
  let priorities = @["sequential", "skip", "normal", "high"]
  discard registerTorrent("test", "", true, priorities, magnetUri = uri)
  let snapshot = parseJson(buildSessionJson())
  bridgeResetForTest()
  restoreSessionFromJson(snapshot)
  doAssert gTorrents.len == 1 and gTorrents[0].paused
  let cmd = startCommand(gTorrents[0], resume = true)
  doAssert cmd.kind == cmdAddTorrentMagnet and cmd.text == uri
  doAssert cmd.priorities == priorities
  let id = gTorrents[0].id
  discard injectEvent(gRuntime, UiEvent(kind: uiClientReady, torrentId: id))
  discard injectEvent(gRuntime, UiEvent(kind: uiRechecking, torrentId: id))
  discard injectEvent(gRuntime, UiEvent(kind: uiRechecked, torrentId: id,
    boolParam: false, intParam: 2, floatParam: 0.5))
  discard processUiEvents()
  doAssert gTorrents[0].filePriorities == priorities
  doAssert gTorrents[0].status == tsDownloading and gTorrents[0].progress == 0.5

echo "PASS: file progress, priority persistence, magnet resume and recheck"

proc sendAction(tag: uint32, fields: openArray[PatchField] = [],
                capabilities = 0'u16): BridgeDispatchTestResult =
  issue(tag, fields, capabilities)

proc intField(id: uint16, value: int): PatchField =
  PatchField(fieldId: id, valueType: bridgeTypeInt64, payload: encodeInt64Bytes(value.int64))

proc strField(id: uint16, value: string): PatchField =
  PatchField(fieldId: id, valueType: bridgeTypeString, payload: bytesFromString(value))

block actionsAndSnapshots:
  ensureInit()
  bridgeResetForTest()
  # Keep the mailboxes in memory and inspect commands without executing effects.
  gEventLoopRunning = true
  gDirtyMask = 0
  let hash = repeat("ab", 20)
  let uri = "magnet:?xt=urn:btih:" & hash & "&dn=Example"
  let invalid = sendAction(3, [strField(9, "magnet:?xt=urn:btih:bad")])
  doAssert gShowAddTorrent and gTorrents.len == 0 and gCommandQueue.drainAll().len == 0
  doAssert invalid.diagnostics == "AddTorrentFromMagnet"
  let drop = sendAction(31, [strField(10, uri)])
  doAssert drop.diagnostics == "DropTorrentFile"
  doAssert gTorrents.len == 1 and gTorrents[0].name == "Example"
  doAssert gCommandQueue.drainAll()[0].kind == cmdAddTorrentMagnet
  let id = gSelectedTorrentId
  discard sendAction(3, [strField(9, "magnet:?xt=urn%3Abtih%3A" & hash.toUpperAscii)])
  doAssert gTorrents.len == 1 and gSelectedTorrentId == id
  doAssert gCommandQueue.drainAll().len == 0 and gShowAddTorrent
  doAssert gRuntime.duplicate != nil and gRuntime.duplicate.id == id
  discard sendAction(tagHideAddTorrent)
  doAssert gRuntime.duplicate == nil and not gShowAddTorrent
  gTorrents[0].downloadDir = "/tmp/example"
  gTorrents[0].fileInfo = @[(path: "one", length: 10'i64), (path: "two", length: 5'i64)]
  gTorrents[0].pieceMapData = repeat('3', 250_000)
  let finder = sendAction(29, [intField(37, id)])
  doAssert finder.diagnostics == "OpenInFinder" and finder.statePatch.len == 0
  let effects = gCommandQueue.drainAll()
  doAssert effects.len == 1 and effects[0].kind == cmdExecuteEffect
  doAssert effects[0].intParam == effOpenPath.ord and effects[0].text == "/tmp/example/Example"
  discard sendAction(28, [intField(37, id)])
  doAssert gCommandQueue.drainAll()[0].text == uri
  discard sendAction(30, [intField(37, id)])
  doAssert gCommandQueue.drainAll()[0].kind == cmdRecheckTorrent
  let files = sendAction(10, [intField(6, 1)])
  doAssert gFiles.len == 2 and files.statePatch.len < 1024
  let priority = sendAction(24, [intField(37, 1), strField(28, "skip")])
  doAssert gFiles[1].priority == "skip" and priority.statePatch.len < 1024
  let cmd = gCommandQueue.drainAll()[0]
  doAssert cmd.kind == cmdSetFilePriority and cmd.intParam == id and cmd.intParam2 == 1
  let pieces = sendAction(10, [intField(6, 4)])
  doAssert pieces.statePatch.len > 250_000 and gVisibleDetails.load() == dmPieceMap
  let overview = sendAction(10, [intField(6, 0)])
  # The initial disk diagnosis is available even before the first graph
  # sample. Switching tabs still clears the map without echoing any tiles.
  let activity = overview.stringValue(fldTransferActivity)
  doAssert activity.len in 1..160
  doAssert parseJson(activity)["diagnosis"].getStr == "Checking the existing files on disk."
  doAssert overview.statePatch.len - activity.len < 100 and gPieceMapData.len == 0
  discard injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    floatParam: 100, intParam2: 3, floatParam5: 0.4, floatParam6: 15))
  let progress = sendAction(0)
  doAssert progress.statePatch.len < 2048, $progress.statePatch.len
  doAssert gTorrents[0].downloadRate == 100 and progress.stringValue(fldPieceMapData).len == 0
  let visible = parseJson(progress.stringValue(fldTorrents))[0]
  for field in ["activeTimers", "introductionStats", "completionDestination", "webSourceStats"]:
    doAssert not visible.hasKey(field)
  discard injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
  discard sendAction(0)
  doAssert gStatusDownRate == 0 and gTorrents[0].peerCount == 0
  discard injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: id))
  discard sendAction(0)
  doAssert gSelectedTorrentId == -1 and gFiles.len == 0
  doAssert parseJson(gPendingSessionSave.drainAll()[^1].data)["torrents"].len == 0
  discard sendAction(32)
  doAssert gCommandQueue.drainAll()[0].kind == cmdShutdown
  gEventLoopRunning = false

echo "PASS: GUI command routing, duplicate magnets, visible detail patches and removal"

block firstFilesFrame:
  bridgeResetForTest()
  gEventLoopRunning = true
  gSelectedTorrentId = 7
  gTorrents.add TorrentState(id: 7, clientActive: true, status: tsDownloading, progress: 0.6,
    totalSize: 5, pieceLength: 2, pieceCount: 3, verifiedPieces: 2,
    fileInfo: @[(path: "one", length: 5'i64)])
  discard sendAction(10, [intField(6, 1)])
  doAssert gFiles.len == 1 and gFiles[0].progress == 0.6
  var large = gTorrents[0]
  large.fileProgress = @[0.1]  # from a previous visit
  large.pieceCount = 25_390
  large.pieceStrip = repeat('A', 768 * 3)
  large.progress = 0.121
  buildFileInfo(large)
  doAssert gFiles[0].progress == 0.121
  large.fileInfo.add (path: "two", length: 5'i64)
  large.fileProgress = @[]
  large.pieceCount = 768 * 3  # encoded length alone is not an exact map
  buildFileInfo(large)
  doAssert gFiles[0].progress == -1 and gFiles[1].progress == -1
  large.pieceCount = 3
  large.pieceLength = 4
  large.filePads = @[3'i64, 0'i64]
  large.pieceStrip = "356"
  large.fileInfo[1].length = 4
  buildFileInfo(large)
  doAssert gFiles[0].progress == 0.8 and gFiles[1].progress == 1
  discard sendAction(10, [intField(6, 0)])
  gTorrents[0] = TorrentState(id: 7, clientActive: true, status: tsDownloading,
    totalSize: 8, pieceLength: 4, pieceCount: 2, fileRevision: 1, verifiedPieces: 1,
    progress: 0.5, pieceStrip: "30", fileProgress: @[1.0, 0.0],
    fileInfo: @[(path: "a", length: 4'i64), (path: "b", length: 4'i64)])
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: 7, totalPieces: 2,
    floatParam6: 8, floatParam5: 0.5, intParam3: 1, pieceStrip: "06", fileRevision: 3,
    wantedProgress: 0.5, wantedRemaining: 4, wantedBytes: 8))
  discard sendAction(0)
  doAssert gTorrents[0].fileProgress.len == 0
  discard sendAction(10, [intField(6, 1)])
  doAssert gFiles[0].progress == 0 and gFiles[1].progress == 1
  gEventLoopRunning = false

echo "PASS: first Files frame matches verified bytes and drops stale hidden-tab samples"

block trackerHistoryTransitions:
  let tc = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "demo",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  let url = "https://example.invalid/private/announce?token=hidden"
  tc.trackerRuntime[url] = TrackerRuntime(url: url, status: "working")
  var last: Table[string, string]
  doAssert tc.captureTrackers(last) == @[("example.invalid", "working")]
  doAssert tc.captureTrackers(last).len == 0
  tc.trackerRuntime[url].errorText = "timed out"
  doAssert tc.captureTrackers(last) == @[("example.invalid", "error")]
  tc.trackerRuntime[url].errorText = ""
  doAssert tc.captureTrackers(last) == @[("example.invalid", "working")]
  doAssert tc.trackerRuntime[url].url == url

block independentTrackerStats:
  bridgeResetForTest()
  let a = "https://a.invalid/announce"
  let b = "https://b.invalid/announce"
  buildTrackerInfo(TorrentState(announceUrls: @[a,b], hasTrackerResponse: true,
    clientActive: true, seedCount: 9))
  doAssert gTrackers.len == 2
  for row in gTrackers:
    doAssert row.status == "pending" and row.seeders == -1 and row.completed == -1
  let info = TorrentInfo(name: "demo", totalLength: 4, pieceLength: 4,
    pieces: repeat('x', 20), files: @[FileEntry(path: "a", length: 4)])
  let tc = newTorrentClient(TorrentMetainfo(info: info, announce: a, announceList: @[@[b,a]]))
  tc.trackerRuntime[a] = TrackerRuntime(url: a, status: "working", seeders: 0,
    leechers: 2, lastAnnounce: 1, nextAnnounce: 121)
  let rows = snapshotTrackers(tc, false)
  # The legacy URL comes second in the list. Its counts must follow its row.
  doAssert rows.len == 2 and rows[0].url == b and rows[1].url == a
  doAssert rows[1].seeders == 0 and rows[1].leechers == 2 and rows[1].completed == -1
  doAssert rows[0].seeders == -1 and rows[0].leechers == -1
  tc.trackerRuntime[a].lastScrape = 2
  tc.trackerRuntime[a].status = "updating"
  let updating = snapshotTrackers(tc, false)
  doAssert updating[1].completed == 0 and updating[1].nextAnnounce == 0
  doAssert snapshotTrackers(tc, true)[0].status == "disabled"
  when declared(restoreTrackers):
    doAssert tc.replaceTrackers(@[@[b]])
    let replaced = snapshotTrackers(tc, false)
    doAssert replaced.len == 1 and replaced[0].url == b
    doAssert tc.restoreTrackers()
    doAssert snapshotTrackers(tc, false) == updating

block trackerTierPrecedence:
  let a = "https://a.invalid/announce"
  let b = "https://b.invalid/announce"
  let legacy = "https://legacy.invalid/announce"
  let root = createTempDir("swell-tiers-", "")
  defer: removeDir(root)
  var cmd = BridgeCommand(kind: cmdAddTorrentFile, text: root / "tiered.torrent", intParam: 42)
  cmd.config.downloadDir = root
  proc field(s: string): string = $s.len & ":" & s
  let header = "d8:announce" & field(legacy)
  let tiers = "13:announce-listll" & field(b) & field(b) & "el" & field(a) & field(b) & "ee"
  let info = "4:infod6:lengthi4e4:name4:demo12:piece lengthi4e6:pieces20:" & repeat('x', 20) & "ee"
  writeFile(cmd.text, header & tiers & info)
  let source = prepareSource(cmd)
  doAssert source.meta.announce == b and readFile(cmd.text) == header & tiers & info
  for update in [inspectPaused(cmd), metadataEvent(42, source.meta[], uiClientReady)]:
    doAssert update.trackerTiers == @[@[b], @[a]]
    doAssert update.announceUrls == @[b, a] and update.intParam2 == 2
  let tc = newTorrentClient(source.meta[])
  let rows = snapshotTrackers(tc, false)
  doAssert rows.len == 2 and rows[0].url == b and rows[1].url == a
  doAssert tc.replaceTrackers(@[@[legacy]])
  doAssert snapshotTrackers(tc, false)[0].url == legacy
  doAssert tc.restoreTrackers() and snapshotTrackers(tc, false) == rows
  tc.stop()
  writeFile(cmd.text, header & info)
  let fallback = inspectPaused(cmd)
  doAssert fallback.trackerTiers == @[@[legacy]] and fallback.announceUrls == @[legacy]
  doAssert prepareSource(cmd).meta.announce == legacy
  echo "PASS: active and paused tracker lists, counts, legacy fallback and manual restore agree"

block clientSnapshots:
  # Feed real client events through the CPS drain without starting any sockets.
  let info = TorrentInfo(name: "demo", totalLength: 6, pieceLength: 4,
    pieces: repeat('x', 40), files: @[FileEntry(path: "a", length: 3),
                                     FileEntry(path: "b", length: 3)])
  let tc = newTorrentClient(TorrentMetainfo(info: info, announce: "http://example.invalid"))
  tc.restorePriorities(@["high", "skip"])
  tc.pieceMgr.pieces[0].state = psVerified
  tc.pieceMgr.verifiedCount = 1
  tc.pieceMgr.downloaded = 4
  when compiles(tc.initialCheckComplete):
    doAssert pauseSnapshot(7, tc).pieceMapData.len == 0
    gClients[7] = tc
    doAssert tc.events.trySend(ClientEvent(kind: cekProgress))
    doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
    runCps(drainClientEvents(7, tc))
    let incomplete = gEventQueue.drainAll()
    doAssert incomplete.len == 2 and incomplete[0].totalPieces == 0
    doAssert incomplete[0].intParam3 == 0 and not incomplete[0].transfer.valid
    doAssert not incomplete[1].transfer.valid
    tc.initialCheckComplete = true
  let paused = pauseSnapshot(7, tc)
  doAssert paused.pieceMapData == "30" and paused.filePriorities == @["high", "skip"]
  doAssert paused.pieceStrip == "30" and paused.recentChecks == ""
  doAssert paused.fileProgress == @[1.0, 1.0 / 3.0]
  gClients[7] = tc
  var conflict = false
  try:
    checkActiveTransfer(8, info.infoHash)
  except ValueError:
    conflict = true
  doAssert conflict
  for tab in 0..4:
    gSelectedTorrentIdAtomic.store(7)
    gVisibleDetails.store(detailMask(tab))
    doAssert tc.events.trySend(ClientEvent(kind: cekPieceVerified, pieceIndex: 0,
      pieceState: psVerified))
    doAssert tc.events.trySend(ClientEvent(kind: cekProgress, completedPieces: 1))
    doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
    runCps(drainClientEvents(7, tc))
    let events = gEventQueue.drainAll()
    doAssert events.len == 2 and events[0].kind == uiProgress and events[1].kind == uiStopped
    let sample = events[0]
    doAssert sample.floatParam5 == 4.0 / 6.0 and sample.snapshotMask == detailMask(tab)
    doAssert (sample.fileProgress.len > 0) == (tab == 1)
    doAssert (sample.trackerSnapshot.len > 0) == (tab == 3)
    doAssert (sample.pieceMapData.len > 0) == (tab == 4)
    doAssert sample.pieceStrip == "30" and sample.recentChecks == ""
    doAssert events[1].pieceStrip == "30" and events[1].recentChecks == ""
  gClients.del(7)

echo "PASS: active tab snapshots, piece event batching and paused data"

block openingPieceMap:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let id = registerTorrent("demo", "", false, @[], torrentPath = "demo.torrent")
  template row: untyped = gTorrents[0]
  doAssert gCommandQueue.drainAll()[0].kind == cmdResumeTorrent
  row.openingSource = false
  row.pieceCount = 4
  row.pieceStrip = "3006"
  row.pieceMapData = "0000"
  proc show(tab: int) =
    discard sendAction(tagSetDetailTab, [intField(fldSelectedTorrentId, id),
      intField(fldDetailTab, tab)])
  show(4)
  doAssert gPieceMapData == "3006"
  let overlay = gCommandQueue.drainAll()
  doAssert overlay.len == 1 and overlay[0].kind == cmdReadPieceMap and overlay[0].intParam == id
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPieceMap, torrentId: id,
    pieceMapData: "3016", requests: "2:1:0:1"))
  discard sendAction(tagPoll)
  doAssert gPieceMapData == "3016" and row.pieceStrip == gPieceMapData
  show(0)
  # A 2304-piece torrent is precisely the byte length of a compressed
  # strip. Never interpret those densities as full-resolution cells.
  const count = 2304
  let info = TorrentInfo(name: "demo", totalLength: count, pieceLength: 1,
    pieces: repeat('x', count * 20), files: @[FileEntry(path: "demo", length: count)])
  let tc = newTorrentClient(TorrentMetainfo(info: info))
  when compiles(tc.initialCheckComplete): tc.initialCheckComplete = true
  gClients[id] = tc
  defer: gClients.del(id)
  doAssert tc.pieceMgr.receiveBlock(count - 1, 0, "x")
  let states = snapshotPieces(tc.pieceMgr)
  let strip = stripFromMap(states)
  doAssert strip.len == count and strip != states
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    totalPieces: count, floatParam6: count, pieceStrip: strip))
  discard sendAction(tagPoll)
  doAssert row.pieceStrip == strip and row.pieceMapData == ""
  show(4)
  let requests = gCommandQueue.drainAll()
  doAssert requests.len == 1 and requests[0].kind == cmdReadPieceMap
  doAssert requests[0].intParam == id and gPieceMapData == ""
  tc.availability[^1] = 4
  runCps(readVisiblePieces(id, tc))
  let firstMap = sendAction(tagPoll)
  doAssert gPieceMapData == states and gPieceMapData[^1] == '2'
  let live = repeat('A', count - 1) & "E"
  doAssert firstMap.stringValue(fldPieceAvailability) == live
  # A queued progress event can arrive after the direct read. Its older
  # count and state snapshots must not replace the first frame.
  doAssert row.mapCapturedAt > 1
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    totalPieces: count, floatParam6: count, pieceStrip: strip, snapshotMask: dmPieceMap,
    mapCapturedAt: row.mapCapturedAt - 1, pieceMapData: repeat('0', count),
    availability: repeat('B', count)))
  discard sendAction(tagPoll)
  doAssert row.availability == live and gPieceMapData == states
  # A late discovery heartbeat has no verified layout to publish.
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    snapshotMask: dmPieceMap))
  discard sendAction(tagPoll)
  doAssert row.availability == live and gPieceMapData == states
  show(0)
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    totalPieces: count, floatParam6: count, pieceStrip: strip, pieceMapData: states))
  discard sendAction(tagPoll)
  doAssert row.availability == live
  let reopened = sendAction(tagSetDetailTab, [intField(fldDetailTab, 4)])
  doAssert reopened.stringValue(fldPieceAvailability) == live
  doAssert gCommandQueue.drainAll()[0].kind == cmdReadPieceMap
  # The local piece revision did not change. The swarm still can.
  tc.availability[^1] = 2
  runCps(readVisiblePieces(id, tc))
  let refreshed = sendAction(tagPoll)
  doAssert refreshed.stringValue(fldPieceAvailability) == repeat('A', count - 1) & "C"
  doAssert refreshed.stringValue(fldPieceMapData) == ""
  show(0)
  runCps(readVisiblePieces(id, tc))
  doAssert gEventQueue.drainAll().len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPieceMap, torrentId: id,
    pieceMapData: repeat('3', count)))
  discard sendAction(tagPoll)
  doAssert gPieceMapData == "" and row.pieceMapData == states
  echo "PASS: exact strips open immediately and larger grids request the selected client only"

when declared(pieceRevision) and declared(restoreVerifiedPiece):
  block runningMaps:
    bridgeResetForTest()
    gEventLoopRunning = true
    defer: gEventLoopRunning = false
    const count = 25_390
    let info = TorrentInfo(name: "switch", totalLength: count, pieceLength: 1,
      pieces: repeat('x', count * 20), files: @[FileEntry(path: "switch", length: count)])
    let tc = newTorrentClient(TorrentMetainfo(info: info))
    when compiles(tc.initialCheckComplete): tc.initialCheckComplete = true
    let pm = tc.pieceMgr
    var cache: PieceMapCache
    pm.restoreVerifiedPiece(10)
    var first = cache.sampleMap(pm, 4, false)
    doAssert first == snapshotPieces(pm)
    first[10] = '0'
    doAssert cache.sampleMap(pm, 4, false)[10] == '3'
    let other = newPieceManager(info)
    other.restoreVerifiedPiece(11)
    doAssert other.pieceRevision == pm.pieceRevision
    doAssert cache.sampleMap(other, 4, false) == snapshotPieces(other)
    other.resetPiece(11)
    other.restoreVerifiedPiece(12)
    doAssert cache.sampleMap(other, 4, false) == snapshotPieces(other)
    doAssert cache.sampleMap(pm, 100, false).len == 0
    doAssert cache.sampleMap(pm, 100, true) == snapshotPieces(pm)

    let id = registerTorrent("switch", "", false, @[], torrentPath = "switch.torrent")
    discard gCommandQueue.drainAll()
    gTorrents[0].openingSource = false
    gTorrents[0].pieceCount = count
    gSelectedTorrentIdAtomic.store(-1)
    gClients[id] = tc
    defer: gClients.del(id)
    doAssert tc.events.trySend(ClientEvent(kind: cekProgress))
    doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
    runCps(drainClientEvents(id, tc))
    var samples = gEventQueue.drainAll()
    doAssert samples.len == 2 and samples[0].snapshotMask == 0
    doAssert samples[0].pieceMapData == snapshotPieces(pm)
    doAssert samples[0].requests == "" and samples[0].availability == repeat('A', count)
    doAssert injectEvent(gRuntime, move samples[0])
    discard processUiEvents()
    gDirtyMask = 0
    let selection = issue(tagSelectTorrent, [input(fldSelectedTorrentId, id), input(fldDetailTab, 4)], 7)
    doAssert selection.stringValue(fldPieceMapData) == snapshotPieces(pm)
    doAssert selection.stringValue(fldPieceAvailability) == repeat('A', count)
    doAssert gCommandQueue.drainAll()[0].kind == cmdReadPieceMap
    proc publishMap(cells, availability, requests: string): BridgeDispatchTestResult =
      doAssert injectEvent(gRuntime, UiEvent(kind: uiPieceMap, torrentId: id,
        pieceMapData: cells, availability: availability, requests: requests))
      issue(tagPoll, [], 7)
    let states = snapshotPieces(pm)
    let copies = repeat('B', count)
    let counts = publishMap(states, copies, "")
    doAssert counts.stringValue(fldPieceAvailability) == copies
    doAssert counts.statePatch.len == count + 12
    let records = publishMap(states, copies, "7:1:0:4")
    doAssert records.stringValue(fldPieceRequests) == "7:1:0:4" and records.statePatch.len == 19
    let cleared = publishMap(states, copies, "")
    doAssert cleared.statePatch.len == 12 and gTorrents[0].requests.len == 0
    doAssert publishMap(states, copies, "").statePatch.len == 0
    issue(tagSelectTorrent, [input(fldSelectedTorrentId, -1)])
    discard publishMap(repeat('3', count), "", "7:1:0:4")
    doAssert gTorrents[0].pieceMapData == states and gTorrents[0].requests.len == 0
    echo "PASS: bounded exact maps, fresh first frames, independent deltas and late reply isolation"

block availabilityEncoding:
  const AvailabilityAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  doAssert encodeAvailability([]) == ""
  doAssert encodeAvailability([-1, 0, 1, 62]) == "AAB+"
  doAssert encodeAvailability([0, 63, 64, 65, 4095]) == ":AAA/BABB//"
  doAssert encodeAvailability([4096, 62, 63]) == ":BAAAA+AA/"
  for copies in [63, 64, 110, 4095, 4096, 262143, 262144, high(int32).int]:
    let text = encodeAvailability([copies, 1, 0])
    let width = (text.len - 1) div 3
    doAssert text[0] == ':' and width in 2..6 and text.len == 3 * width + 1
    var value = 0
    for i in 1..width: value = value * 64 + AvailabilityAlphabet.find(text[i])
    doAssert value == copies
  echo "PASS: exact peer copy counts in small and large swarms"

block pieceFileLayout:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  proc addLarge(name: string): int =
    let id = registerTorrent(name, "", false, @[], torrentPath = name & ".torrent")
    let ts = addr gTorrents[^1]
    ts.openingSource = false
    ts.pieceCount = 300
    ts.pieceLength = 4
    ts.totalSize = 900
    ts.pieceStrip = repeat('3', 300)
    for i in 0..<300:
      ts.fileInfo.add((path: name & "/\"item\"-" & $i, length: 3'i64))
      ts.filePads.add(if i < 299: 1'i64 else: 0'i64)
    id
  let a = addLarge("A")
  let b = addLarge("B")
  gDirtyMask = 0
  for id in [a, b, a]:
    let map = issue(tagSelectTorrent, [input(fldSelectedTorrentId, id), input(fldDetailTab, 4)], 7)
    doAssert map.statePatch.len < 512
    doAssert map.stringValue(fldFiles) == "[]" and map.stringValue(fldPieceLayout) == "pending"
    doAssert map.stringValue(fldPieceMapData) == repeat('3', 300)
    let reply = issue(tagReadPieceLayout, [], 7)
    let rows = parseJson(reply.stringValue(fldPieceLayout))
    doAssert rows.len == 300
    doAssert rows[0] == %*[3, 1, (if id == a: "A" else: "B") & "/\"item\"-0"]
    doAssert rows[299][1].getInt == 0
    doAssert reply.stringValue(fldPieceMapData).len == 0
    let fileTab = issue(tagSetDetailTab, [input(fldDetailTab, 1)], 7)
    let files = parseJson(fileTab.stringValue(fldFiles))
    doAssert files.len == 300 and files[0]["path"] == rows[0][2]
    doAssert files[0]["padLength"].getFloat == 1
    doAssert issue(tagReadPieceLayout, [], 7).statePatch.len == 0
  echo "PASS: large piece layouts are fetched only on inspection, preserving paths and padding"

block pauseAfterDownload:
  # Completion must stop the worker even if Swift is too busy to poll.
  # The worker may finish its tracker announce after the user quits.
  let info = TorrentInfo(name: "demo", totalLength: 8, pieceLength: 4,
    pieces: repeat('x', 40), files: @[FileEntry(path: "a", length: 4),
                                     FileEntry(path: "b", length: 4)])
  defer: gWorkerPauseAfterDownload = false
  for selectedOnly in [false, true]:
    when not declared(wantedComplete):
      if selectedOnly: continue
    for enabled in [false, true]:
      bridgeResetForTest()
      let priorities = @["normal", if selectedOnly: "skip" else: "normal"]
      let id = registerTorrent("demo", "", false, priorities, torrentPath = "demo.torrent")
      let tc = newTorrentClient(TorrentMetainfo(info: info))
      when compiles(tc.initialCheckComplete): tc.initialCheckComplete = true
      tc.pieceMgr.verifiedCount = if selectedOnly: 1 else: 2
      tc.pieceMgr.downloaded = tc.pieceMgr.verifiedCount * 4
      for i in 0 ..< tc.pieceMgr.verifiedCount:
        tc.pieceMgr.pieces[i].state = psVerified
      tc.restorePriorities(priorities)
      tc.state = if selectedOnly: csDownloading else: csSeeding
      gClients[id] = tc
      gWorkerPauseAfterDownload = enabled
      doAssert not tc.finishedDownload(cekStarted)
      doAssert not tc.finishedDownload(cekProgress)
      doAssert tc.events.trySend(ClientEvent(kind: cekPieceVerified,
        pieceIndex: tc.pieceMgr.verifiedCount - 1, pieceState: psVerified))
      if not selectedOnly: doAssert tc.events.trySend(ClientEvent(kind: cekCompleted))
      doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
      let drain = drainClientEvents(id, tc)
      runCps(drain)
      drain.read()
      let events = gEventQueue.drainAll()
      doAssert (tc.state == csStopping) == enabled
      doAssert events.len == (if selectedOnly: 0 else: 1) + (if enabled: 2 else: 1)
      if not selectedOnly:
        doAssert events[0].kind == uiCompleted and events[0].pieceStrip == "33"
      if enabled:
        doAssert events[^2].kind == uiAutoPausing and events[^1].kind == uiTorrentPaused
        for i in 0 ..< events.high: doAssert injectEvent(gRuntime, events[i])
        discard processUiEvents()
        doAssert gTorrents[0].pausePending and parseJson(buildSessionJson())["torrents"][0]["paused"].getBool
        doAssert injectEvent(gRuntime, events[^1])
        discard processUiEvents()
        doAssert gTorrents[0].paused and not gTorrents[0].pausePending
        doAssert gTorrents[0].status == tsPaused and gTorrents[0].errorText == ""
        doAssert gTorrents[0].verifiedPieces == tc.pieceMgr.verifiedCount
      else:
        doAssert events[^1].kind == uiStopped
      gClients.del(id)
echo "PASS: automatic pause on downloaded pieces, explicit seeding and durable shutdown intent"

block magnetProgress:
  bridgeResetForTest()
  let tc = newMagnetClient(default(array[20, byte]), @[])
  tc.state = csDownloading
  tc.metadataExchange.initFromSize(32768)
  discard tc.metadataExchange.receivePiece(0, repeat('x', 16384))
  gClients[9] = tc
  doAssert tc.events.trySend(ClientEvent(kind: cekInfo, errMsg: "DHT diagnostic"))
  doAssert tc.events.trySend(ClientEvent(kind: cekProgress))
  doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
  runCps(drainClientEvents(9, tc))
  let events = gEventQueue.drainAll()
  doAssert events.len == 2 and events[0].kind == uiProgress
  doAssert events[0].protocol.metadataReceived == 1
  doAssert events[0].protocol.metadataPieces == 2
  doAssert events[0].totalPieces == 0 and events[0].floatParam5 == 0
  gClients.del(9)
echo "PASS: magnet metadata progress stays separate from verified pieces"

block committedSettings:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let old = getTempDir() / "previous"
  let newPath = getTempDir() / "new"
  gDownloadDir = old
  let id = registerTorrent("existing", "", true, @[], torrentPath = "file.torrent")
  let draft = [strField(fldDownloadDir, newPath), strField(fldMaxPeers, "42"),
    PatchField(fieldId: fldPauseAfterDownload, valueType: bridgeTypeBool, payload: @[1'u8])]
  discard sendAction(tagShowSettings)
  discard sendAction(tagHideSettings, draft)
  discard sendAction(tagSetDetailTab, draft)
  doAssert gDownloadDir == old and gMaxPeers == NewLibraryDefaults.peers
  doAssert not gRuntime.pauseAfterDownload
  discard sendAction(tagSaveSettings, [draft[0], draft[2], strField(fldListenPort, "65536")])
  doAssert gShowSettings and gRuntime.settingsError.len > 0
  doAssert gDownloadDir == old and gListenPort == "6881"
  doAssert not gRuntime.pauseAfterDownload
  doAssert gCommandQueue.drainAll().len == 0
  discard sendAction(tagSaveSettings, draft)
  doAssert not gShowSettings and gRuntime.settingsError.len == 0
  doAssert gDownloadDir == newPath and gMaxPeers == "42"
  let savedSettings = gCommandQueue.drainAll()
  doAssert savedSettings.len == 1 and savedSettings[0].config.maxPeers == 42
  doAssert savedSettings[0].config.downloadDir == newPath
  doAssert savedSettings[0].pauseAfterDownload and gRuntime.pauseAfterDownload
  discard sendAction(tagResumeTorrent, [intField(fldActionTorrentId, id)])
  let cmd = gCommandQueue.drainAll()[0]
  doAssert cmd.config.downloadDir == old and cmd.config.maxPeers == 42
  let saved = parseJson(buildSessionJson())
  doAssert saved["settings"]["downloadDir"].getStr == newPath
  doAssert saved["torrents"][0]["downloadDir"].getStr == old
  bridgeResetForTest()
  restoreSessionFromJson(saved)
  doAssert gRuntime.pauseAfterDownload
  doAssert gCommandQueue.drainAll()[0].config.downloadDir == old
  doAssert gDownloadDir == newPath
  doAssert folderProblem("relative").len > 0
  doAssert folderProblem("/Volumes/cps-missing-" & $getCurrentProcessId() & "/data").len > 0
  for bad in ["NaN", "inf", "1e90", "-1", "0.00000000001"]:
    gDownloadBandwidth = bad
    doAssert validateSettings().len > 0 and parseBandwidth(bad, "MiB") == 0

echo "PASS: settings rollback, per-transfer paths, detached drives and rate validation"

block routerDiagnostic:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let prefs = settingsJson()
  let draft = [PatchField(fieldId: fldPortMappingEnabled, valueType: bridgeTypeBool, payload: @[0'u8])]
  let request = sendAction(tagCheckRouter, draft)
  doAssert tagCheckRouter == 36 and request.diagnostics == "CheckRouter"
  doAssert gRuntime.routerCheck == "Checking…" and settingsJson() == prefs
  discard sendAction(tagCheckRouter, draft)
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdCheckRouter
  var active: ref MappingStatus
  new(active)
  active[] = MappingStatus(protocol: "NAT-PMP", tcp: "6881 → 49000", udp: "Failed",
    detail: "UDP mapping failed", active: 1)
  doAssert injectEvent(gRuntime, UiEvent(kind: uiNatStatus, mapping: active))
  doAssert injectEvent(gRuntime, UiEvent(kind: uiRouterCheck, text: "Router responded"))
  let report = sendAction(tagPoll)
  var frame = newSeq[byte](4) & report.statePatch
  var mapping: Table[uint16, string]
  for field in decodeRequestFields(addr frame[0], frame.len.uint32):
    if field.fieldId in 54'u16..57'u16:
      mapping[field.fieldId] = decodeStringBytes(field.payload)
  doAssert mapping[54] == "UDP mapping failed" and mapping[55] == "6881 → 49000"
  doAssert mapping[56] == "Failed" and mapping[57] == "Router responded"
  doAssert not gRuntime.mapping.forwarded and settingsJson() == prefs
  echo "PASS: router check coalesces actions and preserves drafts and active mapping details"

block livePortMappingSettings:
  bridgeResetForTest()
  # Capture the commands instead of starting network discovery.
  gEventLoopRunning = true
  defer:
    gEventLoopRunning = false
    gClients.clear()
    gNatMgr = nil
  # The saved default can be a removable drive that is currently unplugged.
  gDownloadDir = "/Volumes/cps-missing-" & $getCurrentProcessId() & "/data"
  let off = PatchField(fieldId: fldPortMappingEnabled, valueType: bridgeTypeBool, payload: @[0'u8])
  let on = PatchField(fieldId: fldPortMappingEnabled, valueType: bridgeTypeBool, payload: @[1'u8])
  discard sendAction(tagSaveSettings, [off, strField(fldListenPort, "65536")])
  doAssert gRuntime.portMappingEnabled and gCommandQueue.drainAll().len == 0
  discard sendAction(tagSaveSettings, [off])
  let disable = gCommandQueue.drainAll()
  doAssert disable.len == 1 and disable[0].kind == cmdSaveSettings
  doAssert not disable[0].portMappingEnabled and not gRuntime.portMappingEnabled
  doAssert not parseJson(buildSessionJson())["settings"]["portMappingEnabled"].getBool

  let original = NatManager(protocol: npNatPmp)
  let independent = NatManager(protocol: npPcp)
  gNatMgr = original
  let running = TorrentClient(config: ClientConfig(sharedNatMgr: original), natMgr: original)
  let starting = TorrentClient(config: ClientConfig(sharedNatMgr: original))
  let other = TorrentClient(config: ClientConfig(sharedNatMgr: independent), natMgr: independent)
  gClients[1] = running
  gClients[2] = starting
  gClients[3] = other
  let disabled = NatManager(protocol: npNone)
  attachPortMapping(disabled)
  doAssert buildConfig(configSnapshot(), privateTorrent = true).sharedNatMgr == disabled
  for tc in [running, starting]:
    doAssert tc.natMgr == disabled and tc.config.sharedNatMgr == disabled
  discard sendAction(tagSaveSettings, [on])
  let enable = gCommandQueue.drainAll()
  doAssert enable.len == 1 and enable[0].kind == cmdSaveSettings
  doAssert enable[0].portMappingEnabled and gRuntime.portMappingEnabled
  let replacement = NatManager(protocol: npUpnpIgd)
  attachPortMapping(replacement)
  doAssert buildConfig(configSnapshot(), privateTorrent = true).sharedNatMgr == replacement
  for tc in [running, starting]:
    doAssert tc.natMgr == replacement and tc.config.sharedNatMgr == replacement
  doAssert other.natMgr == independent and other.config.sharedNatMgr == independent
  echo "PASS: accepted Auto-NAT changes reach active, starting and future shared clients only"

block effectiveHolepunch:
  bridgeResetForTest()
  gLsdEnabled = false
  gHolepunchEnabled = true
  gUtpEnabled = false
  doAssert not configSnapshot().enableHolepunch
  doAssert settingsJson()["holepunchEnabled"].getBool
  gUtpEnabled = true
  let prefs = configSnapshot()
  doAssert prefs.enableHolepunch
  doAssert gSharedUtpMgr == nil
  doAssert not buildConfig(prefs).enableHolepunch
  doAssert not buildConfig(prefs, privateTorrent = true).enableHolepunch
  echo "PASS: inactive uTP prevents advertising hole punching without losing the preference"

when declared(storageVolumeId):
  block destinationIdentity:
    bridgeResetForTest()
    gEventLoopRunning = true
    defer: gEventLoopRunning = false
    gDownloadDir = getTempDir() / "data"
    let id = registerTorrent("example", "", true, @[], torrentPath = "missing.torrent")
    let volume = repeat("AB", 16)
    doAssert injectEvent(gRuntime, UiEvent(kind: uiClientReady, torrentId: id,
      volumeId: volume, downloadDir: gDownloadDir))
    doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
    discard processUiEvents()
    let saved = parseJson(buildSessionJson())
    doAssert saved["settings"]["volumeId"].getStr == volume
    doAssert saved["torrents"][0]["volumeId"].getStr == volume
    bridgeResetForTest()
    restoreSessionFromJson(saved)
    let resume = startCommand(gTorrents[0], true)
    doAssert resume.config.expectedVolumeId == volume
    try:
      discard prepareSource(resume)
      doAssert false, "Cannot resume on a drive without a matching identifier"
    except StorageError as err:
      doAssert "original drive" in err.msg
    discard registerTorrent("second", "", true, @[], torrentPath = "two.torrent")
    doAssert gTorrents[^1].volumeId == volume
    discard registerTorrent("third", "", true, @[], torrentPath = "three.torrent",
      downloadDir = getTempDir() / "elsewhere")
    doAssert gTorrents[^1].volumeId.len == 0
    discard sendAction(tagSaveSettings, [strField(fldDownloadDir, getTempDir())])
    doAssert gRuntime.defaultVolumeId.len == 0 and gTorrents[0].volumeId == volume
    doAssert not settingsJson().hasKey("volumeId")
    gLsdEnabled = false
    let a = buildConfig(configSnapshot())
    let b = buildConfig(configSnapshot())
    when declared(newDownloadDestinations):
      doAssert a.sharedDestinations != nil and a.sharedDestinations == b.sharedDestinations
  echo "PASS: saved drive identity, changed default, and wrong drive rejection"

block selectionAndRecheck:
  bridgeResetForTest()
  let id = registerTorrent("selection", "", true, @[], torrentPath = "paused.torrent")
  gTorrents[0].paused = false
  gTorrents[0].status = tsDownloading
  proc sample(id: int, fraction, wanted, remaining: float) =
    doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
      floatParam: 2, floatParam5: fraction,
      transfer: TransferSample(valid: true, received: 500, stored: 100 * fraction),
      totalPieces: 10, floatParam6: 100, wantedBytes: wanted, wantedRemaining: remaining))
    discard processUiEvents()
  sample(id, 0.6, 60, 0)
  doAssert gTorrents[0].status == tsSelected and gTorrents[0].eta.len == 0
  sample(id, 0.6, 0, 0)
  doAssert gTorrents[0].status == tsIdle
  sample(id, 1, 100, 0)
  doAssert gTorrents[0].status == tsSeeding and gTorrents[0].completedDate.len > 0
  sample(id, 0.6, 100, 40)
  doAssert gTorrents[0].status == tsDownloading and gTorrents[0].eta == "20s"
  doAssert gTorrents[0].completedDate.len == 0
  doAssert formatPercent(15564 / 15566) == "99.9%" and formatEta(1, 5) == "1s"
  doAssert injectEvent(gRuntime, UiEvent(kind: uiRechecking, torrentId: id))
  sample(id, 1, 100, 0)
  doAssert gTorrents[0].status == tsChecking
  doAssert injectEvent(gRuntime, UiEvent(kind: uiCheckProgress, torrentId: id,
    intParam: 3, totalPieces: 10))
  discard processUiEvents()
  doAssert gTorrents[0].scan == (3, 10) and gTorrents[0].progress == 1
  doAssert injectEvent(gRuntime, UiEvent(kind: uiRechecked, torrentId: id,
    pieceMapData: "3333330000", pieceStrip: "3333330000", floatParam: 0.6, intParam: 6,
    wantedBytes: 60, wantedRemaining: 0, fileProgress: @[1.0, 0.2]))
  discard processUiEvents()
  doAssert gTorrents[0].status == tsSelected and gTorrents[0].fileProgress == @[1.0, 0.2]
  doAssert gTorrents[0].pieceMapData == "3333330000"
  doAssert gTorrents[0].pieceStrip == "3333330000" and gTorrents[0].recentChecks == ""
  doAssert gTorrents[0].scan == (0, 0)
  doAssert injectEvent(gRuntime, UiEvent(kind: uiCheckProgress, torrentId: id,
    intParam: 8, totalPieces: 10))
  discard processUiEvents()
  doAssert gTorrents[0].status == tsSelected and gTorrents[0].scan == (0, 0)

block deliveredFileLayout:
  # File names move out of the event before priority sizing and the Pieces
  # tab's extra file update, for both startup and late magnet metadata.
  let files = @[(path: "one", length: 4'i64), (path: "two", length: 8'i64)]
  for kind in [uiClientReady, uiPausedMetadata, uiProgress]:
    bridgeResetForTest()
    let id = registerTorrent("layout", "", true, @[])
    if kind != uiPausedMetadata:
      gTorrents[0].paused = false
      gTorrents[0].status = tsDownloading
    gSelectedTorrentId = id
    gDetailTab = 4
    gDirtyMask = 0
    let priorities = if kind == uiProgress: @["high", "skip"] else: @["high"]
    doAssert injectEvent(gRuntime, UiEvent(kind: kind, torrentId: id,
      text2: "layout", text3: repeat('e', 40), intParam: 3, totalPieces: 3,
      pieceLength: 4, floatParam: 12, floatParam6: 12, wantedBytes: 12,
      wantedRemaining: 12, fileInfo: files, filePriorities: priorities))
    doAssert processUiEvents().selectedTorrentAffected
    doAssert gTorrents[0].fileInfo == files
    doAssert (gDirtyMask and dmFiles) != 0
    if kind == uiProgress:
      doAssert gTorrents[0].filePriorities == priorities
    else:
      doAssert gTorrents[0].filePriorities == @["high", "normal"]

block magnetDiskCheck:
  bridgeResetForTest()
  let id = registerTorrent("magnet", "", true, @[])
  gTorrents[0].paused = false
  gTorrents[0].status = tsDownloading
  doAssert injectEvent(gRuntime, UiEvent(kind: uiCheckProgress, torrentId: id,
    intParam: 4, totalPieces: 10))
  discard processUiEvents()
  doAssert gTorrents[0].status == tsChecking and gTorrents[0].pieceCount == 0
  doAssert gTorrents[0].scan == (4, 10) and gTorrents[0].verifiedPieces == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    totalPieces: 10, intParam3: 7, floatParam5: 0.7, wantedBytes: 100, wantedRemaining: 30))
  discard processUiEvents()
  doAssert gTorrents[0].status == tsDownloading and gTorrents[0].scan == (0, 0)
  doAssert gTorrents[0].verifiedPieces == 7

echo "PASS: selected progress, ETA, recheck, and seeding transitions"

proc sampledPeer(rates: var PeerRates, peer: PeerConn, stamp: float): PeerSnapshotEntry =
  rates.beginSample(stamp)
  result = buildPeerSnapshotEntry(peer, 1)
  result.traffic = rates.samplePeer(peer.connGeneration, peer.bytesDownloaded,
                                   peer.bytesUploaded, peer.reconnectedAt > 0)
  rates.finishSample(1, 0)

block peerSamples:
  bridgeResetForTest()
  let id = registerTorrent("rates", "", true, @[])
  gTorrents[0].paused = false
  gTorrents[0].status = tsDownloading
  var rates: PeerRates
  let peer = PeerConn(ip: "127.0.0.1", port: 6881, connGeneration: 3, transport: ptUtp)
  proc pollPeers(id: int, time: float, downloaded: int64) =
    peer.bytesDownloaded = downloaded
    let row = sampledPeer(rates, peer, time)
    doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
      snapshotMask: dmPeers, peerSnapshotTime: time, intParam2: 1,
      protocol: ProtocolSnapshot(utpPeers: 1), liveDown: row.traffic.down,
      peerSnapshot: @[row]))
    discard processUiEvents()
    buildPeerInfoFromSnapshot(id)
    doAssert gTorrents[0].downloadRate == gPeers[0].downloadRate
  pollPeers(id, 1, 100)
  doAssert 'D' notin gPeers[0].flags
  pollPeers(id, 2, 400)
  let rate = gPeers[0].downloadRate
  doAssert rate > 0 and 'D' in gPeers[0].flags
  buildPeerInfoFromSnapshot(id)
  doAssert gPeers[0].downloadRate == rate and 'D' in gPeers[0].flags
  pollPeers(id, 3, 400)
  doAssert gPeers[0].downloadRate < rate and 'D' notin gPeers[0].flags
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
  discard processUiEvents()
  doAssert gTorrents[0].protocol.utpPeers == 0 and gPeerSnapshots.len == 0
  doAssert gTorrents[0].peerSnapshotTime == 0 and gTorrents[0].downloadRate == 0

echo "PASS: idle peer decay, stable redraws and final transport counts"

block peerPayloadState:
  bridgeResetForTest()
  let id = registerTorrent("peer states", "", true, @[])
  let peer = PeerConn(ip: "127.0.0.1", port: 6882, connGeneration: 1,
                      amInterested: true, peerInterested: true)
  let ts = findTorrentById(id)
  var rates: PeerRates
  template sample(time: float) =
    gPeerSnapshots[id] = @[sampledPeer(rates, peer, time)]
    ts.peerSnapshotTime = time
    buildPeerInfoFromSnapshot(id)
  sample(1.0)
  doAssert 'W' in gPeers[0].flags and 'G' in gPeers[0].flags
  doAssert 'D' notin gPeers[0].flags and 'U' notin gPeers[0].flags
  peer.pendingRequests = 3
  sample(2.0)
  doAssert 'Q' in gPeers[0].flags and "3 outstanding block requests" in gPeers[0].flagsTooltip
  peer.bytesDownloaded += 16_384
  peer.bytesUploaded += 16_384
  sample(3.0)
  doAssert 'D' in gPeers[0].flags and 'U' in gPeers[0].flags
  doAssert 'Q' notin gPeers[0].flags and 'G' notin gPeers[0].flags
  peer.pendingRequests = 0
  peer.amChoking = true
  peer.peerChoking = true
  sample(4.0)
  doAssert 'd' in gPeers[0].flags and 'u' in gPeers[0].flags
  doAssert gPeers[0].downloadRate > 0 and 'D' notin gPeers[0].flags
  inc peer.connGeneration
  peer.reconnectedAt = epochTime()
  peer.bytesUploaded += 16_384
  sample(5.0)
  doAssert gPeers[0].uploadRate == 0 and 'U' notin gPeers[0].flags
  echo "PASS: idle grants, requests and payload samples remain distinct across redraws and reconnects"

block peerRowChanges:
  bridgeResetForTest()
  let id = registerTorrent("peer changes", "", true, @[])
  let original = PeerSnapshotEntry(address: "192.0.2.1:6881", clientName: "Example",
    source: "DHT", connectionID: "one", transport: "uTP", flags: "H", flagsTooltip: "Hole punch")
  gPeerSnapshots[id] = @[original, original]
  buildPeerInfoFromSnapshot(id)
  var changes: seq[int]
  template refresh(expected: untyped) =
    changes.setLen(0)
    buildPeerInfoFromSnapshot(id, addr changes)
    doAssert changes == expected
  refresh(newSeq[int]())
  gPeerSnapshots[id][1].traffic = PeerTraffic(up: 512, sending: true)
  refresh(@[1])
  doAssert gPeers[1].flags == "HU" and "Sent payload" in gPeers[1].flagsTooltip
  refresh(newSeq[int]())
  gPeerSnapshots[id][1] = original
  refresh(@[1])
  doAssert gPeers[0] == gPeers[1] and gPeers[1].flagsTooltip == original.flagsTooltip
  gPeerSnapshots[id][0].connectionID = "two"
  refresh(@[0])
  doAssert gPeers[0].connectionID == "two" and gPeers[1].connectionID == "one"

block peerSourcePatch:
  bridgeResetForTest()
  gEventLoopRunning = true # Poll the in-memory mailbox without starting listeners.
  defer: gEventLoopRunning = false
  let id = registerTorrent("peer source", "", true, @[])
  gTorrents[0].paused = false
  gTorrents[0].status = tsDownloading
  discard sendAction(tagSetDetailTab, [intField(fldSelectedTorrentId, id), intField(fldDetailTab, 2)])
  doAssert gVisibleDetails.load() == dmPeers
  let peer = PeerConn(ip: "127.0.0.1", port: 6881, transport: ptUtp, source: srcIncoming,
                      pexHasHolepunch: true, bytesDownloaded: 1024, bytesUploaded: 512)
  # The listener sets direction when it accepts the socket. Route
  # attribution may change later without changing that direction.
  when compiles(peer.inbound): peer.inbound = true
  var rates: PeerRates
  proc pollPeer(sample: float): JsonNode =
    let row = sampledPeer(rates, peer, sample)
    let rateChanged = gTorrents[0].downloadRate != row.traffic.down or
                      gTorrents[0].uploadRate != row.traffic.up
    doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
      snapshotMask: dmPeers, peerSnapshotTime: sample, intParam2: 1,
      liveDown: row.traffic.down, liveUp: row.traffic.up,
      protocol: ProtocolSnapshot(utpPeers: 1), peerSnapshot: @[row]))
    var frame = newSeq[byte](4) & sendAction(tagPoll, capabilities = 3).statePatch
    for field in decodeRequestFields(addr frame[0], frame.len.uint32):
      if sample > 1 and not rateChanged: doAssert field.fieldId != fldTorrents
      if field.fieldId == fldPeers:
        doAssert field.fieldId == 4 and field.valueType == bridgeTypeJson
        let rows = parseJson(decodeStringBytes(field.payload))
        doAssert rows.len == 1
        result = rows[0]
    doAssert result != nil, "Visible peer update was omitted from the Swift patch"

  let incoming = pollPeer(1)
  doAssert incoming["source"].getStr == "Incoming" and 'H' in incoming["flags"].getStr
  doAssert "No matching relay introduction" in incoming["flagsTooltip"].getStr
  doAssert incoming["address"].getStr == "127.0.0.1:6881" and incoming["transport"].getStr == "uTP"
  # Confirmation wins even if the discovery label is still Incoming.
  when compiles(peer.pendingIntroductions):
    peer.introducedBy = "[::1]:6882"
  else: peer.source = srcHolepunch
  let punched = pollPeer(2)
  incoming["source"] = %"Holepunch"
  doAssert punched["inbound"].getBool and incoming["inbound"].getBool
  doAssert "Connected through a hole punch" in punched["flagsTooltip"].getStr
  incoming["flagsTooltip"] = punched["flagsTooltip"]
  doAssert punched == incoming
  peer.source = srcHolepunch
  peer.pexHasHolepunch = false
  let noFlag = pollPeer(3)
  doAssert noFlag["source"].getStr == "Holepunch" and 'H' notin noFlag["flags"].getStr
  when compiles(peer.relayedConnections):
    peer.source = srcIncoming
    when compiles(peer.introducedBy): peer.introducedBy = ""
    peer.transport = ptTcp
    peer.pexHasHolepunch = true
    let tcp = pollPeer(4)
    doAssert tcp["source"].getStr == "Incoming"
    doAssert "hole punching uses uTP" in tcp["flagsTooltip"].getStr
    peer.relayedConnections = 1
    peer.peerSupportsExtensions = true
    peer.extensions = newExtensionRegistry()
    peer.extensions.decodeExtHandshake("d1:md12:ut_holepunchi7e6:ut_pexi8ee1:v10:Relay teste")
    let idle = pollPeer(5)
    doAssert idle["source"].getStr == "Incoming"
    doAssert "Request queue limit" notin idle["flagsTooltip"].getStr
    peer.extensions.decodeExtHandshake("d4:reqqi125ee")
    peer.bytesDownloaded += 4096
    let relay = pollPeer(6)
    doAssert relay["transport"].getStr == "TCP" and relay["source"].getStr == "Incoming"
    doAssert 'D' in relay["flags"].getStr and relay["downloadRate"].getFloat > 0
    doAssert relay["client"].getStr == "Relay test"
    doAssert 'H' in relay["flags"].getStr and 'P' in relay["flags"].getStr
    doAssert "Peer exchange (ut_pex)" in relay["flagsTooltip"].getStr
    doAssert "Hole punching (ut_holepunch)" in relay["flagsTooltip"].getStr
    doAssert "Received payload" in relay["flagsTooltip"].getStr
    when compiles(peer.extensions.reqqAdvertised):
      doAssert "Request queue limit 125" in relay["flagsTooltip"].getStr
    doAssert peer.source == srcIncoming
    buildPeerInfoFromSnapshot(id)
    doAssert gPeers[0].source == "Incoming" and 'D' in gPeers[0].flags
    let stopped = pollPeer(7)
    doAssert stopped["source"].getStr == "Incoming" and stopped["downloadRate"].getFloat > 0
    peer.relayedConnections = 2
    peer.bytesUploaded += 8192
    let sender = pollPeer(8)
    doAssert sender["source"].getStr == "Incoming"
    doAssert 'U' in sender["flags"].getStr and sender["uploadRate"].getFloat > 0
    inc peer.connGeneration
    peer.reconnectedAt = epochTime()
    peer.bytesUploaded += 8192
    doAssert pollPeer(9)["source"].getStr == "Incoming"
    peer.transport = ptUtp
    peer.bytesUploaded += 8192
    doAssert pollPeer(10)["source"].getStr == "Incoming"
    peer.transport = ptTcp
    peer.source = srcDht
    peer.bytesUploaded += 8192
    peer.bytesDownloaded += 4096
    let outgoing = pollPeer(11)
    doAssert outgoing["source"].getStr == "DHT"
    doAssert 'D' in outgoing["flags"].getStr and 'U' in outgoing["flags"].getStr
  peer.remotePeerId = generatePeerId()
  for bad in ["", "\xFF", "one\ntwo", "    ", "a\u202eb", repeat("q", 257)]:
    peer.extensions.clientName = bad
    doAssert buildPeerSnapshotEntry(peer, 1).clientName == "NimCPS"
  peer.extensions.clientName = "  Client β 4.5  "
  doAssert buildPeerSnapshotEntry(peer, 1).clientName == "Client β 4.5"
  echo "PASS: peer patches distinguish holepunch capability from connection source"

block synchronizedTransferRows:
  privateAccess(TorrentClient)
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let id = registerTorrent("live", "", true, @[])
  discard registerTorrent("unrelated", "", true, @[])
  let tc = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "demo",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  let ts = addr gTorrents[0]
  ts.paused = false
  ts.clientActive = true
  ts.status = tsDownloading
  let tcp = newPeerConn("127.0.0.1", 6881, tc.metainfo.info.infoHash, tc.peerId, tc.peerEvents)
  let utp = newPeerConn("127.0.0.1", 6882, tc.metainfo.info.infoHash, tc.peerId, tc.peerEvents)
  for i, peer in [tcp, utp]:
    peer.state = psActive
    peer.connGeneration = uint32(i + 1)
    peer.transport = if i == 0: ptTcp else: ptUtp
    tc.peers[peer.cachedAddr] = peer
    tc.peerKeysCached.add(peer.cachedAddr)
  var rates: PeerRates
  var metrics: ActivityMetrics
  rates.beginSample(10)
  proc read(stamp: float, immediate = false, details = true): UiEvent =
    let rows = rates.readPeerCounters(tc, 1, details, not immediate, metrics, stamp)
    result = UiEvent(kind: if immediate: uiPeers else: uiProgress, torrentId: id,
      snapshotMask: if details: dmPeers else: 0'u32,
      floatParam: 111, floatParam2: 222, sampledAt: stamp,
      metrics: ActivityMetrics(available: not immediate))
    result.setPeerRead(rows, 1)
  proc publish(event: sink UiEvent): BridgeDispatchTestResult =
    doAssert injectEvent(gRuntime, move event)
    issue(tagPoll, [], 7)
  proc checkLive(count: int, web = 0.0) =
    var down = 0.0
    var up = 0.0
    for row in gPeers:
      down += row.downloadRate
      up += row.uploadRate
    doAssert gPeers.len == count and ts.peerCount == count
    doAssert ts.protocol.tcpPeers + ts.protocol.utpPeers == count
    doAssert ts.downloadRate == down + web and ts.uploadRate == up
    doAssert gStatusDownRate == ts.downloadRate and gStatusUpRate == ts.uploadRate
  # The first visible read must already include previous background traffic.
  tcp.bytesUploaded = 32768
  utp.bytesDownloaded = 16384
  discard publish(read(11, details = false))
  issue(tagSelectTorrent, [input(fldSelectedTorrentId, id), input(fldDetailTab, 2)], 7)
  discard gCommandQueue.drainAll()
  let first = publish(read(11.02, immediate = true))
  doAssert parseJson(first.stringValue(fldPeers)).len == 2
  checkLive(2)
  doAssert ts.uploadRate > 0 and ts.downloadRate > 0
  # Batch several samples and update only the selected library row. The
  # source counters for the chart intentionally have different values.
  tcp.bytesUploaded += 16384
  doAssert injectEvent(gRuntime, read(12))
  utp.bytesDownloaded += 65536
  let both = publish(read(13))
  let delta = parseJson(both.stringValue(fldTorrents, bridgeTypeIndexedUpdate))
  doAssert delta["indices"] == %*[0]
  doAssert delta["items"][0]["peerCount"].getInt == 2
  doAssert both.stringValue(fldPeers).len > 0
  checkLive(2)
  doAssert ts.history.samples[^1].down == 111 and ts.history.samples[^1].up == 222
  var late = read(14)
  tcp.state = psDisconnected
  let left = publish(read(14.1, immediate = true))
  doAssert parseJson(left.stringValue(fldPeers)).len == 1
  doAssert parseJson(left.stringValue(fldTorrents, bridgeTypeIndexedUpdate))["items"][0]["peerCount"].getInt == 1
  checkLive(1)
  doAssert ts.uploadRate == 0 and ts.protocol.tcpPeers == 0
  discard publish(move late)
  checkLive(1)
  doAssert ts.uploadRate == 0 and ts.protocol.tcpPeers == 0
  tc.webSeedBytes = 8192
  discard publish(read(15))
  doAssert rates.webRate > 0
  checkLive(1, rates.webRate)
  utp.state = psDisconnected
  let gone = publish(read(16))
  doAssert gone.stringValue(fldPeers) == "[]"
  checkLive(0, rates.webRate)
  doAssert rates.currentPeer(1) == PeerTraffic() and rates.currentPeer(2) == PeerTraffic()
  echo "PASS: same-sample sidebar and peer rates through tab reads, batches, churn and HTTP seeds"

block peerReadOnDemand:
  bridgeResetForTest()
  gEventLoopRunning = true
  let id = registerTorrent("peer read", "", true, @[])
  let tc = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "demo",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  gClients[id] = tc
  defer:
    gEventLoopRunning = false
    gClients.del(id)
  let ts = addr gTorrents[0]
  ts.paused = false
  ts.clientActive = true
  ts.status = tsDownloading
  ts.peerSnapshotTime = peerSampleTime() - 10
  gPeerSnapshots[id] = @[PeerSnapshotEntry(address: "stale")]
  let opened = issue(tagSelectTorrent, [input(fldSelectedTorrentId, id), input(fldDetailTab, 2)], 7)
  doAssert opened.stringValue(fldPeers) == "[]" and id notin gPeerSnapshots
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdReadPeers and commands[0].intParam == id
  runCps(readVisiblePeers(id, tc))
  issue(tagPoll, [], 7)
  doAssert id in gPeerSnapshots and ts.peerSnapshotTime > 0
  let sample = ts.peerSnapshotTime
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPeers, torrentId: id,
    peerSnapshotTime: sample - 1, peerSnapshot: @[PeerSnapshotEntry(address: "older")]))
  issue(tagPoll, [], 7)
  doAssert gPeerSnapshots[id].len == 0 and ts.peerSnapshotTime == sample
  issue(tagSetDetailTab, [input(fldDetailTab, 0)], 7)
  runCps(readVisiblePeers(id, tc))
  doAssert gEventQueue.drainAll().len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPeers, torrentId: id,
    peerSnapshotTime: sample + 1, peerSnapshot: @[PeerSnapshotEntry(address: "late")]))
  issue(tagPoll, [], 7)
  doAssert gPeerSnapshots[id].len == 0
  echo "PASS: immediate peer reads skip stale cached rows, superseded samples and hidden tabs"

block detailUpdates:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let id = registerTorrent("test", "", true, @[])
  var ts = addr gTorrents[0]
  ts.paused = false
  ts.status = tsDownloading
  ts.fileProgress = newSeq[float](300)
  for i in 0..<300:
    ts.fileInfo.add((path: "File " & $i, length: 10'i64))
    ts.filePads.add(if i == 115: 2'i64 else: 0'i64)
  let baseline = issue(tagSetDetailTab, [input(fldSelectedTorrentId, id), input(fldDetailTab, 1)], 7)
  doAssert parseJson(baseline.stringValue(fldFiles, bridgeTypeJson)).len == 300
  var progress = ts.fileProgress
  progress[115] = 0.25
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    snapshotMask: dmFiles, fileProgress: progress))
  let delta = issue(tagPoll, [], 7).stringValue(fldFiles, bridgeTypeIndexedUpdate)
  let patch = parseJson(delta)
  doAssert delta.len < 256 and patch["indices"] == %*[115] and patch["previousCount"].getInt == 300
  doAssert patch["items"][0]["progress"].getFloat == 0.25
  doAssert patch["items"][0]["padLength"].getFloat == 2
  progress[115] = 0.5
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    snapshotMask: dmFiles, fileProgress: progress))
  doAssert parseJson(issue(tagPoll).stringValue(fldFiles, bridgeTypeJson)).len == 300

  issue(tagSetDetailTab, [input(fldDetailTab, 2)], 7)
  proc pollPeers(entries: seq[PeerSnapshotEntry], sample: float): BridgeDispatchTestResult =
    doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id, snapshotMask: dmPeers,
      peerSnapshotTime: sample, peerSnapshot: entries, intParam2: entries.len))
    issue(tagPoll, [], 7)
  var entries = @[PeerSnapshotEntry(address: "peer1", source: "Incoming", transport: "TCP"),
                  PeerSnapshotEntry(address: "peer2", source: "Incoming", transport: "uTP")]
  doAssert parseJson(pollPeers(entries, 1).stringValue(fldPeers, bridgeTypeJson)).len == 2
  doAssert pollPeers(entries, 2).stringValue(fldPeers) == ""
  entries[1].source = "Holepunch"
  let via = parseJson(pollPeers(entries, 3).stringValue(fldPeers, bridgeTypeIndexedUpdate))
  doAssert via["indices"] == %*[1] and via["items"][0]["source"].getStr == "Holepunch"
  entries[0] = PeerSnapshotEntry(address: "new", source: "DHT", transport: "TCP")
  let replaced = parseJson(pollPeers(entries, 4).stringValue(fldPeers, bridgeTypeIndexedUpdate))
  doAssert replaced["indices"] == %*[0] and replaced["items"][0]["address"].getStr == "new"
  entries.setLen(1)
  doAssert parseJson(pollPeers(entries, 5).stringValue(fldPeers, bridgeTypeJson)).len == 1
  entries.setLen(0)
  doAssert pollPeers(entries, 6).stringValue(fldPeers, bridgeTypeJson) == "[]"
  doAssert pollPeers(entries, 7).stringValue(fldPeers) == ""
  echo "PASS: sparse Files and Peers updates, unchanged suppression and snapshot fallback"

block terminalAndMetadata:
  bridgeResetForTest()
  let tc = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "test",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  tc.state = csStopped
  gClients[30] = tc
  doAssert tc.events.trySend(ClientEvent(kind: cekError, errMsg: "Drive unavailable"))
  doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
  runCps(drainClientEvents(30, tc))
  let terminal = gEventQueue.drainAll()
  doAssert terminal.len == 2 and terminal[0].text == "Drive unavailable"
  doAssert terminal[1].kind == uiStopped and 30 notin gClients
  doAssert unpackVerifiedPieces(packVerifiedPieces("310203433"), 9) == "300003033"
  doAssert unpackVerifiedPieces("bad cache", 9) == ""
  let cmd = BridgeCommand(kind: cmdReadMetadata, text: "/Volumes/cps-missing-" &
    $getCurrentProcessId() & "/missing.torrent")
  let error = inspectPaused(cmd)
  doAssert error.kind == uiPausedMetadata and error.text.len > 0

echo "PASS: startup failure drain and offline verified piece cache"

block interruptedInitialScan:
  bridgeResetForTest()
  gEventLoopRunning = true
  let id = registerTorrent("resume", "", true, @[], torrentPath = "resume.torrent")
  let snapshot = packVerifiedPieces("30")
  let ts = addr gTorrents[0]
  ts.progress = 0.5
  ts.verifiedPieces = 1
  ts.verifiedSnapshot = snapshot
  ts.wantedProgress = 0.5
  ts.wantedRemaining = 4
  ts.wantedBytes = 8
  doAssert injectEvent(gRuntime, UiEvent(kind: uiClientReady, torrentId: id,
    text2: "resume", intParam: 2, pieceLength: 4, floatParam: 8,
    fileInfo: @[(path: "a", length: 8'i64)]))
  doAssert injectEvent(gRuntime, UiEvent(kind: uiCheckProgress, torrentId: id,
    intParam: 1, totalPieces: 2))
  discard processUiEvents()
  doAssert ts.status == tsChecking
  ts.pausePending = true
  doAssert parseJson(buildSessionJson())["torrents"][0]["verifiedSnapshot"].getStr == snapshot
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
  discard processUiEvents()
  doAssert ts.status == tsPaused and ts.progress == 0.5 and ts.verifiedPieces == 1
  doAssert ts.wantedProgress == 0.5 and ts.verifiedSnapshot == snapshot
  gSelectedTorrentId = id
  requestPausedMetadata()
  let requests = gCommandQueue.drainAll()
  doAssert requests.len == 1 and requests[0].kind == cmdReadMetadata
  doAssert requests[0].verifiedSnapshot == snapshot
  let saved = parseJson(buildSessionJson())
  bridgeResetForTest()
  restoreSessionFromJson(saved)
  doAssert gTorrents[0].pieceStrip == "30" and gTorrents[0].pieceMapData == ""
  gEventLoopRunning = false

echo "PASS: interrupting an initial scan retains the last complete piece map"

block malformedVerifiedSnapshot:
  bridgeResetForTest()
  # High bits after the one real piece are not canonical. A later metadata
  # read must not recover this value using a looser base64 decoder.
  doAssert restoreTorrentEntry(%*{"path": "one.torrent", "paused": true,
    "pieceCount": 1, "verifiedSnapshot": "gA=="})
  doAssert gTorrents[0].verifiedSnapshot == "" and gTorrents[0].pieceStrip == ""

block latePauseAfterQuit:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let id = registerTorrent("large", "", false, @[], torrentPath = "large.torrent")
  let other = registerTorrent("active", "", false, @[], torrentPath = "active.torrent")
  discard gCommandQueue.drainAll()
  const count = 1924
  let states = "3060" & repeat('0', count - 4)
  let snapshot = packVerifiedPieces(states)
  discard sendAction(tagPauseTorrent, [intField(fldActionTorrentId, id)])
  discard sendAction(tagAppShutdown)
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 2 and commands[0].kind == cmdPauseTorrent and commands[1].kind == cmdShutdown
  doAssert gTorrents[0].pausePending and gRuntime.shuttingDown
  for tid in [id, other]:
    doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: tid,
      pieceMapData: states, pieceStrip: stripFromMap(states), totalPieces: count,
      intParam3: 2, verifiedSnapshot: snapshot, floatParam: 2.0 / count,
      floatParam6: count, pieceLength: 1, wantedBytes: count, wantedRemaining: count - 2))
  saveFinalPauses()
  doAssert gCommandQueue.drainAll().len == 0
  let final = parseJson(gPendingSessionSave.drainAll()[^1].data)
  let paused = final["torrents"][0]
  doAssert paused["verifiedSnapshot"].getStr == snapshot and paused["paused"].getBool
  doAssert paused["verifiedPieces"].getInt == 2 and paused["pieceCount"].getInt == count
  doAssert not final["torrents"][1]["paused"].getBool
  doAssert not final["torrents"][1].hasKey("verifiedSnapshot")
  bridgeResetForTest()
  doAssert restoreTorrentEntry(paused)
  doAssert gTorrents[0].pieceStrip == stripFromMap("3030" & repeat('0', count - 4))
  doAssert gTorrents[0].recentChecks == ""
  echo "PASS: a late pause acknowledgement preserves saved regions on quit"

block magnetRediscovery:
  bridgeResetForTest()
  let hash = repeat("cd", 20)
  let id = registerTorrent("album", "", true, @[], infoHash = hash,
    magnetUri = "magnet:?xt=urn:btih:" & hash)
  let ts = addr gTorrents[0]
  ts.totalSize = 8
  ts.pieceCount = 2
  ts.verifiedPieces = 2
  ts.progress = 1
  ts.completedDate = "2024-01-01"
  proc row(): JsonNode =
    let patch = buildPatchBinary(false, dmTorrents)
    parseJson(decodeStringBytes(patch[12..^1]))[0]
  doAssert injectEvent(gRuntime, UiEvent(kind: uiClientReady, torrentId: id,
    text2: "Loading metadata…", text3: hash))
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id, intParam2: 3,
    protocol: ProtocolSnapshot(metadataReceived: 1, metadataPieces: 3)))
  discard processUiEvents()
  let waiting = row()
  doAssert waiting["state"].getStr == "downloading" and waiting["pieceCount"].getInt == 0
  doAssert waiting["verifiedPieces"].getInt == 0 and waiting["metadataReceived"].getInt == 1
  doAssert ts.name == "album" and ts.peerCount == 3 and ts.verifiedPieces == 2
  doAssert ts.progress == 1 and ts.completedDate == "2024-01-01"
  doAssert injectEvent(gRuntime, UiEvent(kind: uiCheckProgress, torrentId: id,
    intParam: 1, totalPieces: 2))
  discard processUiEvents()
  doAssert ts.status == tsChecking and ts.scan == (1, 2) and ts.verifiedPieces == 2
  # A completed scan really can find no valid pieces.
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
    totalPieces: 2, floatParam6: 8, wantedBytes: 8, wantedRemaining: 8))
  discard processUiEvents()
  doAssert ts.status == tsDownloading and row()["pieceCount"].getInt == 2
  doAssert ts.verifiedPieces == 0 and ts.progress == 0 and ts.completedDate == ""

echo "PASS: magnet discovery preserves completion history until disk verification"

when compiles(ClientEvent(kind: cekError, retrying: true)):
  block transientDiscoveryFailure:
    bridgeResetForTest()
    let id = registerTorrent("discovery", "", true, @[])
    gTorrents[0].paused = false
    gTorrents[0].status = tsDownloading
    let tc = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "test",
      pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
    tc.state = csDownloading
    gClients[id] = tc
    doAssert tc.events.trySend(ClientEvent(kind: cekError, retrying: true,
      errMsg: "DHT retry pending"))
    doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
    runCps(drainClientEvents(id, tc))
    let events = gEventQueue.drainAll()
    doAssert events.len == 2 and events[0].kind == uiInfo
    doAssert injectEvent(gRuntime, events[0])
    discard processUiEvents()
    doAssert gStatusText == "DHT retry pending" and gTorrents[0].errorText == ""
    doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
    discard processUiEvents()
    doAssert gStatusText == "" and gTorrents[0].errorText == ""
    gClients.del(id)
  echo "PASS: transient discovery failures clear on pause"

block incrementalLibrary:
  bridgeResetForTest()
  gEventLoopRunning = true
  for id in [0, 3, 5, 6, 10]:
    gTorrents.add TorrentState(id: id, name: "test", status: tsDownloading, pieceCount: 2)
  proc patch(capabilities: uint16, expected: uint8): JsonNode =
    let bytes = sendAction(tagPoll, capabilities = capabilities).statePatch
    doAssert bytes.len >= 12
    let raw = cast[ptr UncheckedArray[uint8]](unsafeAddr bytes[0])
    doAssert decodeLeU16(raw, 4) == fldTorrents and bytes[6] == expected
    let size = decodeLeU32(raw, 8).int
    parseJson(decodeStringBytes(bytes[12 ..< 12 + size]))
  proc tick(id: int, rate: float) =
    doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id,
      floatParam: rate, totalPieces: 2, floatParam6: 100, wantedBytes: 100,
      wantedRemaining: 100))
  tick(3, 1)
  doAssert patch(3, bridgeTypeJson).len == 5  # first publish is always full
  tick(10, 10)
  tick(3, 2)
  tick(3, 3)
  let update = patch(3, bridgeTypeIndexedUpdate)
  doAssert update["previousCount"].getInt == 5 and update["indices"] == %*[1, 4]
  doAssert update["items"].len == 2 and update["items"][0]["id"].getInt == 3
  doAssert update["items"][0]["downloadRate"].getFloat == 3
  doAssert update["items"][1]["id"].getInt == 10
  proc position(strip, recent: string) =
    doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: 3,
      floatParam: 3, totalPieces: 2, floatParam6: 100, wantedBytes: 100,
      wantedRemaining: 50, floatParam5: 0.5, intParam3: 1,
      pieceStrip: strip, recentChecks: recent))
  position("60", "0")
  position("06", "1")
  let ordered = patch(3, bridgeTypeIndexedUpdate)
  doAssert ordered["indices"] == %*[1]
  doAssert ordered["items"][0]["pieceStrip"].getStr == "06"
  doAssert ordered["items"][0]["recentChecks"].getStr == "1"
  position("60", "0")
  doAssert patch(3, bridgeTypeIndexedUpdate)["items"][0]["pieceStrip"].getStr == "60"
  position("60", "")
  doAssert patch(3, bridgeTypeIndexedUpdate)["items"][0]["recentChecks"].getStr == ""
  tick(3, 4)
  let legacy = patch(1, bridgeTypeJson)
  doAssert legacy.len == 5 and legacy[1]["downloadRate"].getFloat == 4
  tick(5, 5)
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: 0))
  let removed = patch(3, bridgeTypeJson)
  doAssert removed.len == 4 and removed[0]["id"].getInt == 3
  tick(5, 6)
  let shifted = patch(3, bridgeTypeIndexedUpdate)
  doAssert shifted["previousCount"].getInt == 4 and shifted["indices"] == %*[1]
  doAssert shifted["items"][0]["id"].getInt == 5
  markDirty(dmTorrents)
  tick(6, 7)
  doAssert patch(3, bridgeTypeJson).len == 4
  gEventLoopRunning = false

echo "PASS: negotiated row updates, duplicate samples, legacy readers and structural changes"

block unchangedLibrary:
  bridgeResetForTest()
  for id in [0, 3, 5, 6, 10]:
    gTorrents.add TorrentState(id: id, name: "test", status: tsDownloading, pieceCount: 2)
  doAssert findTorrentIdx(0) == 0 and findTorrentIdx(3) == 1
  doAssert findTorrentIdx(2) == -1 and findTorrentById(10).id == 10
  doAssert findTorrentById(-1) == nil and findTorrentIdx(11) == -1
  gSelectedTorrentId = 5
  gDetailTab = 1
  var progress = UiEvent(kind: uiProgress, torrentId: 5, totalPieces: 2,
    floatParam6: 20, floatParam5: 0.5, intParam3: 1, text2: "Verified name",
    wantedProgress: 0.5, wantedRemaining: 10, wantedBytes: 20)
  proc changed(sample: UiEvent): uint32 =
    gDirtyMask = 0
    doAssert injectEvent(gRuntime, sample)
    discard processUiEvents()
    gDirtyMask
  doAssert changed(progress) == dmTorrents
  doAssert gTorrents[2].name == "Verified name"
  doAssert changed(progress) == 0
  progress.pieceStrip = "30"
  doAssert changed(progress) == dmTorrents
  progress.pieceStrip = "03"
  doAssert changed(progress) == dmTorrents
  doAssert changed(progress) == 0
  progress.fileProgress = @[0.1, 0.75]
  doAssert changed(progress) == dmFiles
  doAssert changed(progress) == 0
  progress.dhtNodeCount = 5
  doAssert changed(progress) == dmStatus and gStatusDhtNodes == 5
  progress.protocol.tcpPeers = 2
  doAssert changed(progress) == dmTorrents
  progress.floatParam = 2
  doAssert changed(progress) == (dmTorrents or dmStatus) and gStatusDownRate == 2
  doAssert changed(progress) == 0
  progress.floatParam = 0
  doAssert changed(progress) == (dmTorrents or dmStatus) and gStatusDownRate == 0
  doAssert changed(progress) == 0
  var writer = initJsonWriter()
  writer.beginArray()
  for rate in [1.0, NaN, Inf, NegInf]:
    writer.writeFloat(rate)
  writer.endArray()
  doAssert parseJson(writer.finish()) == %*[1.0, 0, 0, 0]
  when compiles(TrackerRuntime(scrapeError: "offline")):
    let tr = TrackerRuntime(errorText: "Timed out", scrapeError: "offline")
    doAssert trackerProblem(tr) == "Timed out · Scrape failed — offline"

echo "PASS: unchanged library, independent detail/status updates and finite rates"

block rejectedSettings:
  bridgeResetForTest()
  let oldHome = getEnv("HOME")
  let home = createTempDir("cps-settings-", "")
  putEnv("HOME", home)
  gEventLoopRunning = true
  defer:
    gEventLoopRunning = false
    putEnv("HOME", oldHome)
    removeDir(home)
  let path = sessionFile.expandTilde.normalizedPath
  doAssert path.startsWith(home & DirSep)
  gDownloadDir = home
  gRuntime.defaultVolumeId = "original volume"
  let original = settingsJson()
  saveSession()
  doAssert flushSessionSave() == ""
  let draft = [strField(fldDownloadDir, home / "new"), strField(fldMaxPeers, "42"),
               strField(fldMaxDownloadRate, "3"), strField(fldDownloadBandwidthUnit, "KiB")]
  discard sendAction(tagShowSettings)
  for i in 1..MailboxMaxCapacity:
    doAssert gCommandQueue.send(BridgeCommand(kind: cmdReadMetadata))
  let failed = sendAction(tagSaveSettings, draft)
  doAssert gShowSettings and "retry" in gRuntime.settingsError
  doAssert gStatusText == gRuntime.settingsError and settingsJson() == original
  # Decode the returned dialog fields exactly as a request with a dummy tag.
  var frame = newSeq[byte](4) & failed.statePatch
  var message = ""
  for field in decodeRequestFields(addr frame[0], frame.len.uint32):
    if field.fieldId == fldSettingsError: message = decodeStringBytes(field.payload)
    doAssert field.fieldId != fldMaxPeers  # Leave the draft editable.
  doAssert message == gRuntime.settingsError
  doAssert gCommandQueue.drainAll().len == MailboxMaxCapacity
  doAssert flushSessionSave() == "" and parseFile(path)["settings"] == original
  gRuntime.workerError = "stopped"
  discard sendAction(tagSaveSettings, draft)
  doAssert gShowSettings and "reopen" in gRuntime.settingsError
  doAssert settingsJson() == original and gPendingSessionSave.count.load() == 0
  gRuntime.workerError = ""
  discard sendAction(tagSaveSettings, draft)
  let accepted = gCommandQueue.drainAll()
  doAssert accepted.len == 1 and accepted[0].kind == cmdSaveSettings
  doAssert accepted[0].config.downloadBandwidth == 3072 and accepted[0].config.maxPeers == 42
  doAssert not gShowSettings and gRuntime.settingsError.len == 0
  doAssert flushSessionSave() == "" and parseFile(path)["settings"] == settingsJson()

echo "PASS: rejected saves keep the draft open and preserve committed settings on disk"

block sessionRecovery:
  let oldHome = getEnv("HOME")
  let home = createTempDir("cps-session-recovery-", "")
  putEnv("HOME", home)
  defer:
    putEnv("HOME", oldHome)
    removeDir(home)
  let path = sessionFile.expandTilde.normalizedPath
  doAssert path.startsWith(home & DirSep)
  createDir(path.parentDir)
  discard gPendingSessionSave.drainAll()
  for bad in ["{", "[]", """{"settings":false,"torrents":null}""",
              """{"settings":{},"torrents":[0,{"paused":true,"path":"kept.torrent"}]}"""]:
    bridgeResetForTest()
    writeFile(path, bad)
    loadSession()
    doAssert gRuntime.sessionWarning.len > 0 and not gRuntime.sessionWriteBlocked
    doAssert gTorrents.len == (if "kept" in bad: 1 else: 0)
    saveSession()
    doAssert flushSessionSave() == ""
    doAssert parseFile(path)["torrents"].len == gTorrents.len
    var backups = 0
    for copy in walkFiles(path & ".unreadable-*"):
      inc backups
      doAssert readFile(copy) == bad
      doAssert getFilePermissions(copy) == {fpUserRead, fpUserWrite}
      removeFile(copy)
    doAssert backups == 1
  bridgeResetForTest()
  loadSession()
  doAssert gTorrents.len == 1 and gRuntime.sessionWarning == ""
  for i in 1..100:
    gMaxPeers = $i
    saveSession()
  doAssert gPendingSessionSave.count.load() == 1
  acquire(gSessionWriter)
  doAssert flushSessionSave() == ""
  release(gSessionWriter)
  doAssert gPendingSessionSave.count.load() == 1
  doAssert flushSessionSave() == "" and parseFile(path)["settings"]["maxPeers"].getStr == "100"
  let previous = readFile(path)
  gRuntime.sessionWriteBlocked = true
  gMaxPeers = "90"
  saveSession()
  flushSessionSave()
  doAssert readFile(path) == previous
  doAssert getFilePermissions(path) == {fpUserRead, fpUserWrite}
  block shortWrite:
    # Force a real partial write in this process only, then restore both
    # settings before writing any test output.
    var fileSizeLimit {.importc: "RLIMIT_FSIZE", header: "<sys/resource.h>".}: cint
    var original: RLimit
    doAssert getrlimit(fileSizeLimit, original) == 0
    var limited = original
    limited.rlim_cur = 1
    let handler = posix.signal(SIGXFSZ, SIG_IGN)
    defer: discard posix.signal(SIGXFSZ, handler)
    doAssert setrlimit(fileSizeLimit, limited) == 0
    defer: doAssert setrlimit(fileSizeLimit, original) == 0
    doAssert writeSessionToDisk("{}").len > 0
  doAssert readFile(path) == previous

echo "PASS: library recovery, coalesced saves and preservation on write failure"

block batchPause:
  bridgeResetForTest()
  gEventLoopRunning = true
  for i in 0..3:
    gTorrents.add TorrentState(id: i, status: if i == 2: tsPaused else: tsSeeding,
      torrentFilePath: "test-" & $i, paused: i == 2, removalPending: i == 3)
  discard sendAction(tagPauseAll)
  discard sendAction(tagPauseAll)
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].pauseIds == @[0, 1]
  doAssert gTorrents[0].pausePending and gTorrents[1].pausePending
  doAssert not gTorrents[2].pausePending and not gTorrents[3].pausePending
  let snapshot = parseJson(buildSessionJson())["torrents"]
  doAssert snapshot.len == 3
  for entry in snapshot: doAssert entry["paused"].getBool
  gEventLoopRunning = false

  let tc0 = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "a",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  let tc1 = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "b",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  let first = newCpsVoidFuture()
  let second = newCpsVoidFuture()
  gClients[0] = tc0
  gClients[1] = tc1
  gClientRuns[0] = first
  gClientRuns[1] = second
  let queue = newTransferCommands()
  queue.scheduleTransfer(commands[0])
  doAssert tc0.state in {csStopping, csStopped} and tc1.state in {csStopping, csStopped}
  doAssert gClients.len == 0 and gClientRuns.len == 0
  let ready = queue.stops[1]
  queue.scheduleTransfer(BridgeCommand(kind: cmdRemoveTorrent, intParam: 0))
  let removing = queue.stops[0]
  second.complete()
  runCps(ready)
  let fast = gEventQueue.drainAll()
  doAssert fast.len == 1
  doAssert fast[0].kind == uiTorrentPaused and fast[0].torrentId == 1
  doAssert not removing.finished
  first.complete()
  runCps(removing)
  let events = gEventQueue.drainAll()
  doAssert events.len == 2
  doAssert events[0].kind == uiTorrentPaused and events[0].torrentId == 0
  doAssert events[1].kind == uiTorrentRemoved and events[1].torrentId == 0

echo "PASS: Pause All acknowledges fast clients immediately and orders removal after pause"

block ownedLibraryBuffers:
  bridgeResetForTest()
  var priorities = newSeq[string](4_096)
  for level in priorities.mitems: level = "high"
  let levels = cast[uint](addr priorities[0])
  let id = registerTorrent("test", "", true, move priorities, torrentPath = "test.torrent", restoring = true)
  doAssert id >= 0 and cast[uint](addr gTorrents[0].filePriorities[0]) == levels
  var retained = queueSessionSave()
  doAssert retained.revision > 0
  retained.librarySources.add("test.torrent")
  let queued = gPendingSessionSave.drainAll()
  doAssert queued.len == 1 and queued[0].revision == retained.revision
  doAssert queued[0].librarySources.len == 0 and retained.librarySources.len == 1
  doAssert unsafeAddr(queued[0].data[0]) == unsafeAddr(retained.data[0])
  let queue = newTransferCommands()
  let pending = PendingStart()
  queue.starts[id] = pending
  var update = BridgeCommand(kind: cmdSetFilePriority, intParam: id, priorities: gTorrents[0].filePriorities)
  let original = cast[uint](addr update.priorities[0])
  doAssert original != levels and enqueueCommand(move update)
  var commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and cast[uint](addr commands[0].priorities[0]) == original
  queue.scheduleTransfer(move commands[0])
  doAssert pending.followups.len == 1 and cast[uint](addr pending.followups[0].priorities[0]) == original
  pending.followups[0].priorities[0] = "skip"
  doAssert gTorrents[0].filePriorities[0] == "high"
  echo "PASS: immutable session bytes are shared and priority buffers move without aliasing the live row"

block pendingCommands:
  bridgeResetForTest()
  let queue = newTransferCommands()
  let pending = PendingStart(command: BridgeCommand(kind: cmdResumeTorrent, intParam: 1,
    config: ClientConfig(maxPeers: 10, downloadDir: "/tmp/example", downloadBandwidth: 512)))
  queue.starts[1] = pending
  queue.updatePendingLimits(ClientConfig(maxPeers: 5, downloadBandwidth: 4096,
    uploadBandwidth: 2048, bandwidthPercent: 50, downloadDir: "/tmp/later"))
  doAssert pending.command.config.maxPeers == 5
  doAssert pending.command.config.uploadBandwidth == 2048
  doAssert pending.command.config.downloadBandwidth == 4096
  doAssert pending.command.config.bandwidthPercent == 50
  doAssert pending.command.config.downloadDir == "/tmp/example"
  queue.scheduleTransfer(BridgeCommand(kind: cmdSetFilePriority, intParam: 1, text: "skip"))
  queue.scheduleTransfer(BridgeCommand(kind: cmdRecheckTorrent, intParam: 1))
  doAssert pending.followups.len == 2 and pending.followups[0].text == "skip"
  doAssert pending.followups[1].kind == cmdRecheckTorrent
  queue.scheduleStop(1, false, "")
  doAssert not queue.stillStarting(1, pending)
  queue.starts[1] = PendingStart()
  doAssert not queue.stillStarting(1, pending)
  doAssert queue.stillStarting(1, queue.starts[1])
  discard gEventQueue.drainAll()

block delayedMetadata:
  bridgeResetForTest()
  gEventLoopRunning = true
  let id = registerTorrent("kept", "", true, @[], torrentPath = "A.torrent")
  gSelectedTorrentId = id
  requestPausedMetadata()
  let stale = gCommandQueue.drainAll()[0]
  discard sendAction(tagResumeTorrent, [intField(fldActionTorrentId, id)])
  doAssert gCommandQueue.drainAll()[0].kind == cmdResumeTorrent
  doAssert not gTorrents[0].metadataRequested
  doAssert gTorrents[0].openingSource and gDetailTab == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: id,
    metadataGeneration: stale.metadataGeneration, text2: "old", intParam: 1,
    text3: repeat("ac", 20), pieceMapData: "3"))
  discard sendAction(tagPoll)
  doAssert gTorrents[0].paused and gTorrents[0].name == "kept"
  doAssert not gTorrents[0].openingSource and gTorrents[0].metadataRequested
  let latest = gCommandQueue.drainAll()
  doAssert latest.len == 1 and latest[0].kind == cmdReadMetadata
  doAssert latest[0].metadataGeneration > stale.metadataGeneration
  doAssert gTorrents[0].pieceMapData == ""
  gTorrents[0].pausePending = true
  discard sendAction(tagResumeTorrent, [intField(fldActionTorrentId, id)])
  doAssert gCommandQueue.drainAll().len == 0
  gEventLoopRunning = false

echo "PASS: settings and pending commands survive startup, stale metadata cannot overwrite a pause"

block addOptions:
  bridgeResetForTest()
  gEventLoopRunning = true
  let root = getTempDir() / "default"
  let destination = getTempDir() / "one torrent"
  gDownloadDir = root
  let paused = PatchField(fieldId: fldAddPaused, valueType: bridgeTypeBool, payload: @[1'u8])
  let file = strField(fldAddTorrentPath, "file.torrent")
  let folder = strField(fldAddDownloadDir, destination)
  discard sendAction(tagAddTorrentFromFile, [file, paused, strField(fldAddDownloadDir, "relative")])
  doAssert gShowAddTorrent and gTorrents.len == 0 and gCommandQueue.drainAll().len == 0
  discard sendAction(tagAddTorrentFromFile, [file, paused, folder])
  doAssert not gShowAddTorrent and gTorrents.len == 1
  let inspect = gCommandQueue.drainAll()
  doAssert inspect.len == 1 and inspect[0].kind == cmdReadMetadata
  doAssert gTorrents[0].downloadDir == destination and gTorrents[0].paused
  doAssert gTorrents[0].status == tsPaused and not gTorrents[0].clientActive
  doAssert gDownloadDir == root
  let magnet = "magnet:?xt=urn:btih:" & repeat("12", 20)
  discard sendAction(tagAddTorrentFromMagnet, [strField(fldAddMagnetLink, magnet), paused, folder])
  doAssert gTorrents.len == 2 and gTorrents[1].paused and gCommandQueue.drainAll().len == 0
  # Also keep direct file starts covered when queuing is disabled.
  gRuntime.maxConcurrent = "0"
  discard sendAction(tagDropTorrentFile, [strField(fldAddTorrentPath, "next.torrent"), paused, folder])
  doAssert gTorrents.len == 3 and not gTorrents[2].paused
  let start = gCommandQueue.drainAll()
  doAssert start.len == 1 and start[0].kind == cmdAddTorrentFile
  doAssert start[0].config.downloadDir == root and gTorrents[2].downloadDir == root
  let data = parseJson(buildSessionJson())
  doAssert data["settings"]["downloadDir"].getStr == root
  doAssert data["torrents"][0]["downloadDir"].getStr == destination
  doAssert data["torrents"][1]["downloadDir"].getStr == destination
  gEventLoopRunning = false

echo "PASS: per-transfer destination, paused add, and independent drop defaults"

block cumulativeTraffic:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let id = registerTorrent("example", "", true, @[], torrentPath = "example.torrent")
  proc publish(event: UiEvent) =
    doAssert injectEvent(gRuntime, event)
    discard processUiEvents()
  let started = UiEvent(kind: uiClientReady, torrentId: id, text2: "example",
    intParam: 2, floatParam: 100)
  showNotice("Added paused", id)
  publish(started)
  doAssert gStatusText == ""
  let initial = TransferSample(valid: true, received: 15, sent: 3, stored: 65)
  publish(UiEvent(kind: uiProgress, torrentId: id, transfer: initial))
  doAssert gTorrents[0].downloaded == 15 and gTorrents[0].storedBytes == 65
  publish(UiEvent(kind: uiTorrentPaused, torrentId: id, pieceMapData: "30",
    transfer: TransferSample(valid: true, received: 18, sent: 4, stored: 68)))
  doAssert gTorrents[0].uploaded == 4 and gTorrents[0].downloaded == 18
  let saved = parseJson(buildSessionJson())
  bridgeResetForTest()
  gEventLoopRunning = true
  restoreSessionFromJson(saved)
  doAssert gTorrents[0].id == id and gTorrents[0].paused
  publish(started)
  let rechecked = TransferSample(valid: true, received: 2, sent: 1, stored: 20)
  for _ in 1..3:
    publish(UiEvent(kind: uiProgress, torrentId: id, transfer: rechecked))
  doAssert gTorrents[0].uploaded == 5 and gTorrents[0].storedBytes == 20
  when declared(payloadBytesReceived):
    doAssert gTorrents[0].downloaded == 20 and gTorrents[0].ratio == 0.25
  showNotice("Settings saved")
  gRuntime.noticeExpires = getMonoTime() - initDuration(seconds = 1)
  gRuntime.addError = "Choose a folder"
  discard sendAction(tagPoll)
  doAssert gStatusText == "" and gRuntime.addError == "Choose a folder"

echo "PASS: traffic across pause, restore and recheck, and transient notices"

block offlineSelection:
  bridgeResetForTest()
  let id = registerTorrent("example", "", true, @["normal", "skip", "skip", "skip"],
    torrentPath = "example.torrent")
  gSelectedTorrentId = id
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: id,
    text2: "example", intParam: 3, pieceLength: 4, floatParam: 10,
    pieceMapData: "303", fileInfo: @[(path: "a", length: 3'i64), (path: "b", length: 4'i64),
    (path: "empty", length: 0'i64), (path: "c", length: 3'i64)]))
  discard processUiEvents()
  doAssert gTorrents[0].wantedBytes == 4 and gTorrents[0].wantedProgress == 1
  proc choose(file: int, priority: string) =
    discard sendAction(tagSetFilePriority, [intField(fldActionTorrentId, file),
      strField(fldActionPriority, priority)])
  choose(1, "normal")
  doAssert gTorrents[0].wantedBytes == 8 and gTorrents[0].wantedRemaining == 4
  doAssert gTorrents[0].wantedProgress == 0.5
  choose(3, "high")
  doAssert gTorrents[0].wantedBytes == 10 and gTorrents[0].wantedProgress == 0.6
  for i in 0..3: choose(i, "skip")
  doAssert gTorrents[0].wantedBytes == 0 and gTorrents[0].wantedProgress == 0
  doAssert parseJson(buildSessionJson())["torrents"][0]["wantedBytes"].getFloat == 0
  doAssert not gEventLoopRunning and gCommandQueue.drainAll().len == 0

block selectionWithoutBitset:
  bridgeResetForTest()
  let id = registerTorrent("example", "", true, @["normal", "skip"], torrentPath = "example.torrent")
  gSelectedTorrentId = id
  gTorrents[0].progress = 0.25
  gTorrents[0].wantedBytes = 8
  gTorrents[0].wantedRemaining = 4
  gTorrents[0].wantedProgress = 0.5
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: id,
    text2: "example", intParam: 4, pieceLength: 4, floatParam: 16,
    fileInfo: @[(path: "a", length: 8'i64), (path: "b", length: 8'i64)]))
  discard processUiEvents()
  doAssert gTorrents[0].wantedProgress == 0.5 and gTorrents[0].wantedRemaining == 4
  gTorrents[0].allocatedBytes = 8
  discard sendAction(tagSetFilePriority, [intField(fldActionTorrentId, 0), strField(fldActionPriority, "high")])
  doAssert gTorrents[0].allocatedBytes == 8
  discard sendAction(tagDownloadOnlyFile, [intField(fldActionTorrentId, 1)])
  doAssert gTorrents[0].wantedProgress == 0 and gTorrents[0].wantedRemaining == 8
  doAssert gTorrents[0].allocatedBytes == 0
  # A late allocation for the previous file is still stale, even when both
  # files share a directory and have exactly the same length.
  gTorrents[0].clientActive = true
  for mask in [newSeq[bool](), @[true, false], @[false, true]]:
    doAssert injectEvent(gRuntime, UiEvent(kind: uiAllocation, torrentId: id,
      downloadDir: gTorrents[0].downloadDir, intParam: 8, allocationMask: mask))
    discard processUiEvents()
    doAssert gTorrents[0].allocatedBytes == (if mask == @[false, true]: 8 else: 0)

block storageEstimatesBeforeSelection:
  bridgeResetForTest()
  gEventLoopRunning = true
  # Old sessions lack the three selection counters. They may also contain
  # migrated records in which missing values have already been saved as 0.
  doAssert restoreTorrentEntry(%*{"path": "active.torrent", "totalSize": 120,
    "pieceCount": 6, "pieceLength": 20, "progress": 0.25}, restoring = true)
  doAssert restoreTorrentEntry(%*{"path": "paused.torrent", "totalSize": 80,
    "pieceCount": 4, "paused": true, "filePriorities": ["normal", "high"],
    "wantedBytes": 0, "wantedRemaining": 0}, restoring = true)
  doAssert restoreTorrentEntry(%*{"path": "skipped.torrent", "totalSize": 16,
    "pieceCount": 4, "paused": true, "filePriorities": ["skip", "skip"]}, restoring = true)
  doAssert restoreTorrentEntry(%*{"path": "mixed.torrent", "totalSize": 16,
    "pieceCount": 4, "paused": true, "filePriorities": ["normal", "skip"]}, restoring = true)
  doAssert restoreTorrentEntry(%*{"path": "selected.torrent", "totalSize": 16,
    "pieceCount": 4, "paused": true, "filePriorities": ["normal", "skip"],
    "wantedBytes": 8, "wantedProgress": 0.375}, restoring = true)
  doAssert restoreTorrentEntry(%*{"path": "no-meta.torrent", "paused": true}, restoring = true)
  doAssert gTorrents[0].status == tsQueued and gTorrents[0].wantedBytes == 120
  doAssert gTorrents[0].wantedRemaining == 90 and not gTorrents[0].spacePending
  doAssert gTorrents[1].wantedRemaining == 80 and not gTorrents[1].spacePending
  doAssert gTorrents[2].wantedBytes == 0 and not gTorrents[2].spacePending
  doAssert gTorrents[3].wantedBytes == 0 and gTorrents[3].spacePending
  doAssert gTorrents[4].wantedRemaining == 5 and not gTorrents[4].spacePending
  doAssert gTorrents[5].spacePending and gCommandQueue.count.load() == 0
  let uri = "magnet:?xt=urn:btih:" & repeat("ab", 20) & "&so=0,3"
  when compiles(parseSourceMagnet(uri).selectedFiles):
    doAssert restoreTorrentEntry(%*{"magnetUri": uri, "paused": true, "totalSize": 16,
      "pieceCount": 4}, restoring = true)
    doAssert gTorrents[^1].spacePending and gTorrents[^1].wantedBytes == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: gTorrents[3].id,
    text2: "mixed", intParam: 4, pieceLength: 4, floatParam: 16,
    fileInfo: @[(path: "a", length: 8'i64), (path: "b", length: 8'i64)]))
  discard processUiEvents()
  doAssert not gTorrents[3].spacePending and gTorrents[3].wantedRemaining == 8
  # A first live sample can legitimately have no wanted bytes.
  gTorrents[5].clientActive = true
  gTorrents[5].paused = false
  gTorrents[5].status = tsChecking
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: gTorrents[5].id,
    totalPieces: 4, floatParam6: 16, pieceLength: 4))
  discard processUiEvents()
  doAssert not gTorrents[5].spacePending
  gEventLoopRunning = false

echo "PASS: drive demand for unopened rows, legacy sessions and unavailable selection sizes"

block commandGuards:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer:
    gEventLoopRunning = false
    gShutdownComplete.store(false)
  let uri = "magnet:?xt=urn:btih:" & repeat("ab",20) & "&tr=http%3A%2F%2Ftracker.invalid&so=0,3"
  let id = registerTorrent("example", "", true, @[], magnetUri = uri, infoHash = repeat("ab",20))
  let target = [intField(fldActionTorrentId, id)]
  discard sendAction(tagCopyMagnetLink, target)
  doAssert gCommandQueue.drainAll()[0].text == uri
  gTorrents[0].protocol.isPrivate = true
  discard sendAction(tagCopyMagnetLink, target)
  doAssert "tr=" notin gCommandQueue.drainAll()[0].text
  discard sendAction(tagRecheckTorrent, target)
  doAssert gCommandQueue.drainAll().len == 0
  discard sendAction(tagResumeTorrent, target)
  discard gCommandQueue.drainAll()
  gTorrents[0].fileInfo = @[(path: "a", length: 3'i64)]
  for i in 1..3: discard sendAction(tagRecheckTorrent, target)
  doAssert gCommandQueue.drainAll().len == 1 and gTorrents[0].status == tsChecking
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentStarted, torrentId: id))
  discard processUiEvents()
  doAssert gTorrents[0].status == tsChecking
  doAssert injectEvent(gRuntime, UiEvent(kind: uiRechecked, torrentId: id, floatParam: 1))
  discard processUiEvents()
  doAssert gTorrents[0].status == tsSeeding and not gTorrents[0].recheckPending
  gShutdownComplete.store(true)
  discard sendAction(tagPoll)
  doAssert gRuntime.workerError.len > 0 and gTorrents[0].status == tsError
  discard sendAction(tagResumeTorrent, target)
  doAssert gCommandQueue.drainAll().len == 0 and not gTorrents[0].clientActive

echo "PASS: paused selection, magnet parameters, overlapping rechecks and worker exit"

block workerFailureClearsPending:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer:
    gShutdownComplete.store(false)
    gEventLoopRunning = false
  let large = repeat("6051", 768)
  gTorrents.add TorrentState(id: 1, name: "test", status: tsDownloading, clientActive: true,
    totalSize: 10, storedBytes: 9, progress: 0.5, pieceCount: 6, verifiedPieces: 2,
    recentChecks: "0", pieceStrip: "653124", pieceMapData: "653124",
    agreement: AgreementSample(pending: 1, pendingBytes: 2))
  gTorrents.add TorrentState(id: 2, status: tsDownloading, clientActive: true, pausePending: true,
    pieceCount: large.len, pieceStrip: stripFromMap(large), recentChecks: "0")
  gSelectedTorrentId = 1
  gDetailTab = 4
  gPieceMapData = gTorrents[0].pieceMapData
  gShutdownComplete.store(true)
  discard sendAction(tagPoll)
  doAssert gTorrents[0].status == tsError and gTorrents[0].recentChecks == ""
  doAssert gTorrents[0].storedBytes == 5 and gTorrents[0].agreement.pending == 0
  doAssert gPieceMapData == "603000" and gTorrents[0].pieceStrip == gPieceMapData
  doAssert gTorrents[1].paused and gTorrents[1].pieceStrip == stripFromMap(repeat("6000", 768))
  doAssert gTorrents[1].recentChecks == "" and gTorrents[1].pieceMapData == ""
  echo "PASS: failed worker clears pending cells and partial densities while retaining verified positions"

block interruptedStops:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  gRuntime.maxConcurrent = "0"
  let preempted = registerTorrent("queued", "", false, @[], torrentPath = "queued.torrent")
  let waiting = registerTorrent("waiting", "", false, @[], torrentPath = "waiting.torrent",
    downloadDir = "/tmp/waiting", volumeId = "original-drive")
  let manual = registerTorrent("manual", "", false, @[], torrentPath = "manual.torrent")
  discard gCommandQueue.drainAll()
  doAssert queuePause(@[preempted, manual], forQueue = true)
  doAssert queuePause(@[waiting], waitForVolume = true)
  # A user pause during preemption overrides the earlier queue intent.
  requestActivity(toHashSet([manual]), "pause")
  discard gCommandQueue.drainAll()
  reportWorkerFailure("before stop acknowledgements")
  doAssert gTorrents[0].status == tsQueued and not gTorrents[0].paused
  doAssert gTorrents[1].status == tsWaiting and gTorrents[1].waitForVolume
  doAssert gTorrents[2].status == tsPaused and gTorrents[2].paused
  let rows = parseJson(buildSessionJson())["torrents"]
  for i, row in gTorrents:
    doAssert not row.clientActive and not row.pausePending and not row.queueAfterPause
    doAssert rows[i]["paused"].getBool == (row.id == manual)
  doAssert rows[1]["volumeId"].getStr == "original-drive"
  doAssert gCommandQueue.drainAll().len == 0
  echo "PASS: failed worker retains preemption, missing drive and explicit pause intentions"

block duplicateFiles:
  bridgeResetForTest()
  let hash = repeat("AB", 20)
  let original = registerTorrent("A", "", true, @["high"], torrentPath = "A.torrent")
  let duplicate = registerTorrent("B", "", true, @[], torrentPath = "same.torrent")
  gSelectedTorrentId = duplicate
  for id in [original, duplicate]:
    doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: id,
      text2: "A", text3: hash, intParam: 2, pieceLength: 4, floatParam: 8,
      fileInfo: @[(path: "file", length: 8'i64)]))
  discard processUiEvents()
  doAssert gTorrents.len == 1 and gSelectedTorrentId == original
  doAssert gTorrents[0].filePriorities == @["high"]
  let saved = parseJson(buildSessionJson())
  bridgeResetForTest()
  doAssert restoreSessionFromJson(saved) == 0 and gTorrents.len == 1
  let pending = registerTorrent("copy", "", true, @[], torrentPath = "copy.torrent")
  doAssert claimHash(hash.toLowerAscii, pending) == original
  gEventLoopRunning = true
  gSelectedTorrentId = pending
  doAssert gTorrents[0].fileInfo.len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiDuplicate, torrentId: pending, intParam: original))
  discard sendAction(tagPoll)
  doAssert gSelectedTorrentId == original
  let metadata = gCommandQueue.drainAll()
  doAssert metadata.len == 1 and metadata[0].kind == cmdReadMetadata and metadata[0].intParam == original
  gEventLoopRunning = false
  doAssert gTorrents.len == 1 and gTorrents[0].torrentFilePath == "A.torrent"
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: original))
  discard processUiEvents()
  let again = registerTorrent("new", "", true, @[], torrentPath = "copy.torrent", infoHash = hash)
  doAssert again > pending and gTorrents.len == 1

echo "PASS: duplicate file hashes preserve the original selection and priorities"

block failedHashClaim:
  bridgeResetForTest()
  var meta = TorrentMetainfo(info: TorrentInfo(name: "same", pieceLength: 4,
    totalLength: 4, pieces: repeat('x', 20)))
  meta.info.infoHash[0] = 1
  let hash = meta.info.infoHashHex
  let config = ClientConfig(downloadDir: "/tmp/placeholder")
  let active = newTorrentClient(meta, config)
  active.metainfo.info.infoHash[0] = 2
  gClients[10] = active
  for known in ["", hash]:
    if known.len > 0: doAssert claimHash(known, 11) == 11
    var failed = false
    try:
      startWithMetadata(BridgeCommand(intParam: 11, config: config, expectedHash: known), meta)
    except ValueError:
      failed = true
    doAssert failed
    doAssert claimHash(hash, 12) == (if known.len > 0: 11 else: 12)
    releaseHash(12)
  gClients.del(10)

echo "PASS: failed file starts release new hash reservations and retain saved ones"

block bulkSelection:
  bridgeResetForTest()
  let id = registerTorrent("example", "", true, @[], torrentPath = "bulk.torrent")
  let files = @[(path: "a", length: 3'i64), (path: "b", length: 4'i64), (path: "c", length: 3'i64)]
  gSelectedTorrentId = id
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: id,
    text2: "example", intParam: 3, pieceLength: 4, floatParam: 10,
    pieceMapData: "303", fileInfo: files))
  discard processUiEvents()
  discard sendAction(tagSetDetailTab, [intField(fldDetailTab, 1)])
  discard sendAction(tagSetAllFilePriorities, [strField(fldActionPriority, "skip")])
  doAssert gTorrents[0].wantedBytes == 0 and gFiles[2].priority == "skip"
  discard sendAction(tagDownloadOnlyFile, [intField(fldActionTorrentId, 2)])
  doAssert gTorrents[0].wantedBytes == 6 and gTorrents[0].wantedRemaining == 4
  let only = @["skip", "skip", "normal"]
  doAssert gTorrents[0].filePriorities == only
  doAssert parseJson(buildSessionJson())["torrents"][0]["filePriorities"] == %only
  doAssert startCommand(gTorrents[0], resume = true).priorities == only
  discard sendAction(tagDownloadOnlyFile, [intField(fldActionTorrentId, 3)])
  discard sendAction(tagSetAllFilePriorities)
  doAssert gTorrents[0].filePriorities == only
  doAssert not gEventLoopRunning and gCommandQueue.drainAll().len == 0
  gEventLoopRunning = true
  gTorrents[0].paused = false
  gTorrents[0].clientActive = true
  discard sendAction(tagSetAllFilePriorities, [strField(fldActionPriority, "sequential")])
  discard sendAction(tagSetFilePriority, [intField(fldActionTorrentId, 1), strField(fldActionPriority, "high")])
  let cmds = gCommandQueue.drainAll()
  doAssert cmds.len == 2 and cmds[0].kind == cmdSetFilePriority and cmds[0].intParam == id
  doAssert cmds[0].priorities == @["sequential", "sequential", "sequential"]
  doAssert cmds[1].priorities.len == 0 and gTorrents[0].filePriorities[1] == "high"
  discard sendAction(tagSetAllFilePriorities, [strField(fldActionPriority, "stream")])
  discard sendAction(tagSetFilePriority, [intField(fldActionTorrentId, 1), strField(fldActionPriority, "high")])
  let streaming = gCommandQueue.drainAll()
  doAssert streaming.len == 2 and streaming[0].priorities == @["stream", "stream", "stream"]
  let saved = @["stream", "high", "stream"]
  doAssert startCommand(gTorrents[0], resume = true).priorities == saved
  doAssert parseJson(buildSessionJson())["torrents"][0]["filePriorities"] == %saved
  gTorrents[0].metadataPending = true
  discard sendAction(tagSetAllFilePriorities, [strField(fldActionPriority, "skip")])
  doAssert gTorrents[0].filePriorities[1] == "high" and gCommandQueue.drainAll().len == 0
  gEventLoopRunning = false

echo "PASS: bulk selection, shared boundaries, single-command updates and immutable snapshots"

block locationGuards:
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let id = registerTorrent("test", "", true, @["high"], torrentPath = "test.torrent")
  let folder = strField(fldLocationPath, "/tmp/new")
  let target = intField(fldActionTorrentId, id)
  let mode = PatchField(fieldId: fldLocationMove, valueType: bridgeTypeBool, payload: @[1'u8])
  # A missing mode, missing ID or unbound torrent identity cannot initiate
  # a move, even if a previous request populated those fields.
  discard sendAction(tagChangeTorrentLocation, [target, folder, mode])
  doAssert gTorrents[0].location == nil and gCommandQueue.drainAll().len == 0
  gTorrents[0].infoHash = repeat("ad", 20)
  discard sendAction(tagChangeTorrentLocation, [folder, mode])
  discard sendAction(tagChangeTorrentLocation, [target, folder])
  discard sendAction(tagChangeTorrentLocation, [target, mode])
  doAssert gTorrents[0].location == nil and gCommandQueue.drainAll().len == 0
  gRuntime.sessionWriteBlocked = true
  discard sendAction(tagChangeTorrentLocation, [target, folder, mode])
  doAssert gTorrents[0].location == nil and gCommandQueue.drainAll().len == 0
  gRuntime.sessionWriteBlocked = false
  discard sendAction(tagChangeTorrentLocation, [target, folder, mode])
  doAssert gCommandQueue.drainAll()[0].kind == cmdChangeLocation
  let queue = newTransferCommands()
  queue.copying = LocationWork(id: id, copyProgress: CopyProgress(), pieceCount: 4)
  queue.copying.checkPosition.store(2, moRelaxed)
  queue.sampleLocation()
  discard processUiEvents()
  doAssert gTorrents[0].location.phase == "checking" and gTorrents[0].location.progress == 0.25
  doAssert gTorrents[0].progress == 0 and gTorrents[0].verifiedPieces == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationPrepared, torrentId: id,
    downloadDir: "/tmp/new", volumeId: "new-volume"))
  discard processUiEvents()
  doAssert gTorrents[0].location.phase == "saving"
  doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationProgress, torrentId: id,
    text: "comparing", floatParam: 0.6))
  discard processUiEvents()
  doAssert gTorrents[0].location.phase == "comparing" and gTorrents[0].location.progress == 0.6
  queue.sampleLocation() # Delayed disk-scan progress must not replace the final check.
  discard processUiEvents()
  doAssert gTorrents[0].location.phase == "comparing" and gTorrents[0].location.progress == 0.6
  let commit = gCommandQueue.drainAll()[0]
  doAssert commit.kind == cmdCommitLocation and commit.commit.revision > 0
  doAssert commit.commit.librarySources == @["test.torrent"]
  doAssert parseJson(commit.commit.data)["torrents"][0]["downloadDir"].getStr == "/tmp/new"
  # A worker may have removed the source immediately before an unexpected
  # exit. Subsequent saves must keep pointing at the known published copy.
  reportWorkerFailure("simulated failure")
  let saved = parseJson(buildSessionJson())["torrents"][0]
  doAssert saved["paused"].getBool and saved["downloadDir"].getStr == "/tmp/new"
  doAssert saved["volumeId"].getStr == "new-volume" and gTorrents[0].location == nil
  echo "PASS: move requests require a target, explicit choice and identity, and survive a lost acknowledgement"

block policyDuringLocationCommit:
  for interrupted in [false, true]:
    bridgeResetForTest()
    gEventLoopRunning = true
    defer: gEventLoopRunning = false
    let moving = registerTorrent("moving", "", true, @[], torrentPath = "moving.torrent")
    let other = registerTorrent("next", "", true, @[], torrentPath = "next.torrent")
    requestLocationChange(moving, LocationRequest(target: "/tmp/target", hasChoice: true))
    doAssert gCommandQueue.drainAll()[0].kind == cmdChangeLocation
    doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationPrepared, torrentId: moving,
      downloadDir: "/tmp/target", volumeId: "new-drive"))
    discard processUiEvents()
    doAssert gCommandQueue.drainAll()[0].kind == cmdCommitLocation
    # Moving another row ahead also renumbers the row awaiting publication.
    doAssert rearrange(toHashSet([other]), "priority", "first")
    let expected = gTorrents[0].policy
    doAssert expected.position == 1
    let saved = parseJson(buildSessionJson())["torrents"]
    doAssert saved[0]["policy"]["position"].getInt == 1
    doAssert saved[1]["policy"]["position"].getInt == 0
    if interrupted:
      reportWorkerFailure("after publication")
    else:
      doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationFinished, torrentId: moving,
        boolParam: true))
      discard processUiEvents()
    doAssert gTorrents[0].location == nil and gTorrents[0].downloadDir == "/tmp/target"
    doAssert gTorrents[0].policy == expected and queueOrder() == @[1, 0]
  echo "PASS: session and location acknowledgements keep queue edits made during publication"

block interruptedDriveChange:
  for published in [false, true]:
    bridgeResetForTest()
    gEventLoopRunning = true
    defer: gEventLoopRunning = false
    let id = registerTorrent("waiting", "", true, @[], torrentPath = "waiting.torrent",
      downloadDir = "/tmp/waiting", volumeId = "original-drive")
    gTorrents[0].markWaiting()
    requestLocationChange(id, LocationRequest(target: "/tmp/target", hasChoice: true))
    doAssert gCommandQueue.drainAll()[0].kind == cmdChangeLocation
    if published:
      doAssert injectEvent(gRuntime, UiEvent(kind: uiLocationPrepared, torrentId: id,
        downloadDir: "/tmp/target", volumeId: "new-drive"))
      discard processUiEvents()
      doAssert gCommandQueue.drainAll()[0].kind == cmdCommitLocation
    reportWorkerFailure("during relink")
    let saved = parseJson(buildSessionJson())["torrents"][0]
    doAssert not saved["paused"].getBool
    if published:
      doAssert saved["volumeId"].getStr == "new-drive"
      doAssert gTorrents[0].status == tsQueued and not gTorrents[0].waitForVolume
    else:
      doAssert saved["volumeId"].getStr == "original-drive"
      doAssert gTorrents[0].status == tsWaiting and gTorrents[0].waitForVolume
  echo "PASS: interrupted drive changes preserve resume intent and wait only for the current drive"

when not declared(DownloadReservation):
  block legacyLocationExclusion:
    bridgeResetForTest()
    gEventLoopRunning = true
    defer: gEventLoopRunning = false
    let id = registerTorrent("test", "", true, @[], torrentPath = "test.torrent",
                             infoHash = repeat("ab", 20))
    discard registerTorrent("active", "", true, @[], torrentPath = "second.torrent")
    gTorrents[1].clientActive = true
    requestLocationChange(id, LocationRequest(target: "/tmp/example", moveData: true, hasChoice: true))
    doAssert gTorrents[0].location == nil and gCommandQueue.drainAll().len == 0
    gTorrents[1].clientActive = false
    requestLocationChange(id, LocationRequest(target: "/tmp/example", moveData: true, hasChoice: true))
    doAssert gTorrents[0].location != nil and gCommandQueue.drainAll().len == 1
    doAssert not gTorrents[1].resumeTransfer()
    doAssert not addSource("new.torrent", false, "/tmp", false)
    doAssert gTorrents.len == 2 and gCommandQueue.drainAll().len == 0
    echo "PASS: moves on older engines exclude competing starts and pending writers"

when declared(optimisticBytes):
  block pendingTelemetry:
    bridgeResetForTest()
    gEventLoopRunning = true
    defer: gEventLoopRunning = false
    doAssert configSnapshot().enableOptimisticVerification
    let info = TorrentInfo(name: "demo", totalLength: 10, pieceLength: 4,
      pieces: repeat('x', 60), files: @[FileEntry(path: "a", length: 10)])
    let tc = newTorrentClient(TorrentMetainfo(info: info), configSnapshot())
    tc.initialCheckComplete = true
    let pm = tc.pieceMgr
    pm.pieces[0].state = psVerified
    pm.verifiedCount = 1
    pm.pieces[1].state = psPartial
    pm.pieces[2].state = psComplete
    pm.markOptimistic(2)
    pm.downloaded = 7
    let sample = sampleTransfer(tc)
    doAssert sample.agreement.pending == 1 and sample.agreement.pendingBytes == 2
    doAssert sample.agreement.accepted == 1 and pm.verifiedProgress == 0.4
    let id = registerTorrent("demo", "", true, @[], torrentPath = "demo.torrent")
    gTorrents[0].paused = false
    gTorrents[0].status = tsDownloading
    doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: id, transfer: sample,
      pieceStrip: stripFromMap(snapshotPieces(pm)),
      intParam3: 1, totalPieces: 3, floatParam6: 10, floatParam5: pm.verifiedProgress,
      wantedBytes: 10, wantedRemaining: 6))
    var frame = newSeq[byte](4) & sendAction(tagPoll).statePatch
    var row: JsonNode
    for field in decodeRequestFields(addr frame[0], frame.len.uint32):
      if field.fieldId == fldTorrents:
        row = parseJson(decodeStringBytes(field.payload))[0]
    doAssert row["optimisticAccepted"].getInt == 1 and row["optimisticPending"].getInt == 1
    doAssert row["pieceStrip"].getStr == "315" and row["recentChecks"].getStr == ""
    doAssert row["verifiedPieces"].getInt == 1 and row["pctVerified"].getFloat == 0.4
    doAssert row["pctOptimistic"].getFloat == 0.2
    doAssert abs(row["pctPartial"].getFloat - 0.1) < 1e-6
    let pause = pauseSnapshot(id, tc)
    doAssert pause.pieceMapData == "300" and pause.transfer.stored == 4
    doAssert pause.pieceStrip == "300" and pause.recentChecks == ""
    doAssert pause.transfer.agreement.pending == 0 and pause.floatParam == 0.4
    doAssert unpackVerifiedPieces(pause.verifiedSnapshot, 3) == "300"
    echo "PASS: optimistic tail bytes are visible once and excluded from verified and paused state"
    when compiles(pm.pieces[2].optimisticVerified):
      doAssert snapshotPieces(pm) == "315"
      let start = getMonoTime()
      var checks: RecentChecks
      checks.rememberCheck(2, start)
      doAssert checks.recentVerified(pm, start) == ""
      pm.applyVerification(2, true)
      doAssert pm.verifiedCount == 2 and pm.optimisticCount == 0
      doAssert snapshotPieces(pm) == "316"
      doAssert verifiedFileProgress(info, "316") == @[0.6]
      let verified = pauseSnapshot(id, tc)
      doAssert verified.pieceMapData == "306"
      doAssert verified.pieceStrip == "306" and verified.recentChecks == ""
      doAssert verified.fileProgress == @[0.6] and verified.floatParam == 0.6
      doAssert verified.transfer.agreement.confirmed == 1 and verified.transfer.agreement.pending == 0
      doAssert unpackVerifiedPieces(verified.verifiedSnapshot, 3) == "303"
      echo "PASS: completed background verification survives refresh and pause without inflating progress"
      doAssert checks.recentVerified(pm, start + initDuration(milliseconds = 1999)) == "2"
      doAssert checks.recentVerified(pm, start + initDuration(seconds = 2)) == ""
      checks.rememberCheck(2, start)
      for i in 0 ..< recentCheckLimit:
        checks.rememberCheck(0, start)
      doAssert checks.recentVerified(pm, start) == "" # evicted and standard
      # Admission and commit both happened before the next refresh. The
      # offscreen row still receives activity without a full detail map.
      gVisibleDetails.store(dmPieceMap)
      gSelectedTorrentIdAtomic.store(-1)
      gClients[id] = tc
      doAssert tc.events.trySend(ClientEvent(kind: cekPieceStateChanged,
        changedPieceState: psOptimistic, changedPieceIndex: 2))
      doAssert tc.events.trySend(ClientEvent(kind: cekPieceVerified,
        pieceState: psVerified, pieceIndex: 2))
      for i in 0 .. 1: doAssert tc.events.trySend(ClientEvent(kind: cekProgress))
      doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
      runCps(drainClientEvents(id, tc))
      let samples = gEventQueue.drainAll()
      doAssert samples.len == 3
      for event in samples[0..1]:
        doAssert event.kind == uiProgress and event.pieceMapData == ""
        doAssert event.pieceStrip == "316" and event.recentChecks == "2"
        doAssert event.transfer.agreement.pending == 0
      doAssert samples[^1].kind == uiStopped
      doAssert samples[^1].pieceStrip == "306" and samples[^1].recentChecks == ""
      doAssert injectEvent(gRuntime, samples[0])
      discard processUiEvents()
      doAssert gTorrents[0].recentChecks == "2"
      doAssert injectEvent(gRuntime, verified)
      discard processUiEvents()
      doAssert gTorrents[0].recentChecks == "" and gTorrents[0].pieceStrip == "306"
      gClients.del(id)
      echo "PASS: fast checks survive coalescing, expire, and clear at pause"
