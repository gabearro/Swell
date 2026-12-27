## One check per Add sheet generation, independent of file-list delivery.
## Only aggregate counts cross the bridge. No tracker URL, peer or passkey
## belongs in a preview result or error message.
from cps/bittorrent/tracker import scrape, requiresTrackerUrlData
from cps/bittorrent/tracker_exchange import validTrackerUrl, isWebSocketTracker
from cps/bittorrent/magnet_sources import sourceTrackerOnly
from cps/bittorrent/merkle import truncated
from cps/bittorrent/dht import DhtScrape

const
  MaxPreviewTrackers = 6
  PreviewTrackerMs = 4500

type
  SwarmPreview = ref object
    source: string
    generation: int
    stopped, running: CpsVoidFuture
    exclusions: DhtExclusions
    primary, alternate: array[20, byte]
    trackerReplies, trackerSeeds, trackerPeers: int
    dhtReplies, dhtSeeds, dhtPeers, observed: int

proc blocked(check: SwarmPreview): bool =
  check.exclusions.excludes(check.primary) or check.exclusions.excludes(check.alternate)

proc publishSwarm(check: SwarmPreview, state: string) =
  if check.stopped.finished or gClosingNetwork: return
  var summary: JsonNode
  if state == "private" or check.blocked:
    summary = %*{"state": "private"}
  else:
    summary = %*{"state": state,
      "trackerReplies": check.trackerReplies, "trackerSeeds": check.trackerSeeds,
      "trackerPeers": check.trackerPeers, "dhtReplies": check.dhtReplies,
      "dhtSeeds": check.dhtSeeds, "dhtPeers": check.dhtPeers, "observed": check.observed}
  pushEvent(UiEvent(kind: uiSwarm, torrentId: -1, metadataGeneration: check.generation,
                    text: check.source, text2: $summary))

proc stop(check: SwarmPreview) =
  if check != nil and not check.stopped.finished: check.stopped.complete()

proc previewTrackers(meta: TorrentMetainfo, cfg: ClientConfig): seq[string] =
  if not cfg.enableTrackerScrape: return
  var seen: HashSet[string]
  var examined = 0
  proc offer(url: string, urls: var seq[string]) =
    inc examined
    if not validTrackerUrl(url) or url.isWebSocketTracker: return
    if url.startsWith("udp://"):
      if cfg.route.isProxied or (cfg.disableTrackerUrlData and requiresTrackerUrlData(url)): return
    elif "announce" notin parseUri(url).path: return
    if cfg.route.isProxied and meta.sourceTrackerOnly(url): return
    if not seen.containsOrIncl(normalizedTrackerUrl(url)): urls.add(url)
  # Respect tier order and put a bound on both work and network fan-out.
  if meta.announceList.len == 0:
    if meta.announce.len > 0: offer(meta.announce, result)
  else:
    for tier in meta.announceList:
      for url in tier:
        offer(url, result)
        if result.len >= MaxPreviewTrackers or examined >= 128: return

proc takeTrackerReply(check: SwarmPreview, seeds, peers: int): bool =
  # Keep a whole reply. Adding independent tracker populations (or picking
  # the biggest column from each) can count one participant many times.
  if seeds notin 0 .. high(uint32).int or peers notin 0 .. high(uint32).int: return
  if check.trackerReplies == 0 or seeds + peers > check.trackerSeeds + check.trackerPeers or
      (seeds + peers == check.trackerSeeds + check.trackerPeers and seeds > check.trackerSeeds):
    check.trackerSeeds = seeds
    check.trackerPeers = peers
  inc check.trackerReplies
  true

when declared(scrapeDhtSwarm):
  proc checkPreviewTracker(check: SwarmPreview, url: string, hash: array[20, byte],
                           route: NetworkRoute): CpsVoidFuture {.cps.} =
    if check.stopped.finished or check.blocked: return
    try:
      # Explicit loopback binding is used for isolated local fixtures.
      # Never substitute local resolution for the user's proxy.
      let local = route.bindAddress in ["127.0.0.1", "::1"] and
        parseUri(url).hostname == route.bindAddress
      let job = scrape(url, hash, route, publicEndpointsOnly = not local and not route.isProxied)
      await waitAllOrSignal([job], PreviewTrackerMs, check.stopped)
      if not job.finished: job.cancel()
      elif not check.stopped.finished and not job.hasError:
        let reply = job.read()
        if check.takeTrackerReply(reply.complete, reply.incomplete):
          check.publishSwarm("checking")
    except CatchableError:
      discard # Another tracker or the DHT can still answer.

  proc receiveDhtEstimate(check: SwarmPreview): DhtScrapeUpdate =
    result = proc(estimate: DhtScrape) =
      if check.stopped.finished or check.blocked: return
      if estimate.responses == check.dhtReplies and estimate.observed == check.observed: return
      check.dhtReplies = estimate.responses
      check.dhtSeeds = estimate.seeds
      check.dhtPeers = estimate.peers
      check.observed = estimate.observed
      check.publishSwarm("checking")

  proc checkPreviewDht(check: SwarmPreview, service: DhtService): CpsVoidFuture {.cps.} =
    if check.stopped.finished or check.blocked: return
    try:
      let receive = check.receiveDhtEstimate()
      let job = service.scrapeDhtSwarm(check.primary, check.alternate, onUpdate = receive)
      await waitAllOrSignal([job], 6500, check.stopped)
      if not job.finished: job.cancel()
      elif not check.stopped.finished and not job.hasError:
        receive(job.read())
    except CatchableError:
      discard

  proc collectSwarm(check: SwarmPreview, jobs: seq[CpsVoidFuture]): CpsVoidFuture {.cps.} =
    await waitAll(jobs)
    check.publishSwarm("finished")

proc beginSwarm(cmd: BridgeCommand, meta: TorrentMetainfo): SwarmPreview =
  result = SwarmPreview(source: cmd.text, generation: cmd.metadataGeneration,
    primary: meta.info.infoHash, exclusions: cmd.indexExclusions, stopped: newCpsVoidFuture())
  result.stopped.ensureShared()
  if meta.info.metaVersion == 2 and meta.info.hasV1:
    result.alternate = meta.info.infoHashV2.truncated
  if meta.info.isPrivate or cmd.originalPrivateMagnet or result.blocked:
    result.publishSwarm("private")
    return
  when declared(scrapeDhtSwarm):
    try:
      var cfg = cmd.config
      gWorkerNetwork.applyNetwork(cfg, sessionDir.expandTilde)
      let dht = cfg.enableDht and not cfg.dhtFeatures.disableScrape and not cfg.route.isProxied
      let urls = previewTrackers(meta, cfg)
      if not dht and urls.len == 0:
        result.publishSwarm(if not cfg.enableTrackerScrape: "disabled" else: "unsupported")
        return
      result.publishSwarm("checking")
      var jobs: seq[CpsVoidFuture]
      if dht:
        cfg.useSharedDht()
        jobs.add(result.checkPreviewDht(cfg.sharedDht))
      for url in urls:
        jobs.add(result.checkPreviewTracker(url, result.primary, cfg.route))
        if result.alternate != default(array[20, byte]):
          jobs.add(result.checkPreviewTracker(url, result.alternate, cfg.route))
      result.running = result.collectSwarm(jobs)
    except CatchableError:
      result.publishSwarm("unavailable")
      result.stop()
  else:
    result.publishSwarm("unsupported")
