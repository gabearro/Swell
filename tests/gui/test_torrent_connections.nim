## Exercise the same bridge frames as the GUI. No sessions, listeners, workers,
## trackers or peers are started. Only isolated local list fixtures touch disk.
import std/[importutils, tempfiles]
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

block advertisedIdentity:
  const manifestVersion = staticRead("../../cps_torrent_app.nimble").splitLines()[0].split('"')[1]
  doAssert ClientIdentification == "Swell/" & manifestVersion
  let wireId = peerIdToString(generatePeerId())
  doAssert wireId.startsWith("-NC") and wireId[6..7] == "0-"
  let parts = manifestVersion.split('.')
  doAssert parts.len == 3
  for i, part in parts:
    doAssert "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".find(wireId[i + 3]) == parseInt(part)
  echo "PASS: Swell identifies itself with the release version and NC peer ID family"

const
  Original = "https://original.invalid/announce"
  Primary = "https://one.invalid/announce"
  Backup = "udp://two.invalid:6969/announce"
  Host = "198.51.100.8"

proc reset() =
  bridgeResetForTest()
  gClients.clear()
  gWorkerNetwork = nil
  gEventLoopRunning = true  # Keep commands in the mailbox, never start the worker.
  gRuntime.scheduleMinute = now().toTime.toUnix div 60
  gDirtyMask = 0

proc fixture(): int =
  result = registerTorrent("demo", "", true, @[], torrentPath = getHomeDir() / "demo.torrent",
                           infoHash = repeat("ab", 20))
  let row = findTorrentById(result)
  row.pieceCount = 1
  row.trackerTiers = @[@[Original]]
  row[].refreshTrackerList()

proc replies(patch: BridgeDispatchTestResult): JsonNode =
  let raw = patch.stringValue(fldConnectionReplies, bridgeTypeString)
  if raw.len == 0: return newJArray()
  result = parseJson(raw)
  doAssert result.kind == JArray

proc request(id: int, operation: string, data: JsonNode, token: string): JsonNode =
  let frame = %*{"token": token, "operation": operation, "id": id}
  if data != nil: frame["data"] = data
  replies(issue(tagConnectionCommand, [input(fldConnectionRequest, $frame)]))

proc checkReply(reply: JsonNode, token: string, ok: bool): JsonNode {.discardable.} =
  doAssert reply["token"].getStr == token, $reply
  doAssert reply["error"].kind == JString and (reply["error"].getStr.len == 0) == ok, $reply
  reply{"data"}

proc local(id: int, operation: string, data: JsonNode = nil, ok = true): JsonNode {.discardable.} =
  let events = request(id, operation, data, operation)
  doAssert events.len == 1, operation & " did not return synchronously"
  doAssert gCommandQueue.drainAll().len == 0, operation & " queued unexpected work"
  checkReply(events[0], operation, ok)

proc queued(id: int, operation: string, data: JsonNode = nil): ConnectionTask =
  doAssert request(id, operation, data, operation).len == 0
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdConnection
  doAssert commands[0].intParam == id
  result = commands[0].connectionTask
  doAssert result.operation == operation and result.token == operation

proc runTask(id: int, tc: TorrentClient, task: ConnectionTask, ok = true): JsonNode {.discardable.} =
  runCps(performConnectionTask(id, tc, task))
  let events = replies(issue(tagPoll))
  doAssert events.len == 1
  checkReply(events[0], task.token, ok)

template reject(body: untyped) =
  block:
    var rejected = false
    try: body
    except ValueError: rejected = true
    doAssert rejected

