## Route incoming TCP and uTP streams on the same executor as the client table.
## The dispatcher owns a connection only until it hands it to a torrent client.

import std/[strutils, tables]
import cps/[runtime, transform, eventloop]
import cps/io/[streams, tcp, timeouts]
import cps/bittorrent/[client, metainfo, mse, peer, utp_stream]

type IncomingPeers* = ref object
  clients: ptr Table[int, TorrentClient]
  pending: Table[pointer, AsyncStream]
  accepting: CpsFuture[TcpStream]
  workers: int
  drained: CpsVoidFuture
  timeoutMs, maxPending: int
  closed: bool
  enabled: bool

proc track(dispatcher: IncomingPeers, task: CpsVoidFuture) =
  if task.finished: return
  inc dispatcher.workers
  task.addCallback(proc() =
    dec dispatcher.workers
    if dispatcher.workers == 0 and dispatcher.drained != nil:
      dispatcher.drained.complete())

proc join*(dispatcher: IncomingPeers): CpsVoidFuture =
  ## Join the retired accept loops and pending handshakes after closing the
  ## dispatcher and its transports. Established peers belong to the client.
  if dispatcher == nil or dispatcher.workers == 0: return completedVoidFuture()
  doAssert dispatcher.closed
  if dispatcher.drained == nil: dispatcher.drained = newCpsVoidFuture()
  dispatcher.drained

proc pendingCount*(dispatcher: IncomingPeers): int =
  if dispatcher == nil: 0 else: dispatcher.pending.len

proc setAccepting*(dispatcher: IncomingPeers, enabled: bool) =
  ## Run on the network executor. Keep draining both accept queues while
  ## disabled so stale connections cannot enter when acceptance resumes.
  if dispatcher == nil or dispatcher.closed or dispatcher.enabled == enabled: return
  dispatcher.enabled = enabled
  if not enabled:
    let pending = move(dispatcher.pending)
    for stream in pending.values:
      stream.close()

proc close*(dispatcher: IncomingPeers) =
  ## The caller owns the listener and uTP manager and closes them separately.
  if dispatcher == nil or dispatcher.closed: return
  dispatcher.closed = true
  dispatcher.clients = nil
  # Older runtimes do not wake a pending accept on listener close.
  let accepting = move(dispatcher.accepting)
  if accepting != nil and not accepting.finished: accepting.cancel()
  # Closing a stream can immediately resume its pending read.
  let pending = move(dispatcher.pending)
  for stream in pending.values:
    stream.close()

proc findClientByInfoHash*(dispatcher: IncomingPeers,
                           infoHash: array[20, byte]): TorrentClient =
  if dispatcher == nil or dispatcher.closed: return
  for tc in dispatcher.clients[].values:
    if tc.state notin {csDownloading, csSeeding}: continue
    if tc.metainfo.info.infoHash == infoHash: return tc
    when declared(alternateInfoHash):
      if tc.metainfo.info.alternateInfoHash == infoHash: result = tc

proc activeHashes(dispatcher: IncomingPeers, transport: TransportKind): seq[array[20, byte]] =
  if dispatcher.closed: return
  for tc in dispatcher.clients[].values:
    if tc.state in {csDownloading, csSeeding} and
        (transport != ptUtp or tc.config.enableUtp):
      result.add(tc.metainfo.info.infoHash)
      when declared(alternateInfoHash):
        let alternate = tc.metainfo.info.alternateInfoHash
        if alternate != tc.metainfo.info.infoHash: result.add(alternate)

proc readRoute(dispatcher: IncomingPeers, stream: AsyncStream,
               transport: TransportKind): CpsFuture[MseResult] {.cps.} =
  # Both handshakes require at least 48 bytes. Keep the prefix for the
  # client's peer reader and distinguish plaintext by its entire signature.
  let header: string = await readExactRaw(stream, 48)
  if header.startsWith("\x13BitTorrent protocol"):
    var infoHash: array[20, byte]
    copyMem(addr infoHash[0], unsafeAddr header[28], infoHash.len)
    return MseResult(stream: stream, initialPayload: header, matchedInfoHash: infoHash)
  let tail: string = await readExactRaw(stream, DhKeyLen - header.len)
  let hashes = dispatcher.activeHashes(transport)
  if hashes.len == 0:
    raise newException(AsyncIoError, "No active torrent for incoming peer")
  return await withTimeout(mseRespondMulti(stream, hashes, header & tail), 5000)

