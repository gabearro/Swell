## Additional scalar measurements for the opt-in Activity window. No peer
## addresses, tracker URLs, paths or torrent identifiers cross this boundary.
import std/[atomics, locks, monotimes, tables]
import cps/bittorrent/peer
import ./peer_rates

type
  ArchiveChannel* = object
    peers*, active*: int
    down*, up*: float

  ArchiveRates = object
    sources: array[9, ArchiveChannel]
    transports: array[3, ArchiveChannel]
    read, write, hash: float

  ArchiveCounts = object
    hits, misses, attempts, successes: int64

  ActivityBreakdown* = ref object
    generation: int64
    rates: ArchiveRates
    counts: ArchiveCounts

  ArchiveTransfer = object
    previous: ArchiveCounts
    samples: int
    sum: ArchiveRates
    baseline: bool

  ArchiveInterval* = object
    # Owned by the main thread. Inactive clients age out on the next read.
    transfers: Table[int, ArchiveTransfer]
    counts: ArchiveCounts
    serial: int64

  ArchiveReport* = object
    session*, serial*: int64
    sources*: array[9, ArchiveChannel]
    transports*: array[3, ArchiveChannel]
    read*, write*, hash*, lagMs*: float
    hits*, misses*, attempts*, successes*: int64

# Only the opt-in generation and reactor timer maximum cross executors.
# A generation change invalidates queued, pre-clear transfer messages.
var generation: Atomic[int64]
var timerLock: Lock
var latestSession: int64
var peakMs = -1.0
initLock(timerLock)

proc setRecording*(period: var ArchiveInterval, enabled: bool) =
  # Reset the timer and its session together. An old timer may be finishing
  # concurrently with Clear or a rapid off/on. Never take this lock in the
  # peer counter pass or while rendering the report.
  withLock timerLock:
    peakMs = -1.0
    if enabled: latestSession = max(latestSession + 1, getMonoTime().ticks)
    generation.store((if enabled: latestSession else: 0'i64), moRelease)
  period = ArchiveInterval()

proc recordingActivity*(): bool {.inline.} =
  generation.load(moAcquire) != 0

proc archiveSession*(sampledAt: float): int64 {.inline.} =
  # A delayed engine event can be captured after Clear or a fresh opt-in.
  let current = generation.load(moAcquire)
  if current > 0 and (sampledAt == 0 or sampledAt >= current.float / 1e9): result = current

proc archiveSession*(sample: ActivityBreakdown): int64 {.inline.} =
  if sample != nil: result = sample.generation

proc captureBreakdown*(sampledAt = 0.0): ActivityBreakdown =
  let current = archiveSession(sampledAt)
  if current != 0: result = ActivityBreakdown(generation: current)

proc observeReactorCycle*(started, interval: float) =
  ## Peak overshoot of the existing one-second maintenance timer. Zero
  ## is a valid observation. A missing timer uses the negative sentinel.
  if not recordingActivity(): return
  withLock timerLock:
    let current = generation.load(moAcquire)
    if current != 0 and started >= current.float / 1e9:
      peakMs = max(peakMs, max(0.0, interval - 1.0) * 1000.0)

func sourceIndex(source: PeerSource): int =
  # Explicit wire order, independent of engine enum values.
  case source
  of srcTracker: 0
  of srcDht: 1
  of srcPex: 2
  of srcLsd: 3
  of srcIncoming: 4
  of srcHolepunch: 5
  else:
    when declared(srcManual) and declared(srcMagnet):
      if source == srcManual: return 6
      if source == srcMagnet: return 7
    8

proc observe(channel: var ArchiveChannel, traffic: PeerTraffic, active: bool) {.inline.} =
  inc channel.peers
  if active: inc channel.active
  channel.down += traffic.down
  channel.up += traffic.up

proc observe*(sample: ActivityBreakdown, transport: TransportKind,
              source: PeerSource, traffic: PeerTraffic, active: bool) {.inline.} =
  # Called by the existing counter pass. Smoothed rates can outlive a burst,
  # so only actual byte deltas count as payload-active observations.
  let index = if transport == ptUtp: 1 elif transport == ptWebRtc: 2 else: 0
  sample.rates.transports[index].observe(traffic, active)
  sample.rates.sources[source.sourceIndex].observe(traffic, active)

proc diskSample*(sample: ActivityBreakdown, read, write, hash: float, hits, misses: int64) =
  sample.rates.read = read
  sample.rates.write = write
  sample.rates.hash = hash
  sample.counts.hits = hits
  sample.counts.misses = misses

proc add(channel: var ArchiveChannel, value: ArchiveChannel, scale = 1.0) =
  channel.peers += value.peers
  channel.active += value.active
  channel.down += value.down * scale
  channel.up += value.up * scale

proc collect*(period: var ArchiveInterval, id: int, sample: ActivityBreakdown,
              attempts, successes: int, newRun: bool) =
  if sample == nil or sample.generation != generation.load(moAcquire): return
  let transfer = addr period.transfers.mgetOrPut(id, ArchiveTransfer())
  var current = sample.counts
  current.attempts = attempts
  current.successes = successes
  # The first heartbeat after opt-in establishes a baseline. Each resumed
  # client has fresh counters, even if they already exceed the old totals.
  if transfer.baseline or newRun:
    template count(field: untyped) =
      let old = transfer.previous.field
      let value = current.field
      period.counts.field += (if newRun or value < old: value else: value - old)
    count(hits)
    count(misses)
    count(attempts)
    count(successes)
  transfer.previous = current
  transfer.baseline = true
  inc transfer.samples
  for i, channel in sample.rates.sources: transfer.sum.sources[i].add(channel)
  for i, channel in sample.rates.transports: transfer.sum.transports[i].add(channel)
  transfer.sum.read += sample.rates.read
  transfer.sum.write += sample.rates.write
  transfer.sum.hash += sample.rates.hash

proc takeReport*(period: var ArchiveInterval): ArchiveReport =
  # Two idle windows can have identical counters. Distinguish a fresh read
  # from a missing bridge response without writing timestamps or peer IDs.
  inc period.serial
  result.serial = period.serial
  withLock timerLock:
    result.session = generation.load(moAcquire)
    result.lagMs = peakMs
    peakMs = -1.0
  result.hits = period.counts.hits
  result.misses = period.counts.misses
  result.attempts = period.counts.attempts
  result.successes = period.counts.successes
  reset(period.counts)
  var expired: seq[int]
  for id, transfer in period.transfers.mpairs:
    if transfer.samples == 0:
      expired.add(id)
      continue
    # Rates are averaged within each transfer and then added. Peer counts
    # remain observations, so combining windows preserves the denominator.
    let scale = 1.0 / transfer.samples.float
    for i, channel in transfer.sum.sources: result.sources[i].add(channel, scale)
    for i, channel in transfer.sum.transports: result.transports[i].add(channel, scale)
    result.read += transfer.sum.read * scale
    result.write += transfer.sum.write * scale
    result.hash += transfer.sum.hash * scale
    transfer.samples = 0
    reset(transfer.sum)
  for id in expired: period.transfers.del(id)
