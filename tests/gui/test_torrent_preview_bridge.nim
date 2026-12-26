## Exercise preview, file choices, persisted priorities and verified playback
## through the real command thread. No public trackers or router discovery.
## -d:testPublicMagnet opts into fetching Sintel's HTTPS metadata only.
import std/tempfiles
import cps/bittorrent/sha1 as digests
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

proc seekCancellation() =
  # Stand in for a delayed disk read. Superseding it must neither wait
  # for the device nor append a chain of tasks to the previous worker.
  let read = newCpsFuture[string]()
  let worker = newCpsVoidFuture()
  let service = PlaybackService(running: worker, pendingRead: read)
  for i in 1..100:
    service.schedulePlayback($(%*{"token": i, "id": 0, "file": 0,
      "offset": i * 12000, "length": (if i == 100: 0 else: 8192)}), true)
    doAssert read.isCancelled and service.running == worker
    doAssert service.latest.token == i and service.generation == i
  doAssert service.latest.length == 0
  worker.complete()
  echo "PASS: seeking cancels stale playback waiters and keeps one pending request"

when declared(readPlayback) and declared(setPlaybackWindow) and declared(pieceDeadline):
  proc playbackDeadlines(home: string) =
    # Drive a private, unstarted client through the same range frames as
    # AVFoundation, inspecting the scheduler with no concurrent worker.
    gEventLoopRunning = true
    defer:
      gEventLoopRunning = false
      bridgeResetForTest()
    let info = TorrentInfo(name: "demo", totalLength: 1_048_576, pieceLength: 16384,
      pieces: repeat('x', 64 * 20), files: @[FileEntry(path: "demo", length: 1_048_576)])
    let tc = newTorrentClient(TorrentMetainfo(info: info), ClientConfig())
    tc.state = csDownloading
    tc.storageMgr = newStorageManager(info, home)
    gClients[7] = tc
    defer: gClients.del(7)
    let service = PlaybackService()
    proc readRange(token, offset, length: int) =
      let request = $(%*{"token": token, "id": 7, "file": 0,
                         "offset": offset, "length": length, "rate": 0})
      issue(tagReadPreview, [input(fldPreviewRequest, request)], capabilities = 7)
    proc startRange(cmd: BridgeCommand) =
      doAssert cmd.kind == cmdReadPlayback and cmd.boolParam
      service.schedulePlayback(cmd.text, cmd.boolParam)
    proc finishRange() =
      let completed = withTimeout(service.running, 5000)
      runCps(completed)
      completed.read()
    for i, offset in [0, 983_040]:
      readRange(i + 1, offset, 65_536)
      startRange(gCommandQueue.drainAll()[0])
      finishRange()
      let events = gEventQueue.drainAll()
      doAssert events.len == 1 and parseJson(events[0].text)["waiting"].getBool
      doAssert tc.playbackWindow.offset == offset and tc.pieceDeadline(offset div 16384) > 0
      when declared(setStreamingWindow):
        doAssert tc.playbackWindow.streaming and not tc.playbackWindow.automatic
    doAssert tc.pieceDeadline(0) == 0
    # Hold the client lock to park a real range read. Its delayed
    # completion must not publish a stale response or block the close.
    runCps(lock(tc.mtx))
    try:
      readRange(3, 983_040, 65_536)
      startRange(gCommandQueue.drainAll()[0])
      for _ in 1 .. 16:
        if service.pendingRead != nil: break
        runCps(cpsYield())
      let pending = service.pendingRead
      doAssert pending != nil and not pending.finished
      # A full queue may decline a new read, but the sheet closes just once.
      # Losing its zero-length request would leave the deadline active.
      for _ in 1 .. MailboxMaxCapacity:
        doAssert gCommandQueue.send(BridgeCommand(kind: cmdSaveSettings))
      readRange(4, 0, 65_536)
      doAssert gCommandQueue.count.load() == MailboxMaxCapacity
      readRange(5, 0, 0)
      let commands = gCommandQueue.drainAll()
      doAssert commands.len == MailboxMaxCapacity + 1
      startRange(commands[^1])
      doAssert pending.isCancelled
    finally:
      unlock(tc.mtx)
    finishRange()
    doAssert service.current == nil and not tc.playbackWindow.active and tc.pieceDeadline(60) == 0
    doAssert gEventQueue.drainAll().len == 0
    echo "PASS: header and trailer deadlines clear on close even with a full command queue"

