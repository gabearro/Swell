## Exercise the CLI's actual live setup with a loopback-only listener.
## Private torrents have no trackers and all network discovery is disabled.
{.define: testCliListeners.}
include ../../examples/gui/torrent/cli_debug
import std/tempfiles
import cps/io/[streams, timeouts]
import cps/bittorrent/peer_protocol
import cps/bittorrent/sha1 as sha1mod
import ./v2_fixture
when declared(newTransferLimiter):
  import std/importutils

when declared(DhtPeerDials):
  block aggregateOnly:
    let stats = peerSummary(DhtPeerDials(attempts: 3, handshakes: 1), @[
      PeerRecord(source: "DHT", transport: "TCP", phase: "BitTorrent handshake",
        endpoint: "192.0.2.1:8000", detail: "Read failed: Connection reset by peer"),
      PeerRecord(source: "DHT", transport: "TCP", phase: "Connecting",
        endpoint: "192.0.2.1:8000", detail: "192.0.2.1:8000: Operation timed out")])
    doAssert "DHT handshakes=1 attempts=3" in stats and "192.0.2.1" notin stats
    doAssert "DHT/TCP/BitTorrent handshake/reset=1" in stats and "DHT/TCP/Connecting/timeout=1" in stats
    echo "PASS: peer summary separates stages without including addresses or raw errors"

proc writeFixture(root, name: string): string =
  result = root / (name & ".torrent")
  # Include enough pieces for the installed 1.0 client's allowed-fast set.
  writeFile(result, "d4:infod6:lengthi128e4:name" & $name.len & ":" & name &
    "12:piece lengthi8e6:pieces320:" & repeat('x', 320) & "7:privatei1eee")

proc handshake(tc: TorrentClient): CpsVoidFuture {.cps.} =
  let stream = await tcpConnect("127.0.0.1", tc.config.listenPort.int)
  try:
    await stream.AsyncStream.write(encodeHandshake(tc.metainfo.info.infoHash,
      default(array[20, byte]), supportExtensions = false))
    let response = await readExactRaw(stream.AsyncStream, HandshakeLength)
    let reply = decodeHandshake(response)
    doAssert reply.infoHash == tc.metainfo.info.infoHash
    doAssert reply.peerId == tc.peerId
  finally:
    stream.close()

proc fixtureSession(root: string): seq[BridgeCommand] =
  let raw = "d5:filesld6:lengthi64e4:pathl1:aeed6:lengthi64e4:pathl1:beee" &
    "4:name6:cached12:piece lengthi8e6:pieces320:" & repeat('x', 320) & "7:privatei1ee"
  let hash = parseTorrent("d4:info" & raw & "e").info.infoHashHex
  let dir = sessionDir.expandTilde
  doAssert dir.startsWith(root & "/")
  doAssert cacheMagnetInfo(dir, hash, raw)
  let coldHash = repeat("ab", 20)
  writeFile(dir / "Metadata" / (coldHash & ".info"), raw) # valid data, wrong hash
  let cached = "magnet:?xt=urn%3Abtih%3A" & hash & "&so=1"
  let cold = "magnet:?xt=urn:btih:" & coldHash & "&dn=waiting&so=0,3"
  let session = %*{
    "settings": {"downloadDir": root / "data", "volumeId": "default-drive"},
    "torrents": [
      {"magnetUri": cached, "infoHash": hash, "downloadDir": root / "other",
       "volumeId": "other-drive",
       "policy": {"priority": "first", "downloadLimit": 31, "uploadLimit": 7,
                  "connectionLimit": 3}},
      {"magnetUri": cold, "path": root / "missing.torrent",
       "policy": {"priority": "background", "uploadLimit": 2}},
      {"magnetUri": cached, "paused": true}]}
  writeFile(sessionFile.expandTilde, $session)
  gNextTorrentId = 10
  result = sessionTransfers(loadSettings())
  doAssert result.len == 2 and result[0].volumeId == "other-drive"
  doAssert result[1].volumeId == "default-drive"
  let override = transferCommand(cold, root / "new")
  doAssert override.kind == cmdAddTorrentMagnet and override.volumeId == ""
  doAssert buildConfig(override).downloadDir == root / "new"
  when compiles(buildConfig(override).expectedVolumeId):
    doAssert buildConfig(override).expectedVolumeId == ""
  when compiles(buildConfig(override).resumeDir):
    doAssert buildConfig(override).resumeDir == dir / "Resume"
  when compiles(buildConfig(override).enableDiskPipeline):
    doAssert buildConfig(override).enableDiskPipeline
  doAssert readFile(sessionFile.expandTilde) == $session

