## Standalone CLI debug runner for the BitTorrent bridge.
## Replicates the same threading model as the SwiftUI GUI bridge
## (event loop thread + main thread polling) without needing the UI.
##
## With no arguments the runner performs a network-free smoke test.
## Pass --offline to inspect a file or magnet, or --help for live modes.

import cps/runtime
import cps/private/spinlock
import cps/transform
import cps/eventloop
import cps/mt/mtruntime
import cps/bittorrent/client
when declared(HolepunchExchange): import cps/bittorrent/extensions
import ./peer_diagnostics
import cps/bittorrent/ratelimit
import cps/bittorrent/metainfo
import cps/bittorrent/metadata
import cps/bittorrent/storage
import cps/bittorrent/utils
import ./magnet_cache
import ./dht_exclusions
import ./download_policy
import ./transfer_policy
import ./protocol_settings
import ./connection_settings
import ./descriptor_budget
import ./tracker_display
import std/uri
import cps/bittorrent/pieces
import cps/bittorrent/peer
import cps/bittorrent/mse
import cps/concurrency/channels
import cps/concurrency/sync
import cps/io/tcp
import cps/io/udp
import cps/io/nat
import ./port_mapping
import cps/bittorrent/utp_stream
import ./incoming_peers
import std/nativesockets as sockets

import std/[json, os, strutils, times, atomics, posix, tables, sets, math, locks, strformat]

# ============================================================
# Logging (stdout + file)
# ============================================================

const cliLogPath {.strdefine.} = "/tmp/torrent_cli_debug.log"
var gLogFile: File
# Only the live runner opens the file, before it creates any worker threads.
var gLogLock: Lock
initLock(gLogLock)

proc log(msg: string) =
  # Never persist an input magnet (including embedded tracker parameters).
  let marker = msg.toLowerAscii.find("magnet:?")
  let line = "[" & $epochTime() & "] " &
    (if marker < 0: msg else: msg[0..<marker] & "[magnet]")
  withLock gLogLock:
    echo line
    if gLogFile != nil:
      gLogFile.writeLine(line)
      gLogFile.flushFile()

# ============================================================
# Mailbox (same as bridge.nim)
# ============================================================

const MailboxMaxCapacity = 16384

type
  Mailbox[T] = object
    lock: Lock
    pending: seq[T]

proc initMailbox[T](mb: var Mailbox[T]) =
  initLock(mb.lock)
  mb.pending = @[]

proc send[T](mb: var Mailbox[T], item: sink T, terminal = false): bool =
  acquire(mb.lock)
  if not terminal and mb.pending.len >= MailboxMaxCapacity:
    release(mb.lock)
    return false
  mb.pending.add(move item)
  release(mb.lock)
  true

proc drainAll[T](mb: var Mailbox[T]): seq[T] =
  acquire(mb.lock)
  result = move mb.pending
  mb.pending = @[]
  release(mb.lock)

# ============================================================
# Types
# ============================================================

const supportsOriginals = compiles(ClientConfig(seedSource: sskFile))

type
  TrackerState = object
    origin: string
    status: string
    seeders: int
    leechers: int
    errorText: string

  UiEventKind = enum
    uiTorrentStarted, uiPieceVerified, uiProgress, uiPeerConnected,
    uiPeerDisconnected, uiCompleted, uiError, uiInfo, uiStopped, uiTrackerResponse,
    uiClientReady, uiClientError

  UiEvent = object
    kind: UiEventKind
    torrentId: int
    intParam: int
    intParam2: int
    floatParam: float
    floatParam2: float
    floatParam3: float
    floatParam4: float
    floatParam5: float
    text: string
    text2: string
    text3: string
    diskSummary: string
    trackerSnapshot: seq[TrackerState]
    protocolUtpPeers: int
    protocolTcpPeers: int
    protocolWebTorrentPeers: int
    protocolHolepunchAttempts: int
    protocolHolepunchSuccesses: int

  BridgeCommandKind = enum
    cmdAddTorrentFile, cmdAddTorrentMagnet, cmdShutdown

  BridgeCommand = object
    kind: BridgeCommandKind
    intParam: int
    text: string
    downloadDir: string
    volumeId: string
    expectedHash: string
    originalPrivateMagnet: bool
    priorities: seq[string]
    policy: TransferPolicy
    connections: TorrentConnections
    downloaded, uploaded: float
    when supportsOriginals:
      seedSource: SeedSourceKind

# ============================================================
# Clone helpers (same as bridge — isolate ARC refs across threads)
# ============================================================

proc cloneStringIsolated(s: string): string =
  if s.len == 0: return ""
  result = newString(s.len)
  copyMem(addr result[0], unsafeAddr s[0], s.len)

proc cloneStringSeqIsolated(src: seq[string]): seq[string] =
  if src.len == 0: return @[]
  result = newSeq[string](src.len)
  for i in 0 ..< src.len:
    result[i] = cloneStringIsolated(src[i])

proc cloneTrackerSnapshotSeqIsolated(src: seq[TrackerState]): seq[TrackerState] =
  if src.len == 0: return @[]
  result = newSeq[TrackerState](src.len)
  for i in 0 ..< src.len:
    result[i] = TrackerState(
      origin: cloneStringIsolated(src[i].origin),
      status: cloneStringIsolated(src[i].status),
      seeders: src[i].seeders,
      leechers: src[i].leechers,
      errorText: cloneStringIsolated(src[i].errorText),
    )

proc cloneUiEventIsolated(evt: UiEvent): UiEvent =
  result = evt
  result.text = cloneStringIsolated(evt.text)
  result.text2 = cloneStringIsolated(evt.text2)
  result.text3 = cloneStringIsolated(evt.text3)
  result.diskSummary = cloneStringIsolated(evt.diskSummary)
  result.trackerSnapshot = cloneTrackerSnapshotSeqIsolated(evt.trackerSnapshot)

proc cloneBridgeCommandIsolated(cmd: BridgeCommand): BridgeCommand =
  result = cmd
  result.text = cloneStringIsolated(cmd.text)
  result.downloadDir = cloneStringIsolated(cmd.downloadDir)
  result.volumeId = cloneStringIsolated(cmd.volumeId)
  result.expectedHash = cloneStringIsolated(cmd.expectedHash)
  result.priorities = cloneStringSeqIsolated(cmd.priorities)
  result.policy.priority = cloneStringIsolated(cmd.policy.priority)
  result.policy.tags = cloneStringIsolated(cmd.policy.tags)
  result.connections.bans = cloneStringSeqIsolated(cmd.connections.bans)
  result.connections.tiers = newSeq[seq[string]](cmd.connections.tiers.len)
  for i, tier in cmd.connections.tiers:
    result.connections.tiers[i] = cloneStringSeqIsolated(tier)

# ============================================================
# Shared state
# ============================================================

var gEventQueue: Mailbox[UiEvent]
var gCommandQueue: Mailbox[BridgeCommand]
var gInterrupted {.volatile.}: Sig_atomic
var gRuntimeFailed: Atomic[bool]
var gShutdownComplete: Atomic[bool]
var gDroppedEventCount: Atomic[uint64]
var gDroppedCommandCount: Atomic[uint64]

# Command notify pipe
var gCmdPipeRead: cint = -1
var gCmdPipeWrite: cint = -1
var gCmdNotifyPending: Atomic[bool]

# Shared resources
var gSharedListener: TcpListener
var gSharedUtpMgr: UtpManager
var gSharedLsdSock: UdpSocket
var gNatMgr: NatManager
var gNatDiscovery: CpsVoidFuture
var gPortMapping: PortMappingSession
var gClosingNetwork: bool
var gIncoming: IncomingPeers
when declared(newLsdDispatcher):
  var gLsdDispatcher: LsdDispatcher
when declared(newDhtService):
  var gDht: DhtService

# Client table (event loop thread only)
var gClients: Table[int, TorrentClient]
var gPeerBudget: PeerBudget[TorrentClient]
when declared(newFileCacheBudget):
  var gFileCacheBudget: FileCacheBudget
when declared(newDiskResources):
  var gSharedDisk: DiskResources
var gClientRuns: seq[CpsVoidFuture]
var gSharedBandwidthLimiter: BandwidthLimiter
when declared(newDownloadDestinations):
  var gDestinations: DownloadDestinations

# Settings (loaded from session.json — same as GUI)
var gDownloadDir = "~/Downloads"
var gVolumeId = ""
var gListenPort = "6881"
var gMaxPeers = NewLibraryDefaults.peers
var gDhtEnabled = true
var gPeerStats = false
var gPexEnabled = true
var gLsdEnabled = true
var gUtpEnabled = true
var gPortMappingEnabled = true
var gIncomingPeersEnabled = true
var gProtocols = defaultProtocols()
var gPrivateKeys = newDhtExclusions()
var gPauseAfterDownload = false
var gWebSeedEnabled = true
var gTrackerScrapeEnabled = true
var gHolepunchEnabled = true
var gEncryptionMode = "prefer_encrypted"
var gDownloadBandwidth = "0"
var gUploadBandwidth = "0"
var gDownloadBandwidthUnit = "MiB"
var gUploadBandwidthUnit = "MiB"
var gBandwidthPercent = NewLibraryDefaults.percent
var gStartupProfile: BandwidthProfile
var gNetwork = PreparedNetwork(profile: defaultConnectionProfile())
when declared(NetworkRoute):
  var gRoute: NetworkRoute

