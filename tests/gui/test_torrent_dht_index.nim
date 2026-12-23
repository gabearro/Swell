## An in-memory bridge and one isolated DHT contact. No public bootstrap,
## tracker, app worker, user session, or payload directory.
import std/[importutils, tempfiles]
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"
import cps/io/[udp, streams, buffered]
import cps/bittorrent/[bencode, dht, peer_protocol]
import cps/bittorrent/sha1 as digests
import ../../examples/gui/torrent/dht_catalog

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

proc resetLibrary(root: string) =
  bridgeResetForTest()
  gEventLoopRunning = true  # keep every UI command in its manual mailbox
  gDownloadDir = root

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
  doAssert not tick.hasKey("results")
  exclusions.excludePrivate("", "", v2(2))
  let hidden = await index.searchIndex("fixture", revision)
  doAssert hidden["results"].len == 0 and hidden["revision"].getStr != revision
  # Stand in for a pending last write. Neither Pause nor Clear can acknowledge
  # work that is still in the old generation's executor barrier.
  index.enabled = true
  let pending = newCpsVoidFuture()
  index.holdWrite(pending)
  let pause = indexRequest(index, ClientConfig(), ConnectionTask(operation: "index-pause"))
  let clear = indexRequest(index, ClientConfig(), ConnectionTask(operation: "index-clear"))
  doAssert not pause.finished and not clear.finished and not index.enabled
  pending.complete()
  await waitAll([pause, clear])
  pause.read()
  clear.read()
  let replies = gEventQueue.drainAll()
  doAssert replies.len == 2 and replies[0].text.len == 0 and replies[1].text.len == 0
  let cleared = await index.searchIndex("", "")
  doAssert cleared["count"].getInt == 0 and cleared["results"].len == 0
  doAssert exclusions.excludes(sampleKey(2))
  echo "PASS: revision-aware local search, pause and clear honor the stop barrier"

when declared(startIndex):
  type RootScript = ref object
    sampled, lookups: seq[NodeId]
    invalid: int

  proc serve(socket: UdpSocket, peerPort: uint16, script: RootScript) =
    let node = sampleKey(42)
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
          response = encodeSampleResponse(id, node, DhtSamples(interval: 600,
            total: script.sampled.len, hashes: script.sampled))
        of "get_peers":
          script.lookups.add(query.infoHash)
          if query.scrape: inc script.invalid
          response = encodeGetPeersResponse(id, node, "token", peers = @[(Loopback, peerPort)])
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

  proc answer(server: TcpListener, raw: string, keys: DhtExclusions, blockKey: NodeId): CpsVoidFuture {.cps.} =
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
    await stream.write(encodeMessage(extendedMsg(remote, encodeMetadataData(0, raw.len, raw))))
    let eof = reader.readExact(1)
    await waitAllOrTimeout([eof], 2000)
    doAssert eof.finished and (eof.hasError or eof.read().len == 0)
    stream.close()

  proc checkIndex(path: string): CpsVoidFuture {.cps.} =
    let udpRoot = newUdpSocket()
    udpRoot.bindAddr(Loopback, 0)
    let peer = tcpListen(Loopback, 0)
    let service = newDhtService(bindAddress = Loopback,
      bootstrapNodes = @[DhtNode(ip: Loopback, port: udpRoot.localPort.uint16)])
    var cfg = defaultConfig()
    cfg.sharedDht = service
    cfg.maxPeers = 1  # consume one sample at a time
    cfg.encryptionMode = emPreferPlaintext
    let first = infoBytes("First")
    let restricted = infoBytes("Restricted", true)
    let late = infoBytes("Last")
    let excluded = newDhtExclusions()
    excluded.excludePrivate(bytesToHex(sampleKey(1)), "", v2(2))
    let script = RootScript(sampled: @[sampleKey(1), sampleKey(2), digests.sha1(first),
      sampleKey(3), digests.sha1(restricted), digests.sha1(late)])
    udpRoot.serve(peer.localPort.uint16, script)
    let index = newDhtIndex(path, true, excluded)
    index.startIndex(cfg)
    doAssert index.indexStatus()["running"].getBool
    # 3 becomes private after the batch was read, before its own turn.
    await peer.answer(first, excluded, sampleKey(3))
    await peer.answer(restricted, excluded, default(NodeId))
    # The last hash becomes private after admission, during BEP 9.
    await peer.answer(late, excluded, digests.sha1(late))
    while index.indexStatus()["pending"].getInt > 0: await cpsSleep(10)
    await index.stopIndex()
    doAssert not index.indexStatus()["running"].getBool
    doAssert index.indexStatus()["sampled"].getInt == script.sampled.len
    let page = await index.searchIndex("", "")
    doAssert page["count"].getInt == 1 and page["results"][0]["name"].getStr == "First"
    await service.shutdown()
    doAssert script.lookups == @[digests.sha1(first), digests.sha1(restricted), digests.sha1(late)]
    doAssert script.invalid == 0 and service.dhtHealth().pending == 0
    udpRoot.cancelOnRecv()
    udpRoot.close()
    peer.close()
    echo "PASS: isolated DHT probes skip private aliases and pending keys, and persist only public metadata"

proc main() =
  let root = createTempDir("cps-index-test-", "").expandFilename
  defer: removeDir(root)
  putEnv("HOME", root)
  gLogFile = open(root / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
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
      let online = withTimeout(checkIndex(root / "isolated.sqlite"), 12000)
      runCps(online)
      online.read()
  finally:
    shutdownMtRuntime(loop)
    gEventLoopRunning = false

main()
