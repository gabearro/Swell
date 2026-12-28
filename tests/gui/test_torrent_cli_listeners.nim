## Exercise the CLI's actual live setup with a loopback-only listener.
## Private torrents have no trackers and all network discovery is disabled.
{.define: testCliListeners.}
include ../../examples/gui/torrent/cli_debug
import std/tempfiles
import cps/io/[streams, timeouts]
import cps/bittorrent/peer_protocol
import cps/bittorrent/sha1 as sha1mod
import ./v2_fixture
when declared(newTransferLimiter) or declared(DhtFeatures) or supportsIncomingControl:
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

when declared(UploadSchedulingStats):
  block uploadDecision:
    doAssert uploadSummary(default(UploadSchedulingStats)) == ""
    let stats = uploadSummary(UploadSchedulingStats(intervalSeconds: 2, payloadBytes: 65536,
      interested: 9, granted: 5, sending: 2, pending: 1, idle: 2, waiting: 4, untried: 3,
      returning: 1, deferred: 1, queuePressure: true, target: 4, chokes: 2, unchokes: 1, probing: true))
    doAssert "upload interested=9 granted=5 sending=2 pending=1 idle=2" in stats
    doAssert "waiting=4 untried=3 returning=1 deferred=1 payloadBps=32768" in stats
    doAssert "rateLimited=false queuePressure=true target=4 chokes=2 unchokes=1 probing=true" in stats
    echo "PASS: peer stats separate measured upload demand from the next grant budget"

when declared(HolepunchExchange) and compiles(default(PeerConn).pendingIntroductions):
  block liveRoutes:
    let remote = PeerConn(inbound: true, transport: ptUtp, source: srcIncoming,
      extensions: newExtensionRegistry())
    var counts: PeerSummarySnapshot
    remote.extensions.decodeExtHandshake("d1:md12:ut_holepunchi7eee")
    counts.countRoute(remote)
    remote.source = srcHolepunch
    counts.countRoute(remote)
    doAssert counts.punchedInbound == 0
    remote.source = srcIncoming
    remote.introducedBy = "192.0.2.1:8000"
    counts.countRoute(remote)
    remote.inbound = false
    counts.countRoute(remote)
    remote.transport = ptTcp
    counts.countRoute(remote)
    let stats = holepunchSummary(counts)
    doAssert "activeInbound=1 activeOutbound=1" in stats and "192.0.2.1" notin stats
    echo "PASS: active route counts require a confirmed uTP introduction and preserve direction"

proc checkTrackerSnapshot() =
  const secret = "https://alice:pw@tracker.invalid:444/abcdef/announce?key=private-value"
  let info = TorrentInfo(name: "demo", totalLength: 4, pieceLength: 4, isPrivate: true,
    pieces: repeat('x', 20), files: @[FileEntry(path: "demo", length: 4)])
  const last = "udp://tracker.invalid:6969"
  let tc = newTorrentClient(TorrentMetainfo(info: info, announce: last, announceList:
    @[@[secret], @["udp://tracker.invalid:6970?token=private-value", last]]))
  tc.state = csDownloading
  tc.trackerRuntime[secret] = TrackerRuntime(status: "error", errorText: "Timed out: " & secret &
    "\r\n192.0.2.7")
  when compiles(tc.config.disableTrackerUrlData):
    tc.config.disableTrackerUrlData = true
    tc.trackerRuntime[secret].externalIp = "192.0.2.7"
  let rows = cloneTrackerSnapshotSeqIsolated(snapshotTrackers(tc))
  doAssert rows.len == 3 and rows[0].origin == "https://tracker.invalid:444"
  doAssert rows[0].errorText == "Announce failed · Timed out"
  when compiles(tc.config.disableTrackerUrlData): doAssert rows[1].status == "disabled"
  doAssert rows[2].status == "standby" and rows[2].seeders == -1
  for row in rows:
    for unsafe in ["alice", "pw@", "abcdef", "private-value", "192.0.2.7", "\r", "\n"]:
      doAssert unsafe notin trackerLine(row)
  when compiles(tc.trackerRuntime[secret].scrapeError):
    tc.trackerRuntime[secret].errorText = ""
    tc.trackerRuntime[secret].scrapeError = secret
    doAssert snapshotTrackers(tc)[0].errorText == "Scrape failed"
  tc.stop()
  for row in snapshotTrackers(tc): doAssert row.status == "disabled"
  echo "PASS: CLI redacts tracker credentials, response text and observed addresses before logging"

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

