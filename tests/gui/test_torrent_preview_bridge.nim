## Exercise preview, file choices, persisted priorities and verified playback
## through the real command thread. No public trackers or router discovery.
## -d:testPublicMagnet opts into fetching Sintel's HTTPS metadata only.
import std/tempfiles
import cps/bittorrent/sha1 as digests
import cps/io/buffered
from cps/io/streams import AsyncStream, write, close
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

when declared(scrapeDhtSwarm):
  import cps/io/udp
  from cps/bittorrent/dht import DhtNode, DhtFilters, decodeDhtMessage, encodePingResponse,
    encodeFindNodeResponse, encodeGetPeersResponse, addScrapeIp

  proc checkPreviewDhtOnly(): CpsVoidFuture {.cps.} =
    const local = "127.0.0.1"
    let node = newUdpSocket()
    node.bindAddr(local, 0)
    let root = DhtNode(id: digests.sha1("preview root"), ip: local, port: node.localPort.uint16)
    let cfg = ClientConfig(enableDht: true, route: NetworkRoute(bindAddress: local))
    doAssert gDht == nil
    gDht = newDhtService(bindAddress = local, route = cfg.route, bootstrapNodes = @[root])
    let cmd = BridgeCommand(text: "trackerless.torrent", config: cfg, metadataGeneration: 33,
                            indexExclusions: newDhtExclusions())
    let target = digests.sha1("trackerless fixture")
    let check = beginSwarm(cmd, TorrentMetainfo(info: TorrentInfo(infoHash: target)))
    doAssert check.running != nil
    var answered = false
    while not answered:
      let packet = await node.recvFrom(4096)
      let query = decodeDhtMessage(packet.data)
      var response: string
      case query.queryType
      of "ping": response = encodePingResponse(query.transactionId, root.id)
      of "find_node": response = encodeFindNodeResponse(query.transactionId, root.id, @[])
      of "get_peers":
        doAssert query.scrape and not query.noSeed and query.infoHash == target
        var counts: DhtFilters
        counts.peers.addScrapeIp("192.0.2.1")
        counts.seeds.addScrapeIp("192.0.2.2")
        counts.seeds.addScrapeIp("192.0.2.3")
        response = encodeGetPeersResponse(query.transactionId, root.id, "token", filters = counts)
        answered = true
      else: doAssert false, "unexpected pre-add DHT query"
      doAssert node.trySendToAddr(response, local, packet.port)
    await check.running
    let events = gEventQueue.drainAll()
    doAssert events.len >= 3 and events[^1].kind == uiSwarm and events[^1].metadataGeneration == 33
    let partial = parseJson(events[^2].text2)
    let summary = parseJson(events[^1].text2)
    doAssert partial["state"].getStr == "checking" and partial["dhtReplies"].getInt == 1
    doAssert summary["state"].getStr == "finished" and summary["trackerReplies"].getInt == 0
    doAssert summary["dhtPeers"].getInt == 1 and summary["dhtSeeds"].getInt == 2
    doAssert gTorrents.len == 0 and gDht.dhtHealth().pending == 0
    await gDht.shutdown()
    gDht = nil
    node.close()
    echo "PASS: trackerless Add preview delivers live and final counts from a loopback DHT"

  proc answerScrape(listener: TcpListener): CpsVoidFuture {.cps.} =
    let socket = await listener.accept()
    let stream = socket.AsyncStream
    let reader = newBufferedReader(stream, 4096)
    let line = await reader.readLine("\r\n")
    doAssert line.startsWith("GET /scrape?") and "info_hash=" in line
    doAssert "peer_id=" notin line and "port=" notin line
    while true:
      let header = await reader.readLine("\r\n")
      if header.len == 0: break
    let data = "d5:filesd20:" & repeat('x', 20) &
      "d8:completei12e10:downloadedi4e10:incompletei7eeee"
    await stream.write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: " &
      $data.len & "\r\n\r\n" & data)
    stream.close()

  proc checkPreviewSwarm() =
    let counts = SwarmPreview()
    doAssert not counts.takeTrackerReply(-1, 200) and counts.trackerReplies == 0
    doAssert counts.takeTrackerReply(0, 0) and counts.trackerReplies == 1
    doAssert counts.takeTrackerReply(30, 2) and counts.takeTrackerReply(8, 25)
    doAssert counts.trackerSeeds == 8 and counts.trackerPeers == 25
    doAssert counts.takeTrackerReply(16, 17) and counts.trackerSeeds == 16 and counts.trackerPeers == 17
    let listener = tcpListen("127.0.0.1", 0)
    defer: listener.close()
    let url = "http://127.0.0.1:" & $listener.localPort & "/announce"
    var config = ClientConfig(enableTrackerScrape: true, route: NetworkRoute(bindAddress: "127.0.0.1"))
    var meta = TorrentMetainfo(announce: url,
      announceList: @[@[url, url], @["wss://web.invalid", "https://a.invalid/no-scrape"]])
    for i in 0 ..< 20: meta.info.infoHash[i] = byte('x')
    doAssert previewTrackers(meta, config) == @[url]
    var many = meta
    for i in 0 ..< 100:
      many.announceList.add(@["udp://tracker" & $i & ".invalid:8000/path"])
    doAssert previewTrackers(many, config).len == MaxPreviewTrackers
    config.disableTrackerUrlData = true
    doAssert previewTrackers(many, config) == @[url]
    config.enableTrackerScrape = false
    doAssert previewTrackers(many, config).len == 0
    let cmd = BridgeCommand(text: "draft.torrent", config: config, metadataGeneration: 32,
                            indexExclusions: newDhtExclusions())
    let disabled = beginSwarm(cmd, meta)
    doAssert disabled.running == nil
    doAssert parseJson(gEventQueue.drainAll()[0].text2)["state"].getStr == "disabled"
    var enabled = cmd
    enabled.config.enableTrackerScrape = true
    let response = answerScrape(listener)
    let check = beginSwarm(enabled, meta)
    doAssert check.running != nil
    let completed = withTimeout(check.running, 6000)
    runCps(completed)
    completed.read()
    doAssert response.finished and not response.hasError
    let events = gEventQueue.drainAll()
    doAssert events.len >= 2 and events[^1].kind == uiSwarm and events[^1].metadataGeneration == 32
    let summary = parseJson(events[^1].text2)
    doAssert summary["state"].getStr == "finished" and summary["trackerReplies"].getInt == 1
    doAssert summary["trackerSeeds"].getInt == 12 and summary["trackerPeers"].getInt == 7
    doAssert url notin events[^1].text2 and gTorrents.len == 0
    let cancelled = beginSwarm(enabled, meta)
    cancelled.stop()
    runCps(withTimeout(cancelled.running, 1000))
    doAssert cancelled.running.finished
    let partial = gEventQueue.drainAll()
    doAssert partial.len == 1 and parseJson(partial[0].text2)["state"].getStr == "checking"
    meta.info.isPrivate = true
    doAssert beginSwarm(enabled, meta).running == nil
    doAssert parseJson(gEventQueue.drainAll()[0].text2) == %*{"state": "private"}
    meta.info.isPrivate = false
    enabled.indexExclusions.excludePrivate(bytesToHex(meta.info.infoHash), "", "")
    doAssert beginSwarm(enabled, meta).running == nil
    doAssert parseJson(gEventQueue.drainAll()[0].text2) == %*{"state": "private"}
    echo "PASS: pre-add loopback scrape, overlapping counts, tracker limits, privacy and cancellation"
    let dhtCheck = withTimeout(checkPreviewDhtOnly(), 7000)
    runCps(dhtCheck)
    dhtCheck.read()

