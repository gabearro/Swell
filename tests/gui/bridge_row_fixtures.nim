## Test-only entry point for cross-language parity and decode benchmarks.
## Use exactly the same writer and request negotiation as the shipped library.
include ../../examples/gui/torrent/bridge

proc writeRowFixtures(folder: string, benchmark: bool) =
  bridgeResetForTest()
  defer: bridgeResetForTest()
  block overview:
    var demo = TorrentState(id: 91, status: tsDownloading, peerCount: 2)
    let start = peerSampleTime()
    proc point(n: int) =
      demo.recordActivity(UiEvent(kind: uiProgress, torrentId: demo.id,
        sampledAt: start + n.float, floatParam: n.float * 1000, floatParam2: 128,
        metrics: ActivityMetrics(available: true, requests: n, interested: 2)))
    proc save(label: string, receipt = 0, compact = true): int =
      var fields: seq[PatchField]
      fields.addOverview(addr demo, compact, receipt)
      doAssert fields.len == 1 and fields[0].fieldId == fldTransferActivity
      let payload = fields[0].payload
      doAssert payload.len > 0
      var data = newString(1 + payload.len)
      data[0] = char(fields[0].valueType)
      copyMem(addr data[1], unsafeAddr payload[0], payload.len)
      writeFile(folder / (label & ".graph"), data)
      gRuntime.publishedTrace.revision
    for i in 1..120: point(i)
    for i in 1..64: demo.activityEvent("network", "Example network change " & $i)
    let full = save("start")
    point(121)
    let step = save("step", full)
    demo.activityEvent("tracker", "Tracker replied")
    let events = save("event", step)
    point(122)
    point(123)
    discard save("pair", events)
    discard save("repair", full)
    discard save("legacy", compact = false)

  proc snapshot(label: string, mask: uint32, id = fldTorrents,
                indices: seq[int] = @[], first = -1) =
    for compact in [false, true]:
      var request = [0'u8, 0, 0, 0, 0, 0, 7, (if compact: 128'u8 else: 0'u8)]
      let envelope = decodeRequestEnvelope(addr request[0], request.len.uint32)
      doAssert not envelope.malformed and envelope.compactRows == compact
      doAssert envelope.indexedUpdates and envelope.appendUpdates and envelope.binaryMessages
      let patch = buildPatchBinary(false, mask, indices, first, indices, true, envelope.compactRows)
      # A state patch uses the same TLVs as a request, without the action tag.
      var framed = @[0'u8, 0, 0, 0]
      framed.add(patch)
      let fields = decodeRequestFields(addr framed[0], framed.len.uint32)
      var found = false
      for field in fields:
        if field.fieldId != id: continue
        doAssert not found
        found = true
        doAssert (field.valueType == RowValueType) == compact
        var data = newString(1 + field.payload.len)
        data[0] = char(field.valueType)
        doAssert field.payload.len > 0
        copyMem(addr data[1], unsafeAddr field.payload[0], field.payload.len)
        writeFile(folder / (label & (if compact: ".rows" else: ".json")), data)
      doAssert found

  if benchmark:
    for i in 1..10_008:
      gTorrents.add TorrentState(id: i, name: "Linux " & $i, status: tsSeeding,
        progress: 1.0, pieceCount: 20, pieceStrip: repeat('3', 20), verifiedPieces: 20,
        wantedProgress: 1, totalSize: 1_000_000, wantedBytes: 1_000_000, completedDate: "Yesterday")
      if i == 500 or i == 10_000:
        snapshot($i, dmTorrents)
        gTorrents[249].uploadRate = 131_072
        snapshot("one" & $i, dmTorrents, indices = @[249])
        gTorrents[249].uploadRate = 0
    snapshot("append", dmTorrents, first = 10_000)
    for i in 0..<32_768:
      gFiles.add((i, "Directory/Track " & $i, 1_048_576.0, 0.25, "normal", 0.0))
    snapshot("files", dmFiles, fldFiles)
    for i in 1..500:
      gPeers.add(("192.0.2.1:" & $i, "Peer", 256.0, 8192.0, 0.5, "T", "TCP",
                  "DHT", "TCP", $i, false))
    snapshot("peers", dmPeers, fldPeers)
    return

  snapshot("empty", dmTorrents)
  for i in 1..4:
    gTorrents.add TorrentState(id: i, name: "Café 🌊\n\"" & $i, status: tsSeeding,
      progress: 0.625, uploaded: 5_000_000_000.0, pieceCount: 8, downloaded: 1024.0,
      policy: TransferPolicy(position: i, tags: "Linux,images", protectLastSeed: i != 3),
      downloadDir: "/Volumes/Externe/")
  gTorrents[0].policy.temporaryLimitUntil = 2_100_000_000
  gTorrents[0].policy.temporaryDownload = 256
  gTorrents[0].policy.seedHealthyCopies = 3
  gTorrents[0].protocol.webSeedBytes = 524_288
  gTorrents[0].protocol.holepunchAttempts = 2
  gTorrents[0].protocol.dhtConnects = 1
  gTorrents[0].protocol.dhtIntroduced = 1
  gTorrents[0].protocol.dhtEnabled = true
  gTorrents[0].completion = CompletionMove(target: "/Volumes/Externe/Done", volumeId: "SSD")
  gTorrents[0].seed = SeedInsights(sampled: true, knownPeers: 4, observedCopies: 2,
    connected: 5, readyPeers: 2, interested: 3, active: 2)
  snapshot("torrents", dmTorrents)
  gTorrents[0].completion = nil
  gTorrents[0].policy.temporaryLimitUntil = 0
  gTorrents[0].protocol.webSeedBytes = 0
  gTorrents[2].name = "Changed"
  snapshot("delta", dmTorrents, indices = @[0, 2])
  gTorrents.add TorrentState(id: 5, name: "Fifth", status: tsPaused)
  snapshot("append", dmTorrents, first = 4)

  gTrackers.add TrackerState(url: "https://tracker.example.org/announce?token=hidden",
    status: "working", completed: -1, seeders: 42, source: "Original")
  snapshot("trackers", dmTrackers, fldTrackers)
  for i in 0..2:
    gFiles.add((i, "Dir/Name " & $i, 4096.0, 0.25, "high", 128.0))
    gPeers.add(("[2001:db8::1]:" & $(6881+i), "Swell", 256.0, 131072.0, 0.5,
                "H", "Incoming", "DHT", "uTP", $i, i == 1))
  snapshot("files", dmFiles, fldFiles)
  snapshot("peers", dmPeers, fldPeers)
  gDetailTab = 1
  gFiles[0].progress = 1
  snapshot("file-delta", dmFiles, fldFiles, @[0])
  gDetailTab = 2
  gPeers[1].inbound = false
  snapshot("peer-delta", dmPeers, fldPeers, @[1])

when appType == "lib":
  proc swell_test_settings(start: cint): cint {.cdecl, exportc, dynlib.} =
    ## Exercise the real Save/Cancel path with an in-memory library. Hold
    ## commands in the mailbox so tests never open a listener or contact peers.
    ensureInit()
    if start != 0 and gEventLoopRunning: return 0
    bridgeResetForTest()
    gEventLoopRunning = start != 0
    gSessionLoaded = start != 0
    gShutdownComplete.store(false)
    if start != 0: gRuntime.portMappingEnabled = false
    result = 1

  proc swell_test_rows(folder: cstring): cint {.cdecl, exportc, dynlib.} =
    if gInitialized: return 0
    writeRowFixtures($folder, false)
    result = 1
else:
  if paramCount() == 1: writeRowFixtures(paramStr(1), true)
  else: quit("Pass a temporary benchmark directory")
