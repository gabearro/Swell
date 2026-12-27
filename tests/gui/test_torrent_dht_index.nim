## An in-memory bridge and isolated loopback DHT contacts. No public bootstrap,
## tracker, user session, or payload directory.
import std/[importutils, tempfiles]
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"
import cps/io/[udp, streams, buffered]
import cps/bittorrent/[bencode, dht, peer_protocol]
import cps/bittorrent/sha1 as digests
import ../../examples/gui/torrent/dht_catalog
import ../../examples/gui/torrent/dht_resolver

const Loopback = "127.0.0.1"

proc sampleKey(n: int): NodeId =
  result[0] = byte(n)
  result[19] = 0xff

proc v2(n: int): string = bytesToHex(sampleKey(n)) & repeat("cd", 12)

proc infoBytes(name: string, restricted = false): string =
  let node = bDict()
  node["name"] = bStr(name)
  node["length"] = bInt(1)
  node["piece length"] = bInt(16384)
  node["pieces"] = bStr(newString(20))
  if restricted: node["private"] = bInt(1)
  encode(node)

proc folderBytes(name: string): string =
  let node = bDict()
  let first = bDict()
  first["path"] = bList(bStr("Reports"), bStr("October.pdf"))
  first["length"] = bInt(1)
  let second = bDict()
  second["path"] = bList(bStr("Reports"), bStr("November.pdf"))
  second["length"] = bInt(1)
  node["name"] = bStr(name)
  node["files"] = bList(first, second)
  node["piece length"] = bInt(16384)
  node["pieces"] = bStr(newString(20))
  encode(node)

proc resetLibrary(root: string) =
  bridgeResetForTest()
  gEventLoopRunning = true  # keep every UI command in its manual mailbox
  gDownloadDir = root

proc discoveryCommands(root: string) =
  resetLibrary(root)
  doAssert gRuntime.indexChecksPerMinute == 0 and not gRuntime.indexEnabled
  for rate in [-1, 2, 60]:
    handleConnectionCommand($(%*{"token": "invalid", "operation": "index-budget",
                                  "data": {"checksPerMinute": rate}}))
    doAssert gCommandQueue.drainAll().len == 0 and gRuntime.indexChecksPerMinute == 0
  handleConnectionCommand($(%*{"token": "change", "operation": "index-budget",
                                "data": {"checksPerMinute": 4}}))
  doAssert gCommandQueue.drainAll()[0].connectionTask.checksPerMinute == 4
  doAssert gRuntime.indexChecksPerMinute == 4 and not gRuntime.indexEnabled
  let saved = parseJson(buildSessionJson())
  resetLibrary(root)
  discard restoreSessionFromJson(saved)
  doAssert gRuntime.indexChecksPerMinute == 4 and not gRuntime.indexEnabled
  handleConnectionCommand($(%*{"token": "lookup", "operation": "index-search",
    "data": {"query": "reports", "order": "availability", "includeFiles": true, "since": 42}}))
  let task = gCommandQueue.drainAll()[0].connectionTask
  doAssert task.includeFiles and task.indexOrder == "availability" and task.indexedSince == 42
  doAssert not task.prioritizeResults
  handleConnectionCommand($(%*{"token": "bad", "operation": "index-check", "data": {"hash": "bad"}}))
  doAssert gCommandQueue.drainAll().len == 0
  handleConnectionCommand($(%*{"token": "clear", "operation": "index-clear"}))
  doAssert gCommandQueue.drainAll()[0].connectionTask.operation == "index-clear"
  doAssert gRuntime.indexChecksPerMinute == 0 and not gRuntime.indexEnabled
  restoreSettings(%*{"dhtIndexChecksPerMinute": 3})
  doAssert gRuntime.indexChecksPerMinute == 0
  echo "PASS: index budget round trip, invalid values, query controls and Clear"

