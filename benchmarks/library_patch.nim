## Run with nim c -d:release -r benchmarks/library_patch.nim
include ../examples/gui/torrent/bridge

bridgeResetForTest()
let largeMap = repeat("3300", 62_500)
let largeStrip = stripFromMap(largeMap)
doAssert largeStrip.len == 768 * 3
for i in 1..20:
  gTorrents.add TorrentState(id: i, name: "Torrent " & $i,
    pieceCount: 250_000, pieceMapData: largeMap, pieceStrip: largeStrip,
    progress: 0.5, verifiedPieces: 125_000)

var bytes = 0
const rounds = 100
let start = getMonoTime()
for i in 1..rounds:
  gTorrents[0].downloadRate = float(i)
  bytes += buildPatchBinary(false, dmTorrents).len
let elapsed = (getMonoTime() - start).inMicroseconds
echo "20 torrents x 250k pieces, mean library patch ", elapsed.float / rounds.float,
  " us, ", bytes div rounds, " bytes"
let changed = buildPatchBinary(false, dmTorrents, [0])
doAssert changed.len < 5_000
echo "One changed 250k-piece row, ", changed.len, " bytes"

# A large collection of seeds receiving a progress tick without any changes.
# Include queueing and UI processing in the measured interval.
bridgeResetForTest()
const seeds = 500
for i in 1..seeds:
  gTorrents.add TorrentState(id: i, name: "Seed " & $i, clientActive: true,
    status: tsSeeding, pieceCount: 20, pieceStrip: repeat('3', 20), progress: 1.0, verifiedPieces: 20,
    wantedProgress: 1, totalSize: 1_000_000, wantedBytes: 1_000_000, completedDate: "Yesterday")

proc seedTick(): int =
  for id in 1..seeds:
    pushEvent UiEvent(kind: uiProgress, torrentId: id, intParam3: 20,
      floatParam5: 1, floatParam6: 1_000_000, totalPieces: 20, pieceStrip: repeat('3', 20),
      wantedProgress: 1, wantedBytes: 1_000_000)
  discard processUiEvents()
  if gDirtyMask != 0:
    result = buildPatchBinary(false, gDirtyMask).len
    gDirtyMask = 0

discard seedTick()
var idleTimes: seq[int64]
var idleBytes = 0
for i in 1..rounds:
  let tick = getMonoTime()
  idleBytes += seedTick()
  idleTimes.add((getMonoTime() - tick).inMicroseconds)
idleTimes.sort()
echo seeds, " unchanged seeds, median UI tick ", idleTimes[rounds div 2],
  " us, ", idleBytes div rounds, " bytes"

# One active uploader in the same library. Time receiving the event, updating
# aggregate status and encoding every field destined for Swift.
gRuntime.publishedCount = gTorrents.len
for negotiated in [false, true]:
  var samples: seq[int64]
  var patchBytes = 0
  for i in 1 .. rounds:
    let tick = getMonoTime()
    pushEvent UiEvent(kind: uiProgress, torrentId: 250, intParam3: 20,
      floatParam2: i.float, floatParam5: 1, totalPieces: 20, floatParam6: 1_000_000, pieceStrip: repeat('3', 20),
      wantedProgress: 1, wantedBytes: 1_000_000)
    let change = processUiEvents(indexedUpdates = negotiated)
    let patch = buildPatchBinary(false, gDirtyMask, change.changedRows)
    gDirtyMask = 0
    doAssert patch.len > 0
    doAssert (change.changedRows == @[249]) == negotiated
    patchBytes += patch.len
    samples.add((getMonoTime() - tick).inMicroseconds)
  samples.sort()
  echo (if negotiated: "One row" else: "Full library"), ", median UI tick ",
    samples[rounds div 2], " us, ", patchBytes div rounds, " bytes"

# Large, fully paused sessions can be restored and saved without opening
# files, creating clients or touching the user's preferences.
bridgeResetForTest()
const archiveCount = 10_000
var entries = newJArray()
for i in 0 ..< archiveCount:
  entries.add %*{"path": "/Library Test/" & $i & ".torrent", "name": "Archive " & $i,
    "infoHash": i.toHex(40), "paused": true, "addedDate": "2026-01-01",
    "totalSize": 1000000, "pieceCount": 20, "pieceLength": 50_000,
    "filePriorities": ["normal", "skip"], "policy": {"position": archiveCount - i, "tags": "Archive"}}
let session = %*{"torrents": entries}
let loaded = getMonoTime()
doAssert restoreSessionFromJson(session) == 0
doAssert gTorrents.len == archiveCount and gTorrents[0].policy.position == archiveCount - 1
echo archiveCount, " paused transfers, restore excluding JSON parsing ",
  (getMonoTime() - loaded).inMilliseconds, " ms"
let snapshotStart = getMonoTime()
let snapshot = buildSessionJson()
echo "Session snapshot ", snapshot.len, " bytes in ",
  (getMonoTime() - snapshotStart).inMicroseconds, " us"
let saved = parseJson(snapshot)["torrents"]
doAssert saved.len == archiveCount and saved[^1]["policy"]["position"].getInt == 0
doAssert saved[27]["filePriorities"] == entries[27]["filePriorities"]

for i in 0..<8:
  let name = "Batch " & $i
  discard registerTorrent(name, "", true, @[], torrentPath = "/Library Test/" & name & ".torrent")
for delta in [false, true]:
  var samples: seq[int64]
  var size = 0
  for _ in 1..7:
    let start = getMonoTime()
    let patch = buildPatchBinary(false, dmTorrents, appendFrom = if delta: archiveCount else: -1)
    samples.add((getMonoTime() - start).inMicroseconds)
    size = patch.len
    doAssert patch[6] == (if delta: bridgeTypeArrayUpdate else: bridgeTypeJson)
  samples.sort()
  echo (if delta: "Append only" else: "Republish"), ", 8 into 10,000 rows, ",
    size, " bytes, median ", samples[samples.len div 2], " us"
