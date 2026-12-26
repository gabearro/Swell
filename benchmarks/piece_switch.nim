## Run with nim c -r -d:release benchmarks/piece_switch.nim.
## Run the real progress sampler and select actions against synthetic clients.
## No listeners, disk scans, external peers, or real library are needed.
include ../examples/gui/torrent/bridge
include "../tests/gui/bridge_actions.nim.inc"

proc sample(id: int, tc: TorrentClient): UiEvent =
  doAssert tc.events.trySend(ClientEvent(kind: cekProgress))
  doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
  runCps(drainClientEvents(id, tc))
  var events = gEventQueue.drainAll()
  doAssert events.len == 2 and events[0].kind == uiProgress
  result = move events[0]

proc measure(counts: openArray[int], files, rounds: int) =
  bridgeResetForTest()
  gEventLoopRunning = true
  defer:
    gEventLoopRunning = false
    gClients.clear()
  var expected: seq[string]
  var progress: seq[UiEvent]
  for id, count in counts:
    let name = "Test " & $id
    let size = count.int64 * 16384
    let info = TorrentInfo(name: name, pieceLength: 16384, totalLength: size,
      pieces: repeat('x', count * 20), files: @[FileEntry(path: name, length: size)])
    let client = newTorrentClient(TorrentMetainfo(info: info))
    when compiles(client.initialCheckComplete): client.initialCheckComplete = true
    for i in countup(id, count - 1, 3): client.pieceMgr.restoreVerifiedPiece(i)
    gClients[id] = client
    gTorrents.add TorrentState(id: id, name: name, clientActive: true, status: tsDownloading,
      pieceCount: count, pieceLength: 16384, totalSize: size.float, wantedBytes: size.float)
    # The number of file rows affects the inspector payload, independently
    # of the total bytes in the piece manager.
    for i in 0..<files:
      gTorrents[id].fileInfo.add (name & "/file-" & $i,
        (size * (i+1) div files) - (size * i div files))
    expected.add(snapshotPieces(client.pieceMgr))
  for id in 0..<counts.len:
    let tc = gClients[id]
    progress.add sample(id, tc)
    gClients[id] = tc
  gDirtyMask = 0
  var latencies: seq[int64]
  var firstFrame, sent: int
  for n in 0..<rounds+4:
    let id = n mod counts.len
    doAssert injectEvent(gRuntime, progress[id])
    discard processUiEvents()
    gDirtyMask = 0
    let start = getMonoTime()
    let patch = issue(tagSelectTorrent, [input(fldSelectedTorrentId, id),
      input(fldDetailTab, 4)], 7)
    let elapsed = (getMonoTime() - start).inNanoseconds
    let grid = patch.stringValue(fldPieceMapData)
    if n >= 4:
      latencies.add(elapsed)
      sent += patch.statePatch.len
      if grid.len > 0: inc firstFrame
    if grid.len > 0: doAssert grid == expected[id]
    let calls = gCommandQueue.drainAll()
    if grid.len == 0: doAssert calls.len > 0
    for call in calls:
      doAssert call.kind == cmdReadPieceMap and call.intParam == id
      runCps(readVisiblePieces(id, gClients[id]))
      discard issue(tagPoll, [], 7)
    doAssert gPieceMapData == expected[id]
  latencies.sort()
  echo files, " files, ", counts, " pieces: first-frame grids ", firstFrame, "/", rounds,
    ", median ", latencies[rounds div 2].float / 1000, " us, p95 ",
    latencies[(rounds * 95 - 1) div 100].float / 1000, " us, mean patch ", sent div rounds, " bytes"

  let selected = gSelectedTorrentId
  let active = UiEvent(kind: uiPieceMap, torrentId: selected, pieceMapData: expected[selected],
    availability: gTorrents[selected].availability, requests: "0:1:0:1")
  doAssert injectEvent(gRuntime, active)
  let patch = issue(tagPoll, [], 7)
  doAssert patch.stringValue(fldPieceRequests) == active.requests
  echo "Requests-only patch ", patch.statePatch.len, " bytes"

measure([1_924, 2_904, 1_475, 25_390], 1, 100)
measure([25_390, 25_390], 10_000, 30)
measure([250_003, 250_003], 1, 30)

proc detailUpdates(tab, count: int) =
  # A single file or a single peer changed, with a stable collection size.
  # Time the bridge poll only, including the comparison and serialization.
  bridgeResetForTest()
  gEventLoopRunning = true
  defer: gEventLoopRunning = false
  let id = registerTorrent("Detail", "", true, @[])
  let ts = addr gTorrents[0]
  ts.paused = false
  ts.status = tsDownloading
  var sample = UiEvent(kind: uiProgress, torrentId: id)
  let files = tab == 1
  if files:
    sample.snapshotMask = dmFiles
    for i in 0..<count:
      ts.fileInfo.add(("Example/file-" & $i, 1_000_000'i64))
    sample.fileProgress = newSeq[float](count)
    ts.fileProgress = sample.fileProgress
  else:
    sample.snapshotMask = dmPeers
    sample.intParam2 = count
    for i in 0..<count:
      sample.peerSnapshot.add(PeerSnapshotEntry(address: "192.0.2." & $(i+1) & ":6881",
        clientName: "Example", source: "Incoming", transport: "uTP", flags: "HPT"))
  issue(tagSelectTorrent, [input(fldSelectedTorrentId, id), input(fldDetailTab, tab)], 7)
  var durations: seq[int64]
  var sent = 0
  const rounds = 60
  for i in 0 ..< rounds + 4:
    let active = count div 2
    if files:
      sample.fileProgress[active] = (i+1).float / 100.0
    else:
      sample.peerSnapshotTime = (i+1).float
      sample.peerSnapshot[active].traffic = PeerTraffic(receiving: true, down: (i+1).float * 16384)
    doAssert injectEvent(gRuntime, sample)
    let start = getMonoTime()
    let patch = issue(tagPoll, [], 7)
    let elapsed = (getMonoTime() - start).inNanoseconds
    doAssert patch.statePatch.len > 0
    if i >= 4:
      durations.add(elapsed)
      sent += patch.statePatch.len
  durations.sort()
  echo "One of ", count, (if files: " files" else: " peers"),
    ", median ", durations[rounds div 2].float / 1000, " us, p95 ",
    durations[(rounds * 95 - 1) div 100].float / 1000, " us, mean patch ",
    sent div rounds, " bytes"

detailUpdates(1, 10_000)
detailUpdates(2, 80)
