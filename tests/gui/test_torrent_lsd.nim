## Exercise the same shared-receiver path as the GUI. A loopback-only
## interface and an ephemeral port keep this independent of live LAN peers.
{.define: torrentLsdFixture.}
import std/[atomics, tempfiles]
import cps/io/udp

var groupPort: Atomic[int]
proc torrentLsdFixtureReady(socket: UdpSocket) =
  groupPort.store(socket.localPort(), moRelease)

include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

proc sample(client: TorrentClient, id: int) =
  # Send real client snapshots to the UI without starting peer discovery.
  doAssert client.events.trySend(ClientEvent(kind: cekProgress))
  doAssert client.events.trySend(ClientEvent(kind: cekStopped))
  runCps(drainClientEvents(id, client))
  let events = gEventQueue.drainAll()
  doAssert events.len == 2 and events[0].kind == uiProgress and events[1].kind == uiStopped
  doAssert injectEvent(gRuntime, events[0])
  discard processUiEvents()

proc row(id: int): JsonNode =
  let patch = buildPatchBinary(false, dmTorrents)
  parseJson(decodeStringBytes(patch[12..^1]))[id]

proc discover(home: string) =
  bridgeResetForTest()
  gSessionLoaded = true
  gEventLoopRunning = true
  gRuntime.sessionWriteBlocked = true
  let library = %*{
    "settings": {"downloadDir": home, "lsdEnabled": true, "portMappingEnabled": false,
      "dhtEnabled": false, "pexEnabled": false, "utpEnabled": false,
      "trackerScrapeEnabled": false, "webSeedEnabled": false, "holepunchEnabled": false},
    "torrents": [{"path": home / "first.torrent"}, {"path": home / "second.torrent"},
                 {"path": home / "paused.torrent", "paused": true}]}
  doAssert restoreSessionFromJson(library) == 0
  let starts = gCommandQueue.drainAll()
  doAssert starts.len == 2 and starts[0].config.enableLsd and starts[1].config.enableLsd
  let snapshot = starts[0].config
  doAssert not snapshot.enableDht and not snapshot.enableUtp and not gRuntime.portMappingEnabled
  let info = TorrentInfo(name: "demo", totalLength: 4, pieceLength: 4,
    pieces: repeat('x', 20), files: @[FileEntry(path: "a", length: 4)])
  let meta = TorrentMetainfo(info: info)
  for option in [%*{"bindAddress": "127.0.0.1"},
                 %*{"proxyKind": 1, "proxyHost": "127.0.0.1", "proxyPort": 1080}]:
    when declared(NetworkRoute):
      gRuntime.networkProfile = parseConnectionProfile(option)
      gWorkerNetwork = prepareNetwork(gRuntime.networkProfile)
      let config = buildConfig(snapshot)
      doAssert not config.enableLsd and config.sharedLsdSock == nil
      let restricted = newTorrentClient(meta, config)
      gClients[0] = restricted
      sample(restricted, 0)
      let message = row(0)["protocolLsdRestriction"].getStr
      doAssert (if option.hasKey("proxyKind"): "proxy" else: "interface") in message
      doAssert row(0)["protocolLsdLastError"].getStr.len == 0
  gClients.clear()
  gRuntime.networkProfile = defaultConnectionProfile()
  gWorkerNetwork = prepareNetwork(gRuntime.networkProfile)
  doAssert not buildConfig(snapshot, privateTorrent = true).enableLsd
  var disabled = snapshot
  disabled.enableLsd = false
  doAssert not buildConfig(disabled).enableLsd
  echo "PASS: saved LSD preferences respect privacy, proxy and interface restrictions"

  when declared(newLsdDispatcher):
    doAssert gLocalDiscovery == nil
    gSharedListener = tcpListen("127.0.0.1", 0)
    let first = buildConfig(snapshot)
    let second = buildConfig(starts[1].config)
    let dispatcher = gLocalDiscovery
    doAssert first.enableLsd and second.enableLsd and first.sharedLsdSock != nil
    doAssert first.sharedLsdSock == second.sharedLsdSock and first.sharedLsdSock == dispatcher.socket
    when compiles(first.sharedLsd):
      doAssert first.sharedLsd == dispatcher and second.sharedLsd == dispatcher
    doAssert first.listenPort.int == gSharedListener.localPort()
    let client = newTorrentClient(meta, first)
    let other = newTorrentClient(meta, second)
    when compiles(client.initialCheckComplete):
      client.initialCheckComplete = true
      other.initialCheckComplete = true
    gClients[0] = client
    gClients[1] = other
    client.lsdLastError = "Interface unavailable"
    sample(client, 0)
    doAssert row(0)["protocolLsdLastError"].getStr == client.lsdLastError
    doAssert row(0)["protocolLsdRestriction"].getStr.len == 0
    doAssert "Interface unavailable" in discoveryHint(gTorrents[0])
    let count = gTorrents[0].history.events.len
    sample(client, 0)
    doAssert gTorrents[0].history.events.len == count
    client.lsdLastError = ""
    client.lsdAnnounceCount = 2
    client.lsdPeersDiscovered = 1
    sample(client, 0)
    sample(other, 1)
    let firstRow = row(0)
    doAssert firstRow["protocolLsdEnabled"].getBool and firstRow["protocolLsdLastError"].getStr.len == 0
    doAssert firstRow["protocolLsdAnnounces"].getInt == 2 and firstRow["protocolLsdPeers"].getInt == 1
    doAssert row(1)["protocolLsdPeers"].getInt == 0 and not row(2)["protocolLsdEnabled"].getBool
    doAssert gTorrents[0].history.events.len == count + 2
    echo "PASS: active torrents share a receiver and report independent errors, sent announcements and peers"
    gClients.del(0)
    releaseIdleDiscovery()
    doAssert gLocalDiscovery == dispatcher and not dispatcher.socket.closed
    gClients.del(1)
    releaseIdleDiscovery()
    doAssert gLocalDiscovery == nil and dispatcher.socket.closed
    let next = buildConfig(snapshot)
    doAssert next.sharedLsdSock != nil and next.sharedLsdSock != first.sharedLsdSock
    runCps(retireSockets())
    doAssert next.sharedLsdSock.closed and gLocalDiscovery == nil and gLocalDiscoveryJoin == nil
    echo "PASS: final pause leaves the group and reconfiguration joins the replacement receiver"
  gWorkerNetwork = nil
  gEventLoopRunning = false