proc checkLimits(cached, cold: TorrentClient) =
  when declared(newTransferLimiter):
    privateAccess(BandwidthLimiter)
    let fast = cached.bandwidthLimiter
    let slow = cold.bandwidthLimiter
    doAssert fast != slow and fast.parent == gSharedBandwidthLimiter and slow.parent == fast.parent
    doAssert fast.weight == 12 and slow.weight == 1 and gClients[2].bandwidthLimiter.weight == 4
    doAssert fast.effectiveRate(Download) == 31 * 1024 and fast.effectiveRate(Upload) == 7 * 1024
    doAssert slow.effectiveRate(Upload) == 2 * 1024 and slow.effectiveRate(Download) == 0
    echo "PASS: per-transfer caps and priority weights share one application budget"
  else:
    doAssert cached.bandwidthLimiter == gSharedBandwidthLimiter
    doAssert cold.bandwidthLimiter == gSharedBandwidthLimiter

const cliProfiles = declared(newDiskResources) and declared(PeerIpFilter) and declared(replaceTrackers)

when cliProfiles:
  proc checkNetworkSettings(root: string) =
    # Configure the real client without starting it or contacting any tracker.
    let deny = root / "deny.txt"
    let locations = root / "locations.csv"
    writeFile(deny, "192.0.2.0/24\n")
    writeFile(locations, "network,country,provider\n203.0.113.0/24,AU,Example\n")
    const first = "http://127.0.0.1:8000/announce"
    const second = "udp://127.0.0.1:8001/announce"
    let session = %*{
      "settings": {"network": {"blocklistPath": deny, "locationsPath": locations,
        "persistPeers": true, "dhtReadOnly": true, "uploadPolicy": 1,
        "diskCacheMiB": 4, "verifyWorkers": 3, "writeWorkers": 2}},
      "torrents": [{"magnetUri": "magnet:?xt=urn:btih:" & repeat("ab", 20),
        "downloaded": 5000000000, "uploaded": 812.0,
        "policy": {"connectionLimit": 6, "superSeeding": true, "shareMode": true,
                   "shareTarget": 7, "trackerExchange": true},
        "connections": {"bans": ["::ffff:192.0.2.2"], "overrideTrackers": true,
                        "tiers": [[first, second]]}}]}
    let original = $session
    configureTransport(nil, @[])
    doAssert gNetwork.profile == defaultConnectionProfile()
    let options = configureTransport(session, @["--upload-policy", "fastest",
      "--no-persist-peers", "--disk-cache-mib", "0", "--disk-pending-mib", "17", "--verify-workers", "8",
      "--write-workers", "4", "--connection-limit", "9", "--super-seed",
      "--share-mode", "--share-target", "2", "--tracker-exchange", "--ban",
      "192.0.2.1", "--ban", "192.0.2.1", "--tracker", first, "--tracker", second])
    doAssert $session == original and not gNetwork.profile.persistPeers
    doAssert gNetwork.profile.uploadPolicy == 2 and gNetwork.profile.diskCacheMiB == 0
    doAssert gNetwork.profile.diskPendingMiB == 17
    doAssert gNetwork.profile.verifyWorkers == 8 and gNetwork.profile.writeWorkers == 4
    doAssert options.policy.shareMode and options.policy.shareTarget == 2
    doAssert options.policy.connectionLimit == 9 and options.policy.superSeeding
    doAssert options.policy.trackerExchange and options.connections.overrideTrackers
    doAssert options.connections.bans == @["192.0.2.1"]
    doAssert options.connections.tiers == @[@[first], @[second]]
    let disabled = configureTransport(nil, @["--no-trackers"])
    doAssert disabled.connections.overrideTrackers and disabled.connections.tiers.len == 0
    # Check the resolved settings only. Do not start a client or connect.
    configureTransport(nil, @["--proxy", "socks5", "--proxy-host", "127.0.0.1",
      "--proxy-port", "8080", "--persist-peers", "--dht-read-only",
      "--blocklist", deny, "--locations", locations])
    var proxied = ClientConfig(enableDht: true, enableUtp: true, listenPort: 1234)
    gNetwork.applyNetwork(proxied, root)
    doAssert proxied.route.isProxied and proxied.peerCacheDir.len == 0
    doAssert not proxied.enableDht and not proxied.enableUtp and proxied.listenPort == 0
    doAssert proxied.peerFilter.rangeCount == 1 and proxied.dhtReadOnly
    for args in [@["--disk-cache-mib", "513"], @["--write-workers", "0"],
                 @["--disk-pending-mib", "0"], @["--disk-pending-mib", "1025"],
        @["--verify-workers", "9"], @["--share-target", "1"], @["--ban", "hostname"],
        @["--upload-policy", "other"], @["--tracker", "invalid"], @["--blocklist"]]:
      doAssertRaises(ValueError): configureTransport(nil, args)
    doAssertRaises(ValueError): configureTransport(session, @["--super-seed"], true)
    let malformed = session.copy()
    malformed["torrents"][0]["connections"]["bans"] = %["hostname"]
    doAssert sessionTransfers(malformed).len == 0
    doAssert gRuntimeFailed.exchange(false, moAcquireRelease)
    configureTransport(session, @[], true)
    var entries = sessionTransfers(session)
    doAssert entries.len == 1 and entries[0].policy.connectionLimit == 6
    let cmd = cloneBridgeCommandIsolated(entries[0])
    entries[0].connections.bans[0] = ""
    entries[0].connections.tiers[0][0] = ""
    let cfg = buildConfig(cmd)
    doAssert cfg.peerFilter.blocks("192.0.2.1") and not cfg.peerFilter.blocks("127.0.0.1")
    doAssert cfg.peerLocations.lookup("203.0.113.5").provider == "Example"
    doAssert cfg.bannedPeerIps() == @["192.0.2.2"]
    doAssert cfg.shareMode and cfg.shareModeTarget == 7 and cfg.superSeeding
    doAssert cfg.shareModeDownloaded == 5000000000 and cfg.shareModeUploaded == 812
    doAssert cfg.overrideTrackers and cfg.trackerTiers == @[@[first, second]]
    doAssert cfg.enableTrackerExchange and cfg.uploadPolicy == uspRoundRobin
    doAssert cfg.peerCacheDir == sessionDir.expandTilde / "Peers"
    let restricted = buildConfig(cmd, privateTorrent = true)
    doAssert restricted.peerCacheDir.len == 0 and not restricted.enableTrackerExchange
    doAssert not restricted.overrideTrackers and restricted.trackerTiers.len == 0
    doAssert cfg.sharedDisk != nil and cfg.sharedDisk == restricted.sharedDisk
    let stats = cfg.sharedDisk.diskResourceStats()
    doAssert stats.cacheLimit == 4 * 1024 * 1024 and cfg.diskHashWorkers == 3
    doAssert stats.verifyLimit == 3 and stats.writeLimit == 2
    doAssert gSharedListener == nil and gDht == nil
    echo "PASS: CLI restores app policies, local filters, tracker tiers and shared disk limits"