proc routePeer(dispatcher: IncomingPeers, stream: AsyncStream, remoteIp: string,
               remotePort: uint16, transport: TransportKind): CpsVoidFuture {.cps.} =
  # One deadline covers the first byte, partial headers and MSE negotiation.
  # A late read completion cannot hand off a timed-out connection.
  var route: MseResult
  try:
    route = await withTimeout(dispatcher.readRoute(stream, transport), dispatcher.timeoutMs)
  except CatchableError:
    dispatcher.pending.del(cast[pointer](stream))
    stream.close()
    return

  dispatcher.pending.del(cast[pointer](stream))
  let target = dispatcher.findClientByInfoHash(route.matchedInfoHash)
  if not dispatcher.enabled or target == nil or stream.closed or (transport == ptUtp and not target.config.enableUtp):
    route.stream.close()
    return
  let peerStream = if route.initialPayload.len == 0: route.stream
                   else: newPrefixedStream(route.stream, route.initialPayload).AsyncStream
  when compiles(target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport,
                                         negotiatedCrypto = route.cryptoSelected)):
    target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport,
                              negotiatedCrypto = route.cryptoSelected)
  else:
    # Published 1.0.0 clients do not expose the negotiated mode argument.
    target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport)

proc acceptPeer(dispatcher: IncomingPeers, stream: AsyncStream, ip: string,
                port: uint16, transport: TransportKind) =
  # Reserve a slot before scheduling any work. Both transports share the cap.
  if dispatcher.closed or not dispatcher.enabled or dispatcher.clients[].len == 0 or
      dispatcher.pending.len >= dispatcher.maxPending:
    stream.close()
    return
  when declared(peerIpBlocked):
    # Avoid an MSE handshake for addresses that cannot reach any torrent.
    # The target checks again after the info hash identifies the swarm.
    var allowed = false
    for tc in dispatcher.clients[].values:
      if not tc.peerIpBlocked(ip):
        allowed = true
        break
    if not allowed:
      stream.close()
      return
  dispatcher.pending[cast[pointer](stream)] = stream
  dispatcher.track(dispatcher.routePeer(stream, ip, port, transport))

proc acceptTcp(dispatcher: IncomingPeers, listener: TcpListener): CpsVoidFuture {.cps.} =
  while not dispatcher.closed and not listener.closed:
    try:
      let accepting = listener.accept()
      dispatcher.accepting = accepting
      let stream = await accepting
      dispatcher.accepting = nil
      let remote = stream.peerEndpoint()
      dispatcher.acceptPeer(stream, if remote.ip.len > 0: remote.ip else: "incoming",
                            remote.port, ptTcp)
    except CatchableError:
      if dispatcher.closed or listener.closed: return
      await cpsSleep(50)

proc acceptUtp(dispatcher: IncomingPeers, manager: UtpManager): CpsVoidFuture {.cps.} =
  while not dispatcher.closed and not manager.closed:
    try:
      let stream = await utpAccept(manager)
      dispatcher.acceptPeer(stream, stream.remoteIp, stream.remotePort.uint16, ptUtp)
    except CatchableError:
      if dispatcher.closed or manager.closed: return
      await cpsSleep(50)

proc startIncomingPeers*(listener: TcpListener, utpMgr: UtpManager,
                         clients: ptr Table[int, TorrentClient],
                         timeoutMs = 15_000, maxPending = 128, enabled = true): IncomingPeers =
  ## The client table must outlive the dispatcher. Close the dispatcher before
  ## stopping the clients, then close the shared transports to wake the accepts.
  doAssert clients != nil and timeoutMs > 0 and maxPending > 0
  result = IncomingPeers(clients: clients, enabled: enabled, timeoutMs: timeoutMs, maxPending: maxPending)
  if listener != nil: result.track(result.acceptTcp(listener))
  if utpMgr != nil: result.track(result.acceptUtp(utpMgr))
