## The transfer worker reads all live counters in one pass. Use the same
## unrounded rates for individual rows and their total, including when a
## transfer is in the background. The independent graph timer can keep
## sampling the engine's cumulative counters even after peers disconnect.
import std/[math, tables]

type
  PeerTraffic* = object
    down*, up*: float
    receiving*, sending*: bool
  Previous = object
    downloaded, uploaded: int64
    traffic: PeerTraffic
    seen: float
    # A payload burst between heartbeats belongs to this connection only.
    # Clearing history or opting out invalidates its recording generation.
    burstSession: int64
  PeerRates* = object
    # Generations are unique within one running TorrentClient. A new run
    # starts with a new table even when it reuses a library ID.
    peers: Table[uint32, Previous]
    stamp, elapsed, weight: float
    web: Previous

proc beginSample*(rates: var PeerRates, now: float) =
  rates.elapsed = if rates.stamp > 0: max(0.0, now - rates.stamp) else: 0.0
  rates.stamp = now
  rates.weight = min(0.8, 1.0 - exp(-rates.elapsed / 2.0))

proc observe(rate: var float, delta: int64, elapsed, weight: float): bool =
  if delta < 0:
    rate = 0
    return false
  rate += weight * (delta.float / elapsed - rate)
  if delta == 0 and rate < 100: rate = 0
  delta > 0

proc sample(p: var Previous, downloaded, uploaded: int64,
            now, elapsed, weight: float, restored: bool): PeerTraffic =
  # A replacement transport can inherit lifetime counters. Establish
  # its baseline without reporting that history as a new transfer.
  if elapsed > 0 and (p.seen > 0 or not restored):
    p.traffic.receiving = observe(p.traffic.down, downloaded - p.downloaded, elapsed, weight)
    p.traffic.sending = observe(p.traffic.up, uploaded - p.uploaded, elapsed, weight)
  p.downloaded = downloaded
  p.uploaded = uploaded
  p.seen = now
  p.traffic

proc samplePeerInterval*(rates: var PeerRates, generation: uint32, downloaded, uploaded: int64,
                         restored: bool, session: int64, interim: bool):
                         tuple[traffic: PeerTraffic, active: bool] {.inline.} =
  let p = addr rates.peers.mgetOrPut(generation, Previous())
  result.traffic = p[].sample(downloaded, uploaded, rates.stamp, rates.elapsed, rates.weight, restored)
  # The live flags cover this read only. The optional archive observes
  # activity once per heartbeat, including bytes seen by an interim read.
  if session > 0:
    result.active = p.burstSession == session or result.traffic.receiving or result.traffic.sending
    p.burstSession = if interim and result.active: session else: 0'i64

proc samplePeer*(rates: var PeerRates, generation: uint32, downloaded, uploaded: int64,
                 restored = false): PeerTraffic =
  rates.samplePeerInterval(generation, downloaded, uploaded, restored, 0, false).traffic

proc currentPeer*(rates: PeerRates, generation: uint32): PeerTraffic =
  rates.peers.getOrDefault(generation).traffic

proc webRate*(rates: PeerRates): float = rates.web.traffic.down

proc finishSample*(rates: var PeerRates, connected: int, webBytes: int64) =
  # HTTP seeds do not appear in the peer table, but their payload still
  # belongs in the transfer rate. Never attribute it to a connected peer.
  discard rates.web.sample(webBytes, 0, rates.stamp, rates.elapsed, rates.weight, false)
  if rates.peers.len > connected:
    var gone: seq[uint32]
    for generation, p in rates.peers:
      if p.seen != rates.stamp: gone.add(generation)
    for generation in gone: rates.peers.del(generation)
