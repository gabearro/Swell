## Real TCP and uTP handshakes on loopback. No trackers, storage or discovery.
import std/[atomics, deques, importutils, nativesockets, strutils, tables]
from std/times import epochTime
import cps/[runtime, transform, eventloop]
import cps/concurrency/sync
import cps/mt/mtruntime
import cps/private/concurrent_table
import cps/io/[streams, tcp, udp, timeouts]
import cps/bittorrent/[client, holepunch, metainfo, mse, peer, peer_protocol, utp_stream]
import ../../examples/gui/torrent/incoming_peers
import ./v2_fixture

const Loopback = "127.0.0.1"

proc localManager(): UtpManager =
  # Production managers bind all interfaces. Build the fixture around a
  # loopback-only socket before starting the normal packet handler.
  privateAccess(UtpManager)
  let socket = newUdpSocket()
  socket.bindAddr(Loopback, 0)
  result = UtpManager(udpSock: socket, port: socket.localPort(), domain: AF_INET,
    acceptBacklog: initDeque[UtpStream](),
    connections: initConcurrentTable[string, UtpStream]())
  result.nextConnId.store(1000)
  result.start()

proc fixture(id: byte, utp: bool): TorrentClient =
  var hash: array[20, byte]
  hash[0] = id
  # Run the real incoming peer reader without starting discovery or downloads.
  result = newMagnetClient(hash, @[], config = ClientConfig(maxPeers: 4, enableUtp: utp))
  result.state = csDownloading

proc expectClosed(stream: AsyncStream): CpsVoidFuture {.cps.} =
  try:
    let data = await withTimeout(stream.read(1), 2000)
    doAssert data.len == 0
  except TimeoutError:
    doAssert false, "incoming connection was left open"
  except AsyncIoError:
    discard  # A reset is also a terminal close.

proc waitPending(dispatcher: IncomingPeers, count: int): CpsVoidFuture {.cps.} =
  while dispatcher.pendingCount != count:
    await cpsSleep(2)

proc handshakeFor(tc: TorrentClient): string =
  encodeHandshake(tc.metainfo.info.infoHash, default(array[20, byte]),
                  supportExtensions = false)

proc checkHandshake(stream: AsyncStream, tc: TorrentClient): CpsVoidFuture {.cps.} =
  let reply = await withTimeout(readExactRaw(stream, HandshakeLength), 2000)
  let hs = decodeHandshake(reply)
  doAssert hs.infoHash == tc.metainfo.info.infoHash and hs.peerId == tc.peerId

proc encryptedHandshake(stream: AsyncStream, tc: TorrentClient): CpsVoidFuture {.cps.} =
  let session = await withTimeout(mseInitiate(stream, tc.metainfo.info.infoHash,
                                               MseCryptoRc4), 3000)
  doAssert session.isEncrypted
  await session.stream.write(tc.handshakeFor())
  await checkHandshake(session.stream, tc)
  session.stream.close()

proc checkPolicy(listener: TcpListener, server, remote: UtpManager,
                 tc: TorrentClient): CpsVoidFuture {.cps.} =
  tc.config.encryptionMode = emForceRc4
  let plain = await tcpConnect(Loopback, listener.localPort)
  await plain.write(tc.handshakeFor())
  await expectClosed(plain)
  plain.close()

  # MSE can also negotiate cleartext. Force RC4 must reject that outcome.
  let proposed = await tcpConnect(Loopback, listener.localPort)
  let clear = await withTimeout(mseInitiate(proposed, tc.metainfo.info.infoHash,
                                             MseCryptoPlaintext), 3000)
  doAssert not clear.isEncrypted
  await expectClosed(clear.stream)
  clear.stream.close()

  let tcp = await tcpConnect(Loopback, listener.localPort)
  await encryptedHandshake(tcp, tc)
  tc.config.encryptionMode = emRequireEncrypted
  let utp = await utpConnect(remote, Loopback, server.port)
  await encryptedHandshake(utp, tc)

