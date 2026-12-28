## Process-local descriptor headroom for the GUI and command-line runner.
import std/[monotimes, times]
when defined(posix):
  import std/posix

const TorrentDescriptorTarget* = 4096
  ## Four 400-peer swarms can use two descriptors per TCP socket under
  ## backpressure. Leave room for files, incoming handshakes and session saves.

when defined(posix):
  proc capacity(value: int): int =
    # Some platforms encode RLIM_INFINITY as all ones in an unsigned rlim_t.
    if value < 0: high(int) else: value

proc ensureTorrentDescriptors*(): int {.gcsafe.} =
  ## Call before opening listeners or starting workers. Return the effective
  ## soft limit, or zero when it is unavailable. Never lower an inherited
  ## limit, change the hard limit, or modify other processes.
  when defined(posix):
    var limits: RLimit
    if getrlimit(RLIMIT_NOFILE, limits) != 0: return 0
    result = capacity(limits.rlim_cur)
    var target = min(TorrentDescriptorTarget, capacity(limits.rlim_max))
    while target > result:
      limits.rlim_cur = target
      if setrlimit(RLIMIT_NOFILE, limits) == 0:
        if getrlimit(RLIMIT_NOFILE, limits) == 0:
          return capacity(limits.rlim_cur)
        return target
      # Some systems enforce a kernel ceiling below an unlimited hard limit.
      target = target div 2
  else:
    return 0

type PeerBudget*[Client] = object
  ## Owned by the transfer executor. A client keeps its reservation through
  ## stop, even if a replacement with the same library ID is already queued.
  descriptorLimit*: int
  entries: seq[tuple[client: Client, requested, limit: int]]
  draining: bool
  cursor: int
  nextCheck, rotateAt: MonoTime

proc capacityForPeers[T](budget: PeerBudget[T]): int =
  # Fall back to the typical macOS launch limit if querying failed.
  if budget.descriptorLimit > 0: budget.descriptorLimit else: 256

proc pendingPeerLimit*[T](budget: PeerBudget[T]): int =
  ## Cap incoming handshakes before the dispatcher knows their torrent.
  clamp(budget.capacityForPeers div 32, 1, 128)

proc payloadCacheLimit*[T](budget: PeerBudget[T]): int =
  ## Shared by all disk workers, including active seeds. Keep the rest
  ## for sockets, transient file opens and session writes.
  min(1024, max(0, budget.capacityForPeers - 32) div 4)

proc peerSlots*[T](budget: PeerBudget[T]): int =
  ## Aggregate slots across all transfers, including outstanding dials.
  ## A backpressured TCP connection can own a second selector descriptor.
  let capacity = budget.capacityForPeers
  let process = clamp(capacity div 8, 16, 64)
  let available = max(0, capacity - process - 2 * budget.pendingPeerLimit)
  # Include cached files, announce, scrape and web seeds. Even if every
  # transfer hits its per-client cache limit, all retained files together
  # are bounded by payloadCacheLimit. Leave a quarter for traffic.
  let files = min(32 * budget.entries.len, budget.payloadCacheLimit)
  let overhead = min(files + 32 * budget.entries.len, available - available div 4)
  (available - overhead) div 2

proc occupied[T](client: T): int {.inline.} =
  client.connectedPeerCount + client.halfOpenCount

proc sparePeerSlots*[T](budget: PeerBudget[T]): int =
  ## Background lookups can use idle capacity without forcing peers out.
  result = budget.peerSlots()
  for entry in budget.entries: result -= entry.client.occupied()
  result = max(0, result)

template requestedSlots(entry: untyped): int =
  (if entry.limit > 0: entry.limit else: entry.requested)

proc fairLevel[T](budget: PeerBudget[T], slots, ceiling: int, chargeOpen: bool): int =
  # Highest equal allowance that fits after respecting explicit limits.
  # In the admission pass a live socket still counts even above that limit.
  var upper = ceiling
  var level = ceiling
  while level > 0:
    var demand = 0
    for entry in budget.entries:
      let requested = min(requestedSlots(entry), level)
      demand += (if chargeOpen: max(entry.client.occupied, requested) else: requested)
      if demand > slots: break
    if demand <= slots: result = level
    else: upper = level - 1
    if result >= upper: break
    level = result + (upper - result + 1) div 2