proc libraryKeys(root: string) =
  resetLibrary(root)
  let hash = bytesToHex(sampleKey(1))
  let rows = %*{"torrents": [
    {"path": "one.torrent", "paused": true, "private": true,
     "infoHash": hash.toUpperAscii, "hashV1": hash, "hashV2": v2(2)},
    {"path": "two.torrent", "private": true, "infoHash": v2(3), "hashV1": bytesToHex(sampleKey(4))},
    {"path": "three.torrent", "paused": true, "infoHash": bytesToHex(sampleKey(5))},
    {"magnetUri": "magnet:?xt=urn:btih:" & bytesToHex(sampleKey(6)), "paused": false},
    {"magnetUri": "magnet:?xt=urn:btih:" & bytesToHex(sampleKey(7)) &
       "&xt=urn:btmh:1220" & v2(8), "private": true, "paused": true}
  ]}
  doAssert restoreSessionFromJson(rows) == 0
  let keys = gRuntime.indexExclusions
  doAssert gTorrents[0].paused and gTorrents[1].clientActive
  for i in [1, 2, 3, 4, 7, 8]: doAssert keys.excludes(sampleKey(i)), $i
  for i in [5, 6, 9]: doAssert not keys.excludes(sampleKey(i))
  for cmd in gCommandQueue.drainAll(): doAssert cmd.indexExclusions == keys
  let pending = gTorrents[3].id
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: pending,
    protocol: ProtocolSnapshot(isPrivate: true), totalPieces: 1, pieceLength: 4, floatParam6: 4,
    hashV1: bytesToHex(sampleKey(6)), hashV2: v2(9)))
  discard processUiEvents()
  doAssert keys.excludes(sampleKey(6)) and keys.excludes(sampleKey(9))
  doAssert gTorrents[3].protocol.isPrivate
  let id = registerTorrent("cold", "", true, @[], torrentPath = "cold.torrent")
  doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: id,
    protocol: ProtocolSnapshot(isPrivate: true), intParam: 1, text3: bytesToHex(sampleKey(10))))
  discard processUiEvents()
  doAssert keys.excludes(sampleKey(10))
  let late = registerTorrent("late", "", false, @[], torrentPath = "late.torrent")
  gRuntime.shuttingDown = true
  doAssert injectEvent(gRuntime, UiEvent(kind: uiClientReady, torrentId: late,
    protocol: ProtocolSnapshot(isPrivate: true), text3: bytesToHex(sampleKey(11)), hashV2: v2(12)))
  saveFinalPauses()
  let saved = parseJson(buildSessionJson())
  resetLibrary(root)
  doAssert restoreSessionFromJson(saved) == 0
  for i in 1..12:
    doAssert gRuntime.indexExclusions.excludes(sampleKey(i)) == (i != 5), $i
  echo "PASS: active, paused, late, hybrid and v2-only routing exclusions survive a session round trip"

proc admissions(root: string) =
  resetLibrary(root)
  let source = root / "restricted.torrent"
  let raw = infoBytes("restricted", true)
  let key = digests.sha1(raw)
  writeFile(source, "d4:info" & raw & "e")
  validateImports($(%*[source]), "abcd")
  let read = gCommandQueue.drainAll()[0]
  let event = inspectImports(read.imports, read.indexExclusions)
  doAssert gRuntime.indexExclusions.excludes(key)
  rememberImports(event.imports)
  importTransfers("""{"token":"abcd"}""", root, """{"paused":true}""")
  doAssert gTorrents.len == 1 and gTorrents[0].protocol.isPrivate and gTorrents[0].paused
  resetLibrary(root)
  let response = UiEvent(kind: uiPreview, text: source, expectedLayout: bytesToHex(key),
                         protocol: ProtocolSnapshot(isPrivate: true))
  doAssert injectEvent(gRuntime, response)
  discard processUiEvents()
  doAssert gRuntime.indexExclusions.excludes(key)
  issue(tagAddTorrentFromFile, [input(fldAddTorrentPath, source), input(fldAddPaused, true)])
  doAssert gTorrents.len == 1 and gTorrents[0].paused and gTorrents[0].protocol.isPrivate
  doAssert parseJson(buildSessionJson())["torrents"][0]["private"].getBool
  echo "PASS: checked imports and previews protect paused private sources before first open"

proc privateDiscovery(root: string) =
  let alreadyStopped = pauseSnapshot(87, nil)
  doAssert alreadyStopped.kind == uiTorrentPaused and alreadyStopped.torrentId == 87
  doAssert not alreadyStopped.protocol.isPrivate and alreadyStopped.text3.len == 0
  resetLibrary(root)
  let topic = "magnet:?xt=urn:btih:" & bytesToHex(sampleKey(15))
  let original = "https://tracker.invalid/announce"
  let saved = topic & "&tr=" & encodeUrl(original) & "&x.pe=127.0.0.1:7777"
  doAssert restoreTorrentEntry(%*{"magnetUri": saved, "private": true, "paused": true})
  let row = addr gTorrents[0]
  var cmd = startCommand(row[], resume = true)
  cmd.indexExclusions = gRuntime.indexExclusions
  let prepared = prepareSource(cmd)
  doAssert prepared.meta == nil and cmd.originalPrivateMagnet
  cmd.config.enableTrackerExchange = true
  cmd.config.overrideTrackers = true
  cmd.config.trackerTiers = @[@["https://other.invalid/announce"]]
  cmd.config.peerCacheDir = root / "history"
  # Construct the client, never start it. A known private magnet must
  # apply identical restrictions on preview and after a resume/cache miss.
  defer: gWorkerNetwork = nil
  for proxy in [false, true]:
    let profile = ConnectionProfile(proxyKind: if proxy: 2 else: 0, persistPeers: true)
    let route = if proxy: NetworkRoute(proxyKind: pkSocks5, proxyHost: Loopback, proxyPort: 1080)
                else: NetworkRoute()
    gWorkerNetwork = PreparedNetwork(profile: profile, route: route)
    for preview in [false, true]:
      let tc = discoveryClient(cmd, prepared.magnet, preview = preview)
      doAssert tc.isPrivate and tc.config.route == route
      doAssert tc.config.metadataOnly == preview and tc.config.peerCacheDir.len == 0
      doAssert not tc.config.enableDht and not tc.config.enableLsd and not tc.config.enablePex
      doAssert not tc.config.enableTrackerExchange and not tc.config.enableHolepunch
      doAssert tc.config.disableMagnetPeers and not tc.config.enableWebSeed
      doAssert tc.config.sharedDht == nil and not tc.config.overrideTrackers
      doAssert tc.trackerTiers() == @[@[original]]
      tc.stop()
  doAssert not dirExists(root / "history")
  doAssertRaises(ValueError): discard discoveryClient(cmd, parseSourceMagnet(topic))
  let udpOnly = parseSourceMagnet(topic & "&tr=" & encodeUrl("udp://tracker.invalid:80/announce"))
  doAssertRaises(ValueError): discard discoveryClient(cmd, udpOnly)
  gAddMagnetLink = saved
  previewSource(false)
  doAssert gCommandQueue.drainAll()[0].originalPrivateMagnet
  gAddMagnetLink = topic & "&tr=" & encodeUrl("https://other.invalid/announce")
  previewSource(false)
  let other = gCommandQueue.drainAll()[0]
  doAssert not other.originalPrivateMagnet
  doAssertRaises(ValueError): discard sourcePreview(other)
  doAssertRaises(ValueError): discard discoveryClient(other, parseSourceMagnet(other.text), true)
  # A dual-topic link must also check its v2 route if the primary was
  # previously unknown.
  let alternate = "magnet:?xt=urn:btih:" & bytesToHex(sampleKey(16)) & "&xt=urn:btmh:1220" & v2(15)
  doAssert not addSource(alternate, true, root, true)
  doAssert gTorrents.len == 1
  echo "PASS: original tracker-only metadata recovery preserves proxy and refuses unrelated hints"

