## Route incoming TCP and uTP streams on the same executor as the client table.
## The dispatcher owns a connection only until it hands it to a torrent client.

import std/[monotimes, strutils, tables, times]
import cps/[runtime, transform, eventloop]
import cps/concurrency/sync
import cps/io/[streams, tcp, timeouts]
import cps/bittorrent/[client, metainfo, mse, peer, utp_stream]

type IncomingPeers* = ref object
  clients: ptr Table[int, TorrentClient]
  pending: Table[pointer, tuple[stream: AsyncStream, grant: CpsVoidFuture]]
  accepting: CpsFuture[TcpStream]
  listener: TcpListener
  manager: UtpManager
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

proc withdrawPending(dispatcher: IncomingPeers) =
  # Either cancellation can resume routePeer inline. Remove the entire batch
  # first, so even a lock handoff already in flight cannot deliver a stream.
  let pending = move(dispatcher.pending)
  for item in pending.values:
    if item.grant != nil and not item.grant.finished: item.grant.cancel()
    if not item.stream.closed: item.stream.close()

proc setAccepting*(dispatcher: IncomingPeers, enabled: bool) =
  ## The network owner separately detaches and closes the TCP socket. Keep
  ## the UDP reactor alive for outbound peers and confirmed introductions.
  if dispatcher == nil or dispatcher.closed or dispatcher.enabled == enabled: return
  dispatcher.enabled = enabled
  when declared(setIncomingPeersEnabled):
    dispatcher.manager.setIncomingPeersEnabled(enabled)
  if not enabled: dispatcher.withdrawPending()

proc close*(dispatcher: IncomingPeers) =
  ## The caller owns the listener and uTP manager and closes them separately.
  if dispatcher == nil or dispatcher.closed: return
  dispatcher.closed = true
  dispatcher.clients = nil
  dispatcher.listener = nil
  dispatcher.manager = nil
  # Older runtimes do not wake a pending accept on listener close.
  let accepting = move(dispatcher.accepting)
  if accepting != nil and not accepting.finished: accepting.cancel()
  dispatcher.withdrawPending()

proc findClientByInfoHash*(dispatcher: IncomingPeers,
                           infoHash: array[20, byte]): TorrentClient =
  if dispatcher == nil or dispatcher.closed: return
  for tc in dispatcher.clients[].values:
    if tc.state notin {csDownloading, csSeeding}: continue
    if tc.metainfo.info.infoHash == infoHash: return tc
    when declared(alternateInfoHash):
      if tc.metainfo.info.alternateInfoHash == infoHash: result = tc

proc introduced(stream: AsyncStream): bool =
  when compiles(UtpStream(stream).introducedSwarms):
    return stream of UtpStream and UtpStream(stream).introducedSwarms.len != 0

proc allowsHash(stream: AsyncStream, hash: array[20, byte]): bool =
  when compiles(UtpStream(stream).introducedSwarms):
    if stream.introduced: return hash in UtpStream(stream).introducedSwarms
  true

proc activeHashes(dispatcher: IncomingPeers, transport: TransportKind,
                  stream: AsyncStream): seq[array[20, byte]] =
  if dispatcher.closed: return
  for tc in dispatcher.clients[].values:
    if tc.state in {csDownloading, csSeeding} and
        (transport != ptUtp or tc.config.enableUtp):
      if stream.introduced and (tc.isPrivate or not tc.config.enableHolepunch): continue
      if stream.allowsHash(tc.metainfo.info.infoHash):
        result.add(tc.metainfo.info.infoHash)
      when declared(alternateInfoHash):
        let alternate = tc.metainfo.info.alternateInfoHash
        if alternate != tc.metainfo.info.infoHash and stream.allowsHash(alternate):
          result.add(alternate)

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
  let hashes = dispatcher.activeHashes(transport, stream)
  if hashes.len == 0:
    raise newException(AsyncIoError, "No active torrent for incoming peer")
  return await withTimeout(mseRespondMulti(stream, hashes, header & tail), 5000)

proc acquireClient(dispatcher: IncomingPeers, key: pointer, target: TorrentClient,
                   remainingMs: int): CpsVoidFuture =
  when compiles(lock(target.mtx)):
    let grant = lock(target.mtx)
    if grant.finished: return grant
    dispatcher.pending[key].grant = grant
    # Await the grant itself. Even on old runtimes a timer firing between
    # lock transfer and callback execution must not swallow a held mutex.
    let timer = getEventLoop().registerTimer(remainingMs, proc() =
      if not grant.finished: grant.cancel())
    grant.addCallback(proc() = timer.cancel())
    return grant
  else:
    return completedVoidFuture()

proc releaseClient(target: TorrentClient) =
  when compiles(unlock(target.mtx)): unlock(target.mtx)

proc handOff(target: TorrentClient, route: MseResult, remoteIp: string,
             remotePort: uint16, transport: TransportKind, incomingSynAt: float,
             restricted: bool) =
  let peerStream = if route.initialPayload.len == 0: route.stream
                   else: newPrefixedStream(route.stream, route.initialPayload).AsyncStream
  when compiles(target.config.disableIncomingPeers):
    target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport,
      negotiatedCrypto = route.cryptoSelected, incomingSynAt = incomingSynAt,
      routedHash = route.matchedInfoHash, introducedOnly = restricted)
  elif compiles(target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport,
                                         negotiatedCrypto = route.cryptoSelected, incomingSynAt = incomingSynAt)):
    target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport,
                              negotiatedCrypto = route.cryptoSelected, incomingSynAt = incomingSynAt)
  elif compiles(target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport,
                                           negotiatedCrypto = route.cryptoSelected)):
    target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport,
                              negotiatedCrypto = route.cryptoSelected)
  else:
    # Published 1.0.0 clients do not expose the negotiated mode argument.
    target.handleIncomingPeer(peerStream, remoteIp, remotePort, transport)