proc checkDhtOptions() =
  # Building a config allocates no sockets. Never start discovery on these
  # fixture clients or pass the enabled public config to a running client.
  let cmd = BridgeCommand(kind: cmdAddTorrentFile)
  doAssert not buildConfig(cmd).enableDht
  gDhtEnabled = true
  let restricted = buildConfig(cmd, privateTorrent = true)
  doAssert not restricted.enableDht and not restricted.enableLsd and not restricted.enablePex
  when declared(newDhtService):
    doAssert gDht == nil and restricted.sharedDht == nil
    let a = buildConfig(cmd)
    let b = buildConfig(cmd)
    doAssert a.enableDht and a.sharedDht != nil and a.sharedDht == b.sharedDht
    when cliProfiles:
      doAssert a.dhtReadOnly and a.sharedDht.dhtHealth().readOnly
    doAssert buildConfig(cmd, privateTorrent = true).sharedDht == nil
    echo "PASS: only eligible CLI configurations receive the shared DHT service"
  gDhtEnabled = false
  when declared(newDhtService):
    doAssert buildConfig(cmd).sharedDht == nil

proc originalEntries(root: string): seq[BridgeCommand] =
  let dir = root / "originals"
  var pieces = ""
  for b in sha1mod.sha1("good"): pieces.add(char(b))
  let session = %*{"torrents": []}
  for mode in ["file", "folder"]:
    let name = "seed-" & mode
    let source = root / (name & ".torrent")
    let path = if mode == "file": dir / name else: dir / name / "data"
    createDir(path.parentDir)
    writeFile(path, "good")
    let layout = if mode == "file": "6:lengthi4e"
                 else: "5:filesld6:lengthi4e4:pathl4:dataeee"
    writeFile(source, "d4:infod" & layout & "4:name" & $name.len & ":" & name &
      "12:piece lengthi4e6:pieces20:" & pieces & "7:privatei1eee")
    session["torrents"].add(%*{"seedSource": mode, "seedTorrentPath": source,
      "downloadDir": dir, "infoHash": parseTorrentFile(source).info.infoHashHex,
      "magnetUri": "", "filePriorities": ["skip"]})

  # Even when the usual path and magnet would work, a broken read-only
  # entry must never be treated as a download or use the default directory.
  let good = session["torrents"][0]
  let bad = %*{"torrents": []}
  for key in ["seedSource", "seedTorrentPath", "downloadDir", "infoHash"]:
    let row = good.copy
    row.delete(key)
    bad["torrents"].add(row)
  for (key, value) in {"path": good["seedTorrentPath"].getStr, "seedSource": "unknown",
                       "infoHash": repeat('z', 40), "magnetUri": "magnet:?xt=urn:btih:" & repeat('a', 40)}:
    let row = good.copy
    row[key] = %value
    bad["torrents"].add(row)
  let wasFailed = gRuntimeFailed.exchange(false, moAcquireRelease)
  doAssert sessionTransfers(bad).len == 0
  doAssert gRuntimeFailed.exchange(false, moAcquireRelease)
  result = sessionTransfers(session)
  when supportsOriginals:
    doAssert result.len == 2 and result[0].seedSource == sskFile and result[1].seedSource == sskFolder
    doAssert not gRuntimeFailed.load(moAcquire)
    for cmd in result:
      doAssert cmd.kind == cmdAddTorrentFile and cmd.downloadDir == dir and cmd.priorities.len == 0
    var changed = result[0]
    changed.expectedHash = repeat('0', 40)
    doAssertRaises(ValueError): discard prepareSource(changed)
  else:
    doAssert result.len == 0 and gRuntimeFailed.load(moAcquire)
    echo "PASS: legacy clients skip read-only originals without a download fallback"
  gRuntimeFailed.store(wasFailed, moRelease)