proc holdWrite(index: DhtIndex, gate: CpsVoidFuture) =
  privateAccess(DhtIndex)
  index.barrier = gate

proc catalogLifecycle(path: string): CpsVoidFuture {.cps.} =
  let exclusions = newDhtExclusions()
  let index = newDhtIndex(path, false, exclusions)
  let missing = await index.searchIndex("", "")
  doAssert missing["count"].getInt == 0 and not fileExists(path)
  let row = DhtEntry(name: "Public fixture", infoHash: bytesToHex(sampleKey(1)),
                     v2Hash: v2(2), files: 1, size: 14)
  await spawnBlocking(proc() {.gcsafe.} = catalogStore(path, row))
  let page = await index.searchIndex("fixture", "")
  doAssert page["results"].len == 1 and page["count"].getInt == 1
  let revision = page["revision"].getStr
  let tick = await index.searchIndex("fixture", revision)
  # A clock-minute boundary can legitimately expire the cached page.
  doAssert not tick.hasKey("results") or tick["revision"].getStr != revision
  let different = await index.searchIndex("other", revision)
  doAssert different["results"].len == 0 and different["revision"].getStr != revision
  let changed = await index.searchIndex("fixture", revision, "size", true)
  doAssert changed["results"].len == 1 and changed["revision"].getStr != revision
  exclusions.excludePrivate("", "", v2(2))
  let hidden = await index.searchIndex("fixture", revision)
  doAssert hidden["results"].len == 0 and hidden["revision"].getStr != revision
  # Stand in for a pending last write. Neither Pause nor Clear can acknowledge
  # work that is still in the old generation's executor barrier.
  index.enabled = true
  let pending = newCpsVoidFuture()
  index.holdWrite(pending)
  let another = DhtEntry(name: "Public second fixture", infoHash: bytesToHex(sampleKey(11)), files: 1)
  await spawnBlocking(proc() {.gcsafe.} = catalogStore(path, another))
  # A reply already dispatched to the disk executor must not publish
  # pre-clear matches to a saved-search monitor. Reads initiated while
  # clearing must wait for the destructive operation to retire.
  let priorRead = index.searchIndex("", "", prioritize = true)
  let pause = indexRequest(index, ClientConfig(), ConnectionTask(operation: "index-pause"))
  let clear = indexRequest(index, ClientConfig(), ConnectionTask(operation: "index-clear"))
  let concurrent = index.searchIndex("second", "")
  doAssert not pause.finished and not clear.finished and not index.enabled
  doAssert not concurrent.finished
  let cancelled = await priorRead
  doAssert cancelled["results"].len == 0 and cancelled["revision"].getStr == ""
  pending.complete()
  await waitAll([pause, clear])
  pause.read()
  clear.read()
  let replies = gEventQueue.drainAll()
  doAssert replies.len == 2 and replies[0].text.len == 0 and replies[1].text.len == 0
  let cleared = await index.searchIndex("", "")
  doAssert cleared["count"].getInt == 0 and cleared["results"].len == 0
  let after = await concurrent
  doAssert after["count"].getInt == 0 and after["results"].len == 0
  doAssert exclusions.excludes(sampleKey(2))
  echo "PASS: revision-aware local search, pause and clear honor the stop barrier"

