## An isolated KRPC root and scripted BEP 9 peer. No app, public network,
## external bootstrap, persistent routing table or torrent payloads.
import cps/bittorrent/client
import ../../examples/gui/torrent/dht_resolver

when declared(newDhtMetadataClient):
  import std/[atomics, monotimes, nativesockets, os, strutils, tempfiles, times]
  import cps/[runtime, eventloop, transform]
  import cps/io/[tcp, udp, streams, buffered, timeouts]
  import cps/bittorrent/[bencode, dht, extensions, metadata, metainfo, mse,
                         peer_protocol, sha1, utils]
  when defined(testDhtResolverMt): import cps/mt/mtruntime

  const Loopback = "127.0.0.1"
  type
    Scenario = enum valid, restricted, corrupt, stopped, cancelled, stalled, blocked
    Counters = ref object
      lookups, unexpected: Atomic[int]

  proc rawInfo(private: bool): string =
    let node = bDict()
    node["name"] = bStr("sample")
    node["length"] = bInt(1)
    node["piece length"] = bInt(16384)
    node["pieces"] = bStr(newString(20))
    node["extra"] = bStr(repeat('x', MetadataBlockSize))
    if private: node["private"] = bInt(1)
    encode(node)

  proc startRoot(socket: UdpSocket, target: NodeId, peerPort: uint16,
                 drop: bool, counts: Counters) =
    var root: NodeId
    root[0] = 42
    socket.onRecv(4096, proc(data: string, address: Sockaddr_storage, length: SockLen) =
      # Persistent UDP callbacks catch exceptions. Record unexpected traffic
      # and assert from the test after the service's subscription is gone.
      try:
        var src = address
        let endpoint = extractEndpoint(cast[ptr SockAddr](addr src), length)
        let query = decodeDhtMessage(data)
        if endpoint[0] != Loopback or not query.isQuery:
          discard counts.unexpected.fetchAdd(1)
          return
        let id = query.transactionId
        var response: string
        case query.queryType
        of "ping": response = encodePingResponse(id, root)
        of "find_node": response = encodeFindNodeResponse(id, root, @[])
        of "get_peers":
          discard counts.lookups.fetchAdd(1)
          if query.infoHash != target or query.scrape:
            discard counts.unexpected.fetchAdd(1)
          if drop: return
          # A real token on a writable shared service catches accidental
          # announce_peer calls, even when no peer accepts the connection.
          response = encodeGetPeersResponse(id, root, "token", peers = @[(Loopback, peerPort)])
        else:
          discard counts.unexpected.fetchAdd(1)
          return
        if not socket.trySendToAddr(response, Loopback, endpoint[1]):
          discard counts.unexpected.fetchAdd(1)
      except CatchableError:
        discard counts.unexpected.fetchAdd(1))

  proc readFrame(reader: BufferedReader): CpsFuture[PeerMessage] {.cps.} =
    let header = await reader.readExact(4)
    let size = int(readUint32BE(header, 0))
    doAssert size in 1..4096
    let data = await reader.readExact(size)
    return decodeMessage(data)

  proc check(root: string, scenario: Scenario): CpsVoidFuture {.cps.} =
    let server = tcpListen(Loopback, 0)
    let socket = newUdpSocket()
    socket.bindAddr(Loopback, 0)
    let service = newDhtService(bindAddress = Loopback,
      bootstrapNodes = @[DhtNode(ip: Loopback, port: socket.localPort.uint16)])
    var cfg = defaultConfig()
    cfg.sharedDht = service
    cfg.encryptionMode = emPreferPlaintext
    cfg.downloadDir = root / "data"
    cfg.peerCacheDir = root / "history"
    cfg.resumeDir = root / "resume"
    cfg.overrideTrackers = true
    cfg.trackerTiers = @[@["http://127.0.0.1:" & $server.localPort & "/announce"]]
    cfg.enableTrackerExchange = true
    if scenario == blocked: cfg.peerFilter = parsePeerIpFilter("127.0.0.1")
    let counts = Counters()
    let raw = rawInfo(scenario == restricted)
    let target = sha1(raw)
    socket.startRoot(target, server.localPort.uint16, scenario == stalled, counts)
    let stop = newCpsVoidFuture()
    if scenario == valid:
      var denied = cfg
      denied.enableDht = false
      doAssert resolveDhtMetadata(target, denied, stop).read() == nil
      denied = cfg
      denied.route = NetworkRoute(proxyKind: pkSocks5, proxyHost: Loopback, proxyPort: 1080)
      doAssert resolveDhtMetadata(target, denied, stop).read() == nil
      denied = cfg
      denied.maxPeers = 0
      doAssert resolveDhtMetadata(target, denied, stop).read() == nil
      doAssert resolveDhtMetadata(target, cfg, completedVoidFuture()).read() == nil
      denied = cfg
      denied.encryptionMode = emRequireEncrypted
      denied.setPeerBans([Loopback])
      let limited = newDhtMetadataClient(target, denied)
      doAssert limited.config.maxPeers == 4 and limited.config.metadataOnly
      doAssert limited.config.encryptionMode == emRequireEncrypted and limited.peerIpBlocked(Loopback)
      doAssert limited.config.listenPort == 0 and not limited.config.enablePex
      doAssert not limited.config.enableUtp and not limited.config.enableLsd
      doAssert limited.config.downloadDir.len == 0 and limited.config.trackerTiers.len == 0
      limited.stop()
      denied.encryptionMode = emPreferEncrypted
      let fallback = newDhtMetadataClient(target, denied)
      doAssert fallback.config.maxPeers == 2
      fallback.stop()
    let timeout = if scenario in {stalled, blocked}: 900 elif scenario == corrupt: 1800 else: 5000
    let start = getMonoTime()
    let pending = server.accept()
    let resultFut = resolveDhtMetadata(target, cfg, stop, timeout)
    if scenario == stalled:
      # Stopping one of two probes sharing a service must release only
      # its own subscription, even if neither KRPC request has answered.
      let otherStop = newCpsVoidFuture()
      let other = resolveDhtMetadata(target, cfg, otherStop, 5000)
      while counts.lookups.load() < 2 and not resultFut.finished: await cpsSleep(5)
      doAssert counts.lookups.load() == 2
      otherStop.complete()
      await waitAll([other])
      doAssert other.read() == nil and not resultFut.finished
    var stream: AsyncStream
    var reader: BufferedReader
    if scenario notin {stalled, blocked}:
      let connection = await pending
      stream = connection.AsyncStream
      reader = newBufferedReader(stream, 4096)
      let wire = await reader.readExact(HandshakeLength)
      let handshake = decodeHandshake(wire)
      doAssert handshake.infoHash == target and handshake.supportsExtensions and not handshake.supportsDht
      var remoteId: NodeId
      remoteId[5] = 1
      await stream.write(encodeHandshake(target, remoteId))
      let header = await reader.readFrame()
      doAssert header.id == msgExtended and header.extId == ExtHandshakeId
      let ext = decode(header.extPayload)
      doAssert ext["m"].len == 1 and ext.optInt("p") == 0 and ext.optInt("metadata_size") == 0
      let advertised = ext["m"].optInt(UtMetadataName).uint8
      doAssert advertised > 0
      var registry = newExtensionRegistry()
      discard registry.registerExtension("unrelated")
      let remote: ExtensionId = registry.registerExtension(UtMetadataName)
      await stream.write(encodeMessage(extendedMsg(0, encodeExtHandshake(registry, raw.len))))
      var i = 0
      while i < 2:
        let request = await reader.readFrame()
        doAssert request.id == msgExtended and request.extId == remote
        let piece = decodeMetadataMsg(request.extPayload)
        doAssert piece.msgType == mtRequest and piece.piece == i
        inc i
      if scenario == stopped: stop.complete()
      elif scenario == cancelled: resultFut.cancel()
      else:
        var data = raw
        if scenario == corrupt: data[120] = 'y'
        # Return the two metadata blocks out of order.
        let first = encodeMetadataData(0, data.len, data[0 ..< MetadataBlockSize])
        let last = encodeMetadataData(1, data.len, data[MetadataBlockSize .. ^1])
        await stream.write(encodeMessage(extendedMsg(advertised, last)) &
                           encodeMessage(extendedMsg(advertised, first)))
    let waiting = getMonoTime()
    await waitAll([resultFut])
    let delay = (getMonoTime() - start).inMilliseconds
    if scenario in {stopped, cancelled}: doAssert (getMonoTime() - waiting).inMilliseconds < 500
    if scenario in {stalled, corrupt}: doAssert delay in (timeout - 30)..(timeout + 500)
    if scenario == blocked: doAssert delay < timeout
    if scenario == valid:
      let resultInfo = resultFut.read()
      doAssert resultInfo != nil and resultInfo.rawInfoDict == raw
      doAssert resultInfo.info.name == "sample" and resultInfo.info.infoHash == target
      doAssert resultInfo.announce.len == 0 and resultInfo.announceList.len == 0
    elif scenario == cancelled: doAssert resultFut.isCancelled
    else: doAssert resultFut.read() == nil
    if stream != nil:
      let eof = reader.readExact(1)
      await waitAllOrTimeout([eof], 1000)
      doAssert eof.finished and (eof.hasError or eof.read().len == 0)
      stream.close()
    else:
      doAssert not pending.finished
      pending.cancel()
    await service.shutdown()
    await cpsSleep(10)
    doAssert service.dhtHealth().pending == 0
    let expected = if scenario == stalled: 2 else: int(scenario != blocked)
    doAssert counts.lookups.load() == expected
    doAssert counts.unexpected.load() == 0
    socket.cancelOnRecv()
    socket.close()
    server.close()

  when defined(testDhtResolverMt):
    let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 1)
  let root = createTempDir("cps-dht-resolve-", "")
  try:
    for mode in Scenario:
      let job = withTimeout(check(root, mode), 8000)
      runCps(job)
      job.read()
      for kind, path in walkDir(root): doAssert false, "unexpected file " & path
      echo "PASS: metadata-only DHT lookup ", mode
  finally:
    when defined(testDhtResolverMt): shutdownMtRuntime(loop)
    removeDir(root)