proc waitEvent(id: int, kind: UiEventKind): CpsFuture[UiEvent] {.cps.} =
  while true:
    for event in gEventQueue.drainAll():
      if event.torrentId == id and event.kind == kind: return event
    await cpsSleep(5)

when supportsOriginals:
  proc checkOriginal(cmd: BridgeCommand): CpsVoidFuture {.cps.} =
    enqueueCommand(cmd)
    discard await waitEvent(cmd.intParam, uiTorrentStarted)
    let tc = gClients[cmd.intParam]
    doAssert tc.config.seedSource == cmd.seedSource and tc.config.downloadDir == cmd.downloadDir
    doAssert tc.state == csSeeding and tc.pieceMgr.verifiedCount == 1
    doAssert not dirExists(gDownloadDir / tc.metainfo.info.name)

  proc checkOriginals(root: string): CpsVoidFuture {.cps.} =
    let entries = originalEntries(root)
    await checkOriginal(entries[0])
    await checkOriginal(entries[1])
    doAssert readFile(root / "originals" / "seed-file") == "good"
    doAssert readFile(root / "originals" / "seed-folder" / "data") == "good"
    echo "PASS: file and folder originals verify in place with no writable fallback"
else:
  proc checkOriginals(root: string): CpsVoidFuture =
    discard originalEntries(root)
    completedVoidFuture()