proc checkBandwidthSnapshot() =
  let deadline = getTime().toUnix.int + 3600
  let uri = "magnet:?xt=urn:btih:" & repeat("ef", 20)
  let session = %*{
    "settings":{"bandwidthProfiles":{"pauseUntil": deadline,"selected":"unlimited",
      "temporary":"background","limitUntil": deadline}},
    "torrents":[{"magnetUri":uri},
      {"magnetUri":uri,"policy":{"resumedDuringPause": deadline, "temporaryPauseUntil": deadline}},
      {"magnetUri":uri,"policy":{"resumedDuringPause": deadline}}]}
  writeFile(sessionFile.expandTilde, $session)
  let active = sessionTransfers(loadSettings())
  doAssert active.len == 1
  let config = buildConfig(active[0])
  doAssert config.downloadBandwidth == 1024 * 1024 and config.uploadBandwidth == 128 * 1024
  doAssert config.bandwidthPercent == 100
  session["settings"] = %*{"scheduleRules":
    """[{"name":"Any","start":0,"end":0,"days":127,"download":42,"upload":13}]"""}
  writeFile(sessionFile.expandTilde, $session)
  doAssert sessionTransfers(loadSettings()).len == 2
  doAssert buildConfig(active[0]).downloadBandwidth == 42 * 1024
  removeFile(sessionFile.expandTilde)
  gStartupProfile = BandwidthProfile()
  echo "PASS: CLI session snapshots honor scheduled rates, active limits and independent temporary pauses"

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
       "policy": {"priority": "background", "uploadLimit": 9,
                  "temporaryLimitUntil": getTime().toUnix.int + 3600,
                  "temporaryDownload": 0, "temporaryUpload": 2}},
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
  proc checkPrivateSources() =
    # Construct only. Never announce to a tracker or start a DHT lookup.
    const tracker = "http://127.0.0.1:8000/announce"
    let topic = "magnet:?xt=urn:btih:" & repeat("c7", 20)
    let original = topic & "&tr=" & encodeUrl(tracker) & "&x.pe=127.0.0.1:8999"
    let v2 = repeat("d7", 32)
    let session = %*{"torrents": [
      {"magnetUri": original, "private": true,
       "connections": {"overrideTrackers": true, "tiers": [["http://127.0.0.1:8888/announce"]]}},
      {"private": true, "hashV2": v2, "paused": true}]}
    doAssert rememberPrivateSources(session, original)
    doAssert not rememberPrivateSources(session, topic)
    let entries = sessionTransfers(session)
    doAssert entries.len == 1
    let cmd = cloneBridgeCommandIsolated(entries[0])
    let source = prepareSource(cmd)
    doAssert source.meta == nil and cmd.originalPrivateMagnet and cmd.privateSource(source)
    let disabled = (gDhtEnabled, gPexEnabled, gLsdEnabled, gWebSeedEnabled)
    let route = gRoute
    defer:
      (gDhtEnabled, gPexEnabled, gLsdEnabled, gWebSeedEnabled) = disabled
      gRoute = route
    (gDhtEnabled, gPexEnabled, gLsdEnabled, gWebSeedEnabled) = (true, true, true, true)
    let cfg = buildConfig(cmd, privateTorrent = true)
    let tc = cmd.discoveryClient(source, cfg)
    doAssert tc.isPrivate and tc.metainfo.info.isPrivate
    doAssert not cfg.enableTrackerExchange and not cfg.overrideTrackers
    doAssert cfg.peerCacheDir.len == 0 and cfg.sharedDht == nil and gDht == nil
    doAssert not cfg.enableDht and not cfg.enablePex and not cfg.enableLsd
    doAssert not cfg.enableHolepunch and not cfg.enableWebSeed
    when compiles(cfg.disableMagnetPeers): doAssert cfg.disableMagnetPeers
    doAssert tc.trackerTiers() == @[@[tracker]]
    tc.stop()
    let altered = transferCommand(topic & "&tr=http://127.0.0.1:8777/announce")
    doAssertRaises(ValueError): discard altered.privateSource(prepareSource(altered))
    when declared(MagnetLink):
      let alias = transferCommand("magnet:?xt=urn:btih:" & repeat("e7", 20) & "&xt=urn:btmh:1220" & v2)
      doAssertRaises(ValueError): discard alias.privateSource(prepareSource(alias))
    var noTracker = cmd
    noTracker.text = topic
    doAssertRaises(ValueError): discard noTracker.privateSource(prepareSource(noTracker))
    gRoute = NetworkRoute(proxyKind: pkSocks5, proxyHost: "127.0.0.1", proxyPort: 1080)
    doAssert cmd.privateSource(source)
    var udpOnly = cmd
    udpOnly.text = topic & "&tr=" & encodeUrl("udp://127.0.0.1:8080/announce")
    doAssertRaises(ValueError): discard udpOnly.privateSource(prepareSource(udpOnly))
    doAssert gSharedListener == nil and gDht == nil
    echo "PASS: CLI private cache misses use original trackers and reject alternate magnet sources"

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
    let options = configureTransport(session, @["--upload-policy", "fastest", "--upload-slots", "13",
      "--no-persist-peers", "--disk-cache-mib", "0", "--disk-pending-mib", "17", "--verify-workers", "8",
      "--write-workers", "4", "--connection-limit", "9", "--super-seed",
      "--share-mode", "--share-target", "2", "--tracker-exchange", "--ban",
      "192.0.2.1", "--ban", "192.0.2.1", "--tracker", first, "--tracker", second])
    doAssert $session == original and not gNetwork.profile.persistPeers
    doAssert gNetwork.profile.uploadPolicy == 2 and gNetwork.profile.diskCacheMiB == 0
    doAssert gNetwork.profile.diskPendingMiB == 17 and gNetwork.profile.uploadSlots == 13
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
    when compiles(cfg.allowLocalMagnetPeers): doAssert not cfg.allowLocalMagnetPeers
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
    when declared(DhtFeatures):
      privateAccess(DhtService)
      doAssert a.dhtFeatures == DhtFeatures(disableScrape: true, disableItems: true,
        disableSampleReplies: true)
      doAssert a.sharedDht.features == a.dhtFeatures
      echo "PASS: the shared DHT service inherits disabled extensions"
    doAssert buildConfig(cmd, privateTorrent = true).sharedDht == nil
    echo "PASS: only eligible CLI configurations receive the shared DHT service"
  gDhtEnabled = false
  when declared(newDhtService):
    doAssert buildConfig(cmd).sharedDht == nil