proc seekCancellation() =
  # Stand in for a delayed disk read. Superseding it must neither wait
  # for the device nor append a chain of tasks to the previous worker.
  let read = newCpsFuture[string]()
  let worker = newCpsVoidFuture()
  let service = PlaybackService(running: worker, pendingRead: read)
  for i in 1..100:
    service.schedulePlayback($(%*{"token": i, "id": 0, "file": 0,
      "offset": i * 12000, "length": (if i == 100: 0 else: 8192)}), true)
    doAssert read.isCancelled and service.running == worker
    doAssert service.latest.token == i and service.generation == i
  doAssert service.latest.length == 0
  worker.complete()
  echo "PASS: seeking cancels stale playback waiters and keeps one pending request"

when declared(readPlayback) and declared(setPlaybackWindow) and declared(pieceDeadline):
  proc playbackDeadlines(home: string) =
    # Drive a private, unstarted client through the same range frames as
    # AVFoundation, inspecting the scheduler with no concurrent worker.
    gEventLoopRunning = true
    defer:
      gEventLoopRunning = false
      bridgeResetForTest()
    let info = TorrentInfo(name: "demo", totalLength: 1_048_576, pieceLength: 16384,
      pieces: repeat('x', 64 * 20), files: @[FileEntry(path: "demo", length: 1_048_576)])
    let tc = newTorrentClient(TorrentMetainfo(info: info), ClientConfig())
    tc.state = csDownloading
    tc.storageMgr = newStorageManager(info, home)
    gClients[7] = tc
    defer: gClients.del(7)
    let service = PlaybackService()
    proc readRange(token, offset, length: int) =
      let request = $(%*{"token": token, "id": 7, "file": 0,
                         "offset": offset, "length": length, "rate": 0})
      issue(tagReadPreview, [input(fldPreviewRequest, request)], capabilities = 7)
    proc startRange(cmd: BridgeCommand) =
      doAssert cmd.kind == cmdReadPlayback and cmd.boolParam
      service.schedulePlayback(cmd.text, cmd.boolParam)
    proc finishRange() =
      let completed = withTimeout(service.running, 5000)
      runCps(completed)
      completed.read()
    let probe = $(%*{"token": 10, "id": 7, "file": 0, "offset": 0,
                     "length": 4096, "verifiedOnly": true})
    issue(tagReadPreview, [input(fldPreviewRequest, probe)], capabilities = 7)
    startRange(gCommandQueue.drainAll()[0])
    finishRange()
    let probeEvents = gEventQueue.drainAll()
    doAssert probeEvents.len == 1 and parseJson(probeEvents[0].text)["waiting"].getBool
    doAssert not tc.playbackWindow.active and tc.pieceDeadline(0) == 0
    echo "PASS: Quick Look rejects an unverified prefix without scheduling missing pieces"
    for i, offset in [0, 983_040]:
      readRange(i + 1, offset, 65_536)
      startRange(gCommandQueue.drainAll()[0])
      finishRange()
      let events = gEventQueue.drainAll()
      doAssert events.len == 1 and parseJson(events[0].text)["waiting"].getBool
      doAssert tc.playbackWindow.offset == offset and tc.pieceDeadline(offset div 16384) > 0
      when declared(setStreamingWindow):
        doAssert tc.playbackWindow.streaming and not tc.playbackWindow.automatic
    doAssert tc.pieceDeadline(0) == 0
    # Hold the client lock to park a real range read. Its delayed
    # completion must not publish a stale response or block the close.
    runCps(lock(tc.mtx))
    try:
      readRange(3, 983_040, 65_536)
      startRange(gCommandQueue.drainAll()[0])
      for _ in 1 .. 16:
        if service.pendingRead != nil: break
        runCps(cpsYield())
      let pending = service.pendingRead
      doAssert pending != nil and not pending.finished
      # A full queue may decline a new read, but the sheet closes just once.
      # Losing its zero-length request would leave the deadline active.
      for _ in 1 .. MailboxMaxCapacity:
        doAssert gCommandQueue.send(BridgeCommand(kind: cmdSaveSettings))
      readRange(4, 0, 65_536)
      doAssert gCommandQueue.count.load() == MailboxMaxCapacity
      readRange(5, 0, 0)
      let commands = gCommandQueue.drainAll()
      doAssert commands.len == MailboxMaxCapacity + 1
      startRange(commands[^1])
      doAssert pending.isCancelled
    finally:
      unlock(tc.mtx)
    finishRange()
    doAssert service.current == nil and not tc.playbackWindow.active and tc.pieceDeadline(60) == 0
    doAssert gEventQueue.drainAll().len == 0
    echo "PASS: header and trailer deadlines clear on close even with a full command queue"

