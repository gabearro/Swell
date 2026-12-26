## Compact piece states shared by the GUI bridge and CLI.
import std/[deques, monotimes, times]
import cps/bittorrent/pieces

# The wire state stays psVerified for both kinds of committed pieces. The
# map also records how this run verified them, even between two UI samples.
const verifiedCells* = {'3', '6'}

const recentCheckLimit* = 128
type RecentChecks* = object
  # Owned by one event drain, so a new client always starts clean.
  admissions: Deque[tuple[index: int, started: MonoTime]]

proc rememberCheck*(checks: var RecentChecks, index: int, now = getMonoTime()) =
  ## Hashing and writing can both finish between two progress samples.
  ## Remember admission without delaying verification or waking the UI.
  if checks.admissions.len == recentCheckLimit:
    discard checks.admissions.popFirst()
  checks.admissions.addLast((index, now))

proc recentVerified*(checks: var RecentChecks, pm: PieceManager, now = getMonoTime()): string =
  ## Only a committed candidate may get an outline. Pending, rejected and
  ## cancelled pieces keep their authoritative map state and counters.
  while checks.admissions.len > 0 and
      now - checks.admissions.peekFirst().started >= initDuration(seconds = 2):
    discard checks.admissions.popFirst()
  when compiles(pm.pieces[0].optimisticVerified):
    for check in checks.admissions:
      let i = check.index
      if i >= 0 and i < pm.totalPieces and pm.pieces[i].state == psVerified and
          pm.pieces[i].optimisticVerified:
        if result.len > 0: result.add(',')
        result.addInt(i)

proc pieceStateToChar(state: PieceState): char =
  case state
  of psEmpty: '0'
  of psPartial: '1'
  of psComplete: '2'
  of psVerified: '3'
  of psFailed: '4'
  of psOptimistic: '5'

proc copyCells(dst: var string, pm: PieceManager, indices: Slice[int], verifiedOnly: bool) =
  when compiles(pm.optimisticVerified):
    # A restored seed can have millions of records. Its counters prove the
    # exact state without touching the individual records. Once an optimistic
    # commit has happened, inspect each piece to preserve the special cells.
    if pm.verifiedCount == pm.totalPieces and pm.optimisticVerified == 0:
      for i in indices: dst[i] = '3'
      return
  for i in indices:
    let state = pm.pieces[i].state
    when compiles(pm.pieces[i].optimisticVerified):
      if state == psVerified and pm.pieces[i].optimisticVerified:
        dst[i] = '6'
        continue
    dst[i] = if verifiedOnly and state != psVerified: '0' else: pieceStateToChar(state)

proc snapshotPieces*(pm: PieceManager, verifiedOnly = false): string =
  result = newString(pm.totalPieces)
  result.copyCells(pm, 0 ..< pm.totalPieces, verifiedOnly)

type PieceMapCache* = object
  # Shared by one transfer's heartbeat and direct reads under client.mtx.
  # The UI never reads the manager.
  owner: PieceManager
  revision: uint64
  cells: string

const
  MapBudget = 1024 * 1024
  MapLimit = 256 * 1024
  AvailabilityAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

func mapBudgetPerTransfer*(clients: int): int {.inline.} =
  ## Cap both the number of cells scanned in the background and the
  ## encoded availability bytes kept per background transfer.
  min(MapLimit, MapBudget div max(1, clients))

proc encodeAvailability*(copies: openArray[int], budget = high(int)): string =
  ## One ASCII digit per piece for small swarms, with '/' reserved for
  ## older senders' saturated 63+ values. Use the same fixed-width encoding
  ## across a large swarm so the inspector can seek to any piece in O(1).
  if copies.len == 0 or copies.len > budget: return
  # Most swarms fit in one digit. Emit them in one pass instead of first
  # scanning all the counters just to determine the maximum.
  var firstWide = 0
  if copies[0] <= 62:
    result = newString(copies.len)
    for i, count in copies:
      if count > 62:
        firstWide = i
        break
      result[i] = AvailabilityAlphabet[max(0, count)]
    if firstWide == 0: return
  if copies.len > (budget - 1) div 2: return ""
  var largest = copies[firstWide]
  for i in firstWide+1 ..< copies.len: largest = max(largest, copies[i])
  var width = 2
  while width < 6 and (largest shr (6 * width)) > 0: inc width
  if copies.len > (budget - 1) div width: return ""
  result = newString(1 + copies.len * width)
  result[0] = ':'
  var pos = 1
  for count in copies:
    let value = clamp(count, 0, high(int32).int)
    for digit in countdown(width - 1, 0):
      result[pos] = AvailabilityAlphabet[(value shr (6 * digit)) and 63]
      inc pos

proc sampleMap*(cache: var PieceMapCache, pm: PieceManager, clients: int,
                visible: bool): string =
  ## Called under client.mtx, only for maps larger than the exact sidebar
  ## strip. Divide a one-MiB working set across running clients and bound
  ## the cost of a cold scan for any one transfer. Every event owns its
  ## complete sample, so coalescing cannot lose a changed piece.
  when compiles(pm.pieceRevision):
    if pm != nil and pm.totalPieces in 1 .. mapBudgetPerTransfer(clients):
      let revision = pm.pieceRevision
      if cache.owner != pm or cache.revision != revision:
        when declared(changedPieceRanges):
          let previous = if cache.owner == pm: cache.revision else: high(uint64)
          if cache.cells.len != pm.totalPieces: cache.cells = newString(pm.totalPieces)
          for changed in pm.changedPieceRanges(previous):
            cache.cells.copyCells(pm, changed, false)
        else:
          cache.cells = snapshotPieces(pm)
        cache.owner = pm
        cache.revision = revision
      return cache.cells
  # Older engines have no position-sensitive revision. Large maps and
  # legacy engines continue to use an on-demand snapshot.
  cache = default(PieceMapCache)
  if visible and pm != nil: return snapshotPieces(pm)
