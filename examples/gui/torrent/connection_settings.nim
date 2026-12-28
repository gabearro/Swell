## Immutable settings carried between the GUI, the blocking worker used for
## local list imports and the network executor. Explicitly encode saved keys,
## so a proxy password can never enter session.json or a UI reply.
import std/[json, os, strutils, sets]
import cps/bittorrent/client
from cps/bittorrent/metainfo import TorrentMetainfo
import ./transfer_policy

type
  ConnectionProfile* = object
    bindInterface*, bindAddress*, proxyHost*, proxyUsername*, proxyPassword*: string
    proxyKind*, proxyPort*: int
    blocklistPath*, locationsPath*: string
    dhtReadOnly*, persistPeers*: bool
    uploadPolicy*, uploadSlots*, diskCacheMiB*, diskPendingMiB*, verifyWorkers*, writeWorkers*: int
    error*: string
  PreparedNetwork* = ref object
    profile*: ConnectionProfile
    when declared(NetworkRoute):
      route*: NetworkRoute
    when declared(PeerIpFilter):
      filter*: PeerIpFilter
      locations*: PeerLocations
  TorrentConnections* = object
    bans*: seq[string]
    overrideTrackers*: bool
    tiers*: seq[seq[string]]
  ConnectionTask* = ref object
    operation*, token*, address*, connection*: string
    editTarget*: int = -1
    mergingDuplicate*: bool
    query*, revision*: string
    indexOrder*: string
    includeFiles*, prioritizeResults*: bool
    checksPerMinute*, indexedSince*: int
    restore*: bool
    preferences*: ConnectionProfile
    network*: PreparedNetwork
    tiers*: seq[seq[string]]

proc defaultConnectionProfile*(): ConnectionProfile =
  # One writer per transfer. A second shared permit keeps a slow batch
  # on one drive from serializing every other transfer behind it.
  ConnectionProfile(diskCacheMiB: 32, diskPendingMiB: 64, verifyWorkers: 2,
                    writeWorkers: NewLibraryDefaults.writers)

when declared(newDiskResources):
  proc createSharedDisk*(profile: ConnectionProfile): DiskResources =
    ## Use identical session-wide budgets for desktop and console transfers.
    let readBytes = profile.diskCacheMiB * 1024 * 1024
    when compiles(newDiskResources(pendingBytes = 1)):
      let pending = if profile.diskPendingMiB > 0: profile.diskPendingMiB else: 64
      newDiskResources(readBytes, profile.verifyWorkers, profile.writeWorkers,
                       pendingBytes = pending * 1024 * 1024)
    else:
      newDiskResources(readBytes, profile.verifyWorkers, profile.writeWorkers)

proc invalid(message: string) {.noreturn.} =
  raise newException(ValueError, message)

proc number*(node: JsonNode, key: string, lower, upper: int, fallback = 0): int =
  if not node.hasKey(key): return fallback
  let value = node[key]
  if value.kind != JInt or value.getBiggestInt() < lower or value.getBiggestInt() > upper:
    invalid("Choose a value from " & $lower & " to " & $upper & " for " & key & ".")
  value.getInt()

proc shortString*(node: JsonNode, key: string, limit: int, trim = true): string =
  if not node.hasKey(key): return ""
  let value = node[key]
  if value.kind != JString or value.getStr().len > limit or '\0' in value.getStr():
    invalid("Invalid " & key & ".")
  if trim: value.getStr().strip() else: value.getStr()

proc flag(node: JsonNode, key: string): bool =
  if not node.hasKey(key): return false
  if node[key].kind != JBool: invalid("Invalid " & key & ".")
  node[key].getBool()

proc profileJson*(p: ConnectionProfile): JsonNode =
  result = %*{
    "bindInterface": p.bindInterface, "bindAddress": p.bindAddress,
    "proxyKind": p.proxyKind, "proxyHost": p.proxyHost, "proxyPort": p.proxyPort,
    "proxyUsername": p.proxyUsername, "blocklistPath": p.blocklistPath,
    "locationsPath": p.locationsPath, "dhtReadOnly": p.dhtReadOnly,
    "persistPeers": p.persistPeers, "uploadPolicy": p.uploadPolicy, "uploadSlots": p.uploadSlots,
    "diskCacheMiB": p.diskCacheMiB, "diskPendingMiB": p.diskPendingMiB,
    "verifyWorkers": p.verifyWorkers, "writeWorkers": p.writeWorkers}
  if p.error.len > 0: result["error"] = %p.error

