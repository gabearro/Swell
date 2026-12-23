## Run with nim c -d:release -r benchmarks/file_samples.nim
## Measure construction of visible Files samples, excluding disk/network/UI work.
import std/[monotimes, strutils, times]
import cps/bittorrent/[metainfo, pieces]
import ../examples/gui/torrent/[piece_map, file_progress]

const
  Count = 250_003
  Size = 32_768
  Rounds = 100

proc measure(files: int) =
  let payload = Count.int64 * Size - 113
  var info = TorrentInfo(name: "synthetic", totalLength: payload, pieceLength: Size,
                         pieces: repeat('x', 20 * Count))
  for i in 0..<files:
    let length = payload * (i + 1) div files - payload * i div files
    info.files.add FileEntry(path: $i, length: length)
  let pm = newPieceManager(info)
  for i in 0..<Count:
    if (i mod 7) in [0, 3, 5]: pm.restoreVerifiedPiece(i)
  var cache: FileProgressCache
  cache.captureFiles(pm)
  doAssert cache.fileFractions(info) == verifiedFileProgress(info, snapshotPieces(pm))

  var reference, updated, unchanged: Duration
  for i in 1..Rounds:
    let piece = i * 7
    pm.resetPiece(piece)
    pm.restoreVerifiedPiece(piece + 1)
    let before = getMonoTime()
    let expected = verifiedFileProgress(info, snapshotPieces(pm))
    let start = getMonoTime()
    cache.captureFiles(pm)
    let current = cache.fileFractions(info)
    let middle = getMonoTime()
    cache.captureFiles(pm)
    let repeated = cache.fileFractions(info)
    let finish = getMonoTime()
    reference += start - before
    updated += middle - start
    unchanged += finish - middle
    doAssert current == expected and repeated == expected
  echo Count, " pieces, ", files, " files, ", Rounds, " rounds"
  echo "Full map and byte counts ", reference.inMicroseconds.float / Rounds, " us/sample"
  echo "Updated bitfield and byte counts ", updated.inMicroseconds.float / Rounds, " us/sample"
  echo "No verified changes ", unchanged.inMicroseconds.float / Rounds, " us/sample"

measure(24)
measure(10_000)