# Torrent tracking (main thread)
var gNextTorrentId = 0

# ============================================================
# Notify pipe
# ============================================================

proc openCommandPipe() =
  gCmdNotifyPending.store(false, moRelaxed)

  var cmdFds: array[2, cint]
  if posix.pipe(cmdFds) == 0:
    gCmdPipeRead = cmdFds[0]
    gCmdPipeWrite = cmdFds[1]
    discard fcntl(gCmdPipeRead, F_SETFL,
      fcntl(gCmdPipeRead, F_GETFL) or O_NONBLOCK)
    discard fcntl(gCmdPipeWrite, F_SETFL,
      fcntl(gCmdPipeWrite, F_GETFL) or O_NONBLOCK)

proc closeCommandPipe() =
  if gCmdPipeRead >= 0: discard posix.close(gCmdPipeRead)
  if gCmdPipeWrite >= 0: discard posix.close(gCmdPipeWrite)
  gCmdPipeRead = -1
  gCmdPipeWrite = -1

proc notifyEventLoop() =
  if gCmdPipeWrite < 0: return
  if gCmdNotifyPending.exchange(true, moAcquireRelease): return
  var buf: array[1, byte] = [1'u8]
  while true:
    let n = posix.write(gCmdPipeWrite, addr buf[0], 1)
    if n == 1: return
    if osLastError().int == EINTR: continue
    return

proc drainCommandNotifyPipe() =
  if gCmdPipeRead < 0: return
  var buf: array[64, byte]
  while true:
    let n = posix.read(gCmdPipeRead, addr buf[0], buf.len)
    if n > 0: continue
    if n < 0:
      let err = osLastError()
      if err.int == EINTR: continue
    break
  gCmdNotifyPending.store(false, moRelease)

proc enqueueCommand(cmd: sink BridgeCommand): bool {.discardable.} =
  if not gCommandQueue.send(cloneBridgeCommandIsolated(cmd)):
    discard gDroppedCommandCount.fetchAdd(1'u64, moRelaxed)
    return
  notifyEventLoop()
  result = true

proc pushEvent(evt: sink UiEvent) =
  if not gEventQueue.send(cloneUiEventIsolated(evt), evt.kind in {uiClientError, uiStopped}):
    discard gDroppedEventCount.fetchAdd(1'u64, moRelaxed)
    return

# ============================================================
# Formatting helpers
# ============================================================

proc formatBytes(bytes: float): string =
  if bytes < 1024: return $int(round(bytes)) & " B"
  if bytes < 1024 * 1024: return &"{bytes / 1024:.1f} KB"
  if bytes < 1024 * 1024 * 1024: return &"{bytes / (1024 * 1024):.1f} MB"
  return &"{bytes / (1024 * 1024 * 1024):.2f} GB"

proc formatRate(bytesPerSec: float): string =
  if bytesPerSec < 1: return "0 B/s"
  formatBytes(bytesPerSec) & "/s"

proc parseEncryptionMode(modeStr: string): EncryptionMode =
  case modeStr.toLowerAscii
  of "prefer_plaintext": emPreferPlaintext
  of "require_encrypted": emRequireEncrypted
  of "force_rc4": emForceRc4
  else: emPreferEncrypted


# ============================================================
# JSON helpers (same as bridge)
# ============================================================

proc jStr(node: JsonNode, key: string, default: string): string =
  if node.hasKey(key) and node[key].kind == JString:
    node[key].str
  else: default

proc jBool(node: JsonNode, key: string, default: bool): bool =
  if node.hasKey(key) and node[key].kind == JBool:
    node[key].bval
  else: default

# ============================================================
# Session file (same path as GUI)
# ============================================================

const
  sessionDir = "~/Library/Application Support/CpsTorrent"
  sessionFile = sessionDir / "session.json"

proc loadSettings(): JsonNode =
  ## The diagnostic runner snapshots settings and schedules at launch.
  gStartupProfile = BandwidthProfile()
  let path = sessionFile.expandTilde
  if not fileExists(path):
    log "[SESSION] No session file at " & path
    return

  try:
    let data = parseJson(readFile(path))
    if data.kind != JObject: return
    result = data
    gMaxPeers = LegacyLibraryDefaults.peers
    gBandwidthPercent = LegacyLibraryDefaults.percent
    if data.hasKey("settings") and data["settings"].kind == JObject:
      let s = data["settings"]
      gVolumeId = jStr(s, "volumeId", "")
      gDownloadDir = jStr(s, "downloadDir", gDownloadDir)
      gListenPort = jStr(s, "listenPort", gListenPort)
      gDownloadBandwidth = jStr(s, "downloadBandwidth", gDownloadBandwidth)
      gUploadBandwidth = jStr(s, "uploadBandwidth", gUploadBandwidth)
      gDownloadBandwidthUnit = jStr(s, "downloadBandwidthUnit", gDownloadBandwidthUnit)
      gUploadBandwidthUnit = jStr(s, "uploadBandwidthUnit", gUploadBandwidthUnit)
      gBandwidthPercent = jStr(s, "bandwidthPercent", gBandwidthPercent)
      let clock = now()
      var scheduled: BandwidthProfile
      try: scheduled = currentProfile(parseSchedules(s{"scheduleRules"}.getStr), clock)
      except CatchableError: discard
      gStartupProfile = loadChoices(s{"bandwidthProfiles"}, clock.toTime.toUnix.int).effectiveProfile(scheduled)
      gMaxPeers = jStr(s, "maxPeers", gMaxPeers)
      gDhtEnabled = jBool(s, "dhtEnabled", gDhtEnabled)
      gPexEnabled = jBool(s, "pexEnabled", gPexEnabled)
      gLsdEnabled = jBool(s, "lsdEnabled", gLsdEnabled)
      gUtpEnabled = jBool(s, "utpEnabled", gUtpEnabled)
      gPortMappingEnabled = jBool(s, "portMappingEnabled", gPortMappingEnabled)
      gIncomingPeersEnabled = jBool(s, "incomingPeersEnabled", gIncomingPeersEnabled)
      gProtocols = loadProtocols(s)
      gPauseAfterDownload = jBool(s, "pauseAfterDownload", false)
      gWebSeedEnabled = jBool(s, "webSeedEnabled", gWebSeedEnabled)
      gTrackerScrapeEnabled = jBool(s, "trackerScrapeEnabled", gTrackerScrapeEnabled)
      gHolepunchEnabled = jBool(s, "holepunchEnabled", gHolepunchEnabled)
      gEncryptionMode = jStr(s, "encryptionMode", gEncryptionMode)

    log "[SESSION] Settings loaded:"
    log "  downloadDir: " & gDownloadDir
    log "  listenPort: " & gListenPort
    log "  maxPeers: " & gMaxPeers
    log "  dht: " & $gDhtEnabled & " pex: " & $gPexEnabled &
      " lsd: " & $gLsdEnabled & " utp: " & $gUtpEnabled
    log "  webSeed: " & $gWebSeedEnabled & " scrape: " & $gTrackerScrapeEnabled &
      " holepunch: " & $gHolepunchEnabled
    log "  encryption: " & gEncryptionMode
  except CatchableError:
    # A broken session could contain a required proxy. Do not start a
    # transfer using defaults when the network settings could not be read.
    raise newException(ValueError, "Cannot read the session network settings")

proc configureTransport(session: JsonNode, options: seq[string], sessionMode = false):
    tuple[policy: TransferPolicy, connections: TorrentConnections] {.discardable.} =
  ## Merge one-run overrides before validating with the app's settings parser.
  ## Keep the session immutable and never place credentials in the JSON.
  let saved = if session == nil: nil else: session{"settings", "network"}
  if saved != nil and saved.kind != JObject:
    raise newException(ValueError, "Invalid network settings")
  let network = if session == nil: defaultConnectionProfile().profileJson
                elif saved == nil: newJObject()
                else: saved.copy()
  let policy = newJObject()
  let connections = %*{"bans": [], "tiers": []}
  var proxyOptions = false
  var i = 0
  while i < options.len:
    let key = options[i]
    inc i
    proc nextValue(): string =
      if i >= options.len or options[i].strip.len == 0 or options[i].startsWith("--"):
        raise newException(ValueError, "Missing value for " & key)
      result = options[i]
      inc i
    proc nextNumber(): int =
      let raw = nextValue()
      try: result = parseInt(raw)
      except ValueError: raise newException(ValueError, "Expected a whole number for " & key)
    case key
    of "--bind-interface": network["bindInterface"] = %nextValue()
    of "--bind-address": network["bindAddress"] = %nextValue()
    of "--proxy":
      case nextValue()
      of "http": network["proxyKind"] = %1
      of "socks5": network["proxyKind"] = %2
      else: raise newException(ValueError, "Use --proxy http or --proxy socks5")
    of "--proxy-host", "--proxy-port", "--proxy-user":
      proxyOptions = true
      case key
      of "--proxy-host": network["proxyHost"] = %nextValue()
      of "--proxy-port": network["proxyPort"] = %nextNumber()
      else: network["proxyUsername"] = %nextValue()
    of "--blocklist": network["blocklistPath"] = %nextValue()
    of "--locations": network["locationsPath"] = %nextValue()
    of "--persist-peers", "--no-persist-peers":
      network["persistPeers"] = %(key == "--persist-peers")
    of "--dht-read-only": network["dhtReadOnly"] = %true
    of "--peer-stats":
      when declared(DhtPeerDials): gPeerStats = true
      else: raise newException(ValueError, "Peer statistics require an updated engine")
    of "--upload-policy":
      let mode = ["reciprocal", "round-robin", "fastest"].find(nextValue())
      if mode < 0: raise newException(ValueError, "Use reciprocal, round-robin or fastest")
      network["uploadPolicy"] = %mode
    of "--upload-slots": network["uploadSlots"] = %nextNumber()
    of "--disk-cache-mib": network["diskCacheMiB"] = %nextNumber()
    of "--disk-pending-mib": network["diskPendingMiB"] = %nextNumber()
    of "--verify-workers": network["verifyWorkers"] = %nextNumber()
    of "--write-workers": network["writeWorkers"] = %nextNumber()
    of "--connection-limit": policy["connectionLimit"] = %nextNumber()
    of "--super-seed": policy["superSeeding"] = %true
    of "--share-mode": policy["shareMode"] = %true
    of "--share-target": policy["shareTarget"] = %nextNumber()
    of "--tracker-exchange": policy["trackerExchange"] = %true
    of "--ban": connections["bans"].add(%nextValue())
    of "--tracker", "--no-trackers":
      if connections.hasKey("overrideTrackers") and
          (key == "--no-trackers" or connections["tiers"].len == 0):
        raise newException(ValueError, "Choose --tracker or --no-trackers")
      connections["overrideTrackers"] = %true
      if key == "--tracker": connections["tiers"].add(%[nextValue()])
    else: raise newException(ValueError, "Unknown network option")
  if sessionMode and (policy.len > 0 or connections["bans"].len > 0 or
                      connections.hasKey("overrideTrackers")):
    raise newException(ValueError, "Transfer options require a single source")
  # Apply a single-source override only to the fields explicitly supplied.
  result.policy = TransferPolicy().applyModes(gProtocols, false).withLimits(policy)
  result.connections = loadConnections(connections)
  var profile = parseConnectionProfile(network)
  if proxyOptions and profile.proxyKind == 0:
    raise newException(ValueError, "Specify --proxy http or --proxy socks5")
  if profile.proxyUsername.len > 0:
    profile.proxyPassword = getEnv("CPS_TORRENT_PROXY_PASSWORD")
    if profile.proxyPassword.len == 0:
      raise newException(ValueError, "Set CPS_TORRENT_PROXY_PASSWORD for this run")
  gNetwork = prepareNetwork(profile)
  when declared(NetworkRoute):
    gRoute = gNetwork.route
    if gRoute.constrained:
      gPortMappingEnabled = false
      gLsdEnabled = false
    if gRoute.isProxied:
      gUtpEnabled = false
      gDhtEnabled = false
      gHolepunchEnabled = false
      log "[NETWORK] Proxy active for TCP. Incoming connections and UDP disabled."

proc isMagnet(source: string): bool =
  source.len >= 7 and cmpIgnoreCase(source[0..<7], "magnet:") == 0

proc parseCliMagnet(source: string): auto =
  when declared(MagnetLink):
    parseMagnet(source)
  elif declared(configureFiles):
    parseMagnetLink(source)
  else:
    # Published clients require a literal xt prefix even for escaped URNs.
    var fields = source.split('&')
    for field in fields.mitems:
      if field.startsWith("magnet:?xt=") or field.startsWith("xt="):
        let pos = field.find('=') + 1
        let topic = decodeUrl(field[pos..^1])
        if topic.len in [41, 49] and topic.startsWith("urn:btih:") and '&' notin topic:
          field = field[0 ..< pos] & topic
    parseMagnetLink(fields.join("&"))

proc cliMagnetKey(magnet: typeof(parseCliMagnet(""))): string =
  when declared(MagnetLink): magnet.magnetCacheKey
  else: bytesToHex(magnet.infoHash)

proc rememberPrivateSources(data: JsonNode, source: string): bool =
  # Include paused transfers. An alternative magnet with the same hash can
  # contain entirely different trackers and explicit peer addresses.
  if data == nil or data.kind != JObject or not data.hasKey("torrents") or
      data["torrents"].kind != JArray: return
  for entry in data["torrents"]:
    if entry.kind != JObject or not jBool(entry, "private", false): continue
    gPrivateKeys.excludePrivate(entry{"infoHash"}.getStr, entry{"hashV1"}.getStr,
      entry{"hashV2"}.getStr)
    let original = entry{"magnetUri"}.getStr
    if not original.isMagnet: continue
    if original == source: result = true
    # Older saved magnets may not have separate hash fields.
    try:
      let magnet = parseCliMagnet(original)
      var v2 = ""
      when declared(MagnetLink): v2 = bytesToHex(magnet.infoHashV2)
      gPrivateKeys.excludePrivate(magnet.cliMagnetKey, "", v2)
    except ValueError:
      discard  # prepareSource reports malformed inputs selected for launch.

proc formatVersion(info: TorrentInfo): string =
  when declared(MagnetLink):
    if info.metaVersion == 2:
      return if info.hasV1: "hybrid" else: "v2"
    if info.infoHashV2 != default(Hash256):
      return if info.infoHash == info.infoHashV2.truncated: "v2" else: "hybrid"
  "v1"

proc transferCommand(source: string, overrideDir = ""): BridgeCommand =
  result = BridgeCommand(kind: if source.isMagnet: cmdAddTorrentMagnet else: cmdAddTorrentFile,
    text: source, intParam: gNextTorrentId,
    downloadDir: if overrideDir.len > 0: overrideDir else: gDownloadDir,
    volumeId: if overrideDir.len > 0: "" else: gVolumeId)
  inc gNextTorrentId

proc sessionTransfers(data: JsonNode): seq[BridgeCommand] =
  if data == nil or data.kind != JObject or not data.hasKey("torrents") or
     data["torrents"].kind != JArray: return
  let choices = loadChoices(data{"settings", "bandwidthProfiles"}, getTime().toUnix.int)
  for entry in data["torrents"]:
    if entry.kind != JObject or jBool(entry, "paused", false): continue
    let policy = parsePolicy(entry{"policy"}, result.len)
    if policy.heldUntil(choices) > 0: continue
    let path = jStr(entry, "path", "")
    let magnet = jStr(entry, "magnetUri", "")
    let savedDir = jStr(entry, "downloadDir", "")
    let expected = jStr(entry, "infoHash", "")
    var cmd: BridgeCommand
    # Either marker reserves the entry for read-only originals. Even a
    # malformed entry must never take a writable file or magnet fallback.
    if entry.hasKey("seedSource") or entry.hasKey("seedTorrentPath"):
      when supportsOriginals:
        let mode = jStr(entry, "seedSource", "")
        let source = jStr(entry, "seedTorrentPath", "")
        if mode notin ["file", "folder"] or source.len == 0 or source.isMagnet or
            path.len > 0 or magnet.len > 0 or savedDir.len == 0 or
            expected.len notin [40, 64] or not expected.allCharsInSet(HexDigits):
          log "[SESSION] Skipping invalid read-only seed entry"
          gRuntimeFailed.store(true, moRelease)
          continue
        cmd = transferCommand(source, savedDir)
        cmd.seedSource = if mode == "file": sskFile else: sskFolder
      else:
        log "[SESSION] This engine cannot seed originals read-only. Skipping entry."
        gRuntimeFailed.store(true, moRelease)
        continue
    else:
      let source = if path.len > 0 and fileExists(path): path else: magnet
      if source.len == 0:
        log "[SESSION] Skipping missing .torrent file"
        continue
      cmd = transferCommand(source, savedDir)
      if source == magnet:
        cmd.kind = cmdAddTorrentMagnet
        cmd.originalPrivateMagnet = jBool(entry, "private", false)
      if entry.hasKey("filePriorities") and entry["filePriorities"].kind == JArray:
        for pr in entry["filePriorities"]:
          let priority = pr.getStr
          cmd.priorities.add(if priority in ["skip", "high", "sequential", "stream"]: priority else: "normal")
    cmd.expectedHash = expected
    cmd.policy = policy.applyModes(gProtocols, jBool(entry, "private", false))
    cmd.downloaded = entry{"downloaded"}.getFloat
    cmd.uploaded = entry{"uploaded"}.getFloat
    try:
      cmd.connections = loadConnections(entry{"connections"})
    except ValueError:
      # Never discard a ban or tracker override and start with defaults.
      log "[SESSION] Skipping transfer with invalid peer bans or tracker tiers"
      gRuntimeFailed.store(true, moRelease)
      continue
    cmd.volumeId = jStr(entry, "volumeId", "")
    if cmd.volumeId.len == 0 and
        cmd.downloadDir.expandTilde.normalizedPath == gDownloadDir.expandTilde.normalizedPath:
      cmd.volumeId = gVolumeId
    result.add(move cmd)

# ============================================================
# Shared TCP/uTP resources
# ============================================================

proc configuredPort(): uint16 =
  try:
    let port = parseInt(gListenPort)
    if port in 1 .. 65535: return uint16(port)
  except ValueError:
    discard
  6881'u16

proc reportPortMapping(status: MappingStatus) =
  if gClosingNetwork: return
  log "[NAT] " & status.protocol & " TCP " & status.tcp & " UDP " & status.udp &
    " " & status.detail

proc bindTcp(port: int): TcpListener =
  when declared(NetworkRoute):
    if gRoute.constrained: return gRoute.openRouteListener(port)
  try:
    return tcpListen("::", port, domain = sockets.AF_INET6, dualStack = true)
  except CatchableError:
    discard
  try:
    return tcpListen("0.0.0.0", port)
  except CatchableError:
    return tcpListen("0.0.0.0", 0)

proc bindUtp(port: int): UtpManager =
  when declared(NetworkRoute):
    if gRoute.constrained: return newUtpManager(port, route = gRoute)
  try:
    return newUtpManager(port, sockets.AF_INET6)
  except CatchableError:
    discard
  try:
    return newUtpManager(port)
  except CatchableError:
    return newUtpManager(0)

const supportsIncomingControl = compiles(default(ClientConfig).disableIncomingPeers)

proc checkIncomingSupport() =
  when not supportsIncomingControl:
    # Older clients create a private TCP listener when sharedListener is nil.
    # Port zero asks the OS for a free port, so it cannot disable listening.
    when declared(NetworkRoute):
      if gRoute.isProxied: return
    if not gIncomingPeersEnabled:
      raise newException(ValueError,
        "Disabling incoming peers requires an updated BitTorrent engine. No listener was opened.")

proc boundPeerPorts(): tuple[tcp, udp: uint16] =
  if gSharedListener != nil: result.tcp = gSharedListener.localPort.uint16
  if gSharedUtpMgr != nil: result.udp = gSharedUtpMgr.port.uint16

proc ensureSharedResources(isPrivate: bool) =
  # Called only after parsing a real, explicitly selected transfer.
  when declared(NetworkRoute):
    if gRoute.isProxied: return
  checkIncomingSupport()
  if gIncoming == nil:
    let port = configuredPort().int
    if gIncomingPeersEnabled and gSharedListener == nil:
      gSharedListener = bindTcp(port)
    if gUtpEnabled:
      try:
        # Outgoing uTP and introductions still share a stable UDP endpoint
        # when unsolicited connections and the TCP listener are disabled.
        gSharedUtpMgr = bindUtp(if gSharedListener == nil: port else: gSharedListener.localPort())
        gSharedUtpMgr.start()
      except CatchableError as e:
        if gSharedUtpMgr != nil: gSharedUtpMgr.close()
        gSharedUtpMgr = nil
        log "[NETWORK] uTP unavailable: " & e.msg
    gIncoming = startIncomingPeers(gSharedListener, gSharedUtpMgr, addr gClients,
                                   maxPending = gPeerBudget.pendingPeerLimit,
                                   enabled = gIncomingPeersEnabled)
    let ports = boundPeerPorts()
    log "[NETWORK] TCP " & (if ports.tcp == 0: "disabled" else: $ports.tcp) &
      ", uTP " & (if ports.udp == 0: "off" else: $ports.udp)
    if gPortMappingEnabled and (ports.tcp != 0 or ports.udp != 0):
      try:
        gNatMgr = newNatManager()
        gPortMapping = newPortMappingSession(gNatMgr, ports.tcp, ports.udp,
                                             gUtpEnabled, reportPortMapping)
        gNatDiscovery = gPortMapping.start()
      except CatchableError as e:
        log "[NETWORK] Port mapping unavailable: " & e.msg
    # A nil shared manager would trigger independent discovery per torrent.
    if gNatMgr == nil: gNatMgr = NatManager(protocol: npNone)
  when declared(newLsdDispatcher):
    if not isPrivate and gLsdEnabled and gSharedLsdSock == nil:
      try:
        when compiles(ClientConfig().sharedLsd):
          gLsdDispatcher = newLsdDispatcher(nil)
        else:
          gLsdDispatcher = newLsdDispatcher(proc(hash: array[20, byte]): TorrentClient =
            gIncoming.findClientByInfoHash(hash))
        gSharedLsdSock = gLsdDispatcher.socket
      except CatchableError as e:
        gLsdEnabled = false
        log "[NETWORK] Local discovery unavailable: " & e.msg

proc retireSockets(): CpsVoidFuture =
  # Closing the transports wakes both accept loops. Drain their callbacks
  # and in-progress handshakes before tearing down the runtime.
  if gSharedListener != nil: gSharedListener.close()
  if gSharedUtpMgr != nil: gSharedUtpMgr.close()
  let dispatcher = move gIncoming
  when declared(newLsdDispatcher):
    let lsd = move gLsdDispatcher
    if lsd != nil:
      lsd.close()
      when compiles(lsd.join()): return waitAll([dispatcher.join(), lsd.join()])
  dispatcher.join()

proc stopLiveTransfers(): CpsVoidFuture {.cps.} =
  gClosingNetwork = true
  if gIncoming != nil: gIncoming.close()
  for tc in gClients.values:
    if tc.state notin {csStopping, csStopped}: tc.stop()
  when declared(newDhtService):
    if gDht != nil:
      gClientRuns.add(gDht.shutdown())
      gDht = nil
  await waitAll(gClientRuns)
  gClientRuns.setLen(0)
  gClients.clear()
  gPeerBudget.clearTransfers()
  await retireSockets()
  if gPortMapping != nil:
    try:
      await gPortMapping.stop()
    except CatchableError as e:
      log "[NAT] Shutdown failed: " & e.msg
    gPortMapping = nil
  gSharedListener = nil
  gSharedUtpMgr = nil
  gSharedLsdSock = nil
  gSharedBandwidthLimiter = nil
  when declared(newDiskResources): gSharedDisk = nil
  when declared(newDownloadDestinations): gDestinations = nil
  gNatMgr = nil
  gNatDiscovery = nil

proc bandwidthUnitMultiplier(unit: string): int =
  case unit
  of "GiB": 1024 * 1024 * 1024
  of "MiB": 1024 * 1024
  else: 1024

proc parseBandwidth(value, unit: string): int =
  try:
    let n = parseFloat(value)
    if n <= 0: return 0
    int(n * float(bandwidthUnitMultiplier(unit)))
  except:
    0

proc buildConfig(cmd: BridgeCommand, privateTorrent = false): ClientConfig =
  checkIncomingSupport()
  let ports = boundPeerPorts()
  result = ClientConfig(
    downloadDir: (if cmd.downloadDir.len > 0: cmd.downloadDir else: gDownloadDir).expandTilde,
    listenPort: (if ports.tcp != 0: ports.tcp else: ports.udp),
    maxPeers: (try: parseInt(gMaxPeers) except ValueError: parseInt(LegacyLibraryDefaults.peers)),
    downloadBandwidth: parseBandwidth(gDownloadBandwidth, gDownloadBandwidthUnit),
    uploadBandwidth: parseBandwidth(gUploadBandwidth, gUploadBandwidthUnit),
    bandwidthPercent: (try: parseInt(gBandwidthPercent) except ValueError: parseInt(LegacyLibraryDefaults.percent)),
    enableDht: gDhtEnabled and not privateTorrent,
    enablePex: gPexEnabled and not privateTorrent,
    enableLsd: gLsdEnabled and not privateTorrent,
    enableUtp: gUtpEnabled and gSharedUtpMgr != nil,
    enableWebSeed: gWebSeedEnabled,
    enableTrackerScrape: gTrackerScrapeEnabled,
    enableHolepunch: gHolepunchEnabled and gUtpEnabled and gSharedUtpMgr != nil and not privateTorrent,
    encryptionMode: parseEncryptionMode(gEncryptionMode),
    maxRacersPerBlock: 3,
    raceSlowPeerSec: 5.0,
    enableOptimisticVerification: declared(optimisticBytes),
    optimisticMinAgreePeers: 2,
    optimisticMinAgreeBlocks: 3,
    sharedListener: gSharedListener,
    sharedUtpMgr: gSharedUtpMgr,
    sharedLsdSock: (if privateTorrent: nil else: gSharedLsdSock),
    sharedNatMgr: gNatMgr
  )
  when supportsIncomingControl:
    result.disableIncomingPeers = not gIncomingPeersEnabled
  if gStartupProfile.name.len > 0:
    result.downloadBandwidth = gStartupProfile.download * 1024
    result.uploadBandwidth = gStartupProfile.upload * 1024
    result.bandwidthPercent = 100
  result.applyProtocols(gProtocols)
  gNetwork.applyNetwork(result, sessionDir.expandTilde)
  when defined(torrentHolepunchFixture) and compiles(result.allowLocalMagnetPeers):
    # Only the isolated interoperability harness can dial a loopback x.pe.
    result.allowLocalMagnetPeers = result.route.bindAddress in ["127.0.0.1", "::1"] and
      not result.route.isProxied
  when compiles(result.sharedLsd):
    if result.enableLsd: result.sharedLsd = gLsdDispatcher
  result.applyConnectionRules(cmd.connections, cmd.policy, cmd.downloaded, cmd.uploaded)
  if privateTorrent:
    if cmd.kind == cmdAddTorrentMagnet:
      result.enableWebSeed = false
      when compiles(result.disableMagnetPeers): result.disableMagnetPeers = true
    when compiles(result.peerCacheDir): result.peerCacheDir = ""
    when declared(replaceTrackers):
      result.overrideTrackers = false
      result.trackerTiers = @[]
      result.enableTrackerExchange = false
  when supportsOriginals:
    result.seedSource = cmd.seedSource
  when declared(newFileCacheBudget):
    if gFileCacheBudget == nil:
      gFileCacheBudget = newFileCacheBudget(gPeerBudget.payloadCacheLimit)
    result.fileCacheBudget = gFileCacheBudget
  when declared(newDhtService):
    if result.enableDht:
      if gDht == nil:
        when declared(DhtFeatures):
          gDht = newDhtService(statePath = sessionDir.expandTilde / "dht.dat",
            route = gRoute, readOnly = result.dhtReadOnly, features = result.dhtFeatures)
        elif compiles(newDhtService(route = gRoute, readOnly = result.dhtReadOnly)):
          gDht = newDhtService(statePath = sessionDir.expandTilde / "dht.dat",
            route = gRoute, readOnly = result.dhtReadOnly)
        elif declared(NetworkRoute):
          gDht = newDhtService(statePath = sessionDir.expandTilde / "dht.dat", route = gRoute)
        else:
          gDht = newDhtService(statePath = sessionDir.expandTilde / "dht.dat")
      result.sharedDht = gDht
  when declared(newDownloadDestinations):
    if gDestinations == nil: gDestinations = newDownloadDestinations()
    result.sharedDestinations = gDestinations
  when compiles(result.expectedVolumeId):
    result.expectedVolumeId = cmd.volumeId
  when compiles(result.resumeDir):
    result.resumeDir = sessionDir.expandTilde / "Resume"
  when compiles(result.enableDiskPipeline):
    result.enableDiskPipeline = true
  when declared(newDiskResources):
    let profile {.cursor.} = gNetwork.profile
    if gSharedDisk == nil:
      gSharedDisk = profile.createSharedDisk()
    result.diskHashWorkers = profile.verifyWorkers
    result.sharedDisk = gSharedDisk

# ============================================================
# Console progress reporting
# ============================================================

proc snapshotTrackers(client: TorrentClient): seq[TrackerState] =
  # Snapshot the table under its own lock before collecting tracker URLs.
  var trackers: Table[string, TrackerRuntime]
  withSpinLock(client.trackerLock):
    trackers = client.trackerRuntime
  var urls: seq[string]
  var seen = initHashSet[string]()
  template addUrl(url: string) =
    if url.len > 0 and not seen.containsOrIncl(url):
      urls.add(url)
  addUrl(client.metainfo.announce)
  for tier in client.metainfo.announceList:
    for url in tier:
      addUrl(url)
  for url in trackers.keys:
    addUrl(url)
  for url in urls:
    let tr = trackers.getOrDefault(url, TrackerRuntime(seeders: -1, leechers: -1))
    # Keep both the original URL and any echoed credentials off the mailbox.
    result.add(TrackerState(
      origin: trackerOrigin(url),
      status: client.trackerStatus(url, tr.status, client.state in {csStopped, csStopping}),
      seeders: tr.seeders, leechers: tr.leechers, errorText: trackerErrorLabel(trackerProblem(tr))))

proc trackerLine(ts: TrackerState): string =
  result = "[TRACKER] " & ts.origin & " → " & ts.status
  if ts.seeders > 0 or ts.leechers > 0:
    result.add " (S:" & $ts.seeders & " L:" & $ts.leechers & ")"
  if ts.errorText.len > 0: result.add " err: " & ts.errorText

proc diskSummary(client: TorrentClient): string =
  ## Called on the transfer executor. Aligned v2 pieces and hybrid padding
  ## use the engine's exact payload byte counters.
  result = " " & client.metainfo.info.formatVersion
  when declared(wantedProgress):
    if client.pieceMgr != nil and client.wantedBytes < client.metainfo.info.totalLength:
      result.add &" Selected:{client.wantedProgress * 100:.1f}%"
  when declared(diskStats):
    let stats = client.diskStats()
    result.add " DiskQ:" & $stats.queueDepth & "/" & formatBytes(stats.queueBytes.float) &
      " Hash:" & formatRate(stats.hashBytesPerSec) & " Write:" & formatRate(stats.writeBytesPerSec) &
      " Read:" & formatRate(stats.readBytesPerSec)
  when declared(resumeStats):
    if client.storageMgr != nil:
      let scan = client.storageMgr.resumeStats()
      result.add " Resume:" & $scan.hits & " hits/" & $scan.misses & " misses" &
        " Skipped:" & formatBytes(scan.bytesSkipped.float) &
        " Hashed:" & formatBytes(scan.bytesHashed.float)
      when compiles(scan.fallbackReason):
        if scan.fallbackReason.len > 0: result.add " " & scan.fallbackReason

proc persistMetadata(client: TorrentClient): CpsFuture[bool] =
  let key = client.metainfo.info.magnetCacheKey
  let raw = client.rawInfoDict
  var layers = ""
  when declared(MagnetLink):
    layers = client.metainfo.rawPieceLayers
    if client.metainfo.info.metaVersion == 2 and
        (layers.len == 0 or not client.metainfo.info.layersComplete):
      return completedFuture(true)  # v1 fallback cannot reconstruct v2 layers
  let hints = client.metainfo.magnetHints
  spawnBlocking(proc(): bool {.gcsafe.} =
    cacheMagnetInfo(sessionDir.expandTilde, key, raw, layers, hints))

type PeerSummarySnapshot = object
  when declared(UploadSchedulingStats):
    upload: UploadSchedulingStats
  when declared(DhtPeerDials):
    dials: DhtPeerDials
    closures: seq[PeerRecord]
  when declared(HolepunchExchange):
    exchange: HolepunchExchange
    capable, punchedInbound, punchedOutbound: int

when declared(UploadSchedulingStats):
  proc uploadSummary(s: UploadSchedulingStats): string =
    # Counts describe the demand seen before this decision. Keep the
    # chosen target and successful transitions separate from those counts.
    if s.intervalSeconds <= 0: return ""
    " | upload interested=" & $s.interested & " granted=" & $s.granted &
      " sending=" & $s.sending & " pending=" & $s.pending & " idle=" & $s.idle &
      " waiting=" & $s.waiting & " untried=" & $s.untried & " returning=" & $s.returning &
      " deferred=" & $s.deferred &
      " payloadBps=" & $int64(s.payloadBytes.float / s.intervalSeconds) &
      " rateLimited=" & $s.rateLimited & " queuePressure=" & $s.queuePressure &
      " target=" & $s.target & " chokes=" & $s.chokes & " unchokes=" & $s.unchokes &
      " probing=" & $s.probing

when declared(HolepunchExchange):
  proc countRoute(s: var PeerSummarySnapshot, p: PeerConn) =
    if p.extensions.supportsExtension("ut_holepunch"): inc s.capable
    if p.transport == ptUtp and p.livePeerSource == srcHolepunch:
      if p.inbound: inc s.punchedInbound
      else: inc s.punchedOutbound

  proc holepunchSummary(s: PeerSummarySnapshot): string =
    let e = s.exchange
    " | BEP55 capable=" & $s.capable & " queued=" & $e.requests &
      " connects=" & $e.connects & " declined=" & $e.declines &
      " invitations=" & $e.invitations & " directWins=" & $e.directWins &
      " activeInbound=" & $s.punchedInbound & " activeOutbound=" & $s.punchedOutbound &
      " | DHT unhinted=" & $e.probes & " connects=" & $e.probeConnects &
      " declined=" & $e.probeDeclines & " handshakes=" & $e.probeSuccesses

when declared(DhtPeerDials):
  proc peerSummary(dials: DhtPeerDials, events: seq[PeerRecord]): string =
    # Emit only locally defined categories. Neither endpoints nor raw
    # transport errors belong in the aggregate report.
    result = "DHT handshakes=" & $dials.handshakes & " attempts=" & $dials.attempts
    var counts = initOrderedTable[string, int]()
    for event in events:
      if event.phase.len == 0: continue
      let kind = peerClosureKind(event.detail)
      let key = event.source & "/" & event.transport & "/" & event.phase & "/" & kind
      counts[key] = counts.getOrDefault(key) + 1
    if counts.len > 0:
      result.add " | recent closures"
      for key, count in counts: result.add " " & key & "=" & $count

proc drainClientEvents(torrentId: int, client: TorrentClient, unresolved = false): CpsVoidFuture {.cps.} =
  log "[DRAIN] Started draining events for torrent " & $torrentId
  var awaitingMetadata = unresolved or client.metadataExchange != nil
  var publishedSource = false
  var lastPeerSummary: string
  # The client may finish before the drain is scheduled. Consume the final
  # error and stopped events even if the state has already changed.
  while true:
    let evt = await client.events.recv()
    if (awaitingMetadata or (client.exactSourceResolved and not publishedSource)) and
        evt.kind in {cekStarted, cekProgress, cekStopped} and
        client.metadataExchange == nil and client.pieceMgr != nil and client.rawInfoDict.len > 0:
      awaitingMetadata = false
      publishedSource = true
      let cached = await persistMetadata(client)
      if not cached: log "[CACHE] Could not store magnet metadata"
    case evt.kind
    of cekStarted:
      pushEvent(UiEvent(kind: uiTorrentStarted, torrentId: torrentId))
    of cekPieceVerified, cekPieceStateChanged:
      discard  # Only periodic progress samples are displayed.
    of cekProgress:
      gPeerBudget.refreshPeerLimits()
      # Collect only the counters printed by the CLI. Keep this independent
      # of the total file and piece counts, even on a large torrent.
      var sample = UiEvent(kind: uiProgress, torrentId: torrentId,
        floatParam: evt.downloadRate, floatParam2: evt.uploadRate)
      var diagnostics: PeerSummarySnapshot
      await lock(client.mtx)
      try:
        when declared(DhtPeerDials):
          if gPeerStats:
            diagnostics.dials = client.dhtDials
            diagnostics.closures = client.recentPeerEvents()
            when declared(uploadScheduling):
              diagnostics.upload = client.uploadScheduling()
            when declared(HolepunchExchange):
              diagnostics.exchange = client.hp.exchange
        if client.pieceMgr != nil:
          sample.floatParam3 = client.pieceMgr.downloaded.float
          sample.floatParam4 = client.pieceMgr.uploaded.float
          sample.floatParam5 = client.pieceMgr.progress
        sample.text2 = client.metainfo.info.name
        sample.protocolHolepunchAttempts = client.hp.attempts
        sample.protocolHolepunchSuccesses = client.hp.successes
        for p in client.activePeers:
          when declared(HolepunchExchange):
            if gPeerStats: diagnostics.countRoute(p)
          if p.transport == ptUtp: inc sample.protocolUtpPeers
          elif p.transport == ptWebRtc: inc sample.protocolWebTorrentPeers
          else: inc sample.protocolTcpPeers
        sample.intParam2 = sample.protocolUtpPeers + sample.protocolTcpPeers + sample.protocolWebTorrentPeers
      finally:
        unlock(client.mtx)
      when declared(DhtPeerDials):
        if gPeerStats:
          var summary: string = peerSummary(diagnostics.dials, diagnostics.closures)
          when declared(HolepunchExchange):
            summary.add(holepunchSummary(diagnostics))
          when declared(UploadSchedulingStats):
            summary.add(uploadSummary(diagnostics.upload))
          if summary != lastPeerSummary:
            lastPeerSummary = summary
            log "[PEERS " & $torrentId & "] " & summary
      sample.text = $client.dhtNodeCount
      sample.diskSummary = diskSummary(client)
      sample.trackerSnapshot = snapshotTrackers(client)
      pushEvent(move sample)
    of cekPeerConnected:
      pushEvent(UiEvent(kind: uiPeerConnected, torrentId: torrentId,
                        text: evt.peerAddr))
    of cekPeerDisconnected:
      pushEvent(UiEvent(kind: uiPeerDisconnected, torrentId: torrentId,
                        text: evt.peerAddr))
    of cekCompleted:
      pushEvent(UiEvent(kind: uiCompleted, torrentId: torrentId))
    of cekError:
      pushEvent(UiEvent(kind: uiError, torrentId: torrentId,
                        text: evt.errMsg))
    of cekInfo:
      pushEvent(UiEvent(kind: uiInfo, torrentId: torrentId,
                        text: evt.errMsg))
    of cekStopped:
      pushEvent(UiEvent(kind: uiStopped, torrentId: torrentId))
      break
    of cekTrackerResponse:
      pushEvent(UiEvent(kind: uiTrackerResponse, torrentId: torrentId,
                        intParam: evt.seeders, intParam2: evt.leechers))
    else:
      discard  # No metadata-only previews in the debug runner.
    if gPauseAfterDownload and client.finishedDownload(evt.kind):
      client.stop()

# ============================================================
# Start client (same logic as bridge)
# ============================================================

type PreparedSource = ref object
  meta: ref TorrentMetainfo
  magnet: typeof(parseCliMagnet(""))

proc prepareSource(cmd: BridgeCommand): PreparedSource {.gcsafe.} =
  new(result)
  if cmd.kind == cmdAddTorrentMagnet:
    result.magnet = parseCliMagnet(cmd.text)
    when declared(MagnetLink):
      result.meta = loadMagnetInfo(sessionDir.expandTilde, result.magnet)
    else:
      result.meta = loadMagnetInfo(sessionDir.expandTilde,
        result.magnet.infoHash, result.magnet.trackers)
  else:
    new(result.meta)
    when compiles((proc() {.gcsafe.} = discard parseTorrent(""))):
      result.meta[] = parseTorrent(readFile(cmd.text))
    else:
      # The published bencode parser lacks a gcsafe forward declaration.
      {.cast(gcsafe).}: result.meta[] = parseTorrent(readFile(cmd.text))
  let key = if result.meta != nil: result.meta.info.magnetCacheKey else: result.magnet.cliMagnetKey
  if cmd.expectedHash.len > 0 and cmpIgnoreCase(cmd.expectedHash, key) != 0:
    raise newException(ValueError, "Source no longer matches the saved info hash")

proc watchClient(id: int, tc: TorrentClient, running: CpsVoidFuture, unresolved: bool): CpsVoidFuture {.cps.} =
  # Drain errors and the terminal event before releasing the runtime.
  let drain = drainClientEvents(id, tc, unresolved)
  await waitAll([running])
  if running.hasError:
    gRuntimeFailed.store(true, moRelease)
    if tc.state != csStopped:
      # Older clients can fail during setup without publishing either event.
      discard tc.events.trySend(ClientEvent(kind: cekError, errMsg: running.getError().msg))
      discard tc.events.trySend(ClientEvent(kind: cekStopped))
  await drain
  gPeerBudget.releaseTransfer(tc)

proc loadSource(cmd: BridgeCommand): CpsFuture[PreparedSource] =
  # Capture one command, independent of the command processor's next batch.
  spawnBlocking(proc(): PreparedSource {.gcsafe.} = prepareSource(cmd))

proc privateSource(cmd: BridgeCommand, source: PreparedSource): bool =
  # Complete this check before opening sockets or attaching shared discovery.
  if cmd.kind == cmdAddTorrentMagnet:
    let magnet = source.magnet
    if not cmd.originalPrivateMagnet:
      var known = gPrivateKeys.excludes(magnet.infoHash)
      when declared(MagnetLink):
        known = known or gPrivateKeys.excludes(magnet.infoHashV2.truncated)
      if known:
        raise newException(ValueError, "Private torrent. Resume its original saved source.")
    elif source.meta == nil:
      if magnet.trackers.len == 0:
        raise newException(ValueError, "Private magnet has no original tracker. Restore the .torrent file.")
      when declared(NetworkRoute):
        if gRoute.isProxied:
          var usable = false
          for tracker in magnet.trackers:
            try:
              let url = parseUri(tracker)
              if url.scheme.toLowerAscii in ["http", "https"] and url.hostname.len > 0:
                usable = true
                break
            except ValueError: discard
          if not usable:
            raise newException(ValueError, "The original trackers cannot use this proxy.")
      return true
  if source.meta != nil and source.meta.info.isPrivate:
    let info {.cursor.} = source.meta.info
    var v1, v2: string
    when declared(MagnetLink):
      if info.hasV1: v1 = bytesToHex(info.infoHashV1)
      v2 = bytesToHex(info.infoHashV2)
    gPrivateKeys.excludePrivate(info.magnetCacheKey, v1, v2)
    return true

proc discoveryClient(cmd: BridgeCommand, source: PreparedSource, config: ClientConfig): TorrentClient =
  let magnet = source.magnet
  when declared(MagnetLink):
    var link = magnet
    when compiles(link.peerHints):
      if cmd.originalPrivateMagnet: link.peerHints = @[]
    result = newMagnetClient(link, config)
  else:
    result = newMagnetClient(magnet.infoHash, magnet.trackers, magnet.displayName,
                             config, magnet.selectedFiles)
  if cmd.originalPrivateMagnet:
    result.isPrivate = true
    result.metainfo.info.isPrivate = true

proc activateTransfer(cmd: BridgeCommand, source: PreparedSource) =
  let magnet = source.magnet
  let hash = if source.meta != nil: source.meta.info.infoHash else: magnet.infoHash
  var alternate = hash
  when declared(alternateInfoHash):
    if source.meta != nil: alternate = source.meta.info.alternateInfoHash
    elif magnet.infoHashV2 != default(Hash256): alternate = magnet.infoHashV2.truncated
  for active in gClients.values:
    if active.state == csStopped: continue
    var other = active.metainfo.info.infoHash
    when declared(alternateInfoHash): other = active.metainfo.info.alternateInfoHash
    if active.metainfo.info.infoHash in [hash, alternate] or other in [hash, alternate]:
      raise newException(ValueError, "Torrent already active: " & bytesToHex(hash))
  let privateTorrent = cmd.privateSource(source)
  ensureSharedResources(privateTorrent)
  let config = buildConfig(cmd, privateTorrent)
  var priorities = cmd.priorities
  var tc: TorrentClient
  if source.meta != nil:
    tc = newTorrentClient(source.meta[], config)
    if cmd.kind == cmdAddTorrentMagnet:
      when declared(setMagnetPeers): tc.setMagnetPeers(magnet.peerHints)
      tc.setMagnetSources(magnet)
      log "[CACHE] Verified metadata for " & magnet.cliMagnetKey
      if priorities.len == 0 and magnet.selectedFiles.len > 0:
        priorities = newSeq[string](source.meta.info.files.len)
        for pr in priorities.mitems: pr = "skip"
        for index in magnet.selectedFiles:
          if index in 0 ..< priorities.len: priorities[index] = "normal"
  else:
    tc = cmd.discoveryClient(source, config)
  when declared(configureFiles):
    tc.configureFiles(priorities)
  else:
    if priorities.len > 0: tc.selectedFiles.clear()
    for i, pr in priorities:
      discard tc.setFilePriority(i, pr)
  if gSharedBandwidthLimiter == nil:
    gSharedBandwidthLimiter = tc.bandwidthLimiter
  when declared(newTransferLimiter):
    let rates = cmd.policy.activeRates
    tc.bandwidthLimiter = newTransferLimiter(gSharedBandwidthLimiter,
      uploadBps = rates.upload * 1024, downloadBps = rates.download * 1024,
      weight = cmd.policy.transferWeight)
  else:
    tc.bandwidthLimiter = gSharedBandwidthLimiter

  let info {.cursor.} = tc.metainfo.info
  let ready = UiEvent(kind: uiClientReady, torrentId: cmd.intParam,
    text2: info.name, text3: info.magnetCacheKey,
    floatParam: info.totalLength.float, intParam: info.pieceCount,
    intParam2: snapshotTrackers(tc).len)
  let requested = if cmd.policy.connectionLimit > 0: cmd.policy.connectionLimit else: config.maxPeers
  gPeerBudget.registerTransfer(tc, cmd.policy.connectionLimit)
  if tc.config.maxPeers < requested:
    log "[NETWORK] Runtime peer limit for " & $cmd.intParam & " is " &
      $tc.config.maxPeers & " (requested " & $requested & ")"
  let unresolved = tc.metadataExchange != nil
  let running = tc.start()
  gClients[cmd.intParam] = tc
  pushEvent(ready)
  gClientRuns.add(watchClient(cmd.intParam, tc, running, unresolved))

# ============================================================
# Command processor (event loop thread)
# ============================================================

proc armCommands(wake: AsyncEvent) =
  getEventLoop().registerRead(gCmdPipeRead, proc() =
    drainCommandNotifyPipe()
    wake.set()
  )

proc commandProcessor(): CpsVoidFuture {.cps.} =
  gClosingNetwork = false
  let wake = newAsyncEvent()
  if gCmdPipeRead >= 0: armCommands(wake)
  log "[CMD] Ready, waiting for commands..."
  while true:
    wake.clear()
    let commands = gCommandQueue.drainAll()
    if commands.len == 0:
      if gCmdPipeRead < 0:
        await cpsSleep(100)
      else:
        await wake.wait()
      continue
    for cmd in commands:
      case cmd.kind
      of cmdAddTorrentFile, cmdAddTorrentMagnet:
        if gInterrupted != 0: continue
        try:
          # Preserve mailbox order across slow reads and duplicate checks.
          let source = await loadSource(cmd)
          if gInterrupted == 0: activateTransfer(cmd, source)
        except CatchableError as e:
          pushEvent(UiEvent(kind: uiClientError, torrentId: cmd.intParam, text: e.msg))
      of cmdShutdown:
        log "[CMD] Shutdown"
        await stopLiveTransfers()
        return

proc eventLoopMain() {.thread.} =
  {.cast(gcsafe).}:
    # One owner for the client table and incoming streams. Blocking jobs
    # (file scans, hashing) still run on the separate blocking pool.
    let loop = initMtRuntime(numWorkers = 1,
      numBlockingThreads = gNetwork.profile.verifyWorkers + gNetwork.profile.writeWorkers)
    try:
      let commands = commandProcessor()
      runCps(commands)
      commands.read()
    except CatchableError as e:
      log "[EVENT LOOP] " & e.msg
      gRuntimeFailed.store(true, moRelease)
      try:
        let stopping = stopLiveTransfers()
        runCps(stopping)
        stopping.read()
      except CatchableError as stopError:
        log "[EVENT LOOP] Shutdown failed: " & stopError.msg
    finally:
      shutdownMtRuntime(loop)
      gShutdownComplete.store(true, moRelease)

# The POSIX handler only stores a flag. The main thread logs and enqueues
# shutdown during its normal polling pass, outside signal context.
proc interruptLive() {.noconv, raises: [], gcsafe, stackTrace: off, lineTrace: off.} =
  gInterrupted = 1

proc requestShutdown(): bool =
  result = gCommandQueue.send(BridgeCommand(kind: cmdShutdown))
  if result: notifyEventLoop()

# ============================================================
# Main thread: poll events and print status
# ============================================================

const usage = """Usage:
  cli_debug                              Run an in-memory offline smoke test
  cli_debug --offline [SOURCE]           Inspect a .torrent file or magnet URI
  cli_debug SOURCE [--dl DIR]            Start the given file or magnet live
  cli_debug --check-router               Check router discovery without requesting mappings
  cli_debug --session                    Resume active GUI files, magnets and read-only seeds
                                         Pauses and limits are sampled once at launch.

Options for SOURCE or --session apply only to this run
  --bind-interface NAME   --bind-address IP
  --proxy http|socks5     --proxy-host HOST   --proxy-port PORT
  --proxy-user USER       Read the password from CPS_TORRENT_PROXY_PASSWORD
  --blocklist FILE        Local IP deny list, required to load before starting
  --locations FILE        Local CSV with network,country,provider
  --persist-peers         Remember public peers, off by default and with proxies
  --no-persist-peers      Disable saved peer history for this run
  --dht-read-only         Lookups only when DHT is enabled
  --peer-stats            DHT and holepunch outcomes, recent closures by source and stage
  --upload-policy reciprocal|round-robin|fastest
  --upload-slots 0..64         Per torrent (0 = automatic, 4 = classic)
  --disk-cache-mib 0..512  --disk-pending-mib 1..1024
  --verify-workers 1..8    --write-workers 1..4

Single SOURCE only
  --connection-limit N    Maximum peers, 0 follows the app setting
  --super-seed            Enable super-seeding
  --share-mode            Aim for an upload ratio of 3 by default
  --share-target N        Share mode target, 2..10000 or 0 for the default
  --ban IP                Block a numeric peer address, repeatable
  --tracker-exchange      Exchange trackers on verified public torrents
  --tracker URL           Replace public trackers, repeat for additional tiers
  --no-trackers           Disable public torrent trackers"""

proc runOffline(path: string) =
  # Never consult the session or cache, open a listener or start a client.
  if path.isMagnet:
    let magnet = parseCliMagnet(path)
    var version = "v1"
    when declared(MagnetLink):
      if magnet.infoHashV2 != default(Hash256):
        version = if magnet.hasV1: "hybrid" else: "v2"
    echo "[OFFLINE] Magnet  hash=", magnet.cliMagnetKey,
      "  trackers=", magnet.trackers.len, "  selected=", magnet.selectedFiles.len, "  format=", version
    return
  if path.len > 0:
    let meta = parseTorrentFile(path)
    echo "[OFFLINE] ", meta.info.name, "  ", formatBytes(meta.info.totalLength.float),
      "  files=", meta.info.files.len, "  pieces=", meta.info.pieceCount,
      "  hash=", meta.info.magnetCacheKey, "  format=", meta.info.formatVersion
    return

  # Simulate a delayed progress sample and shutdown through the real drain.
  # The peer count from the queued event is deliberately out of date.
  var meta = parseTorrent("d4:infod6:lengthi4e4:name4:demo12:piece lengthi4e6:pieces20:" &
    repeat('x', 20) & "ee")
  meta.announce = "http://127.0.0.1/announce"
  let tc = newTorrentClient(meta, ClientConfig())
  tc.trackerRuntime[meta.announce] = TrackerRuntime(url: meta.announce, status: "ok", seeders: 3)
  initMailbox[UiEvent](gEventQueue)
  doAssert tc.events.trySend(ClientEvent(kind: cekProgress, peerCount: 1,
    downloadRate: 1024, uploadRate: 256))
  doAssert tc.events.trySend(ClientEvent(kind: cekStopped))
  tc.state = csStopped
  runCps(drainClientEvents(0, tc))
  let events = gEventQueue.drainAll()
  doAssert events.len == 2 and events[0].kind == uiProgress and events[1].kind == uiStopped
  let sample = events[0]
  doAssert sample.intParam2 == sample.protocolUtpPeers + sample.protocolTcpPeers + sample.protocolWebTorrentPeers
  doAssert sample.intParam2 == 0 and sample.text2 == meta.info.name
  doAssert sample.floatParam == 1024 and sample.floatParam2 == 256
  doAssert sample.trackerSnapshot.len == 1 and sample.trackerSnapshot[0].seeders == 3
  doAssert sample.diskSummary.startsWith(" v1")
  echo "[OFFLINE] PASS: progress snapshot, peer counts and shutdown"

proc main() =
  let args = commandLineParams()
  if args.len == 0 or args[0] == "--offline":
    if args.len > 2 or (args.len == 2 and (args[1].len == 0 or args[1].startsWith("-"))):
      quit(usage, QuitFailure)
    try:
      runOffline(if args.len == 2: args[1] else: "")
    except CatchableError as e:
      quit("[OFFLINE] " & e.msg, QuitFailure)
    return
  if args.len == 1 and args[0] in ["-h", "--help"]:
    echo usage
    return
  if args[0] == "--check-router":
    if args.len != 1: quit(usage, QuitFailure)
    let mgr = newNatManager()
    echo runCps(checkRouter(mgr))
    if mgr.protocol == npNone: quit(QuitFailure)
    return
  var outputDir = ""
  var firstOption = 1
  if args[0] != "--session":
    if args[0].startsWith("-"): quit(usage, QuitFailure)
    if args.len >= 2 and args[1] == "--dl":
      if args.len < 3 or args[2].len == 0: quit(usage, QuitFailure)
      outputDir = args[2]
      firstOption = 3
    if not args[0].isMagnet and not fileExists(args[0]):
      quit("Error: file not found: " & args[0], QuitFailure)

  gPeerBudget.descriptorLimit = ensureTorrentDescriptors()
  var torrentsToStart: seq[BridgeCommand]
  try:
    let session = loadSettings()
    let originalPrivate = rememberPrivateSources(session, args[0])
    let sessionMode = args[0] == "--session"
    let overrides = configureTransport(session, args[firstOption ..< args.len], sessionMode)
    if sessionMode:
      torrentsToStart = sessionTransfers(session)
    else:
      var source = transferCommand(args[0], outputDir)
      source.originalPrivateMagnet = originalPrivate
      source.policy = overrides.policy
      source.connections = overrides.connections
      torrentsToStart.add(move source)
  except CatchableError as err:
    quit("[NETWORK] " & err.msg, QuitFailure)
  echo "=== Swell CLI Debug Runner ==="
  echo "  Session: " & sessionFile.expandTilde
  let logPath = getEnv("CPS_TORRENT_CLI_LOG", cliLogPath)
  if logPath.len > 0 and gLogFile.open(logPath, fmAppend):
    echo "  Log: " & logPath
  echo ""

  # Initialize mailboxes and pipes
  initMailbox[UiEvent](gEventQueue)
  initMailbox[BridgeCommand](gCommandQueue)
  gShutdownComplete.store(false, moRelaxed)
  gDroppedEventCount.store(0'u64, moRelaxed)
  gDroppedCommandCount.store(0'u64, moRelaxed)
  if torrentsToStart.len == 0:
    if gLogFile != nil: gLogFile.close()
    if gRuntimeFailed.load(moAcquire): quit(QuitFailure)
    echo "No active torrents or magnets to start."
    return

  echo "Starting " & $torrentsToStart.len & " torrent(s)..."
  echo "Press Ctrl+C to stop."
  echo ""

  # The offline modes never install a signal handler or create a listener.
  openCommandPipe()
  setControlCHook(interruptLive)
  var elThread: Thread[void]
  createThread(elThread, eventLoopMain)

  # Enqueue commands to start torrents (same as GUI's loadSession)
  var remaining = 0
  var startFailed = false
  for t in torrentsToStart:
    if enqueueCommand(t):
      inc remaining
    else:
      startFailed = true
      log "[MAIN] Transfer queue is full"

  # Track state per torrent
  type TorrentInfo = object
    name: string
    progress: float
    dlRate: float
    ulRate: float
    downloaded: float
    uploaded: float
    peers: int
    dhtNodes: int
    utpPeers: int
    webTorrentPeers: int
    tcpPeers: int
    holepunchAttempts: int
    holepunchSuccesses: int
    trackerStates: seq[TrackerState]
    diskSummary: string

  var torrentInfo: Table[int, TorrentInfo]
  var lastPrintTime = 0.0

  var stopping = false
  while not gShutdownComplete.load(moAcquire):
    if not stopping and (gInterrupted != 0 or remaining == 0):
      stopping = requestShutdown()
    let events = gEventQueue.drainAll()
    for i in 0 ..< events.len:
      let evt = events[i]
      case evt.kind
      of uiClientReady:
        torrentInfo[evt.torrentId] = TorrentInfo(name: evt.text2)
        log "[UI] Ready: " & evt.text2 & " hash=" & evt.text3 &
          " size=" & formatBytes(evt.floatParam) &
          " pieces=" & $evt.intParam &
          " trackers=" & $evt.intParam2

      of uiClientError:
        dec remaining
        startFailed = true
        log "[UI] ERROR: " & evt.text

      of uiTorrentStarted:
        log "[UI] Started torrent " & $evt.torrentId

      of uiPieceVerified:
        discard  # too noisy

      of uiProgress:
        if evt.torrentId in torrentInfo:
          var info = torrentInfo[evt.torrentId]
          info.dlRate = evt.floatParam
          info.ulRate = evt.floatParam2
          info.downloaded = evt.floatParam3
          info.uploaded = evt.floatParam4
          info.progress = evt.floatParam5
          info.diskSummary = evt.diskSummary
          info.peers = evt.intParam2
          info.dhtNodes = (try: parseInt(evt.text) except: 0)
          info.utpPeers = evt.protocolUtpPeers
          info.webTorrentPeers = evt.protocolWebTorrentPeers
          info.tcpPeers = evt.protocolTcpPeers
          info.holepunchAttempts = evt.protocolHolepunchAttempts
          info.holepunchSuccesses = evt.protocolHolepunchSuccesses
          if evt.text2.len > 0 and evt.text2 != "unknown":
            info.name = evt.text2

          # Check tracker state changes
          if evt.trackerSnapshot.len > 0:
            var changed = evt.trackerSnapshot.len != info.trackerStates.len
            if not changed:
              for j in 0 ..< evt.trackerSnapshot.len:
                if evt.trackerSnapshot[j].origin != info.trackerStates[j].origin or
                   evt.trackerSnapshot[j].status != info.trackerStates[j].status or
                   evt.trackerSnapshot[j].errorText != info.trackerStates[j].errorText:
                  changed = true
                  break
            if changed:
              info.trackerStates = evt.trackerSnapshot
              for ts in info.trackerStates: log trackerLine(ts)

          torrentInfo[evt.torrentId] = info

      of uiPeerConnected:
        log "[UI] Peer+: " & evt.text

      of uiPeerDisconnected:
        log "[UI] Peer-: " & evt.text

      of uiCompleted:
        log "[UI] COMPLETED torrent " & $evt.torrentId

      of uiError:
        log "[UI] Error: " & evt.text

      of uiInfo:
        log "[UI] Info: " & evt.text

      of uiStopped:
        torrentInfo.del(evt.torrentId)
        dec remaining
        log "[UI] Stopped torrent " & $evt.torrentId

      of uiTrackerResponse:
        log "[UI] Tracker: seeders=" & $evt.intParam & " leechers=" & $evt.intParam2

    # Periodic summary
    let now = epochTime()
    if now - lastPrintTime >= 2.0 and torrentInfo.len > 0:
      lastPrintTime = now
      for tid, info in torrentInfo:
        if info.progress > 0 or info.dlRate > 0 or info.peers > 0:
          log &"[STATUS] [{info.name}] {info.progress * 100:.1f}% " &
            &"DL:{formatRate(info.dlRate)} UL:{formatRate(info.ulRate)} " &
            &"Down:{formatBytes(info.downloaded)} Up:{formatBytes(info.uploaded)} " &
            &"Peers:{info.peers} (uTP:{info.utpPeers} TCP:{info.tcpPeers} WebRTC:{info.webTorrentPeers}) DHT:{info.dhtNodes}" &
            (if info.holepunchAttempts > 0: &" HP:{info.holepunchSuccesses}/{info.holepunchAttempts}" else: "") &
            info.diskSummary

    sleep(50)

  joinThread(elThread)
  when declared(unsetControlCHook): unsetControlCHook()
  closeCommandPipe()
  let dropped = gDroppedEventCount.load(moRelaxed)
  if dropped > 0:
    log "[MAIN] WARNING: " & $dropped & " events dropped"
  log "[MAIN] Done."
  if gLogFile != nil: gLogFile.close()
  if startFailed or gRuntimeFailed.load(moAcquire): quit(QuitFailure)

when isMainModule and not defined(testCliListeners):
  main()
