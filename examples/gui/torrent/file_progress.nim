## Exact payload progress for Files. A compact wire bitfield can be sampled
## under the client mutex. Counting bytes belongs outside the critical section.
import std/bitops
import cps/bittorrent/[metainfo, pieces]
from cps/bittorrent/peer_protocol import hasPiece
import ./piece_map

type FileProgressCache* = object
  owner: PieceManager
  revision: uint64
  pending: seq[byte]
  values: seq[float]

proc fileRevision*(pm: PieceManager): uint64 {.inline.} =
  when declared(verifiedRevision): pm.verifiedRevision
  elif declared(pieceRevision): pm.pieceRevision
  else: 0'u64

proc verifiedFileFraction*(states: string | seq[byte], size, start, length: int64): float =
  ## Files can share a piece. Gaps after short v1/v2 tails never count.
  if length == 0: return 1.0
  if size <= 0 or start < 0 or length < 0 or length > high(int64) - start: return -1.0
  let stop = start + length
  var verified = 0'i64
  var pos = start
  while pos < stop:
    let pi = int(pos div size)
    let offset = pos mod size
    let n = min(stop - pos, size - offset)
    when states is string:
      if pi >= states.len: break
      if states[pi] in verifiedCells: verified += n
    else:
      let first = pi shr 3
      if first >= states.len: break
      if offset == 0 and (pi and 7) == 0:
        # Count groups of eight whole pieces at once, leaving at most two
        # partial bytes at the file boundaries. No partial payload rounds up.
        let bytes = min(int(((stop - pos) div size) shr 3), states.len - first)
        if bytes > 0:
          var i = first
          let after = first + bytes
          var hits = 0
          while i + 8 <= after:
            var word: uint64
            copyMem(addr word, unsafeAddr states[i], sizeof(word))
            hits += countSetBits(word)
            i += 8
          while i < after:
            hits += countSetBits(states[i])
            inc i
          verified += hits.int64 * size
          pos += bytes.int64 * 8 * size
          continue
      if states.hasPiece(pi): verified += n
    pos += n
  verified.float / length.float

proc verifiedFileProgress*(info: TorrentInfo, states: string | seq[byte]): seq[float] =
  let size = info.pieceLength.int64
  if size <= 0: return
  result = newSeqOfCap[float](info.files.len)
  var start = 0'i64
  for f in info.files:
    result.add verifiedFileFraction(states, size, start, f.length)
    start += f.length
    when compiles(f.padLength): start += f.padLength

proc captureFiles*(cache: var FileProgressCache, pm: PieceManager) =
  ## Called under the mutex, only for a visible multi-file transfer. Keep the
  ## snapshot independent from the manager as more pieces can commit immediately.
  when declared(verifiedRevision) or declared(pieceRevision):
    let revision = pm.fileRevision
    if cache.owner == pm and cache.revision == revision: return
    cache.owner = pm
    cache.revision = revision
  cache.pending = pm.generateBitfield()

proc fileFractions*(cache: var FileProgressCache, info: TorrentInfo): seq[float] =
  ## Return a complete sample even on a cache hit. The GUI mailbox can coalesce
  ## progress events before the first snapshot has been consumed.
  if cache.pending.len > 0:
    cache.values = verifiedFileProgress(info, cache.pending)
    reset(cache.pending)
  result = cache.values
