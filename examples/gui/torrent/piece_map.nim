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
  # Private to one drainClientEvents task. The UI never reads the manager.
  owner: PieceManager
  revision: uint64
  cells: string

const
  MapBudget = 1024 * 1024
  MapLimit = 256 * 1024

proc sampleMap*(cache: var PieceMapCache, pm: PieceManager, clients: int,
                visible: bool): string =
  ## Called under client.mtx, only for maps larger than the exact sidebar
  ## strip. Divide a one-MiB working set across running clients and bound
  ## the cost of a cold scan for any one transfer. Every event owns its
  ## complete sample, so coalescing cannot lose a changed piece.
  when compiles(pm.pieceRevision):
    if pm != nil and pm.totalPieces in 1 .. min(MapLimit, MapBudget div max(1, clients)):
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
