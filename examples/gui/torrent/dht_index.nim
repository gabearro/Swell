## A catalog is independent of the torrent library. Only an explicit start
## takes a subscription to the app's DHT. Closing the search sheet retires
## its polling, not the subscription. All state below belongs to the single
## network executor except for the lock-protected private routing keys.
import std/[json, sets, strutils]
import cps/[runtime, eventloop, transform]
import cps/private/spinlock
import cps/mt/mtruntime
import cps/bittorrent/[client, metainfo, utils]
import ./dht_catalog
import ./dht_resolver

type
  IndexHash = array[20, byte]
  DhtExclusions* = ref object
    lock: SpinLock
    keys: HashSet[IndexHash]
  IndexRun = ref object
    stop: CpsVoidFuture
    pending: int
    when declared(DhtSampleLease):
      lease: DhtSampleLease
      cfg: ClientConfig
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

proc newDhtExclusions*(): DhtExclusions =
  ## Shared by the library, metadata readers and every index generation.
  ## A pause, removal or profile change doesn't make a known hash public.
  new(result)
  result.lock.initSpinLock()

proc routingKey(hash: string): IndexHash =
  if hash.len notin [40, 64] or not hash.allCharsInSet(HexDigits): return
  for i, b in hexToBytes(hash[0..<40]): result[i] = b

proc excludePrivate*(excluded: DhtExclusions, hash, hashV1, hashV2: string) =
  if excluded == nil: return
  # Include both sides of a hybrid. DHT routing uses just the first 20
  # bytes of a v2 identity, even when a session has the full 32 bytes.
  let aliases = [routingKey(hash), routingKey(hashV1), routingKey(hashV2)]
  withSpinLock(excluded.lock):
    for key in aliases:
      if key != default(IndexHash): excluded.keys.incl(key)

proc excludes*(excluded: DhtExclusions, key: IndexHash): bool =
  if excluded == nil: return false
  withSpinLock(excluded.lock): result = key in excluded.keys

proc excludes(excluded: DhtExclusions, entry: DhtEntry): bool =
  excluded.excludes(routingKey(entry.infoHash)) or
    (entry.v2Hash.len > 0 and excluded.excludes(routingKey(entry.v2Hash)))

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

  proc resolveOne(index: DhtIndex, run: IndexRun, target: IndexHash): CpsVoidFuture {.cps.} =
    try:
      # Check again at admission: earlier probes in the batch can take
      # seconds, and a private alias can become known during that time.
      if not index.exclusions.excludes(target):
        let meta = await resolveDhtMetadata(target, run.cfg, run.stop)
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
      index.problem = "Couldn’t save the DHT index. Check available disk space."
    finally:
      dec run.pending

  proc collect(index: DhtIndex, run: IndexRun, previous: CpsVoidFuture): CpsVoidFuture {.cps.} =
    if previous != nil: await waitAll(previous)
    if run.stop.finished: return
    try:
      run.lease = run.cfg.sharedDht.openDhtSampleLease()
      while not run.stop.finished and run.lease.active:
        let sample = await run.lease.sampleInfohashBatch()
        if run.stop.finished: break
        if sample.len == 0:
          # The service enforces contact cooldowns and a ten-second global
          # interval. Check readiness more often during initial bootstrap.
          await sleepOrSignal(2500, run.stop)
          continue
        index.sampled += sample.len
        let missing = await unknownKeys(index.path, sample, index.exclusions)
        run.pending = missing.len
        var pos = 0
        while pos < missing.len and not run.stop.finished:
          # Bound both work and retained metadata. Two concurrent lookups
          # share the existing service and use at most four peer slots total.
          var requests: seq[CpsVoidFuture]
          let width = if run.cfg.maxPeers < 2: 1 else: 2
          while pos < missing.len and requests.len < width:
            requests.add(index.resolveOne(run, missing[pos]))
            inc pos
          await waitAll(requests)
          if index.problem.len != 0:
            await sleepOrSignal(30_000, run.stop)
        await sleepOrSignal(1000, run.stop)
      if not run.stop.finished: index.problem = "DHT is unavailable. Pause and resume indexing to retry."
    except CatchableError:
      if not run.stop.finished: index.problem = "Couldn’t update the index. Pause and resume indexing to retry."
    finally:
      if run.lease != nil: await waitAll(run.lease.close())
      if index.current == run: index.current = nil

  proc startIndex*(index: DhtIndex, cfg: ClientConfig) =
    let previous = index.stopIndex()
    if not index.enabled or index.unavailable.len > 0 or not cfg.enableDht or cfg.sharedDht == nil: return
    index.problem = ""
    let run = IndexRun(stop: newCpsVoidFuture(), cfg: cfg)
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
  withSpinLock(index.exclusions.lock):
    if index.exclusionCount != index.exclusions.keys.len:
      index.exclusionCount = index.exclusions.keys.len
      inc index.generation
  let run = index.current
  var nodes, pending = 0
  var message = index.problem
  if run != nil:
    pending = run.pending
    when declared(DhtSampleLease):
      let health = run.cfg.sharedDht.dhtHealth()
      nodes = health.nodes4 + health.nodes6
      if nodes == 0 and health.bootstrapFailures > 0 and message.len == 0:
        message = "Waiting for reachable DHT nodes. Bootstrap will retry."
  result = %*{"enabled": index.enabled, "running": run != nil,
              "unavailable": index.unavailable, "message": message,
              "nodes": nodes, "pending": pending, "sampled": index.sampled,
              "revision": $index.generation, "count": max(0, index.count)}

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
