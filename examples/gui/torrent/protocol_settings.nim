## Settings shared by the library, the session and the network worker.
## Only the three seeding and sharing modes can be overridden per transfer.
import std/[json, strutils]
import cps/bittorrent/[client, peer]
import ./transfer_policy

type ProtocolPreferences* = object
  superSeedingDefault*, shareModeDefault*, trackerExchangeDefault*: bool
  shareTargetDefault*: string
  magnetPeersEnabled*, httpSeedsEnabled*, urlSeedsEnabled*: bool
  trackerIpHintsEnabled*, trackerUrlDataEnabled*: bool
  dhtScrapeEnabled*, dhtItemsEnabled*, dhtSampleRepliesEnabled*: bool
  optimisticVerificationEnabled*, blockRacingEnabled*: bool
  webTorrentEnabled*: bool

proc webTorrentSupported*(): bool =
  when declared(webTorrentAvailable): webTorrentAvailable()
  else: false

proc defaultProtocols*(): ProtocolPreferences =
  ProtocolPreferences(shareTargetDefault: "3", magnetPeersEnabled: true,
    httpSeedsEnabled: true, urlSeedsEnabled: true, trackerIpHintsEnabled: true,
    trackerUrlDataEnabled: true, dhtScrapeEnabled: true, dhtItemsEnabled: true,
    dhtSampleRepliesEnabled: true, optimisticVerificationEnabled: true,
    blockRacingEnabled: true, webTorrentEnabled: webTorrentSupported())

func target(p: ProtocolPreferences): int =
  try:
    let n = parseInt(p.shareTargetDefault.strip)
    if n in 2..10000: return n
  except ValueError: discard
  3

proc loadProtocols*(s: JsonNode): ProtocolPreferences =
  result = defaultProtocols()
  if s == nil or s.kind != JObject: return
  for key, value in fieldPairs(result):
    when value is bool: value = s{key}.getBool(value)
    else: value = s{key}.getStr(value)
  result.shareTargetDefault = $result.target

proc protocolChanges*(old, fresh: JsonNode): bool =
  ## Compare only the settings frozen into a session or running peer connection.
  for key in ["listenPort", "dhtEnabled", "pexEnabled", "lsdEnabled", "utpEnabled",
              "webSeedEnabled", "trackerScrapeEnabled", "holepunchEnabled", "encryptionMode"]:
    if old{key} != fresh{key}: return true
  old.loadProtocols != fresh.loadProtocols

func applyModes*(policy: TransferPolicy, p: ProtocolPreferences, isPrivate: bool): TransferPolicy =
  result = policy
  if not policy.customProtocols:
    result.superSeeding = p.superSeedingDefault
    result.shareMode = p.shareModeDefault
    result.shareTarget = p.target
    result.trackerExchange = p.trackerExchangeDefault
  if isPrivate: result.trackerExchange = false

proc applyProtocols*(cfg: var ClientConfig, p: ProtocolPreferences) =
  when compiles(cfg.enableWebTorrent):
    cfg.enableWebTorrent = p.webTorrentEnabled and webTorrentSupported()
    when compiles(cfg.webTorrentIceServers):
      if cfg.enableWebTorrent: cfg.webTorrentIceServers = defaultConfig().webTorrentIceServers
  cfg.enableRacing = p.blockRacingEnabled
  cfg.enableOptimisticVerification = cfg.enableOptimisticVerification and p.optimisticVerificationEnabled
  when compiles(cfg.disableMagnetPeers):
    cfg.disableMagnetPeers = not p.magnetPeersEnabled
    cfg.disableHttpSeeds = not p.httpSeedsEnabled
    cfg.disableUrlSeeds = not p.urlSeedsEnabled
    cfg.disableTrackerIpHints = not p.trackerIpHintsEnabled
    cfg.disableTrackerUrlData = not p.trackerUrlDataEnabled
  when declared(DhtFeatures):
    cfg.dhtFeatures = DhtFeatures(disableScrape: not p.dhtScrapeEnabled,
      disableItems: not p.dhtItemsEnabled, disableSampleReplies: not p.dhtSampleRepliesEnabled)

func peerTransportLabel*(transport: TransportKind): string =
  when declared(ptWebRtc):
    if transport == ptWebRtc: return "WebRTC"
  if transport == ptUtp: "uTP" else: "TCP"

func peerEncryptionLabel*(transport: TransportKind, mse: bool): string =
  # WebRTC encrypts the data channel independently of BitTorrent MSE.
  when declared(ptWebRtc):
    if transport == ptWebRtc: return if mse: "DTLS + MSE · RC4" else: "DTLS"
  if mse: "MSE · RC4" else: "Plaintext"