when declared(DhtFeatures):
  proc checkProtocolSettings() =
    # Resolve the same settings a live launch sees without starting discovery.
    let uri = "magnet:?xt=urn:btih:" & repeat("cd", 20)
    let session = %*{
      "settings": {"superSeedingDefault": true, "shareTargetDefault": "7",
        "encryptionMode": "REQUIRE_ENCRYPTED",
        "trackerExchangeDefault": true, "blockRacingEnabled": false,
        "optimisticVerificationEnabled": false, "magnetPeersEnabled": false,
        "httpSeedsEnabled": false, "urlSeedsEnabled": false,
        "trackerIpHintsEnabled": false, "trackerUrlDataEnabled": false,
        "dhtScrapeEnabled": false, "dhtItemsEnabled": false, "dhtSampleRepliesEnabled": false,
        "network": {"dhtReadOnly": true}},
      "torrents": [{"magnetUri": uri}, {"magnetUri": uri,
        "policy": {"customProtocols": true, "shareMode": true, "shareTarget": 4}}]}
    writeFile(sessionFile.expandTilde, $session)
    let loaded = loadSettings()
    let cli = configureTransport(loaded, @["--share-mode", "--share-target", "13"])
    var single = transferCommand(uri)
    single.policy = cli.policy
    let cfg = buildConfig(single)
    doAssert cfg.superSeeding and cfg.shareMode and cfg.shareModeTarget == 13
    doAssert cfg.encryptionMode == emRequireEncrypted
    doAssert cfg.enableTrackerExchange and not buildConfig(single, true).enableTrackerExchange
    doAssert not cfg.enableRacing and not cfg.enableOptimisticVerification
    doAssert cfg.disableMagnetPeers and cfg.disableHttpSeeds and cfg.disableUrlSeeds
    doAssert cfg.disableTrackerIpHints and cfg.disableTrackerUrlData
    let restored = sessionTransfers(loaded)
    doAssert restored.len == 2
    let inherited = buildConfig(restored[0])
    let custom = buildConfig(restored[1])
    doAssert inherited.superSeeding and not inherited.shareMode and inherited.shareModeTarget == 7
    doAssert inherited.enableTrackerExchange and not custom.enableTrackerExchange
    doAssert not custom.superSeeding and custom.shareMode and custom.shareModeTarget == 4
    doAssert readFile(sessionFile.expandTilde) == $session
    echo "PASS: GUI protocol switches, one-run overrides and custom per-transfer modes"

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

