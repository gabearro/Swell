## Bounded sidebar snapshots. Short strips use the detail map verbatim.
## Longer strips use three base64 digits per consecutive group of pieces.
import std/bitops
import cps/bittorrent/pieces
import ./piece_map

const
  Columns = 768
  Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  Indexed = compiles(default(PieceManager).pieceRegions) and
            compiles(default(PieceManager).pieceRevision)

func isExactStrip*(strip: string, count: int): bool {.inline.} =
  ## Some large torrents have exactly as many pieces as there are bytes
  ## in a compressed strip. Only the small representation holds states.
  count in 1..Columns and strip.len == count

proc keepVerified*(strip: var string, count: int) =
  ## If the worker exits without a final snapshot, incoming bytes and
  ## pending jobs are gone. Keep each region's two verified densities.
  if strip.isExactStrip(count):
    for cell in strip.mitems:
      if cell notin verifiedCells: cell = '0'
  elif count > Columns and strip.len == Columns * 3:
    for i in countup(2, strip.high, 3): strip[i] = Alphabet[0]
  else:
    strip = ""

when Indexed:
  static: doAssert MaxPieceRegions == Columns
  type Region = PieceRegion
else:
  type Region = object
    total, verified, optimisticVerified, partial, pending, failed: int

type PieceStripCache* = object
  owner: PieceManager
  value: string
  when Indexed:
    revision: uint64
  else:
    counters: tuple[downloaded: int64, completed, verified, pending: int]

proc scaled(n, total, maximum: int): int {.inline.} =
  if n == 0: return 0
  if n == total: return maximum
  # Reserve 63 for full verification and keep sub-pixel contributions visible.
  clamp((n * maximum + total div 2) div total, 1, min(62, maximum))

proc appendRegion(dst: var string, r: Region) =
  dst.add Alphabet[scaled(r.verified, r.total, 63)]
  dst.add Alphabet[scaled(r.optimisticVerified, r.total, 63)]
  var status = scaled(r.partial, r.total, 15)
  if r.pending > 0: status = status or 16
  if r.failed > 0: status = status or 32
  dst.add Alphabet[status]

iterator boundaries(count: int): int =
  # ceil(column * count / width) inverts the engine's floor(piece * width / count).
  let width = min(count, Columns)
  let whole = count div width
  let extra = count mod width
  for i in 1 .. width:
    yield i * whole + (i * extra + width - 1) div width

proc compress(source: string | PieceManager, count: int): string =
  result = newStringOfCap(Columns * 3)
  var pos = 0
  for stop in boundaries(count):
    var r = Region(total: stop - pos)
    while pos < stop:
      when source is string:
        case source[pos]
        of '0': discard
        of '1', '2': inc r.partial
        of '3': inc r.verified
        of '4': inc r.failed
        of '5': inc r.pending
        of '6':
          inc r.verified
          inc r.optimisticVerified
        else: return ""
      else:
        # Older engines have no index. Avoid allocating a full detail map.
        case source.pieces[pos].state
        of psEmpty: discard
        of psPartial, psComplete: inc r.partial
        of psVerified:
          inc r.verified
          when compiles(source.pieces[pos].optimisticVerified):
            if source.pieces[pos].optimisticVerified: inc r.optimisticVerified
        of psFailed: inc r.failed
        of psOptimistic: inc r.pending
      inc pos
    result.appendRegion(r)

proc stripFromMap*(states: string): string =
  if states.len > Columns: return compress(states, states.len)
  for c in states:
    if c notin {'0'..'6'}: return ""
  states

proc sampleStrip*(cache: var PieceStripCache, pm: PieceManager): string =
  ## Called under the client mutex. Each event gets a complete value so
  ## dropping an intermediate progress event never leaves an obsolete strip.
  if pm == nil or pm.totalPieces <= 0:
    cache = default(PieceStripCache)
    return ""
  when Indexed:
    let revision = pm.pieceRevision
    if pm == cache.owner and revision == cache.revision: return cache.value
    cache.revision = revision
  else:
    # Legacy engines can detect changes to totals only. Equal-count position
    # swaps become visible on the next change to these counters.
    let counters = (pm.downloaded, pm.completedCount, pm.verifiedCount, pm.optimisticCount)
    if pm == cache.owner and counters == cache.counters: return cache.value
    cache.counters = counters
  cache.owner = pm
  if pm.totalPieces <= Columns:
    cache.value = snapshotPieces(pm)
  else:
    when Indexed:
      cache.value = newStringOfCap(Columns * 3)
      for r in pm.pieceRegions: cache.value.appendRegion(r)
    else:
      cache.value = compress(pm, pm.totalPieces)
  cache.value

const Sextet = block:
  var table: array[char, int]
  for v in table.mitems: v = -1
  for i, c in Alphabet: table[c] = i
  table

proc stripFromSnapshot*(snapshot: string, count: int): string =
  ## Stream the persisted LSB-first verified bitset directly into regions.
  ## Validate canonical padded base64 and the unused bits in the last byte.
  if count <= 0: return ""
  let bytes = (count - 1) div 8 + 1
  if snapshot.len != (bytes + 2) div 3 * 4: return ""
  let digits = (bytes * 4 + 2) div 3
  for i in digits ..< snapshot.len:
    if snapshot[i] != '=': return ""

  result = newStringOfCap(if count <= Columns: count else: Columns * 3)
  var pos, digit, buffer, available, packed: int
  for stop in boundaries(count):
    var r = Region(total: stop - pos)
    while pos < stop:
      if (pos and 7) == 0:
        while available < 8:
          let n = Sextet[snapshot[digit]]
          if n < 0: return ""
          inc digit
          buffer = (buffer shl 6) or n
          available += 6
        available -= 8
        packed = buffer shr available
        buffer = buffer and ((1 shl available) - 1)
      let take = min(stop - pos, 8 - (pos and 7))
      r.verified += countSetBits(packed and ((1 shl take) - 1))
      packed = packed shr take
      pos += take
    if count <= Columns:
      result.add(if r.verified == 0: '0' else: '3')
    else:
      result.appendRegion(r)
  if buffer != 0 or packed != 0: return ""