proc profiles(root: string) =
  reset()
  let defaults = defaultConnectionProfile()
  doAssert parseConnectionProfile(nil) == defaults
  doAssert defaults.diskCacheMiB == 32 and defaults.verifyWorkers == 2 and defaults.writeWorkers == 2
  doAssert parseConnectionProfile(newJObject()).writeWorkers == 1
  doAssert parseConnectionProfile(defaults.profileJson) == defaults
  doAssert defaults.diskPendingMiB == 64 and defaults.uploadSlots == 0
  doAssert parseConnectionProfile(%*{"uploadSlots": 64}).uploadSlots == 64
  doAssert parseConnectionProfile(%*{"diskCacheMiB": 8}).diskPendingMiB == 64
  let shared = parseConnectionProfile(%*{"diskPendingMiB": 96})
  doAssert parseConnectionProfile(shared.profileJson) == shared
  when compiles(shared.createSharedDisk().diskResourceStats().pendingLimit):
    doAssert shared.createSharedDisk().diskResourceStats().pendingLimit == 96 * 1024 * 1024
  for bad in [ %*{"proxyKind": 3}, %*{"proxyKind": 1, "proxyHost": "example.invalid"},
               %*{"proxyKind": 2, "proxyPort": 443}, %*{"proxyKind": 1, "proxyPort": 65536},
               %*{"uploadPolicy": -1}, %*{"uploadSlots": -1}, %*{"uploadSlots": 65},
               %*{"diskCacheMiB": 513}, %*{"verifyWorkers": 0},
               %*{"diskPendingMiB": 0}, %*{"diskPendingMiB": 1025},
               %*{"writeWorkers": 5}, %*{"persistPeers": 1}, %*{"bindInterface": "a\0b"} ]:
    local(-1, "apply-profile", bad, ok = false)
    doAssert gRuntime.pendingNetwork.len == 0 and gRuntime.networkProfile == defaults

  let list = root / "filter.txt"
  let geo = root / "locations.csv"
  let settings = %*{"blocklistPath": list, "locationsPath": geo, "persistPeers": true,
                    "uploadPolicy": 2, "uploadSlots": 7, "dhtReadOnly": true}
  let profile = parseConnectionProfile(settings)
  reject: discard prepareNetwork(profile)  # missing blocklist
  writeFile(list, "# no active ranges\n")
  reject: discard prepareNetwork(profile)
  writeFile(list, "192.0.2.0/24\n2001:db8::/32\n")
  reject: discard prepareNetwork(profile)  # missing locations
  writeFile(geo, "198.51.100.0/24,A,first\n198.51.100.0/25,B,second\n")
  reject: discard prepareNetwork(profile)
  writeFile(geo, "network,country,provider\n198.51.100.0/24,Fixture,Example ISP\n")
  var cfg = ClientConfig(enableLsd: true, enableDht: true, enableUtp: true,
                         enableHolepunch: true, listenPort: 6881)
  doAssert defaults.allowsWebTorrent and not profile.allowsWebTorrent
  for restricted in [ConnectionProfile(bindAddress: "127.0.0.1"), ConnectionProfile(bindInterface: "en0"),
                     ConnectionProfile(proxyKind: 1), ConnectionProfile(error: "invalid route")]:
    doAssert not restricted.allowsWebTorrent
  when compiles(cfg.enableWebTorrent): cfg.enableWebTorrent = true
  prepareNetwork(profile).applyNetwork(cfg, root)
  when compiles(cfg.enableWebTorrent): doAssert not cfg.enableWebTorrent
  doAssert cfg.peerFilter.rangeCount == 2 and cfg.peerFilter.blocks("2001:db8::1")
  doAssert cfg.peerFilter.blocks("192.0.2.7") and not cfg.peerFilter.blocks(Host)
  doAssert cfg.peerLocations.lookup(Host).provider == "Example ISP"
  doAssert cfg.peerCacheDir == root / "Peers" and cfg.dhtReadOnly and cfg.uploadPolicy.ord == 2
  when compiles(cfg.uploadSlots): doAssert cfg.uploadSlots == 7
  doAssert cfg.enableDht and cfg.enableLsd and cfg.enableUtp and cfg.listenPort == 6881

  const secret = " space sensitive "
  let input = %*{"proxyKind": 1, "proxyHost": " proxy.invalid ", "proxyPort": 1080,
                 "proxyUsername": "user", "proxyPassword": secret, "persistPeers": true}
  let proxy = parseConnectionProfile(input, fromUI = true)
  doAssert proxy.constrained and proxy.proxyPassword == secret and proxy.proxyHost == "proxy.invalid"
  doAssert parseConnectionProfile(input).proxyPassword.len == 0
  let safe = proxy.profileJson
  doAssert not safe.hasKey("proxyPassword") and secret notin $safe
  doAssert parseConnectionProfile(safe, proxy, fromUI = true) == proxy
  for key in ["proxyHost", "proxyUsername", "proxyKind", "proxyPort"]:
    let changed = safe.copy()
    changed[key] = if safe[key].kind == JInt: %(safe[key].getInt + 1) else: %"other.invalid"
    doAssert parseConnectionProfile(changed, proxy, fromUI = true).proxyPassword.len == 0
  when compiles(cfg.enableWebTorrent): cfg.enableWebTorrent = true
  prepareNetwork(proxy).applyNetwork(cfg, root)
  when compiles(cfg.enableWebTorrent): doAssert not cfg.enableWebTorrent
  doAssert cfg.route.proxyHost == proxy.proxyHost and cfg.route.proxyPassword == secret
  doAssert cfg.listenPort == 0 and not cfg.enableDht and not cfg.enableHolepunch
  doAssert not cfg.enableLsd and not cfg.enableUtp and cfg.peerCacheDir.len == 0

  # Simulate the worker rejecting a missing import. Neither an obsolete result
  # nor a concurrent edit may replace the active preferences.
  gRuntime.networkProfile = proxy
  let report = queued(-1, "get-profile")
  doAssert injectEvent(gRuntime, UiEvent(kind: uiConnection, connectionTask: report, text2: $safe))
  let reported = replies(issue(tagPoll))
  doAssert reported.len == 1 and checkReply(reported[0], report.token, true) == safe
  let pending = queued(-1, "apply-profile", %*{"blocklistPath": root / "missing.txt"})
  let overlap = request(-1, "apply-profile", settings, "overlap")
  doAssert overlap.len == 1
  checkReply(overlap[0], "overlap", false)
  doAssert injectEvent(gRuntime, UiEvent(kind: uiNetworkReady, text: "obsolete",
    connectionTask: ConnectionTask(operation: "apply-profile", token: "old")))
  doAssert replies(issue(tagPoll)).len == 0 and gRuntime.pendingNetwork == pending.token
  doAssert injectEvent(gRuntime, UiEvent(kind: uiNetworkReady, text: "Missing list", connectionTask: pending))
  let failures = replies(issue(tagPoll))
  doAssert failures.len == 1 and failures[0]["error"].getStr == "Missing list"
  checkReply(failures[0], pending.token, false)
  doAssert gRuntime.networkProfile == proxy and gRuntime.pendingNetwork.len == 0
  doAssert gCommandQueue.drainAll().len == 0

  gRuntime.networkProfile = profile
  let withList = parseJson(buildSessionJson())
  removeFile(list)
  reset()
  doAssert restoreSessionFromJson(withList) == 0
  doAssert gRuntime.networkProfile.blocklistPath == list
  reject: discard prepareNetwork(gRuntime.networkProfile)
  gRuntime.networkProfile = proxy
  let saved = buildSessionJson()
  doAssert "proxyPassword" notin saved and secret notin saved
  reset()
  doAssert restoreSessionFromJson(parseJson(saved)) == 0
  doAssert gRuntime.networkProfile == parseConnectionProfile(safe)
  reject: discard prepareNetwork(gRuntime.networkProfile)
  reset()
  doAssert restoreSessionFromJson(%*{"settings": {"network": {"proxyKind": 9}}}) == 1
  let broken = gRuntime.networkProfile
  doAssert broken.error.len > 0 and broken.constrained
  reject: discard prepareNetwork(broken)
  gWorkerNetwork = PreparedNetwork(profile: broken)
  reject: discard buildConfig(ClientConfig())
  echo "PASS: connection profiles, local lists, proxy privacy and blocked restoration"