proc parseConnectionProfile*(input: JsonNode, current = defaultConnectionProfile(),
                             fromUI = false): ConnectionProfile =
  if input == nil and not fromUI: return defaultConnectionProfile()
  if input == nil or input.kind != JObject: invalid("Invalid network settings.")
  var node = input
  if fromUI:
    # A partial edit (for example changing disk workers) must not remove
    # the user's proxy, binding or blocklist. profileJson omits secrets.
    if current.error.len > 0 and not (input.hasKey("proxyKind") and
        input.hasKey("bindAddress") and input.hasKey("bindInterface") and
        input.hasKey("blocklistPath")):
      invalid("Review the proxy, interface and blocklist before replacing invalid network settings.")
    node = current.profileJson
    for key, value in input: node[key] = value
  elif not node.hasKey("proxyKind") and
      (node.hasKey("proxyHost") or node.hasKey("proxyUsername") or node.hasKey("proxyPort")):
    invalid("Saved proxy settings are incomplete. Review Connections before starting.")
  result = defaultConnectionProfile()
  if not fromUI: result.error = node{"error"}.getStr
  result.bindInterface = node.shortString("bindInterface", 128)
  result.bindAddress = node.shortString("bindAddress", 80)
  result.proxyKind = node.number("proxyKind", 0, 2)
  if result.proxyKind != 0:
    result.proxyPort = node.number("proxyPort", 1, 65535)
    result.proxyHost = node.shortString("proxyHost", 255)
    result.proxyUsername = node.shortString("proxyUsername", 255)
    if result.proxyPort == 0 or result.proxyHost.len == 0:
      invalid("Enter the proxy hostname and port.")
    if fromUI:
      result.proxyPassword = node.shortString("proxyPassword", 1024, trim = false)
      if result.proxyPassword.len == 0 and result.proxyUsername.len > 0 and
          result.proxyHost == current.proxyHost and result.proxyPort == current.proxyPort and
          result.proxyKind == current.proxyKind and result.proxyUsername == current.proxyUsername:
        result.proxyPassword = current.proxyPassword
  result.blocklistPath = node.shortString("blocklistPath", 4096)
  result.locationsPath = node.shortString("locationsPath", 4096)
  result.dhtReadOnly = node.flag("dhtReadOnly")
  result.persistPeers = node.flag("persistPeers")
  result.uploadPolicy = node.number("uploadPolicy", 0, 2)
  result.uploadSlots = node.number("uploadSlots", 0, 64)
  result.diskCacheMiB = node.number("diskCacheMiB", 0, 512, 32)
  result.diskPendingMiB = node.number("diskPendingMiB", 1, 1024, 64)
  result.verifyWorkers = node.number("verifyWorkers", 1, 8, 2)
  result.writeWorkers = node.number("writeWorkers", 1, 4, LegacyLibraryDefaults.writers)

proc prepareNetwork*(p: ConnectionProfile): PreparedNetwork {.gcsafe.} =
  ## Run before any listener is opened. Do not retry failed profiles directly.
  if p.error.len > 0: invalid(p.error)
  result = PreparedNetwork(profile: p)
  when declared(NetworkRoute):
    if p.proxyKind != 0 and p.proxyUsername.len > 0 and p.proxyPassword.len == 0:
      invalid("Enter the proxy password in Settings → Network → Route, then retry.")
    result.route = NetworkRoute(bindInterface: p.bindInterface, bindAddress: p.bindAddress,
      proxyKind: ProxyKind(p.proxyKind), proxyHost: p.proxyHost, proxyPort: p.proxyPort,
      proxyUsername: p.proxyUsername, proxyPassword: p.proxyPassword).prepareRoute()
  else:
    if p.bindInterface.len != 0 or p.bindAddress.len != 0 or p.proxyKind != 0:
      invalid("This build does not support interface or proxy selection.")
  when declared(loadPeerIpFilter):
    if p.blocklistPath.len > 0:
      try: result.filter = loadPeerIpFilter(p.blocklistPath.expandTilde)
      except CatchableError as err: invalid("Could not read the blocklist. " & err.msg)
      if result.filter.rangeCount == 0: invalid("The selected blocklist has no active ranges.")
    if p.locationsPath.len > 0:
      try: result.locations = loadPeerLocations(p.locationsPath.expandTilde)
      except CatchableError as err: invalid("Could not read peer locations. " & err.msg)
  else:
    if p.blocklistPath.len > 0 or p.locationsPath.len > 0:
      invalid("This build does not support local peer lists.")

proc constrained*(p: ConnectionProfile): bool =
  p.error.len > 0 or p.bindInterface.len > 0 or p.bindAddress.len > 0 or p.proxyKind != 0

func allowsWebTorrent*(p: ConnectionProfile): bool =
  # ICE must not create a peer path outside the selected route or IP list.
  not p.constrained and p.blocklistPath.len == 0

