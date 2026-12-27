## A catalog is independent of the torrent library. Only an explicit start
## takes a subscription to the app's DHT. Closing the search sheet retires
## its polling, not the subscription. All state below belongs to the single
## network executor except for the lock-protected private routing keys.
import std/[deques, json, monotimes, sets, times]
import cps/[runtime, eventloop, transform]
import cps/mt/mtruntime
import cps/bittorrent/[client, metainfo, ratelimit, utils]
import ./dht_catalog
import ./dht_resolver
import ./dht_exclusions
export dht_exclusions

const
  # At most 2.5 KiB of queued raw hashes. No peer sockets or metainfo
  # are allocated until a worker has an admission slot.
  IndexQueueCapacity = 128
  IndexWorkerLimit = 8

type
  IndexHash = array[20, byte]
  IndexHeadroom* = proc(): tuple[slots: int, downloading: bool] {.closure.}
  IndexRun = ref object
    stop: CpsVoidFuture
    admitted: HashSet[IndexHash]  # Queued and resolving, across overlapping samples.
    resolving: int
    when declared(DhtSampleLease):
      lease: DhtSampleLease
      queue: Deque[IndexHash]
      ready: CpsVoidFuture
      workers, allowed: int
      headroom: IndexHeadroom
      retryAfter: MonoTime
      cfg: ClientConfig
      bandwidth: BandwidthLimiter
  DhtIndex* = ref object
    path: string
    exclusions: DhtExclusions
    exclusionCount: int
    enabled*: bool
    unavailable*: string
    problem: string
    generation: uint64
    count, sampled: int
    current: IndexRun
    barrier: CpsVoidFuture

proc excludes(excluded: DhtExclusions, entry: DhtEntry): bool =
  excluded.excludes(entry.infoHash) or
    (entry.v2Hash.len > 0 and excluded.excludes(entry.v2Hash))

proc newDhtIndex*(path: string, enabled = false, exclusions: DhtExclusions = nil): DhtIndex =
  result = DhtIndex(path: path, enabled: enabled, count: -1, generation: 1, exclusions: exclusions)
  if result.exclusions == nil: result.exclusions = newDhtExclusions()

proc stopIndex*(index: DhtIndex): CpsVoidFuture =
  ## Signal synchronously. A following start or clear joins outstanding
  ## metadata and disk work before creating a new generation of results.
  let run = index.current
  index.current = nil
  result = index.barrier
  if result == nil: result = completedVoidFuture()
  if run != nil:
    if not run.stop.finished: run.stop.complete()
    when declared(DhtSampleLease):
      if run.lease != nil: discard run.lease.close()

proc eraseCatalog(path: string): CpsVoidFuture =
  spawnBlocking(proc() {.gcsafe.} = catalogClear(path))

proc eraseAfter(index: DhtIndex, previous: CpsVoidFuture): CpsVoidFuture {.cps.} =
  await waitAll(previous)
  await eraseCatalog(index.path)
  index.count = 0
  index.sampled = 0
  index.problem = ""
  inc index.generation

proc clearIndex*(index: DhtIndex): CpsVoidFuture =
  index.enabled = false
  let previous = index.stopIndex()
  index.barrier = index.eraseAfter(previous)
  index.barrier

