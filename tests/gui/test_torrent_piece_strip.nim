## Offline coverage for the sidebar's live, paused and session representations.
import std/[base64, strutils]
import cps/bittorrent/[metainfo, pieces]
import ../../examples/gui/torrent/[piece_map, piece_strip]

proc manager(count: int): PieceManager =
  newPieceManager(TorrentInfo(name: "strip", pieceLength: 1,
    pieces: repeat('x', 20 * count), totalLength: count.int64))

block boundedAvailability:
  let budget = mapBudgetPerTransfer(16)
  doAssert budget * 16 <= 1024 * 1024
  doAssert mapBudgetPerTransfer(1) == 256 * 1024
  var copies = newSeq[int](budget)
  copies[^1] = 62
  doAssert encodeAvailability(copies, budget) == repeat('A', budget - 1) & "+"
  doAssert encodeAvailability(copies, budget - 1) == ""
  copies[^1] = 63
  doAssert encodeAvailability(copies, budget) == ""
  doAssert encodeAvailability(copies) == ":" & repeat('A', budget * 2 - 1) & "/"
  doAssert encodeAvailability([0, 62, 4096], 9) == ""
  doAssert encodeAvailability([0, 62, 4096], 10) == ":AAAAA+BAA"
  doAssert encodeAvailability([63, 1, 0], 7) == ":A/ABAA"
  echo "PASS: bounded first-frame heatmaps and exact wide count fallback"

when declared(restoreVerifiedPiece):
  block completeMap:
    let pm = manager(2048)
    for i in 0..<pm.totalPieces: pm.restoreVerifiedPiece(i)
    var maps: PieceMapCache
    doAssert maps.sampleMap(pm, 1, true) == repeat('3', pm.totalPieces)
    doAssert snapshotPieces(pm) == repeat('3', pm.totalPieces)
    pm.resetPiece(123)
    doAssert pm.receiveBlock(123, 0, "x")
    pm.markOptimistic(123)
    pm.applyOptimisticVerification(123, true)
    when compiles(pm.pieces[123].optimisticVerified):
      doAssert snapshotPieces(pm)[123] == '6'
      doAssert maps.sampleMap(pm, 1, true)[123] == '6'

block exactPositions:
  doAssert isExactStrip("0123456", 7)
  doAssert not isExactStrip("", 0)
  doAssert not isExactStrip(repeat("AAA", 768), 2304)
  doAssert stripFromMap("") == ""
  doAssert stripFromMap("0123456") == "0123456"
  doAssert stripFromMap("07") == ""
  doAssert stripFromMap(repeat('3', 768)) == repeat('3', 768)
  doAssert stripFromMap(repeat('3', 768) & "?") == ""
  var cache: PieceStripCache
  let first = manager(4)
  doAssert cache.sampleStrip(first) == "0000"
  doAssert first.receiveBlock(2, 0, "x")
  doAssert cache.sampleStrip(first) == "0020"
  first.markOptimistic(2)
  let pending = cache.sampleStrip(first)
  doAssert pending == "0050"
  doAssert cache.sampleStrip(first) == pending
  first.applyOptimisticVerification(2, true)
  when compiles(first.pieces[2].optimisticVerified):
    doAssert cache.sampleStrip(first) == "0060"
  else:
    doAssert cache.sampleStrip(first) == "0030"
  doAssert pending == "0050"
  # The second manager has identical counters and revision but different positions.
  let second = manager(4)
  doAssert second.receiveBlock(0, 0, "x")
  second.markOptimistic(0)
  second.applyOptimisticVerification(0, true)
  doAssert cache.sampleStrip(second) == snapshotPieces(second)
  doAssert cache.sampleStrip(nil) == ""
  doAssert cache.sampleStrip(first) == snapshotPieces(first)

block orderedRegions:
  # At 769 pieces, the first bucket contains two pieces. All others hold one.
  let strip = stripFromMap("653124560" & repeat('0', 759) & "4")
  doAssert strip.len == 768 * 3
  doAssert strip[0 ..< 24] == "ggQ/AAAAPAAPAAgAAQ//AAAA"
  doAssert strip[^3 .. ^1] == "AAg"
  doAssert stripFromMap(repeat("6154", 768)) == repeat("QQ0", 768)
  # A single check, failure, or partial piece remains visible at large scales.
  let tiny = "6" & repeat('0', 255) & repeat('6', 255) & "1" &
             "54" & repeat('0', 768 * 256 - 514)
  doAssert stripFromMap(tiny)[0 ..< 9] == "BBA++BAAw"
  doAssert stripFromMap(repeat(repeat('1', 31) & "0", 768)) == repeat("AAP", 768)

block liveMatchesDetail:
  let pm = manager(2317)
  var cache: PieceStripCache
  doAssert cache.sampleStrip(pm) == repeat("AAA", 768)
  for i in [0, 3, 5, 951, 1720, 2316]:
    doAssert pm.receiveBlock(i, 0, "x")
  pm.markOptimistic(3)
  pm.markOptimistic(5)
  pm.applyOptimisticVerification(5, true)
  pm.applyVerification(951, false)
  pm.applyVerification(1720, true)
  let before = cache.sampleStrip(pm)
  doAssert before == stripFromMap(snapshotPieces(pm))
  doAssert cache.sampleStrip(pm) == before
  when compiles(pm.pieceRevision):
    # No aggregate counter changes between samples, but the pending check moved.
    pm.resetPiece(3)
    doAssert pm.receiveBlock(2000, 0, "x")
    pm.markOptimistic(2000)
    doAssert cache.sampleStrip(pm) != before
    doAssert cache.sampleStrip(pm) == stripFromMap(snapshotPieces(pm))
  pm.resetPiece(2316)
  doAssert cache.sampleStrip(pm) == stripFromMap(snapshotPieces(pm))

block persistedPositions:
  doAssert stripFromSnapshot("gQE=", 9) == "300000033"
  for n in [1, 2, 7, 8, 9, 15, 17, 24, 767, 768, 769, 771, 1541, 7229, 196609]:
    var states = repeat('0', n)
    var bits = newString((n + 7) div 8)
    for i in 0 ..< n:
      if i mod 11 in [0, 2, 6, 8] or i == n - 1:
        states[i] = '3'
        bits[i shr 3] = char(ord(bits[i shr 3]) or (1 shl (i and 7)))
    doAssert stripFromSnapshot(encode(bits), n) == stripFromMap(states)
  for invalid in ["", "AA", "A===", "?A==", "-A==", "AA=A", "AA==\n",
                  "AA==AA==", "AAA=", "AAAA", "AR==", "gA=="]:
    doAssert stripFromSnapshot(invalid, 1) == ""
  doAssert stripFromSnapshot("AAB=", 16) == ""
  doAssert stripFromSnapshot("AQ==", 0) == ""
  doAssert stripFromSnapshot("AQ==", -1) == ""
  doAssert stripFromSnapshot("AQ==", high(int)) == ""

echo "Torrent piece strip tests passed"
