## Scalar bridge for a running transfer. No peer identities, tracker
## estimates, activity history or mutable engine objects cross this boundary.
import cps/bittorrent/client
when not declared(SeedStats):
  import std/sets
  import cps/concurrency/channels
  import cps/bittorrent/[peer, ratelimit, network_route]

include ./json_writer

type SeedInsights* = object
  sampled*, detailed*, accepting*, diskPressure*, writerPressure*, usableWebSeed*: bool
  connected*, incoming*, connecting*, maxPeers*, knownPeers*, observedCopies*: int
  usefulPeers*, readyPeers*, retryPeers*: int
  interested*, waiting*, granted*, pending*, paced*, diskReads*, slotLimit*: int
  uploadLimit*: float
  active*, recent*, scarce*, contribution*: int

proc captureSeedInsights*(client: TorrentClient): SeedInsights =
  ## Called under the torrent lock. The regular rate sampler adds active
  ## receivers using the same successful byte deltas as the Peers table.
  when declared(SeedStats):
    let s = client.seedStats()
    if not s.sampled: return
    result = SeedInsights(sampled: true, detailed: true, accepting: s.accepting,
      diskPressure: s.diskPressure, writerPressure: s.writerPressure, usableWebSeed: s.usableWebSeed,
      connected: s.connected, incoming: s.incoming, connecting: s.connecting,
      maxPeers: s.maxPeers, knownPeers: s.knownPeers, observedCopies: s.observedCopies,
      usefulPeers: s.usefulPeers, readyPeers: s.readyPeers, interested: s.interested,
      waiting: s.waiting, granted: s.granted, pending: s.pending, paced: s.paced,
      diskReads: s.diskReads, slotLimit: s.slotLimit, uploadLimit: s.uploadLimit,
      recent: s.recent, scarce: s.scarce, contribution: s.contribution)
    when compiles(s.retryPeers): result.retryPeers = s.retryPeers
  else:
    # Older builds can still apply the queue and seeding policies. Avoid
    # inventing a contribution score without the writer receipt snapshot.
    when compiles(PeerConn().pieceInventory.total):
      if client == nil or client.state notin {csDownloading, csSeeding} or
          client.pieceMgr == nil or client.pieceMgr.totalPieces <= 0: return
      result.sampled = true
      result.accepting = not client.config.disableIncomingPeers and
        not client.config.route.isProxied
      result.connecting = client.halfOpenCount
      result.maxPeers = client.config.maxPeers
      result.slotLimit = client.uploadSlotLimit()
      result.uploadLimit = client.bandwidthLimiter.effectiveRate(Upload)
      let total = client.pieceMgr.totalPieces
      var copies: HashSet[array[20, byte]]
      for p in client.activePeers:
        inc result.connected
        if p.inbound: inc result.incoming
        if p.commands == nil or p.commands.isClosed: continue
        if p.peerInterested:
          inc result.interested
          if p.amChoking: inc result.waiting
        if not p.amChoking: inc result.granted
        # Older engines do not identify when a complete new report
        # supersedes an inherited bitfield. Do not pause a protected
        # transfer on the strength of those cached pieces.
        let upgraded = when compiles(p.reconnectedAt): p.reconnectedAt > 0 else: false
        if p.availabilityKnown and not upgraded:
          inc result.knownPeers
          if p.pieceInventory.total == total and p.pieceInventory.have == total and
              not p.pendingHaveAll and not p.slotDraining and
              p.remotePeerId != default(array[20, byte]) and p.remotePeerId != client.peerId:
            copies.incl(p.remotePeerId)
        if client.state == csDownloading and (p.pendingRequests > 0 or
            (p.amInterested and p.interestCandidate > 0 and not p.slotDraining)):
          inc result.usefulPeers
          if p.pendingRequests > 0 or (not p.peerChoking and p.requestRetryAt == 0):
            inc result.readyPeers
      result.observedCopies = copies.len

func copiesForDisplay*(s: SeedInsights): int {.inline.} =
  if s.sampled and s.knownPeers > 0: s.observedCopies else: -1

proc encodeSeedInsights*(s: SeedInsights, transferId = -1): string =
  ## Missing or stale observations must never look like a measured zero.
  if not s.sampled: return ""
  var w = initJsonWriter(448)
  w.beginObject()
  w.writeField("id", transferId)
  for name, value in fieldPairs(s):
    w.writeField(name, value)
  w.endObject()
  w.finish()