proc protocolDefaults() =
  reset()
  let original = settingsJson()
  # Old sessions have no WebTorrent entry. An explicit opt-out must persist
  # independently of whether a particular build supports WebRTC.
  doAssert fldWebTorrentEnabled == 106 and fldWebTorrentAvailable == 107
  let settings = issue(tagShowSettings)
  let supported = if webTorrentSupported(): "\1" else: "\0"
  doAssert settings.stringValue(fldWebTorrentEnabled, bridgeTypeBool) == supported
  doAssert settings.stringValue(fldWebTorrentAvailable, bridgeTypeBool) == supported
  issue(tagHideSettings, [input(fldWebTorrentEnabled, not webTorrentSupported())])
  doAssert gRuntime.protocols.webTorrentEnabled == webTorrentSupported()
  let legacy = original.copy()
  legacy.delete("webTorrentEnabled")
  doAssert legacy.loadProtocols.webTorrentEnabled == webTorrentSupported()
  doAssert not protocolChanges(legacy, original)
  let toggled = legacy.copy()
  toggled["webTorrentEnabled"] = %(not webTorrentSupported())
  doAssert protocolChanges(legacy, toggled)
  when compiles(configSnapshot().enableWebTorrent):
    doAssert configSnapshot().enableWebTorrent == webTorrentSupported()
    if webTorrentSupported():
      doAssert configSnapshot().webTorrentIceServers == defaultConfig().webTorrentIceServers
  let id = fixture()
  let row = findTorrentById(id)
  let fields = [
    input(fldSuperSeedingDefault, true), input(fldShareModeDefault, true),
    input(fldShareTargetDefault, "7"), input(fldTrackerExchangeDefault, true),
    input(fldMagnetPeersEnabled, false), input(fldHttpSeedsEnabled, false),
    input(fldUrlSeedsEnabled, false), input(fldTrackerIpHintsEnabled, false),
    input(fldTrackerUrlDataEnabled, false), input(fldDhtScrapeEnabled, false),
    input(fldDhtItemsEnabled, false), input(fldDhtSampleRepliesEnabled, false),
    input(fldOptimisticVerificationEnabled, false), input(fldBlockRacingEnabled, false),
    input(fldWebTorrentEnabled, false)]
  issue(tagSetDetailTab, fields)
  doAssert gRuntime.protocols == defaultProtocols()
  issue(tagSaveSettings, [input(fldShareModeDefault, true), input(fldShareTargetDefault, "1")])
  doAssert gRuntime.settingsError.len > 0 and not gRuntime.protocols.shareModeDefault
  doAssert gRuntime.protocols.shareTargetDefault == "3" and gCommandQueue.drainAll().len == 0
  issue(tagSaveSettings, fields)
  let updates = gCommandQueue.drainAll()
  doAssert updates.len == 1 and updates[0].kind == cmdApplyNetwork
  doAssert injectEvent(gRuntime, UiEvent(kind: uiConnection, connectionTask: updates[0].connectionTask))
  discard processUiEvents()
  let cfg = startCommand(row[]).config
  doAssert cfg.superSeeding and cfg.shareMode and cfg.shareModeTarget == 7 and cfg.enableTrackerExchange
  doAssert not cfg.enableOptimisticVerification and not cfg.enableRacing
  doAssert cfg.disableMagnetPeers and cfg.disableUrlSeeds and cfg.disableHttpSeeds
  doAssert cfg.disableTrackerIpHints and cfg.disableTrackerUrlData
  doAssert cfg.dhtFeatures.disableScrape and cfg.dhtFeatures.disableItems and cfg.dhtFeatures.disableSampleReplies
  let saved = parseJson(buildSessionJson())["settings"]
  doAssert saved["webTorrentEnabled"] == %false
  when compiles(cfg.enableWebTorrent): doAssert not cfg.enableWebTorrent
  doAssert protocolChanges(original, saved)
  restoreSettings(original)
  doAssert gRuntime.protocols == defaultProtocols()
  restoreSettings(saved)
  doAssert not gRuntime.protocols.webTorrentEnabled
  doAssert gRuntime.protocols.shareTargetDefault == "7" and not gRuntime.protocols.trackerUrlDataEnabled
  local(id, "set-options", %*{"connectionLimit": 10})
  let inherited = local(id, "options")
  doAssert inherited["useDefaults"].getBool and inherited["trackerExchange"].getBool
  doAssert inherited["shareTarget"].getInt == 7 and inherited["defaults"]["shareMode"].getBool
  local(id, "set-options", %*{"useDefaults": false, "trackerExchange": false})
  doAssert row.policy.customProtocols and row.policy.shareMode and row.policy.shareTarget == 7
  doAssert not startCommand(row[]).config.enableTrackerExchange
  gRuntime.protocols.shareModeDefault = false
  doAssert startCommand(row[]).config.shareMode
  local(id, "set-options", %*{"useDefaults": true})
  doAssert not row.policy.customProtocols and not startCommand(row[]).config.shareMode
  doAssert row.policy.connectionLimit == 10 and startCommand(row[]).config.enableTrackerExchange
  row.protocol.isPrivate = true
  doAssert not local(id, "options")["defaults"]["trackerExchange"].getBool
  doAssert not startCommand(row[]).config.enableTrackerExchange
  doAssert parsePolicy(%*{"shareTarget": 3}, 0).customProtocols
  doAssert parsePolicy(%*{"trackerExchange": true}, 0).customProtocols
  doAssert not parsePolicy(%*{"shareTarget": 0, "trackerExchange": false}, 0).customProtocols
  doAssert not parsePolicy(%row.policy, 0).customProtocols
  doAssert loadProtocols(%*{"shareTargetDefault": "1"}) == defaultProtocols()
  echo "PASS: BitTorrent defaults, live dispatch, overrides, reset, private restrictions and legacy sessions"

proc pausedSettings() =
  reset()
  local(99, "options", ok = false)
  let id = fixture()
  let row = findTorrentById(id)
  let initial = local(id, "options")
  let quick = %*{"token": "fast-reply", "id": id, "operation": "options"}
  let packet = issue(tagConnectionCommand, [input(fldConnectionRequest, $quick)], capabilities = 7)
  let batch = parseJson(packet.stringValue(fldConnectionReplies, bridgeTypeMessage))
  doAssert batch.len == 1 and batch[0].checkReply("fast-reply", true) == initial
  doAssert packet.stringValue(fldConnectionRequest) == ""
  doAssert initial["editable"].getBool and not initial["running"].getBool
  doAssert initial["original"] == %*[[Original]] and initial["tiers"] == initial["original"]
  local(id, "history", ok = false)
  local(id, "reannounce", ok = false)
  local(id, "set-options", %*{"shareMode": true, "shareTarget": 1}, ok = false)
  local(id, "set-options", %*{"connectionLimit": 9, "superSeeding": 1}, ok = false)
  doAssert local(id, "options") == initial
  let policy = %*{"connectionLimit": 12, "shareMode": true, "shareTarget": 3,
                  "trackerExchange": true, "superSeeding": true}
  local(id, "set-options", policy)
  let options = local(id, "options")
  for key, value in policy: doAssert options[key] == value

  let tiers = @[@[Primary], @[Backup]]
  let edit = %*{"tiers": tiers}
  for malformed in [ %*[[]], %*[[Primary, Backup], [Primary]], %*[["ftp://example.invalid"]],
                     %*[[Primary, "https://ONE.invalid/announce"]] ]:
    local(id, "set-trackers", %*{"tiers": malformed}, ok = false)
  row.metadataPending = true
  local(id, "set-trackers", edit, ok = false)
  row.metadataPending = false
  row.pausePending = true
  local(id, "set-trackers", edit, ok = false)
  row.pausePending = false
  doAssert not row.connections.overrideTrackers and row.announceUrls == @[Original]
  gSelectedTorrentId = id
  gDetailTab = 3
  when declared(ptWebRtc):
    let rtcTiers = @[@["wss://web.invalid/Swarm?key=Token%2FSecret"], @["ws://[::1]:8000/announce"]]
    local(id, "set-trackers", %*{"tiers": rtcTiers})
    doAssert local(id, "options")["tiers"] == %rtcTiers
    doAssert loadConnections(row.connections.connectionsJson).tiers == rtcTiers
    local(id, "set-trackers", %*{"tiers": [["wss://user:key@web.invalid/"]]}, ok = false)
  local(id, "set-trackers", edit)
  doAssert row.announceUrls == @[Primary, Backup] and row.trackerCount == 2
  doAssert gTrackers.len == 2 and gTrackers[0].url == Primary
  doAssert local(id, "options")["original"] == %*[[Original]]
  local(id, "set-trackers", %*{"restore": true, "tiers": [[Backup]]})
  doAssert not row.connections.overrideTrackers and row.announceUrls == @[Original]
  local(id, "set-trackers", edit)
  row.downloaded = 3072
  row.uploaded = 4096
  row.connections.bans = @[Host]
  let saved = parseJson(buildSessionJson())
  reset()
  doAssert restoreSessionFromJson(saved) == 0 and gTorrents.len == 1
  let cfg = startCommand(gTorrents[0], resume = true).config
  doAssert cfg.overrideTrackers and cfg.trackerTiers == tiers and cfg.enableTrackerExchange
  doAssert cfg.bannedPeerIps() == @[Host] and cfg.superSeeding and cfg.shareMode
  doAssert cfg.shareModeTarget == 3 and cfg.shareModeDownloaded == 3072 and cfg.shareModeUploaded == 4096
  let restored = gTorrents[0].id
  local(restored, "unban", %*{"address": Host})
  local(restored, "unban", %*{"address": Host}, ok = false)
  local(restored, "set-trackers", %*{"tiers": []})
  doAssert gTorrents[0].announceUrls.len == 0 and gTorrents[0].connections.overrideTrackers

  # A saved override must not win when verified metadata says private.
  reset()
  saved["torrents"][0]["private"] = %true
  doAssert restoreSessionFromJson(saved) == 0
  let privateId = gTorrents[0].id
  let locked = local(privateId, "options")
  doAssert locked["privateTorrent"].getBool and not locked["editable"].getBool
  doAssert not locked.hasKey("tiers") and not locked.hasKey("original")
  doAssert not locked["trackerExchange"].getBool and not locked["overrideTrackers"].getBool
  local(privateId, "set-trackers", edit, ok = false)
  local(privateId, "set-options", policy, ok = false)
  local(privateId, "add-peer", %*{"address": Host & ":6881"}, ok = false)
  reset()
  saved["torrents"][0]["connections"]["bans"] = %*["bad address"]
  doAssert restoreSessionFromJson(saved) == 1 and gTorrents.len == 0
  echo "PASS: paused connection settings, tracker edits, private metadata and session rules"