when declared(newDownloadDestinations):
  proc checkOverlap(root: string): CpsVoidFuture {.cps.} =
    let conflict = root / "conflict.torrent"
    writeFile(conflict, readFile(root / "second.torrent").replace(repeat('x', 320), repeat('y', 320)))
    let overlap = transferCommand(conflict)
    enqueueCommand(overlap)
    discard await waitEvent(overlap.intParam, uiStopped)
    let conflictRun = gClientRuns[^1]
    await conflictRun
    doAssert gRuntimeFailed.load(moAcquire) and gClients[2].state == csDownloading
    echo "PASS: overlapping destinations fail cleanly without stopping the first writer"

else:
  proc checkOverlap(root: string): CpsVoidFuture = completedVoidFuture()

when declared(MagnetLink):
  proc checkV2Cli(root: string): CpsVoidFuture {.cps.} =
    let meta = v2Fixture(true)
    let key = bytesToHex(meta.info.infoHashV2)
    var cmd = transferCommand("magnet:?xt=urn:btmh:1220" & key, root / "hybrid")
    cmd.expectedHash = key
    let cold = prepareSource(cmd)
    doAssert cold.meta == nil and cold.magnet.infoHashV2 == meta.info.infoHashV2
    let cache = sessionDir.expandTilde
    doAssert cache.startsWith(root & "/")
    doAssert cacheMagnetInfo(cache, key, meta.rawInfoDict, meta.rawPieceLayers)
    enqueueCommand(cmd)
    let ready = await waitEvent(cmd.intParam, uiClientReady)
    doAssert ready.text3 == key and ready.floatParam == 16_385
    let hybrid = gClients[cmd.intParam]
    while hybrid.state != csDownloading:
      await cpsSleep(5)
    doAssert hybrid.metainfo.info.infoHash == meta.info.infoHashV2.truncated
    doAssert hybrid.metainfo.info.alternateInfoHash == meta.info.infoHash
    doAssert hybrid.diskSummary.contains("hybrid")
    when declared(diskStats):
      doAssert hybrid.diskSummary.contains("DiskQ:")
    when declared(resumeStats):
      doAssert hybrid.diskSummary.contains("Resume:")
    await handshake(hybrid)
    let duplicate = transferCommand("magnet:?xt=urn:btih:" & meta.info.infoHashHex)
    enqueueCommand(duplicate)
    let rejected = await waitEvent(duplicate.intParam, uiClientError)
    doAssert "already active" in rejected.text
    echo "PASS: CLI full v2 identity, hybrid cache, alternate swarm deduplication and disk statistics"
else:
  proc checkV2Cli(root: string): CpsVoidFuture = completedVoidFuture()

proc magnets(root: string): CpsVoidFuture {.cps.} =
  let entries = fixtureSession(root)
  for cmd in entries: enqueueCommand(cmd)
  while 10 notin gClients or 11 notin gClients or gClients[10].state != csDownloading:
    await cpsSleep(5)
  let cached = gClients[10]
  let cold = gClients[11]
  checkLimits(cached, cold)
  doAssert cached.config.maxPeers == 3
  when cliProfiles:
    doAssert cached.config.sharedDisk == gSharedDisk and cold.config.sharedDisk == gSharedDisk
    doAssert cached.config.peerCacheDir.len == 0
  doAssert cached.metadataExchange == nil and cached.isPrivate
  doAssert cached.config.downloadDir == root / "other"
  doAssert cached.filePriorities.getOrDefault(0) == "skip"
  doAssert cold.metadataExchange != nil and cold.pieceMgr == nil
  doAssert 0 in cold.selectedFiles and 3 in cold.selectedFiles
  when compiles(cached.config.expectedVolumeId):
    doAssert cached.config.expectedVolumeId == "other-drive"
    doAssert cold.config.expectedVolumeId == "default-drive"
  when declared(newDownloadDestinations):
    doAssert cached.config.sharedDestinations != nil
    doAssert cached.config.sharedDestinations == gClients[2].config.sharedDestinations

  let fileHash = gClients[2].metainfo.info.infoHashHex
  let duplicate = transferCommand("magnet:?xt=urn:btih:" & fileHash)
  enqueueCommand(duplicate)
  let rejected = await waitEvent(duplicate.intParam, uiClientError)
  doAssert "already active" in rejected.text and gClients.len == 4
  echo "PASS: cached and uncached magnets, saved folders, file selection and duplicate hashes"

  await checkOverlap(root)
  await checkV2Cli(root)