when declared(DhtSampleLease) and declared(newDhtMetadataClient):
  proc unknownKeys(path: string, sample: seq[IndexHash], excluded: DhtExclusions): CpsFuture[seq[IndexHash]] =
    spawnBlocking(proc(): seq[IndexHash] {.gcsafe.} =
      var keys = newSeqOfCap[string](sample.len)
      for hash in sample:
        if hash != default(IndexHash) and not excluded.excludes(hash): keys.add(bytesToHex(hash))
      for missing in catalogMissing(path, keys):
        var hash: IndexHash
        for i, b in hexToBytes(missing): hash[i] = b
        result.add(hash))

  proc saveDescription(path: string, entry: DhtEntry, excluded: DhtExclusions): CpsFuture[int] =
    spawnBlocking(proc(): int {.gcsafe.} =
      # A library import can finish while this task waits in the disk queue.
      if excluded.excludes(entry): return -1
      catalogStore(path, entry)
      catalogCount(path))

  proc describe(info: TorrentInfo, target: IndexHash): DhtEntry =
    # The resolver has verified the raw dictionary. Repeat the privacy and
    # identity checks at the only boundary allowed to persist a description.
    if info.isPrivate or not info.hasV1 or info.infoHashV1 != target or
        info.files.len == 0 or info.name.len == 0: return
    result.name = info.name
    result.infoHash = bytesToHex(target)
    if info.metaVersion == 2: result.v2Hash = bytesToHex(info.infoHashV2)
    result.files = info.files.len
    for file in info.files:
      result.size += file.length

  proc retryDelay(run: IndexRun): int =
    max(0, (run.retryAfter - getMonoTime()).inMilliseconds.int)

  proc signalWorkers(run: IndexRun) =
    let waiting = run.ready
    run.ready = newCpsVoidFuture()
    run.ready.ensureShared()
    if waiting != nil and not waiting.finished: waiting.complete()

  proc plan(run: IndexRun): tuple[workers, room, intervalMs: int] =
    # Apply reductions on the next admission. Never discard a metadata
    # exchange that has already started or evict queued hashes.
    result.workers = run.workers
    result.intervalMs = 1000
    if run.headroom != nil:
      let budget = run.headroom()
      result.workers = min(result.workers, max(0, budget.slots) div run.cfg.maxPeers)
      if budget.downloading:
        result.workers = min(result.workers, IndexWorkerLimit div 2)
        result.intervalMs = 2000
    if run.bandwidth != nil:
      let down = run.bandwidth.effectiveRate(Download)
      if down > 0 and down < 512 * 1024:
        result.workers = min(result.workers, max(1, down.int div (64 * 1024)))
      if run.bandwidth.hasBandwidthWaiters(Download) or run.bandwidth.hasBandwidthWaiters(Upload):
        result.workers = min(result.workers, 1)
        result.intervalMs = 6000
    let capacity = min(IndexQueueCapacity, result.workers * 16)
    result.room = max(0, capacity - run.queue.len)
    if result.room == 0: result.intervalMs = 1000
    elif result.room <= capacity div 4: result.intervalMs = max(result.intervalMs, 4000)
    elif result.room <= capacity div 2: result.intervalMs = max(result.intervalMs, 2000)

  proc resolveOne(index: DhtIndex, run: IndexRun, target: IndexHash): CpsVoidFuture {.cps.} =
    inc run.resolving
    try:
      # A private alias can become known after a sample has been queued.
      if not index.exclusions.excludes(target):
        let meta = await resolveDhtMetadata(target, run.cfg, run.stop, bandwidth = run.bandwidth)
        if not run.stop.finished and meta != nil:
          let entry = describe(meta.info, target)
          if entry.infoHash.len != 0 and not index.exclusions.excludes(entry):
            let count = await saveDescription(index.path, entry, index.exclusions)
            if count >= 0:
              index.count = max(index.count, count)
              inc index.generation
              index.problem = ""
    except ValueError:
      # An invalid name or incomplete public description is not searchable.
      discard
    except CatchableError:
      if not run.stop.finished:
        index.problem = "Couldn’t save the DHT index. Check available disk space."
        run.retryAfter = getMonoTime() + initDuration(seconds = 30)
    finally:
      dec run.resolving
      run.admitted.excl(target)

  proc resolveQueue(index: DhtIndex, run: IndexRun): CpsVoidFuture {.cps.} =
    # The network executor owns the queue. Park excess workers without a
    # timer. A finishing worker can immediately claim the next hash.
    while not run.stop.finished and run.lease.active:
      if run.queue.len > 0 and run.resolving < run.allowed:
        # A transfer may have started while a sample or disk read was
        # pending. Check for lost headroom before claiming the next hash.
        run.allowed = min(run.allowed, run.plan().workers)
      if run.queue.len == 0 or run.resolving >= run.allowed:
        await run.ready
        continue
      let delay = run.retryDelay()
      if delay > 0:
        await sleepOrSignal(delay, run.stop)
        continue
      let target = run.queue.popFirst()
      await index.resolveOne(run, target)

  proc enqueue(run: IndexRun, missing: seq[IndexHash]) =
    let before = run.queue.len
    for key in missing:
      if run.stop.finished or run.queue.len >= IndexQueueCapacity: break
      if not run.admitted.containsOrIncl(key): run.queue.addLast(key)
    if run.queue.len > before: run.signalWorkers()

  proc requestSample(run: IndexRun, room, intervalMs: int): CpsFuture[seq[IndexHash]] =
    when compiles(run.lease.sampleInfohashBatch(room, minIntervalMs = intervalMs)):
      run.lease.sampleInfohashBatch(room, minIntervalMs = intervalMs)
    else:
      run.lease.sampleInfohashBatch(room)

  when not declared(waitForSampleBootstrap):
    proc waitForSampleBootstrap(lease: DhtSampleLease): CpsVoidFuture =
      completedVoidFuture()

  proc collect(index: DhtIndex, run: IndexRun, previous: CpsVoidFuture): CpsVoidFuture {.cps.} =
    if previous != nil: await waitAll(previous)
    if run.stop.finished: return
    var workers: seq[CpsVoidFuture]
    try:
      run.lease = run.cfg.sharedDht.openDhtSampleLease()
      # Start when the DHT has routes. An offline network needs no
      # polling from the worker pool.
      await run.lease.waitForSampleBootstrap()
      # The producer and workers share one DHT lease and bandwidth budget.
      # Only hashes wait in the queue, never metadata or open peer sockets.
      run.signalWorkers()
      for i in 0 ..< run.workers:
        workers.add(index.resolveQueue(run))
      while not run.stop.finished and run.lease.active:
        let started = getMonoTime()
        let budget = run.plan()
        let increased = budget.workers > run.allowed
        run.allowed = budget.workers
        if increased and run.queue.len > 0: run.signalWorkers()
        if budget.room > 0 and run.retryDelay() == 0:
          # Ask only for hashes that can be admitted. The service enforces
          # endpoint cooldowns and pacing across every lease.
          let sample = await run.requestSample(budget.room, budget.intervalMs)
          if run.stop.finished or not run.lease.active: break
          if sample.len > 0:
            index.sampled += sample.len
            let missing = await unknownKeys(index.path, sample, index.exclusions)
            if run.stop.finished or not run.lease.active: break
            run.enqueue(missing)
        # Count network and catalog time toward the interval. A slow
        # reply shouldn't require a second full wait before useful work.
        let elapsed = (getMonoTime() - started).inMilliseconds.int
        # Revisit admission even when the network deadline is further
        # away. The engine enforces the full interval across all leases.
        let delay = clamp(budget.intervalMs - elapsed, 100, 1000)
        await sleepOrSignal(max(delay, run.retryDelay()), run.stop)
      if not run.stop.finished: index.problem = "DHT is unavailable. Pause and resume indexing to retry."
    except CatchableError:
      if not run.stop.finished: index.problem = "Couldn’t update the index. Pause and resume indexing to retry."
    finally:
      # Close parked receives and stop in-flight probes before retiring the
      # generation. Pause, clear and route changes also wait for disk writes.
      if not run.stop.finished: run.stop.complete()
      run.signalWorkers()
      await waitAll(workers)
      if run.lease != nil: await waitAll(run.lease.close())
      if index.current == run: index.current = nil

  proc startIndex*(index: DhtIndex, cfg: ClientConfig, bandwidth: BandwidthLimiter = nil,
                   headroom: IndexHeadroom = nil) =
    let previous = index.stopIndex()
    if not index.enabled or index.unavailable.len > 0 or not cfg.enableDht or cfg.sharedDht == nil or
        cfg.route.isProxied or cfg.maxPeers <= 0: return
    index.problem = ""
    let run = IndexRun(stop: newCpsVoidFuture(), cfg: cfg, bandwidth: bandwidth, headroom: headroom)
    run.stop.ensureShared()
    run.cfg.maxPeers = if cfg.maxPeers < 4: 1 else: 2
    run.workers = min(IndexWorkerLimit, cfg.maxPeers div run.cfg.maxPeers)
    index.current = run
    index.barrier = index.collect(run, previous)

