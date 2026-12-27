## Run with nim c -d:release -r benchmarks/library_patch.nim
include ../examples/gui/torrent/bridge

ensureInit()
bridgeResetForTest()
let largeMap = repeat("3300", 62_500)
let largeStrip = stripFromMap(largeMap)
doAssert largeStrip.len == 768 * 3
for i in 1..20:
  gTorrents.add TorrentState(id: i, name: "Torrent " & $i,
    pieceCount: 250_000, pieceMapData: largeMap, pieceStrip: largeStrip,
    progress: 0.5, verifiedPieces: 125_000)

const rounds = 100
const modes = [(false, false), (false, true), (true, false), (true, true)]
func formatLabel(compact: bool): string =
  if compact: "Binary" else: "JSON"
for compact in [false, true]:
  var bytes = 0
  let start = getMonoTime()
  for i in 1..rounds:
    gTorrents[0].downloadRate = float(i)
    bytes += buildPatchBinary(false, dmTorrents, compactRows = compact).len
  let elapsed = (getMonoTime() - start).inMicroseconds
  echo formatLabel(compact), " 20 torrents x 250k pieces, mean library patch ", elapsed.float / rounds.float,
    " us, ", bytes div rounds, " bytes"
  let changed = buildPatchBinary(false, dmTorrents, [0], compactRows = compact)
  doAssert changed.len < 5_000
  echo formatLabel(compact), " one changed 250k-piece row, ", changed.len, " bytes"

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
for (compact, negotiated) in modes:
  var samples: seq[int64]
  var patchBytes = 0
  for i in 1 .. rounds:
    let tick = getMonoTime()
    pushEvent UiEvent(kind: uiProgress, torrentId: 250, intParam3: 20,
      floatParam2: i.float, floatParam5: 1, totalPieces: 20, floatParam6: 1_000_000, pieceStrip: repeat('3', 20),
      wantedProgress: 1, wantedBytes: 1_000_000)
    let change = processUiEvents(indexedUpdates = negotiated)
    let patch = buildPatchBinary(false, gDirtyMask, change.changedRows, compactRows = compact)
    gDirtyMask = 0
    doAssert patch.len > 0
    doAssert (change.changedRows == @[249]) == negotiated
    patchBytes += patch.len
    samples.add((getMonoTime() - tick).inMicroseconds)
  samples.sort()
  echo formatLabel(compact), (if negotiated: " one row" else: " full library"), ", median UI tick ",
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
var snapshot: string
var snapshots: seq[int64]
for i in 1..13:
  let start = getMonoTime()
  snapshot = buildSessionJson()
  snapshots.add((getMonoTime() - start).inMicroseconds)
snapshots.sort()
echo "Session snapshot ", snapshot.len, " bytes, median ", snapshots[6], " us"
let saved = parseJson(snapshot)["torrents"]
doAssert saved.len == archiveCount and saved[^1]["policy"]["position"].getInt == 0
doAssert saved[27]["filePriorities"] == entries[27]["filePriorities"]

for i in 0..<8:
  let name = "Batch " & $i
  discard registerTorrent(name, "", true, @[], torrentPath = "/Library Test/" & name & ".torrent")
for (compact, delta) in modes:
  var samples: seq[int64]
  var size = 0
  for _ in 1..7:
    let start = getMonoTime()
    let patch = buildPatchBinary(false, dmTorrents, appendFrom = (if delta: archiveCount else: -1),
                                 compactRows = compact)
    samples.add((getMonoTime() - start).inMicroseconds)
    size = patch.len
    doAssert patch[6] == (if compact: RowValueType elif delta: bridgeTypeArrayUpdate else: bridgeTypeJson)
  samples.sort()
  echo formatLabel(compact), (if delta: " append only" else: " republish"), ", 8 into 10,000 rows, ",
    size, " bytes, median ", samples[samples.len div 2], " us"

# Time real polls with one uploader among 9,999 paused transfers. Use the
# in-memory mailboxes only. Mark the reactor running to prevent a test poll
# from opening the user's library or starting network workers.
gTorrents.setLen(archiveCount)
gEventLoopRunning = true
gRuntime.shuttingDown = false
gShutdownComplete.store(false)
gRuntime.portMappingEnabled = false
gRuntime.maxConcurrent = "3"
gSelectedTorrentId = -1
let uploader = addr gTorrents[archiveCount div 2]
uploader.paused = false
uploader.status = tsSeeding
uploader.clientActive = true
uploader.progress = 1
uploader.wantedProgress = 1
uploader.verifiedPieces = 20
uploader.wantedBytes = 1_000_000
uploader.wantedRemaining = 0
var poll: seq[byte]
appendLeU32(poll, tagPoll)
appendLeU16(poll, 0)
appendLeU16(poll, RowCapability or TraceCapability or RowReceiptCapability or 7'u16)
proc measurePoll(rate: int): int =
  if rate > 0:
    pushEvent UiEvent(kind: uiProgress, torrentId: uploader.id, intParam3: 20,
      floatParam2: rate.float, floatParam5: 1, totalPieces: 20, floatParam6: 1_000_000,
      wantedProgress: 1, wantedBytes: 1_000_000)
  let receipt = gRuntime.publishedRows
  if receipt != 0:
    poll.setLen(8)
    poll[4] = 1
    appendLeU16(poll, fldTorrents)
    poll.add(bridgeTypeInt64)
    poll.add(0)
    appendLeU32(poll, 8)
    poll.add(encodeInt64Bytes(receipt.int64))
  let response = dispatchTest(gRuntime, poll)
  doAssert response.status == 0
  if rate > 0: doAssert gStatusUpRate == rate.float
  response.statePatch.len

markDirty(dmTorrents)
discard measurePoll(1)
let revision = gNextRevision
for label in ["idle", "rate", "rate with queue and seed timers"]:
  var samples: seq[int64]
  var size = 0
  for i in 1..rounds:
    if label == "rate with queue and seed timers":
      gRuntime.lastQueueService = -1
      gRuntime.lastSeedService = -1
    let start = getMonoTime()
    size = measurePoll(if label == "idle": 0 else: i + 1)
    samples.add((getMonoTime() - start).inNanoseconds)
    doAssert (if label == "idle": size == 0 else: size in 1 ..< 1_024)
  samples.sort()
  echo archiveCount, " transfers, ", label, " poll, ", size, " bytes, median ",
       samples[rounds div 2].float / 1000, " us, p95 ", samples[rounds * 95 div 100].float / 1000, " us"
doAssert gNextRevision == revision