proc previewChecks() =
  let home = createTempDir("cps-preview-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  let root = sessionDir.expandTilde.normalizedPath
  doAssert root.startsWith(home & DirSep)
  createDir(root)
  let folder = home / "Payloads"
  createDir(folder)
  let source = home / "media.torrent"
  let piece = repeat("play", 4096)
  let content = piece & repeat("back", 4096)
  var raw = "d5:filesld6:lengthi32768e4:pathl8:tone.waveed6:lengthi16384e4:pathl7:ext.txteee" &
    "4:name5:media12:piece lengthi16384e6:pieces60:"
  for value in [piece, content[16384..^1], repeat('x', 16384)]:
    for b in digests.sha1(value): raw.add(char(b))
  raw.add "7:privatei1ee"
  writeFile(source, "d4:info" & raw & "e")
  let key = bytesToHex(digests.sha1(raw))
  let magnet = "magnet:?xt=urn:btih:" & key & "&so=1"
  doAssert cacheMagnetInfo(root, key, raw)
  writeFile(sessionFile.expandTilde, $(%*{"settings": {
    "downloadDir": folder, "portMappingEnabled": false, "utpEnabled": false,
    "dhtEnabled": false, "pexEnabled": false, "lsdEnabled": false,
    "webSeedEnabled": false, "trackerScrapeEnabled": false, "holepunchEnabled": false
  }, "torrents": []}))
  gLogFile = open(home / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  when declared(playbackDeadlines): playbackDeadlines(home)
  gSharedListener = tcpListen("127.0.0.1", 0)
  gRuntime.portMappingEnabled = false
  gUtpEnabled = false
  issue(tagStartPoll)
  defer:
    issue(tagAppShutdown)
    doAssert bridgeWaitShutdown(10_000) == 0
  template eventually(check: untyped) =
    block:
      let until = getMonoTime() + initDuration(seconds = 12)
      while not (check):
        doAssert getMonoTime() < until, "Waiting for " & astToStr(check) & " " & gStatusText
        sleep(10)
        issue(tagPoll)
        if gTorrents.len > 0: doAssert gTorrents[0].status != tsError, gTorrents[0].errorText

  proc awaitField(id: uint16, binary = false): string =
    let until = getMonoTime() + initDuration(seconds = 12)
    while result.len == 0:
      doAssert getMonoTime() < until, "Waiting for field " & $id & " " & gRuntime.addPreviewError
      sleep(10)
      let flags = if binary: 7'u16 else: 0'u16
      result = issue(tagPoll, capabilities = flags).stringValue(id,
        if binary: bridgeTypeMessage else: bridgeTypeString)
      doAssert gRuntime.addPreviewError.len == 0, gRuntime.addPreviewError

  when defined(testPublicMagnet):
    const sintelHash = "08ada5a7a6183aae1e09d831df6748d566095a10"
    const sintel = "magnet:?xt=urn:btih:" & sintelHash &
      "&dn=Sintel&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F" &
      "&xs=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2Fsintel.torrent"
    issue(tagPreviewTorrent, [input(fldAddTorrentPath, ""), input(fldAddMagnetLink, sintel)])
    let response = parseJson(awaitField(fldAddPreviewJSON))
    doAssert response["infoHash"].getStr == sintelHash and response["files"].len > 0
    let checked = loadMagnetInfo(root, parseMagnet(sintel))
    doAssert checked != nil and checked.announceList.len == 8 and checked.urlList.len == 1
    var secure = 0
    for tier in checked.announceList:
      for url in tier:
        if url.startsWith("wss://"): inc secure
    doAssert secure == 3 and gTorrents.len == 0 and not dirExists(folder / "Sintel")
    issue(tagCancelPreview)
    echo "PASS: Sintel preview cached all eight tracker tiers including three WSS trackers"

  issue(tagPreviewTorrent, [input(fldAddTorrentPath, source)])
  issue(tagCancelPreview)
  issue(tagPreviewTorrent, [input(fldAddTorrentPath, ""), input(fldAddMagnetLink, magnet)])
  let cached = parseJson(awaitField(fldAddPreviewJSON))
  doAssert gRuntime.addPreviewSource == magnet
  doAssert cached["infoHash"].getStr == key and cached["files"].len == 2
  doAssert cached["files"][0]["priority"].getStr == "skip"
  doAssert not dirExists(folder / "media") and gTorrents.len == 0
  echo "PASS: stale generation canceled, cached magnet preview respects file selection without payload I/O"

  issue(tagPreviewTorrent, [input(fldAddTorrentPath, source), input(fldAddMagnetLink, "")])
  let local = parseJson(awaitField(fldAddPreviewJSON))
  doAssert local["files"][0]["priority"].getStr == "normal" and not dirExists(folder / "media")
  issue(tagAddTorrentFromFile, [input(fldAddTorrentPath, source), input(fldAddPaused, true),
    input(fldAddDownloadDir, folder), input(fldAddFilePriorities, """["high","skip"]""")])
  eventually(gTorrents.len == 1 and gTorrents[0].fileInfo.len == 2)
  doAssert gTorrents[0].paused and not dirExists(folder / "media")
  doAssert gTorrents[0].filePriorities == @["high", "skip"]
  issue(tagSetDetailTab, [input(fldDetailTab, 4)])
  doAssert gPieceMapData == "000" and gTorrents[0].verifiedPieces == 0
  issue(tagSetDetailTab, [input(fldDetailTab, 0)])
  createDir(folder / "media")
  writeFile(folder / "media" / "tone.wav", piece)
  let id = gTorrents[0].id
  issue(tagResumeTorrent, [input(fldActionTorrentId, id)])
  eventually(gTorrents[0].verifiedPieces == 1 and gTorrents[0].history != nil and
             gTorrents[0].history.samples.len > 0)
  when declared(configureFiles):
    # Older clients create all files on open, before applying priorities.
    doAssert not fileExists(folder / "media" / "ext.txt")
  let graph = parseJson(activityJSON(addr gTorrents[0]))
  doAssert graph["samples"][0]["verifiedBytes"].getFloat == 16384
  doAssert graph["samples"][0]["peers"].getInt == 0
  issue(tagSetDetailTab, [input(fldDetailTab, 4)])
  when declared(pieceRequests):
    eventually(gTorrents[0].availability == "AAA")
  doAssert gPieceMapData == "300"
  echo "PASS: disk scan, pre-start priorities, activity and availability through real bridge"

  when declared(readPlayback) and declared(setPlaybackWindow):
    proc media(token, file, offset, length: int): JsonNode =
      issue(tagReadPreview, [input(fldPreviewRequest, $(%*{
        "token": token, "id": id, "file": file, "offset": offset, "length": length, "rate": 128
      }))])
      if length == 0: return
      result = parseJson(awaitField(fldPreviewResult))
      doAssert result["token"].getInt == token
    let playable = media(1, 0, 4, 16380)
    doAssert b64.decode(playable["data"].getStr) == piece[4..^1]
    let pending = media(2, 0, 16380, 8)
    doAssert pending["waiting"].getBool and not pending.hasKey("data")
    let skipped = media(3, 1, 0, 4)
    doAssert skipped["error"].getStr.len > 0 and not skipped.hasKey("data")
    discard media(4, 0, 0, 0)
    issue(tagPauseTorrent, [input(fldActionTorrentId, id)])
    eventually(gTorrents[0].paused)
    let paused = media(5, 0, 0, 4)
    doAssert paused["error"].getStr.len > 0 and not paused.hasKey("data")
    writeFile(folder / "media" / "tone.wav", content)
    issue(tagResumeTorrent, [input(fldActionTorrentId, id)])
    eventually(gTorrents[0].status == tsSelected and gTorrents[0].verifiedPieces == 2)
    doAssert b64.decode(media(6, 0, 16380, 8)["data"].getStr) == "playback"
    let token = 0x102030405.int
    let message = issue(tagReadPreview, [input(fldPreviewRequest, $(%*{
      "token": token, "id": id, "file": 0, "offset": 16380, "length": 8
    }))], capabilities = 7)
    doAssert message.diagnostics == ""
    let packet = awaitField(fldPreviewResult, binary = true)
    doAssert packet == "\x05\x04\x03\x02\x01\0\0\0playback"
    discard media(7, 0, 0, 0)
    echo "PASS: verified range streaming, waiting for missing bytes, skip, close, pause, recheck and seek"

seekCancellation()
previewChecks()
