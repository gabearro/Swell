## Real TCP and uTP handshakes on loopback. No trackers, storage or discovery.
import std/[atomics, deques, importutils, nativesockets, strutils, tables]
import cps/[runtime, transform, eventloop]
import cps/mt/mtruntime
import cps/private/concurrent_table
import cps/io/[streams, tcp, udp, timeouts]
import cps/bittorrent/[client, metainfo, mse, peer_protocol, utp_stream]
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

let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 0)
try:
  let checked = withTimeout(exercise(), 10_000)
  runCps(checked)
  checked.read()
finally:
  shutdownMtRuntime(loop)
echo "PASS: shared TCP/uTP deadlines, capacity, routing and shutdown"
