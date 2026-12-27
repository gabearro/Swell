## A catalog is independent of the torrent library. Only an explicit start
## takes a subscription to the app's DHT. Closing the search sheet retires
## its polling, not the subscription. All state below belongs to the single
## network executor except for the lock-protected private routing keys.
import std/[deques, hashes, json, monotimes, sets, times]
import cps/[runtime, eventloop, transform]
import cps/mt/mtruntime
import cps/bittorrent/[client, metainfo, ratelimit, utils]
from cps/bittorrent/dht import DhtScrape
import ./dht_catalog
import ./dht_resolver
import ./dht_exclusions
export dht_exclusions

const
  # At most 2.5 KiB of queued raw hashes. No peer sockets or metainfo
  # are allocated until a worker has an admission slot.
  IndexQueueCapacity = 128
  IndexWorkerLimit = 8
  IndexCheckRates* = [0, 1, 4, 12]

type
  IndexHash = array[20, byte]
  IndexHeadroom* = proc(): tuple[slots: int, downloading: bool] {.closure.}
  IndexCheck = ref object
    job, stop: CpsVoidFuture
    background: bool
    requested, hash, alias, error: string
  IndexRun = ref object
    stop: CpsVoidFuture
    admitted: HashSet[IndexHash]  # Queued and resolving, across overlapping samples.
    resolving: int
    check: IndexCheck
    hints: seq[string]
    automatic: int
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
    generation, eraseEpoch, lastSearch: uint64
    count, sampled: int
    checksPerMinute*: int
    lastCheck, manualAfter: MonoTime
    attempted, verified, admitted, checks, estimates, contactsOnly: int
    growth: tuple[day, week: int]
    current: IndexRun
    barrier, clearing: CpsVoidFuture

proc excludes(excluded: DhtExclusions, entry: DhtEntry): bool =
  excluded.excludes(entry.infoHash) or
    (entry.v2Hash.len > 0 and excluded.excludes(entry.v2Hash))

proc newDhtIndex*(path: string, enabled = false, exclusions: DhtExclusions = nil): DhtIndex =
  result = DhtIndex(path: path, enabled: enabled, count: -1, generation: 1, exclusions: exclusions)
  if result.exclusions == nil: result.exclusions = newDhtExclusions()

proc cancel(check: IndexCheck) =
  if check != nil and not check.stop.finished: check.stop.complete()

proc setCheckRate*(index: DhtIndex, rate: int) =
  if rate notin IndexCheckRates: raise newException(ValueError, "Choose an availability check budget.")
  if rate == index.checksPerMinute: return
  index.checksPerMinute = rate
  inc index.lastSearch
  let run = index.current
  if run != nil and rate == 0:
    run.hints.setLen(0)
    if run.check != nil and run.check.background: run.check.cancel()

proc stopIndex*(index: DhtIndex): CpsVoidFuture =
  ## Signal synchronously. A following start or clear joins outstanding
  ## metadata and disk work before creating a new generation of results.
  let run = index.current
  index.current = nil
  result = index.barrier
  if result == nil: result = completedVoidFuture()
  if run != nil:
    run.check.cancel()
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
  index.attempted = 0
  index.verified = 0
  index.admitted = 0
  index.checks = 0
  index.estimates = 0
  index.contactsOnly = 0
  index.growth = (0, 0)
  index.problem = ""
  inc index.generation