proc attachPeer(tc: TorrentClient, ip = Host): PeerConn =
  privateAccess(TorrentClient)
  result = newPeerConn(ip, 6881, tc.metainfo.info.infoHash, tc.peerId,
                       tc.peerEvents, tc.localExtensions)
  result.state = psActive
  result.connGeneration = 7
  result.connectedAt = epochTime() - 12
  result.inbound = true
  result.transport = ptUtp
  result.mseEncrypted = true
  result.remoteListenPort = 7001
  result.peerSupportsFastExt = true
  result.peerSupportsExtensions = true
  result.extensions.decodeExtHandshake("d1:md7:fixturei9e11:ut_metadatai7ee4:reqqi42e1:v4:Demoe")
  result.bytesDownloaded = 105
  result.bytesUploaded = 89
  result.activeRequests = @[(pieceIdx: 0, offset: 0)]
  result.pendingRequests = 1
  let address = result.cachedAddr
  tc.peers[address] = result
  tc.peerKeysCached.add(address)
  tc.peerHistory.addLast(PeerRecord(timestamp: 12, endpoint: address, detail: "connected"))
  tc.peerHistory.addLast(PeerRecord(timestamp: 15, endpoint: "other", detail: "unrelated"))
  tc.peerHistory.addLast(PeerRecord(timestamp: 18, endpoint: "another", via: address, detail: "Holepunch connected"))

proc trackerControls(id: int, tc: TorrentClient) =
  privateAccess(TorrentClient)
  let row = findTorrentById(id)
  let tiers = @[@[Primary, Backup]]
  let change = queued(id, "set-trackers", %*{"tiers": tiers})
  doAssert row.announceUrls == @[Original] and not tc.config.overrideTrackers
  runTask(id, tc, change)
  doAssert tc.config.overrideTrackers and tc.config.trackerTiers == tiers
  doAssert row.announceUrls == @[Primary, Backup] and row.connections.tiers == tiers
  doAssert row.trackerTiers == @[@[Original]]
  runTask(id, tc, queued(id, "reannounce"), ok = false)
  # A sleeping announce route has no socket or timer. The command should wake
  # its future without starting a new tracker request or a second transfer.
  privateAccess(typeof(tc.trackers))
  new(tc.trackers)
  tc.trackers.announcing = true
  tc.trackers.urls = @[Primary]
  let swarm = low(tc.trackers.routes)
  type Route = typeof(tc.trackers.routes[swarm][Primary])
  privateAccess(Route)
  let sleeping = Route(url: Primary, delay: newCpsVoidFuture(), interrupted: newCpsVoidFuture(),
                       announce: newCpsVoidFuture())
  tc.trackers.routes[swarm][Primary] = sleeping
  runTask(id, tc, queued(id, "reannounce"))
  doAssert sleeping.forced and sleeping.delay.finished
  tc.trackers = nil

  # Simulate learning the private bit between the UI check and execution.
  let pending = queued(id, "set-trackers", %*{"tiers": []})
  tc.isPrivate = true
  runTask(id, tc, pending, ok = false)
  runTask(id, tc, queued(id, "add-peer", %*{"address": Host & ":6881"}), ok = false)
  doAssert row.connections.tiers == tiers and tc.config.trackerTiers == tiers
  tc.isPrivate = false
  runTask(id, tc, queued(id, "set-trackers", %*{"restore": true}))
  doAssert not tc.config.overrideTrackers and not row.connections.overrideTrackers
  doAssert row.announceUrls == @[Original] and tc.trackerTiers == @[@[Original]]