when compiles(ClientConfig(allowLocalMagnetPeers: true)):
  proc resolvePrivateReview(home, raw, tracker: string): string =
    # A real BEP 9 metadata exchange with one loopback peer. Only this
    # fixture grants the preview client permission to use a local x.pe.
    let listener = tcpListen("127.0.0.1", 0)
    defer: listener.close()
    let meta = parseTorrent("d4:info" & raw & "e")
    let seed = newTorrentClient(meta, ClientConfig(downloadDir: home / "fixture",
      sharedListener: listener, sharedNatMgr: NatManager(protocol: npNone),
      maxPeers: 2, encryptionMode: emPreferPlaintext))
    let serving = seed.start()
    defer:
      seed.stop()
      runCps(withTimeout(serving, 5000))
      serving.read()
    doAssert runCps(withTimeout(seed.events.recv(), 5000)).kind == cekStarted
    result = "magnet:?xt=urn:btih:" & meta.info.magnetCacheKey & "&tr=" & encodeUrl(tracker) &
      "&x.pe=127.0.0.1:" & $listener.localPort()
    inc gRuntime.previewGeneration
    doAssert enqueueCommand(BridgeCommand(kind: cmdPreview, text: result, boolParam: true,
      metadataGeneration: gRuntime.previewGeneration, config: ClientConfig(
        downloadDir: home / "unused", allowLocalMagnetPeers: true, maxPeers: 2,
        encryptionMode: emPreferPlaintext)))
    let incoming = runCps(withTimeout(listener.accept(), 6000))
    seed.handleIncomingPeer(incoming, "127.0.0.1", gSharedListener.localPort.uint16)
    let deadline = getMonoTime() + initDuration(seconds = 8)
    while gRuntime.previewHash != meta.info.magnetCacheKey:
      doAssert getMonoTime() < deadline and gRuntime.addPreviewError.len == 0, gRuntime.addPreviewError
      runCps(cpsSleep(10))
      issue(tagPoll)
    doAssert gRuntime.addPreviewSource == result and gRuntime.previewPrivate
    doAssert not dirExists(home / "unused")