when compiles(default(ClientConfig).sharedLsd):
  import cps/bittorrent/lsd

  proc advertisePeer(path: string) =
    doAssert gTorrents[0].protocol.lsdPeers == 0
    let target = groupPort.load(moAcquire)
    doAssert target in 1..65535
    let peer = tcpListen("127.0.0.1", 0)
    defer: peer.close()
    let sender = newUdpSocket()
    defer: sender.close()
    sender.bindAddr("127.0.0.1", 0)
    let hash = loadMetainfo(path, "").info.infoHash
    let wire = encodeLsdBatch([hash], peer.localPort().uint16, "test-fixture", target)
    doAssert sender.trySendToAddr(wire, "127.0.0.1", target)
    let deadline = getMonoTime() + initDuration(seconds = 6)
    while gTorrents[0].protocol.lsdPeers == 0:
      discard processUiEvents()
      doAssert getMonoTime() < deadline, $gTorrents[0].protocol
      sleep(5)
    doAssert row(0)["protocolLsdPeers"].getInt == 1 and row(1)["protocolLsdPeers"].getInt == 0

  proc live(home: string) =
    # Both the BitTorrent listener and multicast sender are scoped to
    # loopback in this build. The transfer has no tracker or web seed.
    bridgeResetForTest()
    gRuntime.portMappingEnabled = false
    gUtpEnabled = false
    gDhtEnabled = false
    let path = home / "public.torrent"
    writeFile(path, "d4:infod6:lengthi1e4:name6:public12:piece lengthi16384e6:pieces20:" &
      repeat('x', 20) & "ee")
    let session = sessionFile.expandTilde
    createDir(session.parentDir)
    writeFile(session, $(%*{
      "settings": {"downloadDir": home, "lsdEnabled": true, "portMappingEnabled": false,
        "dhtEnabled": false, "pexEnabled": false, "utpEnabled": false,
        "trackerScrapeEnabled": false, "webSeedEnabled": false, "holepunchEnabled": false},
      "torrents": [{"path": path}, {"path": home / "paused.torrent", "paused": true}]}))
    issue(tagStartPoll)
    defer:
      issue(tagAppShutdown)
      doAssert bridgeWaitShutdown(10_000) == 0
      doAssert gLocalDiscovery == nil and gLocalDiscoveryJoin == nil
      doAssert gClients.len == 0 and gNetworkTasks.len == 0
    doAssert gTorrents.len == 2 and gTorrents[1].paused
    proc waitDiscovery(enabled: bool, generation: int) =
      let deadline = getMonoTime() + initDuration(seconds = 10)
      while true:
        discard processUiEvents()
        let current = gTorrents[0]
        doAssert gRuntime.workerError.len == 0, gRuntime.workerError
        doAssert current.status != tsError, current.errorText
        if not gRuntime.networkChanging and current.metadataGeneration >= generation and
            current.clientActive and current.protocol.encryptionMode.len > 0 and
            current.protocol.lsdEnabled == enabled and
            (current.protocol.lsdAnnounces > 0) == enabled: break
        doAssert getMonoTime() < deadline, $current.protocol & " " & gRuntime.networkIssue
        sleep(5)
      doAssert gTorrents[0].protocol.lsdLastError == ""
      doAssert gTorrents[1].paused and not gTorrents[1].clientActive
    waitDiscovery(true, 0)
    advertisePeer(path)
    let initial = gTorrents[0].metadataGeneration
    issue(tagSaveSettings, [input(fldLsdEnabled, false)])
    waitDiscovery(false, initial + 1)
    issue(tagSaveSettings, [input(fldLsdEnabled, true)])
    waitDiscovery(true, initial + 2)
    advertisePeer(path)
    echo "PASS: a restored transfer sends on loopback and finds peers before and after a live restart"

proc exercise() =
  let home = createTempDir("cps-lsd-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  doAssert sessionFile.expandTilde.normalizedPath.startsWith(home & DirSep)
  gLogFile = open(home / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  discover(home)
  when compiles(default(ClientConfig).sharedLsd): live(home)

exercise()