type CatalogRows = object
  count: int
  rows: seq[DhtEntry]

proc queryCatalog(path, query: string): CpsFuture[CatalogRows] =
  spawnBlocking(proc(): CatalogRows {.gcsafe.} =
    result.count = catalogCount(path)
    result.rows = catalogSearch(path, query))

proc indexStatus*(index: DhtIndex): JsonNode =
  # Invalidate a cached search page if the library just learned a private
  # identity. The catalog itself never stores the exclusion list.
  let count = index.exclusions.len
  if index.exclusionCount != count:
    index.exclusionCount = count
    inc index.generation
  let run = index.current
  var nodes, pending, resolving = 0
  var message = index.problem
  result = newJObject()
  if run != nil:
    pending = run.admitted.len
    resolving = run.resolving
    when declared(DhtSampleLease):
      let health = run.cfg.sharedDht.dhtHealth()
      nodes = health.nodes4 + health.nodes6
      result["nodes4"] = %health.nodes4
      result["nodes6"] = %health.nodes6
      when compiles(health.recentContacts) and compiles(health.sampleReplies) and compiles(health.sampleFailures):
        result["recentContacts"] = %health.recentContacts
        result["sampleReplies"] = %health.sampleReplies
        result["sampleFailures"] = %health.sampleFailures
      if nodes == 0 and health.bootstrapFailures > 0 and message.len == 0:
        message = "Waiting for reachable DHT nodes. Bootstrap will retry."
  result["enabled"] = %index.enabled
  result["running"] = %(run != nil)
  result["unavailable"] = %index.unavailable
  result["message"] = %message
  result["nodes"] = %nodes
  result["pending"] = %pending
  result["resolving"] = %resolving
  result["sampled"] = %index.sampled
  result["revision"] = %($index.generation)
  result["count"] = %max(0, index.count)

proc searchIndex*(index: DhtIndex, query, revision: string): CpsFuture[JsonNode] {.cps.} =
  ## Don't repeat a lookup when just the progress counters have changed.
  ## Snapshot the revision before dispatch so a concurrent insert can never
  ## give stale rows the newest revision and suppress a later refresh.
  let response = index.indexStatus()
  let generation = index.generation
  if revision == $generation and index.count >= 0: return response
  let page = await queryCatalog(index.path, query)
  if generation == index.generation: index.count = page.count
  response["count"] = %page.count
  let rows = newJArray()
  for entry in page.rows:
    if not index.exclusions.excludes(entry): rows.add(%entry)
  response["results"] = rows
  return response