when declared(startIndex):
  type RootScript = ref object
    sampled, later, lookups, held: seq[NodeId]
    heldPort, fallbackPort: uint16
    invalid, samples: int
    checks: seq[NodeId]
    scrapeMode: int

  proc serve(socket: UdpSocket, peerPort: uint16, script: RootScript, nodeIndex = 42) =
    let node = sampleKey(nodeIndex)
    socket.onRecv(4096, proc(data: string, address: Sockaddr_storage, length: SockLen) =
      try:
        var src = address
        let endpoint = extractEndpoint(cast[ptr SockAddr](addr src), length)
        let query = decodeDhtMessage(data)
        if endpoint[0] != Loopback or not query.isQuery:
          inc script.invalid
          return
        let id = query.transactionId
        var response: string
        case query.queryType
        of "ping": response = encodePingResponse(id, node)
        of "find_node": response = encodeFindNodeResponse(id, node, @[])
        of "sample_infohashes":
          inc script.samples
          let hashes = if script.samples == 1: script.sampled else: script.later
          response = encodeSampleResponse(id, node, DhtSamples(interval: 600,
            total: hashes.len, hashes: hashes))
        of "get_peers":
          if query.scrape and script.scrapeMode != 0:
            script.checks.add(query.infoHash)
            if script.scrapeMode == 3: return
            var filters: DhtFilters
            if script.scrapeMode == 1:
              filters.seeds.addScrapeIp("192.0.2.1")
              filters.seeds.addScrapeIp("192.0.2.2")
              filters.peers.addScrapeIp("192.0.2.3")
            response = encodeGetPeersResponse(id, node, "token", peers = @[(Loopback, 6123'u16)],
                                              filters = filters)
            if not socket.trySendToAddr(response, Loopback, endpoint[1]): inc script.invalid
            return
          script.lookups.add(query.infoHash)
          if query.scrape: inc script.invalid
          let port = if query.infoHash in script.held: script.heldPort
                     elif script.fallbackPort > 0 and script.lookups.len > 3: script.fallbackPort
                     else: peerPort
          response = encodeGetPeersResponse(id, node, "token", peers = @[(Loopback, port)])
        else:
          inc script.invalid
          return
        if not socket.trySendToAddr(response, Loopback, endpoint[1]): inc script.invalid
      except CatchableError: inc script.invalid)

  proc frame(reader: BufferedReader): CpsFuture[PeerMessage] {.cps.} =
    let header = await reader.readExact(4)
    let size = int(readUint32BE(header, 0))
    doAssert size in 1..4096
    let data = await reader.readExact(size)
    return decodeMessage(data)

  proc answer(server: TcpListener, raw: string, keys: DhtExclusions, blockKey: NodeId,
              delayMs = 0, drop = false): CpsVoidFuture {.cps.} =
    let connection = await server.accept()
    let stream = connection.AsyncStream
    let reader = newBufferedReader(stream, 4096)
    let wire = await reader.readExact(HandshakeLength)
    let hello = decodeHandshake(wire)
    doAssert hello.infoHash == digests.sha1(raw) and hello.supportsExtensions
    if blockKey != default(NodeId): keys.excludePrivate(bytesToHex(blockKey), "", "")
    await stream.write(encodeHandshake(hello.infoHash, sampleKey(19)))
    let msg = await reader.frame()
    let remote = bencode.decode(msg.extPayload)["m"].optInt(UtMetadataName).uint8
    var reg = newExtensionRegistry()
    discard reg.registerExtension(UtMetadataName)
    await stream.write(encodeMessage(extendedMsg(0, encodeExtHandshake(reg, raw.len))))
    let request = await reader.frame()
    doAssert decodeMetadataMsg(request.extPayload).msgType == mtRequest
    if delayMs > 0: await cpsSleep(delayMs)
    if drop:
      stream.close()
      return
    await stream.write(encodeMessage(extendedMsg(remote, encodeMetadataData(0, raw.len, raw))))
    let eof = reader.readExact(1)
    await waitAllOrTimeout([eof], 2000)
    doAssert eof.finished and (eof.hasError or eof.read().len == 0)
    stream.close()

  when declared(scrapeDhtSwarm):
    proc checkProbeFallback(): CpsVoidFuture {.cps.} =
      # Each half of the shortlist knows a different metadata peer.
      # A responsive first peer saves half the queries. Losing that peer
      # while a block is outstanding must still reach the second group.
      let first = tcpListen(Loopback, 0)
      let backup = tcpListen(Loopback, 0)
      let script = RootScript(fallbackPort: backup.localPort.uint16)
      var nodes: seq[DhtNode]
      var sockets: seq[UdpSocket]
      for i in 1..6:
        let socket = newUdpSocket()
        socket.bindAddr(Loopback, 0)
        sockets.add(socket)
        nodes.add(DhtNode(id: sampleKey(i), ip: Loopback, port: socket.localPort.uint16))
        socket.serve(first.localPort.uint16, script, i)
      let service = newDhtService(bindAddress = Loopback, bootstrapNodes = nodes)
      let lease = service.openDhtSampleLease()
      while not service.dhtHealth.ready or service.dhtHealth.nodes4 < 6: await cpsSleep(10)
      let stop = newCpsVoidFuture()
      var cfg = defaultConfig()
      cfg.sharedDht = service
      cfg.encryptionMode = emPreferPlaintext
      cfg.maxPeers = 2
      for drop in [false, true]:
        script.lookups.setLen(0)
        let raw = infoBytes(if drop: "Fallback" else: "First")
        let probe = resolveDhtMetadata(digests.sha1(raw), cfg, stop, 5000)
        await first.answer(raw, nil, default(NodeId), 450, drop)
        doAssert script.lookups.len == 3
        if drop: await backup.answer(raw, nil, default(NodeId))
        let meta = await probe
        doAssert meta != nil and meta.info.infoHash == digests.sha1(raw)
        doAssert script.lookups.len == (if drop: 6 else: 3)
      doAssert script.invalid == 0
      await lease.close()
      await service.shutdown()
      doAssert service.dhtHealth.pending == 0
      for socket in sockets:
        socket.cancelOnRecv()
        socket.close()
      first.close()
      backup.close()
      echo "PASS: an active metadata request defers redundant queries and a lost source resumes discovery"

  proc checkPreviewBudget(cfg: ClientConfig): CpsVoidFuture {.cps.} =
    let parent = gSharedBandwidthLimiter
    let preview = MetadataPreview(generation: 1)
    var cmd = BridgeCommand(kind: cmdPreview, metadataGeneration: 1, config: cfg)
    cmd.config.enableDht = false
    cmd.config.sharedDht = nil
    let source = PreparedSource(magnet: parseSourceMagnet("magnet:?xt=urn:btih:" & bytesToHex(sampleKey(90))))
    let running = preview.previewMagnet(cmd, source)
    doAssert preview.current != nil and gClients.len == 0
    let lookup = preview.current.bandwidthLimiter
    let download = transferBandwidth(TransferPolicy(downloadLimit: 5))
    when declared(newTransferLimiter):
      privateAccess(BandwidthLimiter)
      doAssert lookup.parent == parent and download.parent == parent
      doAssert lookup.weight == 1 and download.weight == 4
    else:
      doAssert lookup == parent and download == parent
    # A saturated transfer blocks a preview on the same budget. Unlimiting
    # one direction releases waiters while the other stays rate limited.
    let blocked = download.consume(MinBurstBytes, Download)
    let pending = lookup.consume(128, Download)
    doAssert not blocked.finished and not pending.finished
    var edited = cfg
    edited.downloadBandwidth = 0
    edited.uploadBandwidth = 8192
    edited.bandwidthPercent = 50
    doAssert enqueueCommand(BridgeCommand(kind: cmdSaveSettings, config: edited))
    await waitAll([blocked, pending])
    doAssert lookup.effectiveRate(Upload) == 4096 and lookup.effectiveRate(Download) == 0
    gRuntime.activeProfile = BandwidthProfile(name: "Evening", download: 12, upload: 3)
    doAssert enqueueCommand(BridgeCommand(kind: cmdSaveSettings, config: configSnapshot()))
    while lookup.effectiveRate(Upload) != 3072: await cpsSleep(1)
    doAssert parent == gSharedBandwidthLimiter and lookup.effectiveRate(Download) == 12288
    when declared(newTransferLimiter): doAssert download.effectiveRate(Download) == 5120
    gRuntime.activeProfile = BandwidthProfile()
    preview.retirePreview("")
    await waitAll(running)
    doAssert preview.current == nil
    echo "PASS: preview shares transfer bandwidth and follows manual and scheduled edits"

  proc checkIndex(path: string): CpsVoidFuture {.cps.} =
    let udpRoot = newUdpSocket()
    udpRoot.bindAddr(Loopback, 0)
    let peer = tcpListen(Loopback, 0)
    let service = newDhtService(bindAddress = Loopback, route = NetworkRoute(bindAddress: Loopback),
      bootstrapNodes = @[DhtNode(ip: Loopback, port: udpRoot.localPort.uint16)])
    var cfg = defaultConfig()
    cfg.sharedDht = service
    cfg.maxPeers = 1  # consume one sample at a time
    cfg.encryptionMode = emPreferPlaintext
    cfg.uploadBandwidth = 16384
    cfg.downloadBandwidth = 32768
    cfg.bandwidthPercent = 50
    var profile = defaultConnectionProfile()
    profile.bindAddress = Loopback
    let worker = commandProcessor(NetworkOptions(indexConfig: cfg, profile: profile,
      incomingPeersEnabled: not compiles(default(ClientConfig).disableIncomingPeers)))
    let parent = gSharedBandwidthLimiter
    doAssert parent != nil and gClients.len == 0
    doAssert parent.effectiveRate(Upload) == 8192 and parent.effectiveRate(Download) == 16384
    gDht = service
    let first = folderBytes("First")
    let restricted = infoBytes("Restricted", true)
    let late = infoBytes("Last")
    let excluded = newDhtExclusions()
    excluded.excludePrivate(bytesToHex(sampleKey(1)), "", v2(2))
    let script = RootScript(sampled: @[sampleKey(1), sampleKey(2), digests.sha1(first),
      sampleKey(3), digests.sha1(restricted), digests.sha1(late)])
    udpRoot.serve(peer.localPort.uint16, script)
    let index = newDhtIndex(path, true, excluded)
    index.configureIndex(cfg)
    doAssert index.indexStatus()["running"].getBool
    # 3 becomes private after the batch was read, before its own turn.
    await peer.answer(first, excluded, sampleKey(3))
    # Change rates with the index already running. A tiny rate keeps its
    # initial burst but makes later debits visible without timing assertions.
    var edited = cfg
    edited.uploadBandwidth = 1
    edited.downloadBandwidth = 1
    edited.bandwidthPercent = 100
    doAssert enqueueCommand(BridgeCommand(kind: cmdSaveSettings, config: edited))
    while parent.effectiveRate(Download) != 1: await cpsSleep(1)
    let sent = parent.buckets[Upload].tokens
    let received = parent.buckets[Download].tokens
    await peer.answer(restricted, excluded, default(NodeId))
    # The last hash becomes private after admission, during BEP 9.
    await peer.answer(late, excluded, digests.sha1(late))
    while index.indexStatus()["pending"].getInt > 0: await cpsSleep(10)
    await index.stopIndex()
    doAssert parent.buckets[Upload].tokens < sent - HandshakeLength
    doAssert parent.buckets[Download].tokens < received - HandshakeLength
    doAssert not index.indexStatus()["running"].getBool
    doAssert index.indexStatus()["sampled"].getInt == script.sampled.len
    doAssert index.indexStatus()["metadataAttempts"].getInt == 3
    doAssert index.indexStatus()["metadataVerified"].getInt == 1
    let page = await index.searchIndex("", "")
    doAssert page["count"].getInt == 1 and page["results"][0]["name"].getStr == "First"
    let filePage = await index.searchIndex("November", "", includeFiles = true)
    doAssert filePage["results"][0]["matchingFile"].getStr == "Reports/November.pdf"
    doAssert "October" notin $filePage
    await checkPreviewBudget(cfg)
    doAssert enqueueCommand(BridgeCommand(kind: cmdShutdown))
    await worker
    doAssert gSharedBandwidthLimiter == nil and gDht == nil
    doAssert script.lookups == @[digests.sha1(first), digests.sha1(restricted), digests.sha1(late)]
    doAssert script.invalid == 0 and service.dhtHealth().pending == 0
    udpRoot.cancelOnRecv()
    udpRoot.close()
    peer.close()
    echo "PASS: isolated DHT probes skip private aliases and pending keys, and persist only public metadata"

  type Load = ref object
    available: int
    downloading: bool

  proc headroom(load: Load): IndexHeadroom =
    result = proc(): tuple[slots: int, downloading: bool] =
      (load.available, load.downloading)

  when declared(checkAvailability):
    proc checkEstimates(path: string): CpsVoidFuture {.cps.} =
      let node = newUdpSocket()
      node.bindAddr(Loopback, 0)
      let script = RootScript(scrapeMode: 1)
      node.serve(0'u16, script)
      let service = newDhtService(bindAddress = Loopback,
        bootstrapNodes = @[DhtNode(ip: Loopback, port: node.localPort.uint16)])
      var cfg = defaultConfig()
      cfg.sharedDht = service
      cfg.maxPeers = 20
      let keys = newDhtExclusions()
      keys.excludePrivate("", "", v2(55))
      let index = newDhtIndex(path, true, keys)
      let load = Load(available: 10)
      let blocked = DhtEntry(name: "Known private alias", infoHash: bytesToHex(sampleKey(54)),
                            v2Hash: v2(55), files: 1)
      let visible = DhtEntry(name: "Visible", infoHash: bytesToHex(sampleKey(52)), files: 1)
      let requested = DhtEntry(name: "Selected", infoHash: bytesToHex(sampleKey(51)), files: 1)
      await spawnBlocking(proc() {.gcsafe.} = catalogStoreBatch(path, [blocked, visible, requested]))
      index.startIndex(cfg, headroom = load.headroom())
      while not service.dhtHealth().ready: await cpsSleep(10)
      await cpsSleep(250)
      doAssert index.indexStatus()["checksPerMinute"].getInt == 0 and script.checks.len == 0
      await index.checkAvailability(requested.infoHash)
      let repeated = index.checkAvailability(requested.infoHash)
      await waitAll([repeated])
      doAssert repeated.hasError
      let page = await index.searchIndex("", "", order = "availability")
      doAssert page["results"].len == 2 and page["results"][0]["infoHash"].getStr == requested.infoHash
      doAssert page["results"][0]["estimate"]["seeds"].getInt == 2
      doAssert page["estimates"].getInt == 1 and page["checks"].getInt == 1
      doAssert script.checks == @[sampleKey(51)]
      # No automatic work while a foreground download is underway.
      load.downloading = true
      script.scrapeMode = 2
      index.setCheckRate(12)
      await cpsSleep(1250)
      doAssert script.checks == @[sampleKey(51)]
      load.downloading = false
      while index.indexStatus()["checks"].getInt < 2: await cpsSleep(20)
      doAssert script.checks == @[sampleKey(51), sampleKey(52)]
      let contacts = await index.searchIndex("Visible", "")
      doAssert contacts["results"][0]["estimate"]["replies"].getInt == 0
      doAssert contacts["results"][0]["estimate"]["observed"].getInt == 1
      doAssert contacts["contactsOnly"].getInt == 1 and contacts["estimates"].getInt == 1
      let pending = DhtEntry(name: "New entry", infoHash: bytesToHex(sampleKey(53)), files: 1)
      await spawnBlocking(proc() {.gcsafe.} = catalogStore(path, pending))
      script.scrapeMode = 3
      index.setCheckRate(0)
      index.setCheckRate(12)
      await cpsSleep(500)
      doAssert script.checks.len == 2  # 12/minute requires a five second gap.
      await index.stopIndex()
      cfg.dhtFeatures.disableScrape = true
      index.startIndex(cfg, headroom = load.headroom())
      await cpsSleep(500)
      doAssert not index.indexStatus()["canCheck"].getBool and script.checks.len == 2
      let disabled = index.checkAvailability(pending.infoHash)
      await waitAll([disabled])
      doAssert disabled.hasError and script.checks.len == 2
      await index.stopIndex()
      cfg.dhtFeatures.disableScrape = false
      index.startIndex(cfg, headroom = load.headroom())
      while script.checks.len < 3: await cpsSleep(20)
      # Closing the budget cancels this unanswered check without recording a zero.
      index.setCheckRate(0)
      while index.indexStatus(){"checking"}.getStr.len > 0: await cpsSleep(10)
      let late = DhtEntry(name: "Newly private", infoHash: bytesToHex(sampleKey(56)), files: 1)
      await spawnBlocking(proc() {.gcsafe.} = catalogStore(path, late))
      let checking = index.checkAvailability(late.infoHash)
      while script.checks.len < 4: await cpsSleep(10)
      keys.excludePrivate(late.infoHash, "", "")
      doAssert index.indexStatus(){"checking"}.getStr.len == 0
      await waitAll([checking])
      doAssert checking.hasError
      let hidden = await index.searchIndex("Newly", "")
      doAssert hidden["results"].len == 0
      await index.stopIndex()
      await service.shutdown()
      doAssert service.dhtHealth().pending == 0 and script.invalid == 0 and script.lookups.len == 0
      doAssert script.checks == @[sampleKey(51), sampleKey(52), sampleKey(53), sampleKey(56)]
      doAssert index.indexStatus()["checks"].getInt == 2
      node.cancelOnRecv()
      node.close()
      echo "PASS: opt-in read-only availability checks, private aliases, demand, pacing and cancellation"

  proc checkAdaptive(path: string): CpsVoidFuture {.cps.} =
    let node = newUdpSocket()
    node.bindAddr(Loopback, 0)
    let service = newDhtService(bindAddress = Loopback,
      bootstrapNodes = @[DhtNode(ip: Loopback, port: node.localPort.uint16)])
    let server = tcpListen(Loopback, 0)
    let script = RootScript()
    for i in 1..16: script.sampled.add(sampleKey(i))
    node.serve(server.localPort.uint16, script)
    let load = Load()
    let index = newDhtIndex(path, true)
    var cfg = defaultConfig()
    cfg.sharedDht = service
    cfg.maxPeers = 50
    cfg.encryptionMode = emPreferPlaintext
    index.startIndex(cfg, headroom = load.headroom())
    while not service.dhtHealth().ready: await cpsSleep(10)
    await cpsSleep(250)
    doAssert script.samples == 0 and index.indexStatus()["pending"].getInt == 0
    load.available = 16
    load.downloading = true
    var held: seq[TcpStream]
    for i in 0 ..< 4:
      let next = await server.accept()
      held.add(next)
    doAssert index.indexStatus()["resolving"].getInt == 4
    load.downloading = false
    for i in 4 ..< 8:
      let next = await server.accept()
      held.add(next)
    doAssert index.indexStatus()["resolving"].getInt == 8
    # Keep the existing connections open as the available budget drops.
    # Replacements may start only after foreground traffic releases slots.
    load.available = 0
    doAssert index.indexStatus()["resolving"].getInt == 8
    for socket in held: socket.close()
    while index.indexStatus()["resolving"].getInt > 0: await cpsSleep(10)
    doAssert index.indexStatus()["pending"].getInt == 8
    load.available = 2
    let replacement = await server.accept()
    doAssert index.indexStatus()["resolving"].getInt == 1
    await index.stopIndex()
    replacement.close()
    await service.shutdown()
    doAssert script.samples == 1 and script.invalid == 0 and service.dhtHealth().pending == 0
    server.close()
    node.cancelOnRecv()
    node.close()
    echo "PASS: index pauses at zero headroom, scales from four to eight probes and resumes within budget"

  proc nextSampleDue(service: DhtService) =
    # Advance only this isolated service's next poll. Leave both contacts'
    # advertised cooldowns intact so the other contact must supply batch two.
    privateAccess(DhtService)
    service.nextSample = getMonoTime()

  proc checkPipeline(path: string): CpsVoidFuture {.cps.} =
    let a = newUdpSocket()
    let b = newUdpSocket()
    a.bindAddr(Loopback, 0)
    b.bindAddr(Loopback, 0)
    let service = newDhtService(bindAddress = Loopback,
      bootstrapNodes = @[DhtNode(ip: Loopback, port: a.localPort.uint16),
                         DhtNode(ip: Loopback, port: b.localPort.uint16)])
    let waiting = tcpListen(Loopback, 0)
    let peer = tcpListen(Loopback, 0)
    let first = infoBytes("Quick")
    let second = infoBytes("Next")
    let script = RootScript(held: @[sampleKey(51), sampleKey(52)], heldPort: waiting.localPort.uint16)
    script.sampled = @[script.held[0], digests.sha1(first), digests.sha1(second), script.held[1]]
    for i in 60 ..< 72: script.sampled.add(sampleKey(i))
    for i in 80 ..< 96: script.later.add(sampleKey(i))
    a.serve(peer.localPort.uint16, script)
    b.serve(peer.localPort.uint16, script, 43)
    let index = newDhtIndex(path, true)
    var cfg = defaultConfig()
    cfg.sharedDht = service
    cfg.encryptionMode = emPreferPlaintext
    cfg.maxPeers = 0
    index.startIndex(cfg)
    doAssert not index.indexStatus()["running"].getBool
    cfg.maxPeers = 50
    cfg.route = NetworkRoute(proxyKind: pkSocks5, proxyHost: Loopback, proxyPort: 1080)
    index.startIndex(cfg)
    doAssert not index.indexStatus()["running"].getBool and script.samples == 0
    cfg.route = NetworkRoute()
    cfg.maxPeers = 4 # Two concurrent probes with room for two endpoints each.
    index.startIndex(cfg)
    let parked = await waiting.accept()
    let slow = newBufferedReader(parked.AsyncStream, 4096)
    let opening = await slow.readExact(HandshakeLength)
    doAssert decodeHandshake(opening).infoHash == script.held[0]
    let stopped = slow.readExact(1)
    # The first metadata peer never replies. A free worker must request
    # the third key without waiting for that peer or the next sample.
    await peer.answer(first, nil, default(NodeId))
    await peer.answer(second, nil, default(NodeId))
    let other = await waiting.accept()
    let next = newBufferedReader(other.AsyncStream, 4096)
    let hello = await next.readExact(HandshakeLength)
    doAssert decodeHandshake(hello).infoHash == script.held[1]
    let closed = next.readExact(1)
    doAssert not stopped.finished and script.samples == 1
    let before = index.indexStatus()
    doAssert before["count"].getInt == 2 and before["resolving"].getInt == 2
    doAssert before["pending"].getInt == 14 and before["sampled"].getInt == 16
    service.nextSampleDue()
    # Both resolvers are parked but the sampler can take a full second
    # response without issuing a third peer lookup.
    while index.indexStatus()["pending"].getInt < 30: await cpsSleep(10)
    let status = index.indexStatus()
    doAssert script.samples == 2 and script.invalid == 0
    doAssert status["sampled"].getInt == 32 and status["resolving"].getInt == 2
    doAssert status["pending"].getInt == 30 and status["nodes"].getInt == 2
    doAssert status["nodes4"].getInt == 2 and status["nodes6"].getInt == 0
    when compiles(service.dhtHealth().recentContacts):
      doAssert status["recentContacts"].getInt == 2
      doAssert status["sampleReplies"].getInt == 2 and status["sampleFailures"].getInt == 0
    let page = await index.searchIndex("", "")
    doAssert page["results"].len == 2 and not stopped.finished and not closed.finished
    # A restart immediately followed by clear must drain the old generation
    # without admitting a queued key or reviving either metadata socket.
    let draining = index.stopIndex()
    index.startIndex(cfg)
    let clear = index.clearIndex()
    await waitAll([draining, clear])
    draining.read()
    clear.read()
    await waitAllOrTimeout([stopped, closed], 1000)
    doAssert stopped.finished and (stopped.hasError or stopped.read().len == 0)
    doAssert closed.finished and (closed.hasError or closed.read().len == 0)
    for hash in script.lookups: doAssert hash in script.sampled[0..3]
    let empty = await index.searchIndex("", "")
    doAssert not empty["running"].getBool and not empty["enabled"].getBool
    doAssert empty["pending"].getInt == 0 and empty["resolving"].getInt == 0
    doAssert empty["results"].len == 0 and empty["sampled"].getInt == 0 and script.samples == 2
    await service.shutdown()
    doAssert service.dhtHealth().pending == 0
    parked.close()
    other.close()
    peer.close()
    waiting.close()
    a.cancelOnRecv()
    b.cancelOnRecv()
    a.close()
    b.close()
    echo "PASS: a blocked peer permits two verified results and a second sample, with 28 queued hashes and two probes"

proc main() =
  let root = createTempDir("cps-index-test-", "").expandFilename
  defer: removeDir(root)
  putEnv("HOME", root)
  gLogFile = open(root / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  discoveryCommands(root)
  libraryKeys(root)
  admissions(root)
  privateDiscovery(root)
  resetLibrary(root)
  let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 2)
  try:
    let lifecycle = withTimeout(catalogLifecycle(root / "catalog.sqlite"), 5000)
    runCps(lifecycle)
    lifecycle.read()
    when declared(startIndex):
      when declared(checkEstimates):
        let checks = withTimeout(checkEstimates(root / "checks.sqlite"), 16000)
        runCps(checks)
        checks.read()
      let online = withTimeout(checkIndex(root / "isolated.sqlite"), 12000)
      runCps(online)
      online.read()
      let pipeline = withTimeout(checkPipeline(root / "pipeline.sqlite"), 12000)
      runCps(pipeline)
      pipeline.read()
      when declared(checkProbeFallback):
        let adaptive = withTimeout(checkAdaptive(root / "adaptive.sqlite"), 15000)
        runCps(adaptive)
        adaptive.read()
        let backup = withTimeout(checkProbeFallback(), 10000)
        runCps(backup)
        backup.read()
  finally:
    shutdownMtRuntime(loop)
    gEventLoopRunning = false

main()