proc previewChecks() =
  let home = createTempDir("cps-preview-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  let root = sessionDir.expandTilde.normalizedPath
  doAssert root.startsWith(home & DirSep)
  createDir(root)
  let folder = home / "Payloads"
  createDir(folder)
  let source = home / "media.torrent"
  let piece = repeat("play", 4096)
  let content = piece & repeat("back", 4096)
  var raw = "d5:filesld6:lengthi32768e4:pathl8:tone.waveed6:lengthi16384e4:pathl7:ext.txteee" &
    "4:name5:media12:piece lengthi16384e6:pieces60:"
  for value in [piece, content[16384..^1], repeat('x', 16384)]:
    for b in digests.sha1(value): raw.add(char(b))
  raw.add "7:privatei1ee"
  writeFile(source, "d4:info" & raw & "e")
  let key = bytesToHex(digests.sha1(raw))
  let magnet = "magnet:?xt=urn:btih:" & key & "&so=1"
  doAssert cacheMagnetInfo(root, key, raw)
  writeFile(sessionFile.expandTilde, $(%*{"settings": {
    "downloadDir": folder, "portMappingEnabled": false, "utpEnabled": false,
    "dhtEnabled": false, "pexEnabled": false, "lsdEnabled": false,
    "webSeedEnabled": false, "trackerScrapeEnabled": false, "holepunchEnabled": false
  }, "torrents": []}))
  gLogFile = open(home / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  when declared(playbackDeadlines): playbackDeadlines(home)
  when declared(checkPreviewSwarm): checkPreviewSwarm()
  gSharedListener = tcpListen("127.0.0.1", 0)
  gRuntime.portMappingEnabled = false
  gUtpEnabled = false
  issue(tagStartPoll)
  defer:
    issue(tagAppShutdown)
    doAssert bridgeWaitShutdown(10_000) == 0
  template eventually(check: untyped) =
    block:
      let until = getMonoTime() + initDuration(seconds = 12)
      while not (check):
        doAssert getMonoTime() < until, "Waiting for " & astToStr(check) & " " & gStatusText
        sleep(10)
        issue(tagPoll)
        if gTorrents.len > 0: doAssert gTorrents[0].status != tsError, gTorrents[0].errorText

  proc awaitField(id: uint16, binary = false): string =
    let until = getMonoTime() + initDuration(seconds = 12)
    while result.len == 0:
      doAssert getMonoTime() < until, "Waiting for field " & $id & " " & gRuntime.addPreviewError
      sleep(10)
      let flags = if binary: 7'u16 else: 0'u16
      result = issue(tagPoll, capabilities = flags).stringValue(id,
        if binary: bridgeTypeMessage else: bridgeTypeString)
      doAssert gRuntime.addPreviewError.len == 0, gRuntime.addPreviewError

  when defined(testPublicMagnet):
    const sintelHash = "08ada5a7a6183aae1e09d831df6748d566095a10"
    const sintel = "magnet:?xt=urn:btih:" & sintelHash &
      "&dn=Sintel&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F" &
      "&xs=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2Fsintel.torrent"
    issue(tagPreviewTorrent, [input(fldAddTorrentPath, ""), input(fldAddMagnetLink, sintel)])
    let response = parseJson(awaitField(fldAddPreviewJSON))
    doAssert response["infoHash"].getStr == sintelHash and response["files"].len > 0
    let checked = loadMagnetInfo(root, parseMagnet(sintel))
    doAssert checked != nil and checked.announceList.len == 8 and checked.urlList.len == 1
    var secure = 0
    for tier in checked.announceList:
      for url in tier:
        if url.startsWith("wss://"): inc secure
    doAssert secure == 3 and gTorrents.len == 0 and not dirExists(folder / "Sintel")
    issue(tagCancelPreview)
    echo "PASS: Sintel preview cached all eight tracker tiers including three WSS trackers"

  issue(tagPreviewTorrent, [input(fldAddTorrentPath, source)])
  issue(tagCancelPreview)
  issue(tagPreviewTorrent, [input(fldAddTorrentPath, ""), input(fldAddMagnetLink, magnet)])
  let cached = parseJson(awaitField(fldAddPreviewJSON))
  doAssert gRuntime.addPreviewSource == magnet
  doAssert parseJson(gRuntime.addSwarmJSON)["state"].getStr == "private"
  doAssert cached["infoHash"].getStr == key and cached["files"].len == 2
  doAssert cached["files"][0]["priority"].getStr == "skip"
  doAssert not dirExists(folder / "media") and gTorrents.len == 0
  echo "PASS: stale generation canceled, cached magnet preview respects file selection without payload I/O"

  issue(tagCancelPreview)
  let alternate = magnet & "&tr=https%3A%2F%2Fother.invalid%2Fannounce"
  issue(tagPreviewTorrent, [input(fldAddTorrentPath, ""), input(fldAddMagnetLink, alternate)])
  let sameLayout = parseJson(awaitField(fldAddPreviewJSON))
  doAssert sameLayout["infoHash"].getStr == key and gRuntime.previewPrivate
  doAssert parseJson(gRuntime.addSwarmJSON)["state"].getStr == "private"
  issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, alternate), input(fldAddPaused, true),
    input(fldAddDownloadDir, folder), input(fldAddFilePriorities, """["skip","high"]""")])
  doAssert gTorrents.len == 0 and gRuntime.duplicate == nil
  doAssert gShowAddTorrent and gRuntime.addError == PrivateReviewRequired
  doAssert "original .torrent file" in gRuntime.addError and "other.invalid" notin gRuntime.addError
  doAssert gRuntime.indexExclusions.excludes(key) and not dirExists(folder / "media")
  issue(tagCancelPreview)
  echo "PASS: a cached private preview cannot make an alternate tracker the original source"

  issue(tagPreviewTorrent, [input(fldAddTorrentPath, source), input(fldAddMagnetLink, "")])
  let local = parseJson(awaitField(fldAddPreviewJSON))
  doAssert local["files"][0]["priority"].getStr == "normal" and not dirExists(folder / "media")
  doAssert parseJson(gRuntime.addSwarmJSON)["state"].getStr == "private"
  issue(tagAddTorrentFromFile, [input(fldAddTorrentPath, source), input(fldAddPaused, true),
    input(fldAddDownloadDir, folder), input(fldAddFilePriorities, """["high","skip"]""")])
  eventually(gTorrents.len == 1 and gTorrents[0].fileInfo.len == 2)
  doAssert gTorrents[0].paused and not dirExists(folder / "media")
  doAssert gTorrents[0].filePriorities == @["high", "skip"]
  issue(tagSetDetailTab, [input(fldDetailTab, 4)])
  doAssert gPieceMapData == "000" and gTorrents[0].verifiedPieces == 0
  issue(tagSetDetailTab, [input(fldDetailTab, 0)])
  createDir(folder / "media")
  writeFile(folder / "media" / "tone.wav", piece)
  let id = gTorrents[0].id
  issue(tagResumeTorrent, [input(fldActionTorrentId, id)])
  eventually(gTorrents[0].verifiedPieces == 1 and gTorrents[0].history != nil and
             gTorrents[0].history.samples.len > 0)
  when declared(configureFiles):
    # Older clients create all files on open, before applying priorities.
    doAssert not fileExists(folder / "media" / "ext.txt")
  let graph = parseJson(activityJSON(addr gTorrents[0]))
  doAssert graph["samples"][0]["verifiedBytes"].getFloat == 16384
  doAssert graph["samples"][0]["peers"].getInt == 0
  issue(tagSetDetailTab, [input(fldDetailTab, 4)])
  when declared(pieceRequests):
    eventually(gTorrents[0].availability == "AAA")
  doAssert gPieceMapData == "300"
  echo "PASS: disk scan, pre-start priorities, activity and availability through real bridge"

  when declared(readPlayback) and declared(setPlaybackWindow):
    proc media(token, file, offset, length: int): JsonNode =
      issue(tagReadPreview, [input(fldPreviewRequest, $(%*{
        "token": token, "id": id, "file": file, "offset": offset, "length": length, "rate": 128
      }))])
      if length == 0: return
      result = parseJson(awaitField(fldPreviewResult))
      doAssert result["token"].getInt == token
    let quickLook = issue(tagReadPreview, [input(fldPreviewRequest, $(%*{
      "token": (1 shl 48) + 1, "id": id, "file": 0, "offset": 0, "length": 4096,
      "verifiedOnly": true
    }))], capabilities = 7)
    doAssert quickLook.diagnostics == ""
    let excerpt = awaitField(fldPreviewResult, binary = true)
    doAssert excerpt == "\x01\0\0\0\0\0\x01\0" & piece[0 ..< 4096]
    echo "PASS: Quick Look receives the verified prefix through the binary preview channel"
    let playable = media(1, 0, 4, 16380)
    doAssert b64.decode(playable["data"].getStr) == piece[4..^1]
    let pending = media(2, 0, 16380, 8)
    doAssert pending["waiting"].getBool and not pending.hasKey("data")
    let skipped = media(3, 1, 0, 4)
    doAssert skipped["error"].getStr.len > 0 and not skipped.hasKey("data")
    discard media(4, 0, 0, 0)
    issue(tagPauseTorrent, [input(fldActionTorrentId, id)])
    eventually(gTorrents[0].paused)
    let paused = media(5, 0, 0, 4)
    doAssert paused["error"].getStr.len > 0 and not paused.hasKey("data")
    writeFile(folder / "media" / "tone.wav", content)
    issue(tagResumeTorrent, [input(fldActionTorrentId, id)])
    eventually(gTorrents[0].status == tsSelected and gTorrents[0].verifiedPieces == 2)
    doAssert b64.decode(media(6, 0, 16380, 8)["data"].getStr) == "playback"
    let token = 0x102030405.int
    let message = issue(tagReadPreview, [input(fldPreviewRequest, $(%*{
      "token": token, "id": id, "file": 0, "offset": 16380, "length": 8
    }))], capabilities = 7)
    doAssert message.diagnostics == ""
    let packet = awaitField(fldPreviewResult, binary = true)
    doAssert packet == "\x05\x04\x03\x02\x01\0\0\0playback"
    discard media(7, 0, 0, 0)
    echo "PASS: verified range streaming, waiting for missing bytes, skip, close, pause, recheck and seek"

    issue(tagPauseTorrent, [input(fldActionTorrentId, id)])
    eventually(gTorrents[0].paused and not gTorrents[0].pausePending)
    let path = folder / "media" / "tone.wav"
    doAssert gSelectedTorrentId == id
    doAssert b64.decode(media(8, 0, 16380, 8)["data"].getStr) == "playback"
    doAssert gTorrents[0].paused and not gTorrents[0].clientActive
    doAssert media(9, 1, 0, 4).hasKey("error")
    discard media(10, 0, 0, 0)
    var alteredPayload = content
    alteredPayload[0] = char(ord(alteredPayload[0]) xor 1)
    writeFile(path, alteredPayload)
    # The requested four bytes are intact. The containing piece is not.
    let corrupt = media(11, 0, 8, 4)
    doAssert corrupt.hasKey("error") and not corrupt.hasKey("data")
    discard media(12, 0, 0, 0)
    removeFile(path)
    let gone = media(13, 0, 0, 4)
    doAssert gone.hasKey("error") and not gone.hasKey("data") and not fileExists(path)
    discard media(14, 0, 0, 0)
    writeFile(path, content)
    doAssert b64.decode(media(15, 0, 0, 4)["data"].getStr) == content[0..<4]
    discard media(16, 0, 0, 0)
    doAssert gTorrents[0].paused and not gTorrents[0].clientActive
    doAssert not fileExists(folder / "media" / "ext.txt")
    issue(tagResumeTorrent, [input(fldActionTorrentId, id)])
    eventually(gTorrents[0].status == tsSelected and gTorrents[0].verifiedPieces == 2)
    echo "PASS: completed paused files play across a piece boundary, rehash on reopen and never create missing files"

  when declared(resolvePrivateReview):
    # The bridge worker owns the process default reactor. Keep this
    # fixture's seeder on its own reactor with exactly one consumer.
    let peerRuntime = newCurrentThreadRuntime().toHandle
    var peerContext = enter(peerRuntime)
    defer:
      getEventLoop(peerRuntime).shutdownGracefully()
      leave(peerContext)
    let listener = tcpListen("127.0.0.1", 0)
    defer: listener.close()
    let tracker = "http://127.0.0.1:" & $listener.localPort & "/announce"
    let reviewed = resolvePrivateReview(home, raw.replace("5:media", "5:trial"), tracker)
    let reviewedHash = gRuntime.previewHash
    let rows = gTorrents.len
    doAssert gRuntime.indexExclusions.excludes(reviewedHash)
    doAssert reviewed notin buildSessionJson()
    issue(tagCancelPreview)
    issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, reviewed), input(fldAddPaused, true),
      input(fldAddDownloadDir, folder)])
    doAssert gTorrents.len == rows and gRuntime.addError == PrivateReviewRequired
    let changed = reviewed.replace(encodeUrl(tracker), encodeUrl(tracker & "/other"))
    proc previewAndAdd(uri: string) =
      issue(tagPreviewTorrent, [input(fldAddTorrentPath, ""), input(fldAddMagnetLink, uri)])
      discard awaitField(fldAddPreviewJSON)
      doAssert gRuntime.previewHash == reviewedHash and gRuntime.previewPrivate
      issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, uri), input(fldAddPaused, true),
        input(fldAddDownloadDir, folder), input(fldAddFilePriorities, """["high","skip"]""")])
    for other in [changed, reviewed & "&x.pe=127.0.0.1:7777"]:
      previewAndAdd(other)
      doAssert gTorrents.len == rows and gRuntime.duplicate == nil
      doAssert gRuntime.addError == PrivateReviewRequired and tracker notin gRuntime.addError
      issue(tagCancelPreview)
    previewAndAdd(reviewed)
    eventually(gTorrents.len == rows + 1 and gTorrents[^1].fileInfo.len == 2)
    doAssert gTorrents[^1].paused and gTorrents[^1].magnetUri == reviewed
    doAssert gTorrents[^1].protocol.isPrivate and startCommand(gTorrents[^1]).originalPrivateMagnet
    doAssert gTorrents[^1].announceUrls == @[tracker]
    previewAndAdd(changed)
    doAssert gTorrents.len == rows + 1 and gRuntime.duplicate != nil
    doAssert gRuntime.duplicate.privateSource and gRuntime.duplicate.proposed.len == 0
    doAssert gTorrents[^1].magnetUri == reviewed and gTorrents[^1].announceUrls == @[tracker]
    issue(tagHideAddTorrent)
    echo "PASS: exact private magnet survives Cancel, altered trackers and hints cannot replace it"

    let first = resolvePrivateReview(home, raw.replace("5:media", "5:first"), tracker)
    issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, first), input(fldAddPaused, true),
      input(fldAddDownloadDir, folder)])
    doAssert gTorrents.len == rows + 2 and gTorrents[^1].protocol.isPrivate
    doAssert gTorrents[^1].magnetUri == first and gTorrents[^1].announceUrls == @[tracker]
    echo "PASS: a new private magnet can be added directly after its first successful review"

  # A public cached layout is still eligible for a normal reviewed add.
  gDhtEnabled = false
  gTrackerScrapeEnabled = false
  let publicRaw = raw.replace("5:media", "5:other").replace("7:privatei1ee", "e")
  let publicHash = bytesToHex(digests.sha1(publicRaw))
  let publicLink = "magnet:?xt=urn:btih:" & publicHash & "&so=0"
  doAssert cacheMagnetInfo(root, publicHash, publicRaw)
  let countBefore = gTorrents.len
  issue(tagPreviewTorrent, [input(fldAddTorrentPath, ""), input(fldAddMagnetLink, publicLink)])
  discard awaitField(fldAddPreviewJSON)
  doAssert not gRuntime.previewPrivate and not gRuntime.indexExclusions.excludes(publicHash)
  issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, publicLink), input(fldAddPaused, true),
    input(fldAddDownloadDir, folder)])
  eventually(gTorrents.len == countBefore + 1 and gTorrents[^1].fileInfo.len == 2)
  doAssert gTorrents[^1].magnetUri == publicLink and not gTorrents[^1].protocol.isPrivate
  doAssert gTorrents[^1].filePriorities == @["normal", "skip"]
  echo "PASS: a reviewed public cache hit remains eligible for normal magnet admission"

seekCancellation()
previewChecks()