proc clearIndex*(index: DhtIndex): CpsVoidFuture =
  inc index.eraseEpoch
  index.enabled = false
  index.setCheckRate(0)
  let previous = index.stopIndex()
  index.barrier = index.eraseAfter(previous)
  index.clearing = index.barrier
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
    var room = DhtPathByteLimit
    for file in info.files:
      result.size += file.length
      # Single-file names are already searchable. Keep the path index
      # bounded even for a torrent with many very long nested paths.
      if result.files > 1 or file.path != info.name:
        if file.path.len < room:
          result.paths.add(file.path)
          room -= file.path.len + 1
        else:
          result.pathsTruncated = true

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
        if not run.stop.finished: inc index.attempted
        if not run.stop.finished and meta != nil:
          let entry = describe(meta.info, target)
          if entry.infoHash.len != 0 and not index.exclusions.excludes(entry):
            let count = await saveDescription(index.path, entry, index.exclusions)
            if count >= 0:
              inc index.verified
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

  proc enqueue(index: DhtIndex, run: IndexRun, missing: seq[IndexHash]) =
    let before = run.queue.len
    for key in missing:
      if run.stop.finished or run.queue.len >= IndexQueueCapacity: break
      if not run.admitted.containsOrIncl(key): run.queue.addLast(key)
    if run.queue.len > before:
      index.admitted += run.queue.len - before
      run.signalWorkers()

  proc requestSample(run: IndexRun, room, intervalMs: int): CpsFuture[seq[IndexHash]] =
    when compiles(run.lease.sampleInfohashBatch(room, minIntervalMs = intervalMs)):
      run.lease.sampleInfohashBatch(room, minIntervalMs = intervalMs)
    else:
      run.lease.sampleInfohashBatch(room)

  when not declared(waitForSampleBootstrap):
    proc waitForSampleBootstrap(lease: DhtSampleLease): CpsVoidFuture =
      completedVoidFuture()

  when declared(scrapeDhtSwarm):
    proc canCheck(run: IndexRun): bool =
      run != nil and not run.stop.finished and run.lease != nil and run.lease.active and
        run.cfg.enableDht and not run.cfg.dhtFeatures.disableScrape and not run.cfg.route.isProxied

    proc spareCapacity(run: IndexRun): bool =
      if run.headroom != nil:
        let budget = run.headroom()
        if budget.slots <= 0 or budget.downloading: return false
      run.bandwidth == nil or not (run.bandwidth.hasBandwidthWaiters(Download) or
                                   run.bandwidth.hasBandwidthWaiters(Upload))

    proc chooseTarget(path, key: string, background: bool, excluded: DhtExclusions): CpsFuture[DhtEntry] =
      spawnBlocking(proc(): DhtEntry {.gcsafe.} =
        for entry in catalogCandidates(path, key, manual = not background):
          if not excluded.excludes(entry): return entry
        if background and key.len > 0:
          for entry in catalogCandidates(path):
            if not excluded.excludes(entry): return entry)

    proc storeEstimate(path: string, row: DhtEntry, value: DhtEstimate,
                       excluded: DhtExclusions): CpsVoidFuture =
      spawnBlocking(proc() {.gcsafe.} =
        if not excluded.excludes(row): catalogRecordEstimate(path, row.infoHash, value))

    proc routingHash(key: string): IndexHash =
      if key.len >= 40:
        for i, b in hexToBytes(key[0..<40]): result[i] = b

    proc checkEstimate(index: DhtIndex, run: IndexRun, check: IndexCheck): CpsVoidFuture {.cps.} =
      try:
        let row = await chooseTarget(index.path, check.requested, check.background, index.exclusions)
        if row.infoHash.len == 0 or check.stop.finished or not run.canCheck or
            index.exclusions.excludes(row):
          check.error = "No eligible swarm. Wait at least 30 seconds between checks of a result."
          return
        if check.background and (index.checksPerMinute == 0 or not run.spareCapacity): return
        check.hash = row.infoHash
        check.alias = row.v2Hash
        # Reuse the read-only preview lookup. No tracker or peer contact,
        # announce, or arbitrary hash supplied by the UI is permitted here.
        let job = run.cfg.sharedDht.scrapeDhtSwarm(routingHash(row.infoHash), routingHash(row.v2Hash))
        let deadline = getMonoTime() + initDuration(milliseconds = 6500)
        while not job.finished and getMonoTime() < deadline and not check.stop.finished:
          await waitAllOrSignal([job], 250, check.stop)
          if index.exclusions.excludes(row) or (check.background and not run.spareCapacity):
            check.cancel()
        if not job.finished: job.cancel()
        if check.stop.finished or not run.canCheck or index.exclusions.excludes(row): return
        let reply = if job.hasError: DhtScrape() else: job.read()
        let value = DhtEstimate(checked: getTime().toUnix, seeds: reply.seeds, peers: reply.peers,
                                replies: reply.responses, observed: reply.observed)
        await storeEstimate(index.path, row, value, index.exclusions)
        inc index.checks
        if value.replies > 0: inc index.estimates
        elif value.observed > 0: inc index.contactsOnly
        inc index.generation
      except CatchableError:
        check.error = "Couldn’t check swarm availability. Try again later."

    proc beginCheck(index: DhtIndex, run: IndexRun, key: string, automatic: bool): IndexCheck =
      result = IndexCheck(requested: key, background: automatic, stop: newCpsVoidFuture())
      result.stop.ensureShared()
      run.check = result
      result.job = index.checkEstimate(run, result)

    proc checkAvailability*(index: DhtIndex, hash: string): CpsVoidFuture {.cps.} =
      let run = index.current
      if not index.enabled or not run.canCheck or hash.len != 40:
        raise newException(ValueError, "Enable DHT indexing and swarm estimates before checking a result.")
      if (run.check != nil and not run.check.job.finished) or getMonoTime() < index.manualAfter:
        raise newException(ValueError, "An availability check just started. Try again in a few seconds.")
      index.manualAfter = getMonoTime() + initDuration(seconds = 5)
      let check = index.beginCheck(run, hash, false)
      await check.job
      if check.stop.finished or run != index.current:
        raise newException(ValueError, "The availability check stopped.")
      if check.error.len > 0: raise newException(ValueError, check.error)

    proc refreshDue(index: DhtIndex, run: IndexRun) =
      if index.checksPerMinute <= 0 or not run.canCheck or
          (index.lastCheck != default(MonoTime) and
           (getMonoTime() - index.lastCheck).inSeconds < 60 div index.checksPerMinute) or
          (run.check != nil and not run.check.job.finished) or not run.spareCapacity: return
      # Use a monotonic gap even for unsuccessful lookups. Reserve at
      # least every fourth check for old entries outside the current page.
      index.lastCheck = getMonoTime()
      inc run.automatic
      var preferred = ""
      if run.hints.len > 0 and run.automatic mod 4 != 0:
        preferred = run.hints.pop()
      discard index.beginCheck(run, preferred, true)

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
        when declared(scrapeDhtSwarm):
          if run.retryDelay() == 0: index.refreshDue(run)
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
            index.enqueue(run, missing)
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
      run.check.cancel()
      if run.check != nil: workers.add(run.check.job)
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
  growth: tuple[day, week: int]
  rows: seq[DhtEntry]