proc rebalance[T](budget: var PeerBudget[T], now = default(MonoTime)) =
  budget.draining = false
  if budget.entries.len == 0: return
  let slots = budget.peerSlots
  let share = slots div budget.entries.len
  if share == 0:
    # Keep connected peers. Rotate spare admission slots among the idle
    # swarms so one unreachable transfer cannot block another indefinitely.
    var spare = slots
    for entry in budget.entries: spare -= entry.client.occupied
    budget.draining = slots > 0
    if now != default(MonoTime):
      if budget.rotateAt == default(MonoTime):
        budget.rotateAt = now + initDuration(seconds = 10)
      elif budget.rotateAt <= now:
        budget.cursor = (budget.cursor + max(1, spare)) mod budget.entries.len
        budget.rotateAt = now + initDuration(seconds = 10)
    for i in 0 ..< budget.entries.len:
      let entry = budget.entries[(budget.cursor + i) mod budget.entries.len]
      if entry.client.occupied > 0:
        entry.client.config.maxPeers = 1
      elif spare > 0:
        entry.client.config.maxPeers = 1
        dec spare
      else:
        entry.client.config.maxPeers = 0
    return
  budget.rotateAt = default(MonoTime)
  budget.cursor = 0
  # An older swarm can still be above its new share. Never give its open
  # sockets to another client until disconnects actually free those slots.
  # Distribute capacity left by small explicit limits among larger swarms.
  # Include the integer remainder. With 100 torrents and 472 slots,
  # rounding every allowance down would leave 72 connections unused.
  var extra = slots mod budget.entries.len
  var receivers = 0
  for entry in budget.entries:
    let requested = requestedSlots(entry)
    if requested > share: inc receivers
    else: extra += share - requested
  # Separate the steady-state target from the number we can admit now.
  # Otherwise a small newcomer can briefly halve the incumbent's cap,
  # disconnecting useful peers only to dial replacements a second later.
  # The final pass can give each receiver one extra slot. Raise the
  # common level first if some swarms can use more than one, even when
  # the other limits exactly match the equal share.
  let targetLevel = if receivers == 0 or extra <= receivers: share
                    else: budget.fairLevel(slots, share + extra, false)
  let available = budget.fairLevel(slots, targetLevel, true)
  budget.draining = available < targetLevel
  var remainder = slots
  for entry in budget.entries: remainder -= min(requestedSlots(entry), targetLevel)
  var free = slots
  for entry in budget.entries:
    let occupied = entry.client.occupied
    var target = min(requestedSlots(entry), targetLevel)
    # Keep an already connected or dialing peer when this swarm can
    # use a remainder slot. Preserve the target while excess peers drain.
    if occupied > targetLevel and requestedSlots(entry) > targetLevel and remainder > 0:
      inc target
      dec remainder
    entry.client.config.maxPeers = min(target, max(available, occupied))
    free -= max(occupied, entry.client.config.maxPeers)
    if occupied > target: budget.draining = true
  # Hand out only genuinely free slots. The admission level may still
  # be below the target if another transfer is closing connections.
  for entry in budget.entries:
    if free <= 0: break
    if entry.client.config.maxPeers == available and requestedSlots(entry) > available:
      inc entry.client.config.maxPeers
      dec free

proc registerTransfer*[T](budget: var PeerBudget[T], client: T, limit = 0) =
  ## Apply the current runtime allowance before a new client's first dial.
  ## Retain the requested value separately for when capacity returns.
  let requested = max(1, client.config.maxPeers)
  budget.entries.add((client, requested, max(0, limit)))
  budget.rebalance()

proc setTransferLimit*[T](budget: var PeerBudget[T], client: T, limit: int): bool =
  ## Zero restores the current default, even after global settings changed.
  for entry in budget.entries.mitems:
    if entry.client == client:
      # Batch priority/rate edits also carry unchanged connection limits.
      # Do not reschedule the whole library once per selected transfer.
      let updated = max(0, limit)
      if entry.limit != updated:
        entry.limit = updated
        budget.rebalance()
      return true

proc releaseTransfer*[T](budget: var PeerBudget[T], client: T) =
  ## Release by object identity after sockets and files have been closed.
  for i, entry in budget.entries:
    if entry.client == client:
      budget.entries.del(i)
      budget.rebalance()
      break

proc setRequestedPeers*[T](budget: var PeerBudget[T], requested: int) =
  ## Apply a settings change without saving a temporary runtime cap.
  for entry in budget.entries.mitems: entry.requested = max(1, requested)
  budget.rebalance()

proc refreshPeerLimits*[T](budget: var PeerBudget[T], now = default(MonoTime)) =
  ## Only a contended budget needs periodic work. At most one scan per
  ## second regardless of the number of transfers posting progress.
  if not budget.draining: return
  let tick = if now == default(MonoTime): getMonoTime() else: now
  if tick < budget.nextCheck: return
  budget.nextCheck = tick + initDuration(seconds = 1)
  budget.rebalance(tick)

proc clearTransfers*[T](budget: var PeerBudget[T]) =
  ## Release all references after a complete shutdown.
  budget.entries.setLen(0)
  budget.draining = false
  budget.nextCheck = default(MonoTime)
  budget.rotateAt = default(MonoTime)
  budget.cursor = 0