proc peerProgressSnapshots() =
  let peer = newPeerConn(Host, 6881, default(array[20, byte]), default(array[20, byte]), nil)
  peer.peerBitfield = @[0xa0'u8, 0x3f]  # 3 of 11 pieces, all padding bits set.
  doAssert buildPeerSnapshotEntry(peer, 0).progress == 0
  doAssert buildPeerSnapshotEntry(peer, 11).progress == 3.0 / 11.0
  when declared(recountPeerPieces): peer.recountPeerPieces(11)
  let raw = copyRawPeerData(peer, totalPieces = 11)
  static: doAssert not compiles(raw.peerBitfield)
  peer.peerBitfield[0] = 0xff
  when declared(recountPeerPieces): peer.recountPeerPieces(11)
  doAssert buildPeerSnapshotFromRaw(raw, 11).progress == 3.0 / 11.0
  doAssert buildPeerSnapshotEntry(peer, 11).progress == 9.0 / 11.0
  peer.isSuperSeeder = true
  doAssert buildPeerSnapshotEntry(peer, 11).progress == 1
  echo "PASS: peer progress snapshots retain a scalar count across subsequent bitfield changes"

proc liveConnections() =
  reset()
  let id = fixture()
  let row = findTorrentById(id)
  row.paused = false
  row.status = tsDownloading
  row.clientActive = true
  let info = TorrentInfo(name: "demo", totalLength: 4, pieceLength: 4,
    pieces: repeat('x', 20), files: @[FileEntry(path: "demo", length: 4)])
  let meta = TorrentMetainfo(info: info, announce: Original)
  let cfg = ClientConfig(maxPeers: 31,
    peerLocations: parsePeerLocations("198.51.100.0/24,Fixture,Example ISP\n"),
    peerFilter: parsePeerIpFilter("192.0.2.0/24\n"))
  let tc = newTorrentClient(meta, cfg)
  tc.state = csDownloading
  gClients[id] = tc
  defer: gClients.del(id)
  trackerControls(id, tc)
  let p = attachPeer(tc)
  let snapshot = buildPeerSnapshotFromRaw(copyRawPeerData(p), 0)
  let peer = %*{"address": p.cachedAddr, "connection": snapshot.connectionID}
  local(id, "inspect", %*{"address": p.cachedAddr}, ok = false)
  local(id, "add-peer", %*{"address": "malformed"}, ok = false)
  runTask(id, tc, queued(id, "add-peer", %*{"address": "192.0.2.3:6881"}), ok = false)
  runTask(id, tc, queued(id, "add-peer", %*{"address": "198.51.100.10:6881"}))

  # Two replies may share one poll. A later poll must not replay either.
  for task in [queued(id, "inspect", peer), queued(id, "history")]:
    runCps(performConnectionTask(id, tc, task))
  let events = replies(issue(tagPoll))
  doAssert events.len == 2 and replies(issue(tagPoll)).len == 0
  let detail = checkReply(events[0], "inspect", true)
  let history = checkReply(events[1], "history", true)
  doAssert detail["address"].getStr == p.cachedAddr and detail["client"].getStr == "Demo"
  doAssert detail["ip"].getStr == Host and detail["country"].getStr == "Fixture"
  doAssert detail["provider"].getStr == "Example ISP" and detail["limit"].getInt == 31
  doAssert detail["direction"].getStr == "Incoming" and detail["transport"].getStr == "uTP"
  doAssert not detail["holepunched"].getBool
  when compiles(p.pendingIntroductions):
    p.source = srcHolepunch
    doAssert not sampleConnection(tc, p).holepunched
    p.source = srcIncoming
  else: p.source = srcHolepunch
  p.introducedBy = "[::1]:6882"
  let latest = sampleConnection(tc, p)
  doAssert latest.holepunched and latest.direction == "Incoming" and latest.via == "[::1]:6882"
  p.transport = ptTcp
  when compiles(p.relayedConnections):
    p.relayedConnections = 2
  let tcpRoute = sampleConnection(tc, p)
  doAssert not tcpRoute.holepunched and tcpRoute.via == ""
  when compiles(p.relayedConnections):
    doAssert tcpRoute.introductions == 2 and tcpRoute.direction == "Incoming"
  when declared(ptWebRtc):
    p.transport = ptWebRtc
    p.source = srcIncoming
    doAssert sampleConnection(tc, p).encryption == "DTLS + MSE · RC4"
    p.mseEncrypted = false
    let rtc = sampleConnection(tc, p)
    doAssert rtc.transport == "WebRTC" and rtc.encryption == "DTLS"
    doAssert not rtc.holepunched and rtc.via.len == 0
    when declared(recentDownloads):
      privateAccess(TorrentClient)
      p.peerInterested = true
      p.timeline.channelAt = 30
      p.timeline.establishedAt = 31
      p.timeline.firstRequestAt = 33
      p.timeline.requested = 3
      p.timeline.declined = 1
      p.timeline.cancelled = 1
      p.noteReceivedBlock(0, 0, 4, 32)
      runCps(p.sendPieceBlock(0, 0, "data", 33))
      let duplex = runTask(id, tc, queued(id, "inspect", peer))
      doAssert duplex["peerInterested"].getBool and duplex["uploadStatsAvailable"].getBool
      doAssert not duplex["seeding"].getBool and duplex["uploadRequested"].getInt == 3
      doAssert duplex["uploadCancelled"].getInt == 1 and duplex["uploadDeclined"].getInt == 1
      doAssert duplex["uploadSent"].getInt == 0 and duplex["recentUploads"].len == 0
      doAssert duplex["uploads"].len == 1 and duplex["requests"].len == 1
      doAssert duplex["uploads"][0]["stage"].getStr == "Queued"
      doAssert duplex["requests"][0]["length"].getInt == 4
      doAssert duplex["recentDownloads"][0]["receivedAt"].getFloat == 32
      doAssert duplex["history"][0]["detail"].getStr == "Peer requested its first block"
      doAssert duplex["history"][1]["detail"].getStr == "First block received"
      doAssert duplex["history"][2]["detail"].getStr == "WebTorrent peer connected"
      doAssert duplex["history"][3]["detail"].getStr == "WebRTC data channel opened"
      when defined(cpsWebTorrent):
        tc.webCounters = WebTorrentStats(offersSent: 3, channelsOpened: 1, handshakes: 1)
        tc.peerHistory.addLast(PeerRecord(timestamp: 31, endpoint: p.cachedAddr,
          detail: "WebTorrent peer connected", transport: "WebRTC", generation: p.connGeneration))
        let session = runTask(id, tc, queued(id, "history"))
        doAssert session["webTorrent"]["handshakes"].getInt == 1
        doAssert session["history"][0]["transport"].getStr == "WebRTC"
        doAssert "recentUploads" notin buildSessionJson() and "recentDownloads" notin buildSessionJson()
      doAssert p.cancelUpload(0, 0, 4)
      echo "PASS: inspector keeps both block directions and WebRTC session history separate"
    var rates: PeerRates
    var metrics: ActivityMetrics
    var update = UiEvent(kind: uiProgress)
    update.setPeerRead(readPeerCounters(rates, tc, 1, true, true, metrics, peerSampleTime()), 1)
    doAssert update.intParam2 == 1 and update.protocol.webTorrentPeers == 1
    doAssert update.protocol.tcpPeers == 0 and update.protocol.utpPeers == 0
    doAssert update.peerSnapshot.len == 1 and update.peerSnapshot[0].transport == "WebRTC"
    doAssert 'E' notin update.peerSnapshot[0].flags and "Incoming TCP" notin update.peerSnapshot[0].flagsTooltip
    doAssert tc.trackerStatus("wss://web.invalid", "working", false) == "disabled" # IP filter
    p.mseEncrypted = true
  p.transport = ptUtp
  p.source = srcIncoming
  p.introducedBy = ""
  doAssert detail["encryption"].getStr == "MSE · RC4" and detail["remotePort"].getInt == 7001
  doAssert detail["fast"].getBool and detail["metadata"].getBool and detail["extensionProtocol"].getBool
  doAssert detail["downloaded"].getInt == 105 and detail["uploaded"].getInt == 89
  doAssert detail["negotiated"] == %*["ut_metadata (7)"] and detail["supported"] == %*["fixture (9)"]
  doAssert detail["queueLimit"].getInt == 42 and detail["pending"].getInt == 1
  doAssert detail["requests"].len == 1 and detail["requests"][0]["piece"].getInt == 0
  doAssert detail["advertised"].getBool and detail["roundTripMs"].getFloat == 0
  doAssert detail["uploads"].len == 0 and detail["requests"][0]["age"].getFloat == 0
  doAssert detail["history"].len == 2 and detail["history"][0]["detail"].getStr == "Holepunch connected"
  doAssert history["history"].len == 3 and history["history"][1]["detail"].getStr == "unrelated"

  block handshakeHistory:
    # A failed dial belongs to this run's connection history, even while
    # another peer is successfully serving the transfer.
    privateAccess(TorrentClient)
    const reason = "Peer sent an invalid BitTorrent handshake (protocol name length 0, expected 19)"
    var failed = PeerRecord(timestamp: 20, endpoint: "[::1]:6991", detail: reason)
    when declared(DhtPeerDials):
      tc.dhtDials = DhtPeerDials(attempts: 11, handshakes: 3)
      failed.source = "DHT"
      failed.transport = "TCP"
      failed.phase = "BitTorrent handshake"
    tc.peerHistory.addLast(failed)
    let notice = gStatusText
    let recent = runTask(id, tc, queued(id, "history"))
    doAssert recent["history"][0]["detail"].getStr == reason
    when declared(DhtPeerDials):
      doAssert recent["history"][0]["source"].getStr == "DHT"
      doAssert recent["history"][0]["transport"].getStr == "TCP"
      doAssert recent["history"][0]["phase"].getStr == "BitTorrent handshake"
      doAssert recent["dhtDials"] == %*{"attempts": 11, "handshakes": 3}
      doAssert recent["recentDhtFailures"]["endpoints"].getInt == 0
      # Report an address once even if two different dials have failed.
      # An established connection, a policy close and a tracker dial
      # should not inflate the DHT failure summary.
      for (endpoint, source, phase, message) in [
          ("[::1]:6991", "DHT", "BitTorrent handshake", "Read failed: Connection reset by peer"),
          ("[::1]:6991", "DHT", "Connecting", "Operation timed out"),
          ("[::1]:6992", "DHT", "Connecting", "Connection refused"),
          ("[::1]:6993", "DHT", "Established session", "Connection reset by peer"),
          ("[::1]:6994", "DHT", "Connecting", "Blocked by peer policy"),
          ("[::1]:6995", "Tracker", "BitTorrent handshake", "Operation timed out")]:
        tc.peerHistory.addLast(PeerRecord(timestamp: 21, endpoint: endpoint, phase: phase,
          transport: "TCP", source: source, detail: message))
      let updated = runTask(id, tc, queued(id, "history"))
      doAssert updated["recentDhtFailures"] == %*{"endpoints": 2, "resets": 1,
        "timeouts": 1, "refusals": 1}
      doAssert "recentDhtFailures" notin buildSessionJson()
      doAssert "dhtDials" notin buildSessionJson()
    doAssert row.status == tsDownloading and row.errorText.len == 0 and gStatusText == notice
    doAssert reason notin buildSessionJson()
    # Reading history must not dismiss a separate transfer-level warning.
    const warning = "Failed to create TCP listener"
    doAssert injectEvent(gRuntime, UiEvent(kind: uiError, torrentId: id, text: warning))
    runTask(id, tc, queued(id, "history"))
    doAssert row.errorText == warning and row.status == tsDownloading
    echo "PASS: peer handshake failures stay in connection history and preserve transfer warnings"

  # Both an old client and a replacement peer with a reused generation must
  # reject stale inspector actions, even when the endpoint has not changed.
  let stale = queued(id, "ban", peer)
  gClients.del(id)
  runTask(id, tc, stale, ok = false)
  gClients[id] = tc
  p.connectedAt += 1
  for operation in ["ban", "disconnect", "inspect"]:
    runTask(id, tc, queued(id, operation, peer), ok = false)
  doAssert p.state == psActive and not tc.peerIpBlocked(Host) and row.connections.bans.len == 0
  peer["connection"] = %connectionToken(p.connGeneration, p.connectedAt)
  runTask(id, tc, queued(id, "ban", peer))
  doAssert tc.peerIpBlocked(Host) and row.connections.bans == @[Host]
  let saved = gPendingSessionSave.drainAll()
  doAssert saved.len > 0 and parseJson(saved[^1].data)["torrents"][0]["connections"]["bans"] == %*[Host]
  runTask(id, tc, queued(id, "unban", %*{"address": Host}))
  doAssert not tc.peerIpBlocked(Host) and row.connections.bans.len == 0
  let dropped = attachPeer(tc, "198.51.100.11")
  let disconnect = %*{"address": dropped.cachedAddr,
                       "connection": connectionToken(dropped.connGeneration, dropped.connectedAt)}
  runTask(id, tc, queued(id, "disconnect", disconnect))
  doAssert tc.peerIpBlocked(dropped.ip) and tc.config.bannedPeerIps.len == 0
  doAssert row.connections.bans.len == 0
  tc.state = csStopping
  runTask(id, tc, queued(id, "history"), ok = false)
  runTask(id, nil, queued(id, "history"), ok = false)
  let late = queued(id, "ban", peer)
  row.removalPending = true
  local(id, "options", ok = false)
  doAssert injectEvent(gRuntime, UiEvent(kind: uiConnection, torrentId: id,
                                        connectionTask: late, text3: Host))
  let staleReply = replies(issue(tagPoll))
  doAssert staleReply.len == 1 and staleReply[0]["token"].getStr == late.token
  doAssert row.connections.bans.len == 0
  echo "PASS: fake tracker wake, worker ownership, batched inspector replies and stale peer controls"

proc privateMagnet() =
  reset()
  let key = repeat("cd", 20)
  let id = registerTorrent("pending", "", true, @[], magnetUri = "magnet:?xt=urn:btih:" & key,
                           infoHash = key)
  local(id, "set-options", %*{"trackerExchange": true})
  doAssert injectEvent(gRuntime, UiEvent(kind: uiClientReady, torrentId: id, text3: key))
  issue(tagPoll)
  doAssert gTorrents[0].metadataPending
  # Unlike a local .torrent, an uncached magnet first reports its verified
  # private bit on progress, after options have already been configured.
  var verified = UiEvent(kind: uiProgress, torrentId: id, totalPieces: 1,
                         pieceLength: 4, floatParam6: 4, text2: "private")
  verified.protocol.isPrivate = true
  doAssert injectEvent(gRuntime, move verified)
  issue(tagPoll)
  let options = local(id, "options")
  doAssert options["privateTorrent"].getBool and not options["trackerExchange"].getBool
  doAssert not options["editable"].getBool and not options.hasKey("tiers")
  local(id, "set-options", %*{"trackerExchange": true}, ok = false)
  local(id, "add-peer", %*{"address": Host & ":6881"}, ok = false)
  let changed = request(id, "set-options", %*{"connectionLimit": 17}, "limit")
  doAssert changed.len == 1
  checkReply(changed[0], "limit", true)
  let limits = gCommandQueue.drainAll()
  doAssert limits.len == 1 and limits[0].kind == cmdTransferPolicy
  doAssert limits[0].policies[0].id == id and limits[0].policies[0].policy.connectionLimit == 17
  doAssert not limits[0].policies[0].policy.trackerExchange
  echo "PASS: private magnet metadata disables exchange without blocking limit changes"

proc sourceTrackerUpdates() =
  reset()
  let key = repeat("ef", 20)
  let id = registerTorrent("preview", "", true, @[], magnetUri = "magnet:?xt=urn:btih:" & key,
                           infoHash = key)
  let row = findTorrentById(id)
  row.paused = false
  row.clientActive = true
  row.status = tsDownloading
  const ws = "wss://tracker.invalid/announce"
  issue(tagSelectTorrent, [input(fldSelectedTorrentId, id), input(fldDetailTab, 3)])
  doAssert injectEvent(gRuntime, UiEvent(kind: uiMagnetTrackers, torrentId: id,
    text3: key, trackerTiers: @[@[Original], @[ws]]))
  let rows = parseJson(issue(tagPoll).stringValue(fldTrackers))
  doAssert rows.len == 2 and rows[1]["url"].getStr == "wss://tracker.invalid"
  doAssert rows[1]["source"].getStr == "Magnet"
  doAssert row.announceUrls == @[Original, ws] and row.trackerCount == 2
  # A late refresh cannot overwrite user edits, or a different identity.
  row.connections.overrideTrackers = true
  row.connections.tiers = @[@[Primary]]
  doAssert injectEvent(gRuntime, UiEvent(kind: uiMagnetTrackers, torrentId: id,
    text3: key, trackerTiers: @[@[Original, Backup], @[ws]]))
  issue(tagPoll)
  doAssert row.announceUrls == @[Primary] and row.trackerTiers == @[@[Original, Backup], @[ws]]
  doAssert injectEvent(gRuntime, UiEvent(kind: uiMagnetTrackers, torrentId: id,
    text3: repeat("cc", 20), trackerTiers: @[@[Backup]]))
  issue(tagPoll)
  doAssert row.trackerTiers == @[@[Original, Backup], @[ws]]
  row.connections.overrideTrackers = false
  row[].refreshTrackerList()
  gEncryptionMode = "force_rc4"
  buildTrackerInfo(row[])
  doAssert gTrackers[^1].status == "disabled"
  gEncryptionMode = "prefer_encrypted"
  row.torrentFormat = "v2"
  buildTrackerInfo(row[])
  doAssert gTrackers[^1].status == "disabled"
  echo "PASS: verified magnet tiers appear immediately, respect edits and reject stale identities"

proc exchangeInspector() =
  reset()
  const secret = "https://alice:pw@tracker.invalid:444/abcdef/announce?key=private-value"
  let id = fixture()
  let row = findTorrentById(id)
  row.policy.customProtocols = true
  row.policy.trackerExchange = true
  row.trackerTiers = @[@[secret]]
  row[].refreshTrackerList()
  let opening = issue(tagSelectTorrent, [input(fldSelectedTorrentId, id), input(fldDetailTab, 3)])
  let report = parseJson(opening.stringValue(88, bridgeTypeString))
  doAssert report["torrentId"].getInt == id and report["enabled"].getBool
  doAssert not report["available"].getBool and report["messagesSent"].getInt == 0
  doAssert report["recent"].len == 0 and report["suggestions"].len == 0
  let initial = parseJson(opening.stringValue(fldTrackers))
  doAssert initial[0]["url"].getStr == "https://tracker.invalid:444"
  doAssert initial[0]["source"].getStr == "Original"
  doAssert row.announceUrls == @[secret]  # editing retains the owner's exact URL
  doAssert trackerOrigin("udp://[2001:db8::1]:6969/announce?private") == "udp://[2001:db8::1]:6969"
  doAssert trackerOrigin("wss://user:pw@tracker.invalid:444/secret?key=Token") == "wss://tracker.invalid:444"
  doAssert trackerOrigin("ws://[2001:db8::1]:8080/announce") == "ws://[2001:db8::1]:8080"
  for url in ["ws://example.invalid", "wss://example.invalid/announce", "WSS://example.invalid"]:
    doAssert waitingTrackerStatus(url, false, false, true) == "pending"
    doAssert waitingTrackerStatus(url, false, true, false) == "disabled"
    doAssert waitingTrackerStatus(url, true, true, true) == "disabled"
  doAssert trackerOrigin("not a URL") == ""
  doAssert exchangeEndpoint("https://example.invalid:4300").len == 0
  when compiles(ClientConfig(disableTrackerUrlData: true)):
    gRuntime.protocols.trackerUrlDataEnabled = false
    var pending = TorrentState(clientActive: true, announceUrls: @[Original, Backup])
    pending.protocol.isPrivate = true
    buildTrackerInfo(pending)
    doAssert gTrackers[0].status == "standby" and gTrackers[1].status == "disabled"
    gRuntime.protocols.trackerUrlDataEnabled = true
  buildTrackerInfo(TorrentState(magnetUri: "magnet:", trackerStates: @[
    TrackerState(url: Original, source: "Original")]))
  doAssert gTrackers[0].source == "Magnet"  # cached-metadata constructor
  buildTrackerInfo(TorrentState(connections: TorrentConnections(overrideTrackers: true),
    announceUrls: @[Primary]))
  doAssert gTrackers[0].source == "Manual"
  discard gCommandQueue.drainAll()

  row.paused = false
  row.clientActive = true
  row.status = tsDownloading
  let peer = Host & ":6881"
  let info = TorrentInfo(name: "demo", totalLength: 4, pieceLength: 4,
    pieces: repeat('x', 20), files: @[FileEntry(path: "demo", length: 4)])
  let tc = newTorrentClient(TorrentMetainfo(info: info, announce: Original),
      ClientConfig(enableTrackerExchange: true))
  tc.state = csDownloading
  when declared(ptWebRtc):
    const ws = "wss://web.invalid/announce"
    var public = info
    public.infoHashV1[0] = 1
    let rtc = newTorrentClient(TorrentMetainfo(info: public, announce: ws),
      ClientConfig(enableWebTorrent: true))
    rtc.state = csDownloading
    doAssert snapshotTrackers(rtc, false)[0].status ==
      (if webTorrentSupported(): "pending" else: "disabled")
    rtc.trackerRuntime[ws] = TrackerRuntime(status: "working", lastAnnounce: 1.0, seeders: 3)
    let webRow = snapshotTrackers(rtc, false)[0]
    doAssert webRow.status == (if webTorrentSupported(): "working" else: "disabled")
    doAssert webRow.seeders == 3 and webRow.completed == -1
    doAssert snapshotTrackers(rtc, true)[0].status == "disabled"
    rtc.config.encryptionMode = emForceRc4
    doAssert snapshotTrackers(rtc, false)[0].status == "disabled"
    rtc.config.encryptionMode = emPreferEncrypted
    rtc.config.enableWebTorrent = false
    doAssert snapshotTrackers(rtc, false)[0].status == "disabled"
  when compiles(ClientConfig(disableTrackerUrlData: true)):
    const bare = "udp://three.invalid:6969"
    var privateInfo = info
    privateInfo.isPrivate = true
    let restricted = newTorrentClient(TorrentMetainfo(info: privateInfo, announce: Original,
      announceList: @[@[Original, Backup, bare]]), ClientConfig(disableTrackerUrlData: true))
    restricted.trackerRuntime[Original] = TrackerRuntime(status: "working", externalIp: "192.0.2.7")
    let privateRows = snapshotTrackers(restricted, false)
    doAssert privateRows[0].status == "working" and privateRows[0].observedIp == "192.0.2.7"
    doAssert privateRows[1].status == "disabled" and privateRows[2].status == "standby"
    doAssert snapshotTrackers(restricted, true)[0].observedIp.len == 0
    restricted.config.disableTrackerIpHints = true
    doAssert snapshotTrackers(restricted, false)[0].observedIp.len == 0
    restricted.config.disableTrackerUrlData = false
    doAssert snapshotTrackers(restricted, false)[1].status == "standby"
    doAssert snapshotTrackers(tc, false)[0].status == "pending"
  let p = attachPeer(tc)
  doAssert 'X' notin buildPeerSnapshotEntry(p, 1).flags
  p.extensions.decodeExtHandshake("d1:md6:lt_texi12eee")
  let advertised = buildPeerSnapshotEntry(p, 1)
  doAssert 'X' in advertised.flags and "advertises" in advertised.flagsTooltip
  when declared(trackerExchangeStats):
    privateAccess(TorrentClient)
    privateAccess(typeof(tc.texLog))
    if tc.texLog == nil: new(tc.texLog)
    tc.texCandidates.add(Primary)
    tc.texLog.sources[Primary] = (peer: peer, verified: true)
    let rows = snapshotTrackers(tc, false)
    doAssert rows.len == 2 and rows[0].source == "Original" and rows[1].source == "Peer Exchange"
    let state = parseJson(liveExchangeReport(id, tc, rows))
    doAssert state["enabled"].getBool and state["available"].getBool
    doAssert state["advertisedPeers"].getInt == 1
    doAssert state["successfulUrls"].getInt == 1
    doAssert state["suggestions"] == %*[{"index": 1, "peer": peer, "verified": true}]
    let negotiated = buildPeerSnapshotFromRaw(copyRawPeerData(p, tc), 1)
    doAssert 'X' in negotiated.flags and "negotiated" in negotiated.flagsTooltip
    doAssert state["negotiatedPeers"].getInt == 1
  p.extensions.decodeExtHandshake("d1:md6:lt_texi0eee")
  doAssert 'X' notin buildPeerSnapshotEntry(p, 1).flags

  var stats = ExchangeReport(enabled: true, available: true, advertisedPeers: 3,
    negotiatedPeers: 2, shareableUrls: 1, activeUrls: 1, successfulUrls: 1,
    messagesSent: 2, messagesReceived: 3, urlsSent: 5, urlsReceived: 7,
    urlsAccepted: 1, urlsRejected: 6, invalidMessages: 1, lastActivity: 123.5, lastPeer: peer)
  stats.recent.setLen(2)
  stats.recent[0].time = 123.5
  stats.recent[0].action = "rejected"
  stats.recent[0].reason = "Duplicate tracker"
  stats.recent[0].peer = peer
  stats.recent[0].url = secret
  stats.recent[0].count = 1
  stats.recent[1].action = "announced"
  stats.recent[1].peer = "[2001:db8::1]:5000"
  stats.recent[1].url = secret
  stats.recent[1].reason = "failure: " & secret
  const observed = "2001:db8::ca"
  let raw = @[RawTrackerData(url: secret, source: "Original", observedIp: observed),
              RawTrackerData(url: Primary, source: "Peer Exchange", contributor: peer,
                             exchangeVerified: true, observedIp: secret)]
  let tracks = @[TrackerState(url: secret, source: "Original", status: "error", errorText: secret),
                 TrackerState(url: Primary, source: "Peer Exchange", status: "working")]
  template sample(): UiEvent =
    UiEvent(kind: uiProgress, torrentId: id, snapshotMask: dmTrackers,
      trackerSnapshot: tracks, trackerExchangeReport: encodeExchangeReport(id, stats, raw))
  doAssert injectEvent(gRuntime, sample())
  let frame = issue(tagPoll)
  let body = frame.stringValue(fldTrackerExchangeReport, bridgeTypeString)
  let list = frame.stringValue(fldTrackers)
  for unsafe in ["alice", "pw@", "abcdef", "private-value", "key="]:
    doAssert unsafe notin body and unsafe notin list and unsafe notin frame.diagnostics
  let value = parseJson(body)
  doAssert value["observations"] == %*[{"index": 0, "address": observed}]
  doAssert observed notin list and observed notin frame.diagnostics
  doAssert observed notin frame.stringValue(fldTorrents) and observed notin buildSessionJson()
  doAssert value["urlsAccepted"].getInt == 1 and value["urlsRejected"].getInt == 6
  doAssert value["messagesReceived"].getInt == 3 and value["urlsReceived"].getInt == 7
  doAssert value["invalidMessages"].getInt == 1 and value["successfulUrls"].getInt == 1
  doAssert value["lastActivity"].getFloat == 123.5 and value["lastPeer"].getStr == peer
  doAssert value["recent"][0]["reason"].getStr == "Duplicate tracker"
  doAssert value["recent"][0]["url"].getStr.len == 0
  doAssert value["recent"][1]["url"].getStr == "https://tracker.invalid:444"
  doAssert value["recent"][1]["peer"].getStr == "[2001:db8::1]:5000"
  doAssert value["suggestions"] == %*[{"index": 1, "peer": peer, "verified": true}]
  doAssert parseJson(list)[1]["source"].getStr == "Peer Exchange"
  inc stats.messagesSent
  doAssert injectEvent(gRuntime, sample())
  let tick = issue(tagPoll)
  doAssert parseJson(tick.stringValue(88))["messagesSent"].getInt == 3
  doAssert tick.stringValue(fldTrackers).len == 0 and tick.stringValue(fldTorrents).len == 0
  doAssert injectEvent(gRuntime, sample())
  doAssert issue(tagPoll).stringValue(88).len == 0
  issue(tagSetDetailTab, [input(fldDetailTab, 0)])
  doAssert row.trackerExchangeReport.len == 0
  doAssert injectEvent(gRuntime, sample())
  doAssert issue(tagPoll).stringValue(88).len == 0 and row.trackerExchangeReport.len == 0
  discard issue(tagSetDetailTab, [input(fldDetailTab, 3)])
  doAssert injectEvent(gRuntime, sample())
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id))
  let stopped = parseJson(issue(tagPoll).stringValue(88))
  doAssert not stopped["available"].getBool and stopped["lastPeer"].getStr.len == 0
  doAssert stopped["activeUrls"].getInt == 0 and stopped["recent"].len == 0
  doAssert stopped["observations"].len == 0
  doAssert "trackerExchangeReport" notin buildSessionJson()
  echo "PASS: tracker exchange flags, source attribution, private URL redaction and selected-only patches"

proc main() =
  let root = createTempDir("cps-torrent-connections-", "").expandFilename
  defer: removeDir(root)
  putEnv("HOME", root)
  doAssert sessionFile.expandTilde.startsWith(root & DirSep)
  gLogFile = open(root / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  defer: gEventLoopRunning = false
  profiles(root)
  protocolDefaults()
  pausedSettings()
  peerProgressSnapshots()
  liveConnections()
  privateMagnet()
  sourceTrackerUpdates()
  exchangeInspector()

main()