proc queryCatalog(path, query, order: string, includeFiles: bool, since: int64): CpsFuture[CatalogRows] =
  spawnBlocking(proc(): CatalogRows {.gcsafe.} =
    result.count = catalogCount(path)
    result.growth = catalogGrowth(path)
    result.rows = catalogSearch(path, query, order = order, includeFiles = includeFiles, since = since))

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
  result["admitted"] = %index.admitted
  result["metadataAttempts"] = %index.attempted
  result["metadataVerified"] = %index.verified
  result["addedToday"] = %index.growth.day
  result["addedWeek"] = %index.growth.week
  result["checksPerMinute"] = %index.checksPerMinute
  result["checks"] = %index.checks
  result["estimates"] = %index.estimates
  result["contactsOnly"] = %index.contactsOnly
  when declared(canCheck):
    result["canCheck"] = %run.canCheck
    if run != nil and run.check != nil and not run.check.job.finished and
        not index.exclusions.excludes(run.check.hash) and not index.exclusions.excludes(run.check.alias):
      result["checking"] = %run.check.hash
  result["revision"] = %($index.generation)
  result["count"] = %max(0, index.count)

proc searchIndex*(index: DhtIndex, query, revision: string, order = "",
                  includeFiles = false, prioritize = false,
                  since = 0'i64): CpsFuture[JsonNode] {.cps.} =
  ## Don't repeat a lookup when just the progress counters have changed.
  ## Snapshot the revision before dispatch so a concurrent insert can never
  ## give stale rows the newest revision and suppress a later refresh.
  # A local read can already be on the disk queue when the user clears
  # the index. Read through an ongoing Clear, or drop superseded results.
  if prioritize: inc index.lastSearch
  let request = index.lastSearch
  let epoch = index.eraseEpoch
  let run = index.current
  if index.clearing != nil and not index.clearing.finished: await waitAll(index.clearing)
  var response = index.indexStatus()
  let generation = index.generation
  # Bind a revision to the actual query and sort choice. Rolling counts
  # and the expiry of a previous estimate also change while idle.
  let version = $hash((generation, getTime().toUnix div 60, query, order, includeFiles, since))
  response["revision"] = %version
  if revision == version and index.count >= 0: return response
  let page = await queryCatalog(index.path, query, order, includeFiles, since)
  response = index.indexStatus()
  if epoch != index.eraseEpoch:
    response["revision"] = %""
    response["results"] = newJArray()
    return response
  response["revision"] = %version
  if generation == index.generation:
    index.count = page.count
    index.growth = page.growth
  response["count"] = %page.count
  response["addedToday"] = %page.growth.day
  response["addedWeek"] = %page.growth.week
  let rows = newJArray()
  var hints: seq[string]
  let cutoff = getTime().toUnix - DhtEstimateLifetime
  for entry in page.rows:
    if index.exclusions.excludes(entry): continue
    rows.add(%entry)
    if prioritize and index.checksPerMinute > 0 and entry.estimate.checked <= cutoff and hints.len < 12:
      hints.add(entry.infoHash)
  if prioritize and request == index.lastSearch and run != nil and run == index.current and
      index.checksPerMinute > 0:
    run.hints.setLen(0)
    for i in countdown(hints.high, 0): run.hints.add(hints[i])
  response["results"] = rows
  return response