proc checkSharedMse(listener: TcpListener, server, remote: UtpManager,
                    tc: TorrentClient): CpsVoidFuture =
  when compiles(tc.handleIncomingPeer(default(AsyncStream), negotiatedCrypto = 0'u32)):
    checkPolicy(listener, server, remote, tc)
  else:
    echo "SKIP: client dependency lacks shared MSE handoff support"
    completedVoidFuture()

when declared(alternateInfoHash):
  proc checkAliases(listener: TcpListener, dispatcher: IncomingPeers,
                    clients: ptr Table[int, TorrentClient]): CpsVoidFuture {.cps.} =
    let tc = newTorrentClient(v2Fixture(true), ClientConfig(maxPeers: 4))
    tc.state = csDownloading
    clients[][4] = tc
    let alias = tc.metainfo.info.infoHashV2.truncated
    doAssert alias != tc.metainfo.info.infoHash
    doAssert dispatcher.findClientByInfoHash(alias) == tc
    doAssert dispatcher.findClientByInfoHash(tc.metainfo.info.infoHash) == tc
    let handshake = encodeHandshake(alias, default(array[20, byte]), supportExtensions = false)
    let plain = await tcpConnect(Loopback, listener.localPort)
    await plain.write(handshake)
    let reply = await withTimeout(readExactRaw(plain, HandshakeLength), 2000)
    doAssert decodeHandshake(reply).infoHash == alias
    plain.close()
    let stream = await tcpConnect(Loopback, listener.localPort)
    let session = await withTimeout(mseInitiate(stream, alias, MseCryptoRc4), 3000)
    await session.stream.write(handshake)
    let encrypted = await withTimeout(readExactRaw(session.stream, HandshakeLength), 2000)
    doAssert decodeHandshake(encrypted).infoHash == alias
    session.stream.close()
    clients[].del(4)
else:
  proc checkAliases(listener: TcpListener, dispatcher: IncomingPeers,
                    clients: ptr Table[int, TorrentClient]): CpsVoidFuture =
    completedVoidFuture()

when compiles(lock(default(TorrentClient).mtx)):
  proc waitingForClient(dispatcher: IncomingPeers): int =
    privateAccess(IncomingPeers)
    for pending in dispatcher.pending.values:
      if pending.grant != nil: inc result

  proc waitForClient(dispatcher: IncomingPeers, expected: int): CpsVoidFuture {.cps.} =
    while dispatcher.waitingForClient() != expected: await cpsSleep(2)

  proc holdRoute(listener: TcpListener, dispatcher: IncomingPeers,
                 tc: TorrentClient): CpsFuture[TcpStream] {.cps.} =
    doAssert tc.mtx.tryLock()
    let stream = await tcpConnect(Loopback, listener.localPort)
    await stream.write(tc.handshakeFor()[0 ..< 48])
    await dispatcher.waitForClient(1)
    doAssert dispatcher.pendingCount == 1 and tc.halfOpenCount == 0
    return stream

  proc checkWaitingRoutes(): CpsVoidFuture {.cps.} =
    let listener = tcpListen(Loopback, 0)
    let tc = fixture(5, false)
    var clients = initTable[int, TorrentClient]()
    clients[1] = tc
    let dispatcher = startIncomingPeers(listener, nil, addr clients, timeoutMs = 500, maxPending = 1)

    let timedOut = await listener.holdRoute(dispatcher, tc)
    await expectClosed(timedOut)
    timedOut.close()
    doAssert dispatcher.pendingCount == 0 and tc.halfOpenCount == 0
    tc.mtx.unlock()

    let cancelled = await listener.holdRoute(dispatcher, tc)
    dispatcher.setAccepting(false)
    dispatcher.setAccepting(true)
    await expectClosed(cancelled)
    cancelled.close()
    tc.mtx.unlock()
    doAssert dispatcher.pendingCount == 0 and tc.halfOpenCount == 0

    # A resumed transfer can own the same hash and numeric ID.
    let replaced = await listener.holdRoute(dispatcher, tc)
    let replacement = fixture(5, false)
    clients[1] = replacement
    tc.mtx.unlock()
    await expectClosed(replaced)
    replaced.close()
    doAssert tc.halfOpenCount == 0 and replacement.halfOpenCount == 0
    doAssert tc.mtx.tryLock()
    tc.mtx.unlock()

    let stopped = await listener.holdRoute(dispatcher, replacement)
    replacement.state = csStopping
    replacement.mtx.unlock()
    await expectClosed(stopped)
    stopped.close()
    doAssert replacement.halfOpenCount == 0
    replacement.state = csDownloading

    let retiring = await listener.holdRoute(dispatcher, replacement)
    dispatcher.close()
    listener.close()
    # Joining cannot depend on a busy transfer giving back its lock.
    await withTimeout(dispatcher.join(), 250)
    await expectClosed(retiring)
    retiring.close()
    doAssert dispatcher.pendingCount == 0 and replacement.halfOpenCount == 0
    replacement.mtx.unlock()
    doAssert replacement.mtx.tryLock()
    replacement.mtx.unlock()
    echo "PASS: routing slots and mutex grants retire on timeout, disable, replacement, stop and shutdown"

when declared(waitForClient) and declared(alternateInfoHash) and
    compiles(default(UtpStream).incomingSynAt) and compiles(default(PeerConn).incomingSynAt):
  proc acceptedSyn(server, remote: UtpManager): float =
    privateAccess(UtpManager)
    for stream in server.connections.snapshotValues():
      if stream.remoteIp == Loopback and stream.remotePort == remote.port:
        doAssert stream.incomingSynAt > 0
        return stream.incomingSynAt
    doAssert false, "missing accepted uTP stream"

  proc checkArrival(tc: TorrentClient, remote: UtpManager, syn: float,
                    hash: array[20, byte], encrypted: bool) =
    privateAccess(TorrentClient)
    doAssert tc.peers.len == 1
    for p in tc.peers.values:
      doAssert p.inbound and p.transport == ptUtp and p.mseEncrypted == encrypted
      doAssert p.ip == Loopback and p.port == remote.port.uint16
      doAssert p.incomingSynAt == syn and p.connectedAt - syn > 2.0
      doAssert p.requestedSwarm == hash
      when compiles(p.pendingIntroductions):
        if tc.isPrivate:
          doAssert p.source == srcIncoming and p.pendingIntroductions.len == 0
        else:
          doAssert p.source == srcHolepunch and p.pendingIntroductions.len == 1
          doAssert p.pendingIntroductions[0].swarm == hash

  proc checkDelayedRouting(privateHybrid: bool): CpsVoidFuture {.cps.} =
    let listener = tcpListen(Loopback, 0)
    let server = localManager()
    let a = localManager()
    let b = localManager()
    let first = fixture(6, true)
    let second = newTorrentClient(v2Fixture(true, privateHybrid),
      ClientConfig(maxPeers: 4, enableUtp: true, enableHolepunch: true))
    doAssert second.isPrivate == privateHybrid
    second.state = csDownloading
    let alternate = second.metainfo.info.alternateInfoHash
    doAssert alternate != second.metainfo.info.infoHash
    var clients = initTable[int, TorrentClient]()
    clients[1] = first
    clients[2] = second
    let dispatcher = startIncomingPeers(listener, server, addr clients, timeoutMs = 6000, maxPending = 2)

    let plain = await utpConnect(a, Loopback, server.port)
    let encrypted = await utpConnect(b, Loopback, server.port)
    await dispatcher.waitPending(2)
    let plainSyn = server.acceptedSyn(a)
    let encryptedSyn = server.acceptedSyn(b)
    when compiles(server.sharedListener):
      doAssert server.sharedListener
      first.config.enableHolepunch = true
      # Inject the same evidence for the private control. Admission must
      # still enforce the torrent's policy when handing off that stream.
      let relay: RelayRef = ("[::1]:65001", 42'u32)
      first.hp.rememberConnect(Loopback & ":" & $a.port, relay, first.metainfo.info.infoHash, plainSyn)
      second.hp.rememberConnect(Loopback & ":" & $b.port, relay, alternate, encryptedSyn)
    # Both SYNs predate the routing prefix and the client mutex wait.
    # A wrapped stream's handoff time must never replace that evidence.
    await cpsSleep(2100)
    doAssert first.mtx.tryLock() and second.mtx.tryLock()
    await plain.write(first.handshakeFor())
    let session = await withTimeout(mseInitiate(encrypted, alternate, MseCryptoRc4), 2000)
    await session.stream.write(encodeHandshake(alternate, default(array[20, byte]),
                                              supportExtensions = false))
    await dispatcher.waitForClient(2)
    doAssert first.halfOpenCount == 0 and second.halfOpenCount == 0
    let rejected = await tcpConnect(Loopback, listener.localPort)
    await expectClosed(rejected)
    rejected.close()
    doAssert dispatcher.pendingCount == 2
    first.mtx.unlock()
    second.mtx.unlock()
    await checkHandshake(plain, first)
    let reply = await withTimeout(readExactRaw(session.stream, HandshakeLength), 2000)
    doAssert decodeHandshake(reply).infoHash == alternate
    doAssert dispatcher.pendingCount == 0
    first.checkArrival(a, plainSyn, first.metainfo.info.infoHash, false)
    second.checkArrival(b, encryptedSyn, alternate, true)
    dispatcher.close()
    listener.close()
    plain.close()
    session.stream.close()
    a.close()
    b.close()
    server.close()
    await dispatcher.join()
    echo "PASS: delayed plain and MSE uTP handoffs preserve SYN time, endpoint, swarm and privacy, private=", privateHybrid

when declared(allowIntroducedPeer) and declared(introductionWindow):
  proc permit(server, remote: UtpManager, tc: TorrentClient) =
    let key = Loopback & ":" & $remote.port
    let swarm = tc.metainfo.info.infoHash
    let relay: RelayRef = ("127.0.0.1:61000", 3'u32)
    tc.hp.rememberConnect(key, relay, swarm, epochTime())
    let window = tc.hp.introductionWindow(key, swarm)
    doAssert window.until > window.since
    server.allowIntroducedPeer(Loopback, remote.port.uint16, swarm, window.since, window.until)

  proc checkRestrictedRouting(): CpsVoidFuture {.cps.} =
    let server = localManager()
    let early = localManager()
    let encrypted = localManager()
    let wrong = localManager()
    let first = fixture(7, true)
    let second = fixture(8, true)
    var clients = initTable[int, TorrentClient]()
    for tc in [first, second]:
      tc.config.enableHolepunch = true
      tc.config.disableIncomingPeers = true
      tc.config.sharedUtpMgr = server
      tc.utpMgr = server
      clients[clients.len] = tc
    let dispatcher = startIncomingPeers(nil, server, addr clients, timeoutMs = 3000, enabled = false)
    let dialing = early.utpConnect(Loopback, server.port)
    await cpsSleep(50)
    doAssert not dialing.finished and dispatcher.pendingCount == 0 and server.connectionCount == 0
    server.permit(early, first)
    let plain = await dialing
    await plain.write(first.handshakeFor())
    await checkHandshake(plain, first)
    # This CONNECT arrived before Save. The new restricted listener must
    # respect the original grant without granting unrelated addresses.
    dispatcher.setAccepting(true)
    first.config.disableIncomingPeers = false
    first.hp.rememberConnect(Loopback & ":" & $encrypted.port, ("127.0.0.1:61000", 3'u32),
                             first.metainfo.info.infoHash, epochTime())
    dispatcher.setAccepting(false)
    first.updateSharedPeerListener(nil)
    let mse = await encrypted.utpConnect(Loopback, server.port)
    await encryptedHandshake(mse, first)
    # One socket and IP serve both torrents. Neither is permission to
    # exchange data on the wrong swarm or use a different source port.
    server.permit(wrong, first)
    let denied = await wrong.utpConnect(Loopback, server.port)
    await denied.write(second.handshakeFor())
    await expectClosed(denied)
    doAssert second.halfOpenCount == 0 and dispatcher.pendingCount == 0
    # Outbound uTP uses the same manager while incoming is off.
    let outbound = server.utpConnect(Loopback, wrong.port)
    let accepted = await wrong.utpAccept()
    let connected = await outbound
    await connected.write("ok")
    let data = await readExactRaw(accepted, 2)
    doAssert data == "ok"
    dispatcher.close()
    plain.close()
    denied.close()
    connected.close()
    accepted.close()
    early.close()
    encrypted.close()
    wrong.close()
    server.close()
    await dispatcher.join()
    echo "PASS: restricted uTP permits only introduced swarms, with plain, MSE and outbound peers"

proc exercise(): CpsVoidFuture {.cps.} =
  let listener = tcpListen(Loopback, 0)
  let server = localManager()
  let remote = localManager()
  let first = fixture(1, false)
  let second = fixture(2, true)
  var clients = initTable[int, TorrentClient]()
  clients[1] = first
  clients[2] = second
  let dispatcher = startIncomingPeers(listener, server, addr clients,
                                      timeoutMs = 700, maxPending = 2)

  # Fill both slots using two distinct transports, then verify the next peer
  # is closed immediately. Neither partial header may retain a slot forever.
  let slowTcp = await tcpConnect(Loopback, listener.localPort)
  await slowTcp.write("\x13")
  let slowUtp = await utpConnect(remote, Loopback, server.port)
  await slowUtp.write(repeat('x', 49))
  await dispatcher.waitPending(2)
  let rejected = await tcpConnect(Loopback, listener.localPort)
  await expectClosed(rejected)
  doAssert dispatcher.pendingCount == 2
  await expectClosed(slowTcp)
  await expectClosed(slowUtp)
  await dispatcher.waitPending(0)
  slowTcp.close()
  slowUtp.close()
  rejected.close()

  # Reject a torrent removed while the prefix was still arriving, and
  # honor a per-torrent uTP opt-out on the shared listener.
  let stale = await tcpConnect(Loopback, listener.localPort)
  await dispatcher.waitPending(1)
  clients.del(1)
  await stale.write(first.handshakeFor()[0 ..< 48])
  await expectClosed(stale)
  stale.close()
  clients[1] = first
  let disabled = await utpConnect(remote, Loopback, server.port)
  await disabled.write(first.handshakeFor()[0 ..< 48])
  await expectClosed(disabled)
  disabled.close()
  doAssert first.halfOpenCount == 0 and second.halfOpenCount == 0

  let strict = fixture(3, true)
  clients[3] = strict
  await checkSharedMse(listener, server, remote, strict)
  await checkAliases(listener, dispatcher, addr clients)

  # Send only enough bytes for routing. The peer IDs arrive after dispatcher
  # shutdown, so a successful exchange proves ownership has transferred.
  let goodTcp = await tcpConnect(Loopback, listener.localPort)
  let goodUtp = await utpConnect(remote, Loopback, server.port)
  await goodTcp.write(first.handshakeFor()[0 ..< 48])
  await goodUtp.write(second.handshakeFor()[0 ..< 48])
  while first.halfOpenCount == 0 or second.halfOpenCount == 0:
    await cpsSleep(2)
  doAssert dispatcher.pendingCount == 0
  let silentTcp = await tcpConnect(Loopback, listener.localPort)
  let silentUtp = await utpConnect(remote, Loopback, server.port)
  await dispatcher.waitPending(2)
  dispatcher.close()
  dispatcher.close()
  doAssert dispatcher.pendingCount == 0
  doAssert dispatcher.findClientByInfoHash(first.metainfo.info.infoHash) == nil
  await expectClosed(silentTcp)
  await expectClosed(silentUtp)
  await goodTcp.write(first.handshakeFor()[48 .. ^1])
  await goodUtp.write(second.handshakeFor()[48 .. ^1])
  await checkHandshake(goodTcp, first)
  await checkHandshake(goodUtp, second)
  silentTcp.close()
  silentUtp.close()
  goodTcp.close()
  goodUtp.close()
  listener.close()
  remote.close()
  server.close()
  await dispatcher.join()

let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 0)
try:
  let checked = withTimeout(exercise(), 10_000)
  runCps(checked)
  checked.read()
  when declared(checkRestrictedRouting):
    let restricted = withTimeout(checkRestrictedRouting(), 8000)
    runCps(restricted)
    restricted.read()
  when declared(checkWaitingRoutes):
    let waiting = withTimeout(checkWaitingRoutes(), 5000)
    runCps(waiting)
    waiting.read()
  when declared(checkDelayedRouting):
    for privateHybrid in [false, true]:
      let delayed = withTimeout(checkDelayedRouting(privateHybrid), 10000)
      runCps(delayed)
      delayed.read()
finally:
  shutdownMtRuntime(loop)
echo "PASS: shared TCP/uTP deadlines, capacity, routing and shutdown"