proc live(root: string): CpsVoidFuture {.cps.} =
  gDownloadDir = root / "data"
  gDhtEnabled = false
  gPexEnabled = false
  gUtpEnabled = false
  gLsdEnabled = false
  gWebSeedEnabled = false
  gTrackerScrapeEnabled = false
  gHolepunchEnabled = false
  gPortMappingEnabled = false
  when cliProfiles: checkNetworkSettings(root)
  gListenPort = "1" # Client config must use the bound port instead.
  initMailbox[BridgeCommand](gCommandQueue)
  let commands = commandProcessor()
  let bad = root / "invalid.torrent"
  writeFile(bad, "bad torrent")
  enqueueCommand(BridgeCommand(kind: cmdAddTorrentFile, text: bad))
  var errors = gEventQueue.drainAll()
  while errors.len == 0:
    await cpsSleep(5)
    errors = gEventQueue.drainAll()
  doAssert errors.len == 1 and errors[0].kind == uiClientError
  doAssert gIncoming == nil and gSharedListener == nil and gNatMgr == nil
  echo "PASS: rejected files do not start a listener or NAT discovery"

  let listener = tcpListen("127.0.0.1", 0)
  gSharedListener = listener
  let bound = listener.localPort.uint16
  enqueueCommand(BridgeCommand(kind: cmdAddTorrentFile, intParam: 1,
    text: writeFixture(root, "first")))
  enqueueCommand(BridgeCommand(kind: cmdAddTorrentFile, intParam: 2,
    text: writeFixture(root, "second")))
  while gClients.len != 2 or gClients[1].state != csDownloading or
        gClients[2].state != csDownloading:
    await cpsSleep(5)
  let a = gClients[1]
  let b = gClients[2]
  doAssert a.config.sharedListener == listener and b.config.sharedListener == listener
  doAssert a.config.listenPort == bound and b.config.listenPort == bound
  doAssert a.config.sharedNatMgr != nil and a.config.sharedNatMgr == b.config.sharedNatMgr
  doAssert gNatDiscovery == nil and gSharedUtpMgr == nil and gSharedLsdSock == nil
  await handshake(a)
  await handshake(b)
  a.stop()
  await gClientRuns[0]
  doAssert not listener.closed
  await handshake(b)
  echo "PASS: two CLI transfers share one TCP port and route by info hash"

  await magnets(root)
  await checkOriginals(root)
  checkDhtOptions()
  let partial = await tcpConnect("127.0.0.1", bound.int)
  await partial.AsyncStream.write("\x13")
  while gIncoming.pendingCount == 0: await cpsSleep(5)
  interruptLive()
  doAssert gInterrupted == 1 and requestShutdown()
  await commands
  doAssert gClients.len == 0 and gClientRuns.len == 0
  doAssert gSharedListener == nil and listener.closed and gIncoming == nil
  when declared(newDhtService): doAssert gDht == nil
  when declared(newDiskResources): doAssert gSharedDisk == nil
  doAssert gSharedBandwidthLimiter == nil
  doAssert a.state == csStopped and b.state == csStopped
  let eof = await partial.AsyncStream.read(1)
  doAssert eof.len == 0
  partial.close()
  echo "PASS: shutdown closes partial handshakes and stops both clients"

let root = createTempDir("cps-cli-listeners-", "")
putEnv("HOME", root)
try:
  runOffline("")
  runOffline(writeFixture(root, "offline"))
  runOffline("magnet:?xt=urn:btih:" & repeat("ab", 20) & "&so=1,3")
  doAssert not dirExists(sessionDir.expandTilde)
  doAssert gIncoming == nil and gSharedListener == nil and gSharedUtpMgr == nil
  doAssert gNatMgr == nil and gSharedLsdSock == nil
  openCommandPipe()
  let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 2)
  try:
    let test = withTimeout(live(root), 6000)
    runCps(test)
    test.read()
  finally:
    shutdownMtRuntime(loop)
    closeCommandPipe()
finally:
  removeDir(root)
