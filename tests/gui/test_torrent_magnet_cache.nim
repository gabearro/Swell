## A paused magnet can display files and resume from trusted local metadata.
## Use a private torrent, a loopback listener and an isolated app directory.
import std/tempfiles
import cps/bittorrent/sha1 as digests
include ../../examples/gui/torrent/bridge

proc action(tag: uint32, target = -1) =
  var frame: seq[byte]
  appendLeU32(frame, tag)
  appendLeU16(frame, uint16(target >= 0))
  appendLeU16(frame, 0)
  if target >= 0:
    appendLeU16(frame, if tag == tagSelectTorrent: fldSelectedTorrentId else: fldActionTorrentId)
    frame.add bridgeTypeInt64
    frame.add 0
    appendLeU32(frame, 8)
    frame.add encodeInt64Bytes(target.int64)
  doAssert dispatchTest(gRuntime, frame).status == 0

template pollUntil(condition: untyped) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 6)
    while not (condition):
      doAssert getMonoTime() < deadline, "timed out waiting for " & astToStr(condition)
      sleep(10)
      action(tagPoll)
      if gTorrents.len > 0:
        doAssert gTorrents[0].status != tsError, gTorrents[0].errorText

proc testCache() =
  let home = createTempDir("cps-torrent-magnet-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  let root = sessionDir.expandTilde.normalizedPath
  doAssert root.startsWith(home & DirSep)
  var raw = "d5:filesld6:lengthi4e4:pathl1:aeed6:lengthi4e4:pathl1:beee" &
    "4:name5:album12:piece lengthi4e6:pieces40:"
  for value in ["abcd", "efgh"]:
    for b in digests.sha1(value): raw.add(char(b))
  raw.add "7:privatei1ee"
  let hash = digests.sha1(raw)
  let key = bytesToHex(hash)
  let source = "magnet:?xt=urn:btih:" & key & "&so=0"
  let cacheFile = root / "Metadata" / (key.toLowerAscii & ".info")
  doAssert loadMagnetInfo(root, hash, @[]) == nil
  doAssert not cacheMagnetInfo(root, key, "wrong")
  doAssert cacheMagnetInfo(root, key.toUpperAscii, raw)
  let trackers = @["https://example.invalid/announce"]
  let loaded = loadMagnetInfo(root, hash, trackers)
  doAssert loaded != nil and loaded.info.isPrivate and loaded.info.files.len == 2
  doAssert loaded.announce == trackers[0] and loaded.announceList == @[trackers]
  doAssert readFile(cacheFile) == raw and getFilePermissions(cacheFile) == {fpUserRead, fpUserWrite}
  writeFile(cacheFile, raw & "changed")
  doAssert loadMagnetInfo(root, hash, trackers) == nil
  doAssert cacheMagnetInfo(root, key, raw)
  let paused = inspectPaused(BridgeCommand(kind: cmdReadMetadata,
    intParam: 3, magnetSource: source, verifiedSnapshot: packVerifiedPieces("30")))
  doAssert paused.kind == uiPausedMetadata and paused.fileInfo.len == 2
  doAssert paused.filePriorities == @["normal", "skip"]
  doAssert paused.fileProgress == @[1.0, 0.0]
  doAssert not dirExists(home / "album")
  echo "PASS: magnet hash verification, tracker preservation, BEP 53 and offline files"

  # Keep a local original tracker in the saved link. This fixture is
  # private, so an uncached resume without one must fail before discovery.
  # Leave the tracker silent while we check that a pending resume and
  # subsequent pause preserve the authenticated state on disk.
  let originalTracker = tcpListen("127.0.0.1", 0)
  defer: originalTracker.close()
  let savedSource = source & "&tr=http%3A%2F%2F127.0.0.1%3A" &
                    $originalTracker.localPort() & "%2Fannounce"
  let session = %*{
    "settings": {
      "downloadDir": home, "portMappingEnabled": false, "utpEnabled": false,
      "dhtEnabled": false, "pexEnabled": false, "lsdEnabled": false,
      "webSeedEnabled": false, "trackerScrapeEnabled": false, "holepunchEnabled": false
    },
    "torrents": [{"magnetUri": savedSource, "paused": true, "pieceCount": 2}]
  }
  writeFile(sessionFile.expandTilde, $session)
  gLogFile = open(home / "bridge.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  gSharedListener = tcpListen("127.0.0.1", 0)
  gRuntime.portMappingEnabled = false
  gUtpEnabled = false
  action(tagStartPoll)
  let id = gTorrents[0].id
  action(tagSelectTorrent, id)
  pollUntil(gTorrents[0].fileInfo.len == 2)
  doAssert gTorrents[0].filePriorities == @["normal", "skip"]
  doAssert gTorrents[0].paused and not dirExists(home / "album")
  createDir(home / "album")
  writeFile(home / "album" / "a", "abcd")
  action(tagResumeTorrent, id)
  pollUntil(gTorrents[0].verifiedPieces == 1)
  doAssert gTorrents[0].progress == 0.5
  when declared(payloadBytesReceived):
    doAssert gTorrents[0].downloaded == 0
    doAssert gTorrents[0].status == tsSelected
  action(tagPauseTorrent, id)
  pollUntil(gTorrents[0].paused)
  doAssert fileExists(cacheFile)

  # An older library can have disk progress but no cached metadata. Resume
  # via its original tracker, wait for an actual heartbeat, then pause again.
  let original = parseJson(buildSessionJson())["torrents"][0]
  removeFile(cacheFile)
  let cmd = startCommand(gTorrents[0], resume = true)
  doAssert cmd.originalPrivateMagnet
  doAssertRaises(ValueError): discard discoveryClient(cmd, parseSourceMagnet(source))
  action(tagResumeTorrent, id)
  pollUntil(gTorrents[0].metadataPending)
  when declared(payloadBytesReceived):
    # The published 1.0 client starts progress events only after metadata.
    pollUntil(gTorrents[0].protocol.encryptionMode.len > 0)
  proc savedEntry(): JsonNode = parseFile(sessionFile.expandTilde)["torrents"][0]
  proc checkHistory(entry: JsonNode) =
    for field in ["name", "totalSize", "pieceCount", "verifiedPieces", "verifiedSnapshot",
                  "progress", "wantedProgress", "wantedBytes", "wantedRemaining", "filePriorities"]:
      doAssert entry[field] == original[field], field
  pollUntil(not savedEntry()["paused"].getBool)
  checkHistory(savedEntry())
  action(tagPauseTorrent, id)
  pollUntil(gTorrents[0].paused and savedEntry()["paused"].getBool)
  checkHistory(savedEntry())
  doAssert cacheMagnetInfo(root, key, raw)
  echo "PASS: uncached magnet discovery and pause retain verified history on disk"

  action(tagRemoveTorrent, id)
  pollUntil(gTorrents.len == 0)
  doAssert not fileExists(cacheFile)
  let undo = gRuntime.edits.latest
  doAssert undo != nil and undo.kind == editRemove
  let ticket = $undo.serial
  discard handleLibraryCommand("", "undo", ticket, false)
  discard handleLibraryCommand("", "undo", ticket, false)
  pollUntil(gTorrents.len == 1 and gTorrents[0].fileInfo.len == 2 and fileExists(cacheFile))
  doAssert gTorrents[0].paused and gTorrents[0].id != id and gTorrents[0].protocol.isPrivate
  doAssert readFile(cacheFile) == raw
  checkHistory(parseJson(buildSessionJson())["torrents"][0])
  action(tagRemoveTorrent, id)
  doAssert not gTorrents[0].removalPending
  action(tagRemoveTorrent, gTorrents[0].id)
  pollUntil(gTorrents.len == 0)
  echo "PASS: remove and undo restore authenticated private metadata and reject the retired identity"
  action(tagAppShutdown)
  doAssert gui_bridge_get_table().waitShutdown(10_000) == 0
  doAssert not fileExists(cacheFile)
  doAssert readFile(home / "album" / "a") == "abcd"
  echo "PASS: local magnet resume, disk verification and cache-only cleanup"

testCache()
