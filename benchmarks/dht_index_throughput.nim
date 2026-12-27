## Reproducible, offline index benchmark. No public nodes or torrent payloads.
## nim c -r -d:release --threads:on --mm:atomicArc benchmarks/dht_index_throughput.nim
## Add -d:IndexSources=60 -d:DurationMs=90000 to exercise referrals and backpressure.
import std/[json, monotimes, nativesockets, os, sequtils, tables, tempfiles, times]
import cps/[runtime, eventloop, transform]
import cps/mt/mtruntime
import cps/io/[tcp, udp, streams, buffered, timeouts]
import cps/bittorrent/[client, bencode, dht, extensions, metadata, mse, peer_protocol, sha1, utils]
import ../examples/gui/torrent/[dht_catalog, dht_index]

const
  Local = "127.0.0.1"
  DurationMs {.intdefine.} = 15000
  PeerDelayMs {.intdefine.} = 650
  IndexSources {.intdefine.} = 6
  Roots = 6
  Batch = 16

static: doAssert IndexSources in Roots..256

type Fixture = ref object
  bodies: Table[NodeId, string]
  sockets: seq[UdpSocket]
  seeds: seq[DhtNode]
  requests, lookups, errors: int
  pending: seq[CpsVoidFuture]

proc serveRoot(f: Fixture, number: int, port: uint16) =
  let socket = newUdpSocket()
  socket.bindAddr(Local, 0)
  f.sockets.add(socket)
  let own = sha1("root" & $number)
  f.seeds.add(DhtNode(id: own, ip: Local, port: socket.localPort.uint16))
  var keys: seq[NodeId]
  for i in 0 ..< Batch:
    let info = bDict()
    info["name"] = bStr("fixture-" & $number & "-" & $i)
    info["length"] = bInt(1)
    info["piece length"] = bInt(16384)
    info["pieces"] = bStr(newString(20))
    let body = encode(info)
    let key = sha1(body)
    f.bodies[key] = body
    keys.add(key)
  var sampled = false
  socket.onRecv(4096, proc(data: string, address: Sockaddr_storage, length: SockLen) =
    try:
      var src = address
      let endpoint = extractEndpoint(cast[ptr SockAddr](addr src), length)
      let query = decodeDhtMessage(data)
      doAssert endpoint[0] == Local and query.isQuery
      let tx = query.transactionId
      var packet: string
      case query.queryType
      of "ping": packet = encodePingResponse(tx, own)
      of "find_node": packet = encodeFindNodeResponse(tx, own, @[])
      of "sample_infohashes":
        doAssert not sampled, "endpoint refresh interval ignored"
        sampled = true
        inc f.requests
        var referrals: seq[CompactNodeInfo]
        if number + Roots < f.seeds.len:
          let next = f.seeds[number + Roots]
          referrals.add(CompactNodeInfo(id: next.id, ip: next.ip, port: next.port))
        packet = encodeSampleResponse(tx, own,
          DhtSamples(interval: 600, total: keys.len, hashes: keys), referrals)
      of "get_peers":
        inc f.lookups
        doAssert not query.scrape
        packet = encodeGetPeersResponse(tx, own, "token", peers = @[(Local, port)])
      else: raise newException(ValueError, "unexpected KRPC operation")
      if not socket.trySendToAddr(packet, Local, endpoint[1]): inc f.errors
    except CatchableError: inc f.errors)

proc frame(r: BufferedReader): CpsFuture[PeerMessage] {.cps.} =
  let header = await r.readExact(4)
  let size = int(readUint32BE(header, 0))
  doAssert size in 1..4096
  let body = await r.readExact(size)
  return decodeMessage(body)

proc servePeer(f: Fixture, stream: AsyncStream): CpsVoidFuture {.cps.} =
  try:
    let reader = newBufferedReader(stream, 4096)
    let wire = await reader.readExact(HandshakeLength)
    let hello = decodeHandshake(wire)
    let raw = f.bodies[hello.infoHash]
    await stream.write(encodeHandshake(hello.infoHash, sha1("metadata peer")))
    let msg = await reader.frame()
    let remote = bencode.decode(msg.extPayload)["m"].optInt(UtMetadataName).uint8
    var reg = newExtensionRegistry()
    discard reg.registerExtension(UtMetadataName)
    await stream.write(encodeMessage(extendedMsg(0, encodeExtHandshake(reg, raw.len))))
    let request = await reader.frame()
    doAssert decodeMetadataMsg(request.extPayload).msgType == mtRequest
    await cpsSleep(PeerDelayMs)
    await stream.write(encodeMessage(extendedMsg(remote, encodeMetadataData(0, raw.len, raw))))
  except CatchableError:
    discard # The timed run may stop while the simulated peer is waiting.
  finally:
    stream.close()

proc measure(path: string): CpsVoidFuture {.cps.} =
  let peer = tcpListen(Local, 0)
  let f = Fixture()
  peer.acceptEach(proc(sock: TcpStream) =
    f.pending.keepItIf(not it.finished)
    f.pending.add(f.servePeer(sock.AsyncStream)))
  for i in 0 ..< IndexSources: f.serveRoot(i, peer.localPort.uint16)
  let service = newDhtService(bindAddress = Local, bootstrapNodes = f.seeds[0 ..< Roots])
  var cfg = defaultConfig()
  cfg.maxPeers = 50
  cfg.encryptionMode = emPreferPlaintext
  cfg.sharedDht = service
  let index = newDhtIndex(path, true)
  let start = getMonoTime()
  index.startIndex(cfg)
  var peak, queued: int
  var first = -1'i64
  while (getMonoTime() - start).inMilliseconds < DurationMs:
    let status = index.indexStatus()
    let active = status["resolving"].getInt
    peak = max(peak, active)
    queued = max(queued, status["pending"].getInt - active)
    if first < 0 and status["count"].getInt > 0: first = (getMonoTime() - start).inMilliseconds
    await cpsSleep(20)
  let saved = index.indexStatus()["count"].getInt
  let stop = getMonoTime()
  await index.stopIndex()
  let drained = (getMonoTime() - stop).inMilliseconds
  peer.close()
  await waitAll(f.pending)
  await service.shutdown()
  for socket in f.sockets:
    socket.cancelOnRecv()
    socket.close()
  doAssert f.errors == 0 and saved in 1..IndexSources*Batch
  doAssert catalogCount(path) >= saved and service.dhtHealth().pending == 0
  echo "window_ms=", DurationMs, " peer_delay_ms=", PeerDelayMs, " samples=", f.requests,
    " get_peers=", f.lookups, " peak_workers=", peak, " peak_queue=", queued,
    " first_result_ms=", first, " verified=", saved, " stop_ms=", drained

proc main() =
  let dir = createTempDir("swell-index-bench-", "")
  defer: removeDir(dir)
  let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 2)
  try:
    let work = withTimeout(measure(dir / "catalog.sqlite"), DurationMs + 8000)
    runCps(work)
    work.read()
  finally:
    shutdownMtRuntime(loop)

main()
