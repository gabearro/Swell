## An ephemeral metadata probe for one hash on the application's DHT.
## No GUI state or saved transfer library is accessed.

import std/[monotimes, times]
import cps/[runtime, eventloop]
import cps/bittorrent/[client, metainfo, ratelimit]

proc resolveDhtMetadata*(target: array[20, byte], cfg: ClientConfig,
                         stopped: CpsVoidFuture,
                         timeoutMs: int = 15000,
                         bandwidth: BandwidthLimiter = nil): CpsFuture[ref TorrentMetainfo] =
  ## Run on the DHT executor. Return only authenticated public v1 or hybrid
  ## metadata. An unavailable route, unsupported engine, private metadata,
  ## timeout or stop signal yields nil. No peer diagnostics leave the lookup.
  ## The budget covers bootstrap, peer handshakes and the BEP 9 exchange.
  template unavailable(): untyped = completedFuture[ref TorrentMetainfo](nil)
  when not declared(newDhtMetadataClient):
    return unavailable()
  else:
    if timeoutMs <= 0 or (stopped != nil and stopped.finished): return unavailable()
    let start = getMonoTime()
    var probe: TorrentClient
    try:
      probe = newDhtMetadataClient(target, cfg)
      if probe == nil: return unavailable()
      if bandwidth != nil: probe.bandwidthLimiter = bandwidth
      let running = probe.start()
      let response = newCpsFuture[ref TorrentMetainfo]()
      response.pinFutureRuntime()
      # Cancelling the caller's own future must also terminate pending dials.
      # The engine owns its final DHT leave and releases the subscription
      # independently of the caller's deadline.
      response.addCallback(proc() = probe.stop())
      let remaining = max(0, timeoutMs - (getMonoTime() - start).inMilliseconds.int)
      let ready = waitAllOrSignal([running], remaining, stopped)
      ready.addCallback(proc() =
        if response.finished: return
        var metadata: ref TorrentMetainfo
        if running.finished and not running.hasError and
            (stopped == nil or not stopped.finished) and
            (getMonoTime() - start).inMilliseconds < timeoutMs and
            probe.metainfo.rawInfoDict.len > 0 and not probe.metainfo.info.isPrivate and
            probe.metainfo.info.hasV1 and probe.metainfo.info.infoHashV1 == target:
          new(metadata)
          metadata[] = move(probe.metainfo)
        probe.stop()
        response.complete(metadata))
      return response
    except CatchableError:
      if probe != nil: probe.stop()
      return unavailable()
