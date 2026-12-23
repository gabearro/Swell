## Exercise both location choices through the same command/event queues as Swift.
## A private one-piece torrent, local listener and disposable HOME keep this offline.
import std/tempfiles
import cps/bittorrent/sha1 as digests
include ../../examples/gui/torrent/bridge

proc action(tag: uint32, id = -1, folder = "", moveData = false): BridgeDispatchTestResult {.discardable.} =
  var fields: seq[PatchField]
  if id >= 0:
    addPatchIntField(fields, if tag == tagSelectTorrent: fldSelectedTorrentId else: fldActionTorrentId, id)
  if folder.len > 0:
    addPatchStringField(fields, fldLocationPath, folder)
    addPatchBoolField(fields, fldLocationMove, moveData)
  var frame: seq[byte]
  appendLeU32(frame, tag)
  appendLeU16(frame, fields.len.uint16)
  appendLeU16(frame, 0)
  for field in fields:
    appendLeU16(frame, field.fieldId)
    frame.add field.valueType
    frame.add 0
    appendLeU32(frame, field.payload.len.uint32)
    frame.add field.payload
  result = dispatchTest(gRuntime, frame)
  doAssert result.status == 0

template pollUntil(condition: untyped) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while not (condition):
      doAssert getMonoTime() < deadline, "timed out waiting for " & astToStr(condition) &
        " " & gStatusText & " " & gTorrents[0].errorText & " " & $gTorrents[0].status
      sleep(10)
      action(tagPoll)
      doAssert gRuntime.workerError == "", gRuntime.workerError

when declared(SeedSourceKind):
  proc testOriginal(home, target, volumeId: string) =
    let bytes = "original seed bytes"
    let original = home / "seed"
    let source = home / "original.torrent"
    let copy = target / "seed"
    var info = "d6:lengthi" & $bytes.len & "e4:name4:seed12:piece lengthi16384e6:pieces20:"
    for value in digests.sha1(bytes): info.add(char(value))
    info.add "7:privatei1ee"
    writeFile(source, "d4:info" & info & "e")
    writeFile(original, bytes)
    setFilePermissions(original, {fpUserRead})
    let id = gNextTorrentId
    doAssert addSource(source, false, home, false, expected = bytesToHex(digests.sha1(info)),
                       seedSource = "file")
    template seed: untyped = gTorrents[^1]
    doAssert seed.id == id
    pollUntil(seed.clientActive and seed.status == tsSeeding)
    doAssert seed.verifiedPieces == 1 and seed.downloadDir == home.expandFilename
    action(tagChangeTorrentLocation, id, target, true)
    doAssert seed.location == nil and not fileExists(copy)
    action(tagPauseTorrent, id)
    pollUntil(seed.paused and not seed.clientActive)
    writeFile(copy, repeat('x', bytes.len))
    action(tagChangeTorrentLocation, id, target, false)
    pollUntil(seed.location == nil)
    doAssert seed.errorText.len > 0 and seed.downloadDir == home.expandFilename
    doAssert readFile(copy) == repeat('x', bytes.len)
    writeFile(copy, bytes)
    action(tagChangeTorrentLocation, id, target, false)
    pollUntil(seed.location == nil)
    doAssert seed.paused and seed.volumeId == volumeId and seed.downloadDir == target.expandFilename
    doAssert seed.verifiedPieces == 1 and seed.pieceMapData == "3"
    action(tagResumeTorrent, id)
    pollUntil(seed.clientActive and seed.status == tsSeeding)
    doAssert readFile(original) == bytes and readFile(copy) == bytes
    echo "PASS: original file seeds without a wrapper, rejects moves and only relinks verified copies"