proc applyNetwork*(network: PreparedNetwork, cfg: var ClientConfig, root: string) =
  if network == nil: return
  let p = network.profile
  if p.error.len > 0: invalid(p.error)
  when declared(NetworkRoute): cfg.route = network.route
  when declared(PeerIpFilter):
    cfg.peerFilter = network.filter
    cfg.peerLocations = network.locations
  when compiles(cfg.dhtReadOnly): cfg.dhtReadOnly = p.dhtReadOnly
  when declared(UploadSlotPolicy): cfg.uploadPolicy = UploadSlotPolicy(p.uploadPolicy)
  when compiles(cfg.uploadSlots): cfg.uploadSlots = p.uploadSlots
  when compiles(cfg.peerCacheDir):
    if p.persistPeers and p.proxyKind == 0: cfg.peerCacheDir = root / "Peers"
    else: cfg.peerCacheDir = ""
  when compiles(cfg.enableWebTorrent):
    cfg.enableWebTorrent = cfg.enableWebTorrent and p.allowsWebTorrent
  if p.constrained:
    cfg.enableLsd = false
    cfg.sharedNatMgr = nil
  if p.proxyKind != 0:
    cfg.listenPort = 0
    cfg.enableDht = false
    cfg.enableHolepunch = false
    cfg.enableUtp = false

proc decodeTiers*(node: JsonNode): seq[seq[string]] =
  if node == nil or node.kind != JArray: invalid("Expected a list of tracker tiers.")
  var seen: HashSet[string]
  for tier in node:
    if tier.kind != JArray or tier.len == 0: invalid("Empty tracker tier.")
    var urls: seq[string]
    for entry in tier:
      let url = entry.getStr().strip()
      if url.len == 0 or url.len > 8192:
        invalid("Each tracker needs a different, valid address.")
      let key = when declared(normalizedTrackerUrl): normalizedTrackerUrl(url) else: url
      if key.len == 0 or seen.containsOrIncl(key):
        invalid("Each tracker needs a different, valid address.")
      urls.add(url)
    result.add(move(urls))
  when declared(validateTrackerTiers):
    if not validateTrackerTiers(result):
      invalid("Use valid HTTP, HTTPS, UDP, WS or WSS tracker addresses, one per line.")
  else:
    if result.len > 0: invalid("Tracker editing requires an updated engine.")

proc connectionsJson*(value: TorrentConnections): JsonNode =
  %*{"bans": value.bans, "overrideTrackers": value.overrideTrackers, "tiers": value.tiers}

proc loadConnections*(node: JsonNode): TorrentConnections =
  if node == nil: return
  if node.kind != JObject: invalid("Invalid torrent connection settings.")
  if node.hasKey("bans"):
    let entries = node["bans"]
    if entries.kind != JArray: invalid("Invalid list of banned addresses.")
    when declared(setPeerBans):
      var cfg: ClientConfig
      var ips: seq[string]
      if entries.len > MaxPeerBans: invalid("Too many individual peer bans.")
      for ip in entries: ips.add(ip.getStr)
      cfg.setPeerBans(ips)
      result.bans = cfg.bannedPeerIps()
    else:
      if entries.len > 0: invalid("Peer bans require an updated engine.")
  result.overrideTrackers = node.flag("overrideTrackers")
  if result.overrideTrackers: result.tiers = decodeTiers(node{"tiers"})

proc applyConnectionRules*(cfg: var ClientConfig, settings: TorrentConnections, policy: TransferPolicy,
                           received, sent: float) =
  when declared(setPeerBans): cfg.setPeerBans(settings.bans)
  when declared(replaceTrackers):
    cfg.overrideTrackers = settings.overrideTrackers
    cfg.trackerTiers = settings.tiers
    cfg.enableTrackerExchange = policy.trackerExchange
    cfg.shareMode = policy.shareMode
    cfg.shareModeTarget = policy.shareTarget
    cfg.superSeeding = policy.superSeeding
    if received > 0 and received < high(int64).float: cfg.shareModeDownloaded = received.int64
    if sent > 0 and sent < high(int64).float: cfg.shareModeUploaded = sent.int64

proc originalTiers*(announce: string, tiers: seq[seq[string]]): seq[seq[string]] =
  ## Preserve BEP 12 tier order and use the legacy URL only without a list.
  var seen: HashSet[string]
  for tier in tiers:
    var urls: seq[string]
    for url in tier:
      if url.len > 0 and not seen.containsOrIncl(url): urls.add(url)
    if urls.len > 0: result.add(move urls)
  if result.len == 0 and announce.len > 0: result.add(@[announce])

proc preferAnnounceList*(meta: var TorrentMetainfo) =
  ## Apply only to the engine's working copy of a parsed .torrent. Older
  ## engines prepend announce even when a different list takes precedence.
  if meta.announceList.len > 0 and meta.announceList[0].len > 0:
    meta.announce = meta.announceList[0][0]