proc routePeer(dispatcher: IncomingPeers, stream: AsyncStream, remoteIp: string, remotePort: uint16,
               transport: TransportKind, incomingSynAt: float): CpsVoidFuture {.cps.} =
  # Prefix, MSE and mutex wait share one deadline and one pending slot.
  # Never hold the client's mutex while reading from an untrusted peer.
  let key = cast[pointer](stream)
  let started = getMonoTime()
  var route: MseResult
  var delivered = false
  try:
    route = await withTimeout(dispatcher.readRoute(stream, transport), dispatcher.timeoutMs)
    let target = dispatcher.findClientByInfoHash(route.matchedInfoHash)
    let remaining = dispatcher.timeoutMs - (getMonoTime() - started).inMilliseconds.int
    if target != nil and key in dispatcher.pending and not stream.closed and remaining > 0 and
        stream.allowsHash(route.matchedInfoHash) and
        (transport != ptUtp or target.config.enableUtp):
      await dispatcher.acquireClient(key, target, remaining)
      try:
        # The transfer may have stopped or been replaced, or acceptance may
        # have been disabled and re-enabled, while waiting for the client.
        if key in dispatcher.pending and not stream.closed and (dispatcher.enabled or stream.introduced) and
            (getMonoTime() - started).inMilliseconds < dispatcher.timeoutMs and
            dispatcher.findClientByInfoHash(route.matchedInfoHash) == target and
            (transport != ptUtp or target.config.enableUtp):
          dispatcher.pending.del(key)
          target.handOff(route, remoteIp, remotePort, transport, incomingSynAt, stream.introduced)
          delivered = true
      finally:
        target.releaseClient()
  except CatchableError:
    discard
  finally:
    if not delivered:
      dispatcher.pending.del(key)
      if route.stream != nil: route.stream.close()
      else: stream.close()

proc acceptPeer(dispatcher: IncomingPeers, stream: AsyncStream, ip: string,
                port: uint16, transport: TransportKind, incomingSynAt = 0.0) =
  # Reserve a slot before scheduling any work. Both transports share the cap.
  if dispatcher.closed or (not dispatcher.enabled and not stream.introduced) or
      dispatcher.clients[].len == 0 or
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
  dispatcher.pending[cast[pointer](stream)] = (stream, CpsVoidFuture(nil))
  dispatcher.track(dispatcher.routePeer(stream, ip, port, transport, incomingSynAt))

proc acceptTcp(dispatcher: IncomingPeers, listener: TcpListener): CpsVoidFuture {.cps.} =
  while not dispatcher.closed and dispatcher.listener == listener and not listener.closed:
    try:
      let accepting = listener.accept()
      dispatcher.accepting = accepting
      let stream = await accepting
      if dispatcher.listener != listener or dispatcher.closed or listener.closed:
        stream.close()
        return
      dispatcher.accepting = nil
      let remote = stream.peerEndpoint()
      dispatcher.acceptPeer(stream, if remote.ip.len > 0: remote.ip else: "incoming",
                            remote.port, ptTcp)
    except CatchableError:
      if dispatcher.closed or dispatcher.listener != listener or listener.closed: return
      await cpsSleep(50)

proc replaceTcpListener*(dispatcher: IncomingPeers, listener: TcpListener) =
  ## Detach before cancellation. A late accept on the old descriptor must
  ## not resume the old loop or clear the replacement's pending accept.
  ## The caller owns both sockets and must close the retired one.
  if dispatcher == nil or dispatcher.closed or dispatcher.listener == listener: return
  dispatcher.listener = listener
  let accepting = move(dispatcher.accepting)
  if accepting != nil and not accepting.finished: accepting.cancel()
  if listener != nil: dispatcher.track(dispatcher.acceptTcp(listener))

proc acceptUtp(dispatcher: IncomingPeers, manager: UtpManager): CpsVoidFuture {.cps.} =
  while not dispatcher.closed and not manager.closed:
    try:
      let stream = await utpAccept(manager)
      # MSE and plaintext routing both wrap the original UtpStream. Preserve
      # its SYN time before those wrappers obscure the transport metadata.
      let syn = when compiles(stream.incomingSynAt): stream.incomingSynAt else: 0.0
      dispatcher.acceptPeer(stream, stream.remoteIp, stream.remotePort.uint16, ptUtp, syn)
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
  result.replaceTcpListener(listener)
  if utpMgr != nil:
    result.manager = utpMgr
    when declared(setIncomingPeersEnabled):
      utpMgr.setIncomingPeersEnabled(enabled)
    # A SYN carries no info hash. Keep other torrents' dials alive until
    # the routing handshake identifies the actual owner of a crossed SYN.
    when compiles(utpMgr.sharedListener):
      utpMgr.sharedListener = true
    result.track(result.acceptUtp(utpMgr))
