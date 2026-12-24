## A catalog is independent of the torrent library. Only an explicit start
## takes a subscription to the app's DHT. Closing the search sheet retires
## its polling, not the subscription. All state below belongs to the single
## network executor except for the lock-protected private routing keys.
import std/[json, monotimes, sets, times]
import cps/[runtime, eventloop, transform]
import cps/concurrency/channels
import cps/mt/mtruntime
import cps/bittorrent/[client, metainfo, ratelimit, utils]
import ./dht_catalog
import ./dht_resolver
import ./dht_exclusions
export dht_exclusions

const
  # A full BEP 51 batch can be retained as 320 bytes of raw keys. Each
  # resolver holds at most one more key outside the FIFO.
  IndexQueueCapacity = 16
  IndexWorkerLimit = 2

type
  IndexHash = array[20, byte]
  IndexRun = ref object
    stop: CpsVoidFuture
    admitted: HashSet[IndexHash]  # Queued and resolving, across overlapping samples.
    resolving: int
    when declared(DhtSampleLease):
      lease: DhtSampleLease
      queue: AsyncChannel[IndexHash]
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
    # Each worker takes the next key as soon as its own probe finishes.
    # A peer withholding metadata cannot occupy both slots.
    while not run.stop.finished and run.lease.active:
      var target: IndexHash
      try:
        target = await run.queue.recv()
      except ChannelClosed:
        break
      # A sibling write may extend the backoff while this worker sleeps.
      while not run.stop.finished and run.lease.active:
        let delay = run.retryDelay()
        if delay == 0: break
        await sleepOrSignal(delay, run.stop)
      if run.stop.finished or not run.lease.active: break
      await index.resolveOne(run, target)

  proc enqueue(run: IndexRun, missing: seq[IndexHash]) =
    for key in missing:
      if run.stop.finished: break
      if key in run.admitted: continue
      # A handoff can run the resolver inline, including its final release.
      run.admitted.incl(key)
      if not run.queue.trySend(key):
        run.admitted.excl(key)
        break

  proc collect(index: DhtIndex, run: IndexRun, previous: CpsVoidFuture): CpsVoidFuture {.cps.} =
    if previous != nil: await waitAll(previous)
    if run.stop.finished: return
    var workers: seq[CpsVoidFuture]
    try:
      run.lease = run.cfg.sharedDht.openDhtSampleLease()
      # The producer and workers share one DHT lease and bandwidth budget.
      # Only hashes wait in the queue, never metadata or open peer sockets.
      for i in 0 ..< min(IndexWorkerLimit, run.cfg.maxPeers):
        workers.add(index.resolveQueue(run))
      while not run.stop.finished and run.lease.active:
        let room = IndexQueueCapacity - run.queue.len
        if room > 0 and run.retryDelay() == 0:
          # Ask only for hashes that can be admitted. The service enforces
          # endpoint cooldowns and pacing independently of this local poll.
          let sample = await run.lease.sampleInfohashBatch(room)
          if run.stop.finished or not run.lease.active: break
          if sample.len > 0:
            index.sampled += sample.len
            let missing = await unknownKeys(index.path, sample, index.exclusions)
            if run.stop.finished or not run.lease.active: break
            run.enqueue(missing)
        await sleepOrSignal(max(2500, run.retryDelay()), run.stop)
      if not run.stop.finished: index.problem = "DHT is unavailable. Pause and resume indexing to retry."
    except CatchableError:
      if not run.stop.finished: index.problem = "Couldn’t update the index. Pause and resume indexing to retry."
    finally:
      # Close parked receives and stop in-flight probes before retiring the
      # generation. Pause, clear and route changes also wait for disk writes.
      if not run.stop.finished: run.stop.complete()
      run.queue.close()
      await waitAll(workers)
      if run.lease != nil: await waitAll(run.lease.close())
      if index.current == run: index.current = nil

  proc startIndex*(index: DhtIndex, cfg: ClientConfig, bandwidth: BandwidthLimiter = nil) =
    let previous = index.stopIndex()
    if not index.enabled or index.unavailable.len > 0 or not cfg.enableDht or cfg.sharedDht == nil or
        cfg.route.isProxied or cfg.maxPeers <= 0: return
    index.problem = ""
    let run = IndexRun(stop: newCpsVoidFuture(), cfg: cfg, bandwidth: bandwidth,
                       queue: newAsyncChannel[IndexHash](IndexQueueCapacity))
    run.stop.ensureShared()
    run.cfg.maxPeers = min(2, cfg.maxPeers)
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