proc testLocations() =
  let home = createTempDir("cps-torrent-location-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  let session = sessionFile.expandTilde.normalizedPath
  doAssert session.startsWith(home & DirSep)
  createDir(session.parentDir)
  let old = home / "initial"
  # Optional mounted test volume. Only touch the fresh directory underneath
  # it, even when the caller uses their regular downloads folder as parent.
  let volume = getEnv("CPS_TORRENT_TEST_VOLUME")
  let target = createTempDir("cps location ", "", if volume.len == 0: home else: volume)
  defer: removeDir(target)
  var targetVolume = ""
  when declared(storageVolumeId):
    targetVolume = storageVolumeId(target.expandFilename)
  let other = home / "volume B"
  let collision = home / "occupied"
  let source = home / "test.torrent"
  let payload = "test" / "test"
  let bytes = "test payload"
  var info = "d6:lengthi" & $bytes.len & "e4:name4:test12:piece lengthi16384e6:pieces20:"
  for value in digests.sha1(bytes): info.add(char(value))
  info.add "7:privatei1ee"
  writeFile(source, "d4:info" & info & "e")
  let hash = bytesToHex(digests.sha1(info))
  for dir in [old / "test", other, collision / "test"]: createDir(dir)
  writeFile(old / payload, bytes)
  writeFile(old / "test" / "notes", "unrelated")
  writeFile(collision / payload, "wrong")
  let saved = %*{
    "settings": {
      "downloadDir": home, "portMappingEnabled": false, "utpEnabled": false,
      "dhtEnabled": false, "pexEnabled": false, "lsdEnabled": false, "pauseAfterDownload": false,
      "webSeedEnabled": false, "trackerScrapeEnabled": false, "holepunchEnabled": false
    },
    "torrents": [{"path": source, "infoHash": hash, "name": "test", "downloadDir": old,
      "paused": true, "filePriorities": ["high"], "downloaded": 45, "uploaded": 9,
      "totalSize": bytes.len, "verifiedPieces": 1, "pieceCount": 1,
      "progress": 1.0, "completedDate": "2026-01-01"}]
  }
  writeFile(session, $saved)
  gLogFile = open(home / "bridge.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  gSharedListener = tcpListen("127.0.0.1", 0)
  gRuntime.portMappingEnabled = false
  gUtpEnabled = false
  action(tagStartPoll)
  doAssert gTorrents.len == 1
  let id = gTorrents[0].id
  template row: untyped = gTorrents[0]
  action(tagSelectTorrent, id)
  pollUntil(row.fileInfo.len == 1)
  action(tagChangeTorrentLocation, id, "relative", true)
  doAssert row.location == nil and row.downloadDir == old
  let alias = home / "same folder"
  createSymlink(old, alias)
  action(tagChangeTorrentLocation, id, alias, true)
  pollUntil(row.location == nil)
  doAssert row.downloadDir == old and "different folder" in row.errorText
  doAssert readFile(old / payload) == bytes
  action(tagChangeTorrentLocation, id, collision, true)
  pollUntil(row.location == nil)
  doAssert row.downloadDir == old and row.paused and row.errorText.len > 0
  doAssert readFile(collision / payload) == "wrong" and readFile(old / payload) == bytes
  echo "PASS: a failed move keeps the original row and both existing files"

  let blocked = home / "storage error"
  createDir(blocked)
  acquire(gSessionWriter)
  action(tagChangeTorrentLocation, id, blocked, true)
  pollUntil(row.location != nil and row.location.candidate != nil)
  moveFile(session, session & ".backup")
  createDir(session)
  writeFile(session / "inaccessible", "untouched")
  release(gSessionWriter)
  pollUntil(row.location == nil)
  doAssert row.paused and row.downloadDir == old and "Both copies" in row.errorText
  doAssert readFile(blocked / payload) == bytes and readFile(old / payload) == bytes
  doAssert readFile(session / "inaccessible") == "untouched"
  acquire(gSessionWriter)
  removeDir(session)
  moveFile(session & ".backup", session)
  release(gSessionWriter)
  echo "PASS: a failed library write keeps the previous location and both payloads"

  # Hold the writer across publication. No original may disappear before
  # release, and concurrent resume/remove requests cannot race the operation.
  acquire(gSessionWriter)
  let pending = action(tagChangeTorrentLocation, id, target, true)
  doAssert row.location != nil and pending.statePatch.len > 0
  pollUntil(row.location != nil and row.location.candidate != nil)
  action(tagResumeAll)
  action(tagRemoveTorrent, id)
  action(tagChangeTorrentLocation, id, other, false)
  doAssert not row.clientActive and not row.removalPending and row.location != nil
  doAssert readFile(target / payload) == bytes and readFile(old / payload) == bytes
  doAssert parseFile(session)["torrents"][0]["downloadDir"].getStr == old
  release(gSessionWriter)
  pollUntil(row.location == nil)
  doAssert row.paused and row.status == tsPaused and row.downloadDir == target.expandFilename
  doAssert row.downloaded == 45 and row.uploaded == 9 and row.filePriorities == @["high"]
  when declared(inspectStoredPieces):
    doAssert row.verifiedPieces == 1 and row.completedDate == "2026-01-01"
  doAssert not fileExists(old / payload) and readFile(old / "test" / "notes") == "unrelated"
  let committed = parseFile(session)
  doAssert committed["torrents"][0]["downloadDir"].getStr == target.expandFilename
  doAssert row.volumeId == targetVolume and committed["torrents"][0]{"volumeId"}.getStr == targetVolume
  doAssert committed["torrents"][0]["paused"].getBool and committed["settings"]["downloadDir"].getStr == home
  echo "PASS: the library commit precedes cleanup and preserves paused state and priorities"

  # A previous volume may be gone. An explicit re-link must neither validate
  # its old identity nor trust any completion state belonging to that drive.
  row.volumeId = "detached"
  action(tagChangeTorrentLocation, id, collision, false)
  pollUntil(row.location == nil)
  doAssert row.downloadDir == collision.expandFilename and row.volumeId == ""
  doAssert row.paused and row.verifiedPieces == 0 and row.verifiedSnapshot == ""
  doAssert row.progress == 0 and row.storedBytes == 0 and row.completedDate == ""
  doAssert '3' notin row.pieceMapData and row.wantedProgress == 0
  for progress in row.fileProgress: doAssert progress == 0
  doAssert readFile(target / payload) == bytes and readFile(collision / payload) == "wrong"
  action(tagChangeTorrentLocation, id, target, false)
  pollUntil(row.location == nil)
  doAssert row.volumeId == targetVolume
  when declared(inspectStoredPieces):
    doAssert row.progress == 1 and row.pieceMapData == "3" and row.fileProgress == @[1.0]
    doAssert row.pieceStrip == "3" and row.recentChecks == ""
  else:
    doAssert row.progress == 0
  action(tagResumeTorrent, id)
  pollUntil(row.clientActive and row.status == tsSeeding)
  doAssert row.verifiedPieces == 1 and row.progress == 1
  echo "PASS: relinking drops stale verification and the live client rediscovers the local piece"

  action(tagChangeTorrentLocation, id, other, true)
  pollUntil(row.location == nil and row.clientActive and row.status == tsSeeding)
  doAssert row.downloadDir == other.expandFilename and not row.paused and row.volumeId == ""
  doAssert not fileExists(target / payload) and readFile(other / payload) == bytes
  doAssert row.uploaded == 9 and row.filePriorities == @["high"]
  action(tagChangeTorrentLocation, id, collision, true)
  pollUntil(row.location == nil and row.clientActive and row.status == tsSeeding)
  doAssert row.downloadDir == other.expandFilename and readFile(collision / payload) == "wrong"
  when declared(SeedSourceKind): testOriginal(home, target, targetVolume)
  action(tagAppShutdown)
  doAssert gui_bridge_get_table().waitShutdown(10_000) == 0
  let final = parseFile(session)["torrents"][0]
  doAssert not final["paused"].getBool and final["downloadDir"].getStr == other.expandFilename
  doAssert final{"volumeId"}.getStr == ""
  doAssert final["filePriorities"] == %*["high"]
  when declared(SeedSourceKind):
    let restored = parseFile(session)["torrents"][1]
    doAssert restored["seedSource"].getStr == "file" and not restored.hasKey("path")
    doAssert restored["downloadDir"].getStr == target.expandFilename
  doAssert gClients.len == 0 and gClientRuns.len == 0
  echo "PASS: active transfers stop, change folders, recheck and resume through shutdown"

testLocations()