when supportsIncomingControl and declared(NetworkRoute):
  proc availablePeerPort(host: string): uint16 =
    # TCP's ephemeral allocator doesn't know which ports UDP is using.
    for attempt in 0 ..< 8:
      let tcp = tcpListen(host, 0)
      let udp = newUdpSocket()
      try:
        udp.bindAddr(host, tcp.localPort())
        return tcp.localPort().uint16
      except AsyncIoError:
        discard
      finally:
        udp.close()
        tcp.close()
    raise newException(AsyncIoError, "No free TCP/UDP loopback port")

  proc checkColdClient(tc: TorrentClient, port: uint16, incoming, utp: bool) =
    privateAccess(TorrentClient)
    doAssert tc.config.disableIncomingPeers == not incoming
    doAssert tc.config.enableUtp == utp
    doAssert tc.config.listenPort == (if incoming or utp: port else: 0'u16)
    when compiles(tc.config.allowLocalMagnetPeers):
      doAssert tc.config.allowLocalMagnetPeers == defined(torrentHolepunchFixture)
    # Inspect the engine's live sockets too. A nil shared listener alone
    # would not catch it binding an independent ephemeral TCP port.
    doAssert tc.config.sharedListener == gSharedListener and tc.listener == gSharedListener
    doAssert tc.config.sharedUtpMgr == gSharedUtpMgr and tc.utpMgr == gSharedUtpMgr

  proc checkUtpIntake(tc: TorrentClient, incoming: bool): CpsVoidFuture {.cps.} =
    let remote = newUtpManager(0, route = gRoute)
    remote.start()
    try:
      if incoming:
        let accepted = await utpConnect(remote, "127.0.0.1", tc.utpMgr.port, timeoutMs = 1500)
        await accepted.AsyncStream.write(encodeHandshake(tc.metainfo.info.infoHash,
          default(array[20, byte]), supportExtensions = false))
        let reply = await readExactRaw(accepted.AsyncStream, HandshakeLength)
        doAssert decodeHandshake(reply).peerId == tc.peerId
        accepted.close()
      else:
        # A uTP socket is still available for introductions, but an
        # unsolicited SYN must not even receive a STATE in response.
        var timedOut = false
        try:
          let unwanted = await utpConnect(remote, "127.0.0.1", tc.utpMgr.port, timeoutMs = 200)
          unwanted.close()
        except AsyncIoError as e:
          timedOut = "timed out" in e.msg
        doAssert timedOut and gIncoming.pendingCount == 0 and tc.utpMgr.connectionCount == 0
    finally:
      remote.close()

  proc coldListeners(root: string, incoming, utp: bool): CpsVoidFuture {.cps.} =
    const host = "127.0.0.1"
    doAssert gIncoming == nil and gSharedListener == nil and gSharedUtpMgr == nil
    let port = availablePeerPort(host)
    let settings = %*{"settings": {"incomingPeersEnabled": incoming, "utpEnabled": utp,
      "listenPort": $port, "portMappingEnabled": false, "dhtEnabled": false,
      "lsdEnabled": false, "pexEnabled": false, "holepunchEnabled": false}}
    writeFile(sessionFile.expandTilde, $settings)
    configureTransport(loadSettings(), @["--bind-address", host])
    doAssert gRoute.isBound and not gPortMappingEnabled
    gClosingNetwork = false
    for id in 81 .. 82:
      let name = "cold-" & $incoming & "-" & $utp & "-" & $id
      let cmd = BridgeCommand(kind: cmdAddTorrentFile, intParam: id, text: writeFixture(root, name))
      activateTransfer(cmd, prepareSource(cmd))
      discard await waitEvent(id, uiTorrentStarted)
    let dispatcher = gIncoming
    let manager = gSharedUtpMgr
    let listener = gSharedListener
    doAssert dispatcher != nil and (manager != nil) == utp and (listener != nil) == incoming
    doAssert gNatDiscovery == nil and gPortMapping == nil and gNatMgr.protocol == npNone
    let ports = boundPeerPorts()
    doAssert ports.tcp == (if incoming: port else: 0'u16)
    doAssert ports.udp == (if utp: port else: 0'u16)
    # Inspect the CLI's input before the engine can correct it at startup.
    # A configured port may differ from the socket after a fallback bind.
    gListenPort = "1"
    let advertised = buildConfig(BridgeCommand(), privateTorrent = true)
    doAssert advertised.listenPort == (if incoming or utp: port else: 0'u16)
    gListenPort = $port
    let first = gClients[81]
    let second = gClients[82]
    checkColdClient(first, port, incoming, utp)
    checkColdClient(second, port, incoming, utp)
    if utp: await checkUtpIntake(first, incoming)
    if incoming:
      await handshake(second)
    else:
      # Prove the configured TCP port is free while both clients are live.
      let freeTcp = tcpListen(host, port.int)
      freeTcp.close()
    first.stop()
    await gClientRuns[0]
    if utp: doAssert not manager.closed
    await stopLiveTransfers()
    doAssert first.state == csStopped and second.state == csStopped
    doAssert gClients.len == 0 and gClientRuns.len == 0
    doAssert gSharedListener == nil and gSharedUtpMgr == nil and gIncoming == nil
    doAssert dispatcher.join().finished and gNatMgr == nil
    doAssert not gRuntimeFailed.load(moAcquire)
    discard gEventQueue.drainAll()
    if incoming: doAssert listener.closed
    if utp:
      doAssert manager.closed
      let freeUdp = newUdpSocket()
      freeUdp.bindAddr(host, port.int)
      freeUdp.close()
    echo "PASS: cold CLI startup and shutdown with incoming=", incoming, " uTP=", utp

  proc checkColdStarts(root: string): CpsVoidFuture {.cps.} =
    await coldListeners(root, false, false)
    await coldListeners(root, false, true)
    await coldListeners(root, true, false)
    await coldListeners(root, true, true)
    configureTransport(nil, @[])
    gUtpEnabled = false
else:
  proc checkColdStarts(root: string): CpsVoidFuture =
    when not supportsIncomingControl:
      writeFile(sessionFile.expandTilde, """{"settings":{"incomingPeersEnabled":false}}""")
      discard loadSettings()
      doAssertRaises(ValueError): ensureSharedResources(true)
      doAssertRaises(ValueError): discard buildConfig(BridgeCommand())
      doAssert gIncoming == nil and gSharedListener == nil and gSharedUtpMgr == nil and gNatMgr == nil
      gIncomingPeersEnabled = true
      echo "PASS: old engines reject disabled incoming peers before opening sockets"
    completedVoidFuture()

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

when compiles(ClientConfig().sharedLsd):
  # Older CPS transforms hoist locals before evaluating a conditional import.
  var testLsd: LsdDispatcher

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
  createDir(sessionDir.expandTilde)
  checkBandwidthSnapshot()
  await checkColdStarts(root)
  when cliProfiles:
    checkNetworkSettings(root)
    checkPrivateSources()
  writeFile(sessionFile.expandTilde, """{"settings":{"incomingPeersEnabled":true}}""")
  discard loadSettings()
  doAssert gIncomingPeersEnabled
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
  gIncoming.setAccepting(false)
  let disabled = await tcpConnect("127.0.0.1", bound.int)
  let rejected = await withTimeout(disabled.AsyncStream.read(1), 1000)
  doAssert rejected.len == 0 and gIncoming.pendingCount == 0
  disabled.close()
  gIncoming.setAccepting(true)
  echo "PASS: disabling a running dispatcher rejects connections before handshake"
  await handshake(a)
  await handshake(b)
  a.stop()
  await gClientRuns[0]
  doAssert not listener.closed
  await handshake(b)
  echo "PASS: two CLI transfers share one TCP port and route by info hash"

  await magnets(root)
  await checkOriginals(root)
  when declared(DhtFeatures): checkProtocolSettings()
  checkDhtOptions()
  when compiles(ClientConfig().sharedLsd):
    testLsd = newLsdDispatcher(nil, 0, "127.0.0.1")
    gLsdDispatcher = testLsd
    gSharedLsdSock = testLsd.socket
    gLsdEnabled = true
    doAssert buildConfig(BridgeCommand()).sharedLsd == testLsd
    doAssert buildConfig(BridgeCommand(), true).sharedLsd == nil
    gLsdEnabled = false
  let partial = await tcpConnect("127.0.0.1", bound.int)
  await partial.AsyncStream.write("\x13")
  while gIncoming.pendingCount == 0: await cpsSleep(5)
  let retiring = gIncoming
  interruptLive()
  doAssert gInterrupted == 1 and requestShutdown()
  await commands
  doAssert gClients.len == 0 and gClientRuns.len == 0
  doAssert gSharedListener == nil and listener.closed and gIncoming == nil
  doAssert retiring.join().finished
  when compiles(ClientConfig().sharedLsd):
    doAssert testLsd.join().finished and gLsdDispatcher == nil
    testLsd = nil
    echo "PASS: CLI shares local discovery only with public transfers and drains it at shutdown"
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
  checkTrackerSnapshot()
  runOffline(writeFixture(root, "offline"))
  runOffline("magnet:?xt=urn:btih:" & repeat("ab", 20) & "&so=1,3")
  doAssert not dirExists(sessionDir.expandTilde)
  doAssert gIncoming == nil and gSharedListener == nil and gSharedUtpMgr == nil
  doAssert gNatMgr == nil and gSharedLsdSock == nil
  openCommandPipe()
  let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 2)
  try:
    # The published runtime can leave a closed partial read asleep until
    # the dispatcher's 15-second deadline. Current runtimes wake it on close.
    const deadline = when supportsIncomingControl: 12000 else: 21000
    let test = withTimeout(live(root), deadline)
    runCps(test)
    test.read()
  finally:
    shutdownMtRuntime(loop)
    closeCommandPipe()
finally:
  removeDir(root)
