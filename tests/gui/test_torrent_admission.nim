## Replay add, queue, drive and location transitions without a GUI, listeners,
## physical removable drives or a user session. All worker replies for /Volumes
## are synthetic. The metadata reader uses only the test's private cache.
import std/tempfiles
import cps/bittorrent/sha1 as digests
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

proc resetAdmission() =
  bridgeResetForTest()
  # Capture commands in memory without starting any network services.
  gEventLoopRunning = true
  gRuntime.shuttingDown = false
  gRuntime.workerError = ""
  gRuntime.portMappingEnabled = false
  gShutdownComplete.store(false)

proc deliver(event: sink UiEvent) =
  doAssert injectEvent(gRuntime, move event)
  discard processUiEvents()

proc previewedMagnet(home: string) =
  let destination = home / "untouched"
  let root = sessionDir.expandTilde
  doAssert root.startsWith(home & "/")
  var raw = "d5:filesld6:lengthi4e4:pathl1:aeed6:lengthi4e4:pathl1:beee" &
    "4:name5:album12:piece lengthi4e6:pieces40:"
  for piece in ["abcd", "efgh"]:
    for b in digests.sha1(piece): raw.add(char(b))
  raw.add "7:privatei1ee"
  let key = bytesToHex(digests.sha1(raw))
  let source = "magnet:?xt=urn:btih:" & key & "&so=1"
  doAssert cacheMagnetInfo(root, key, raw)
  for paused in [true, false]:
    resetAdmission()
    if not paused:
      gRuntime.maxConcurrent = "1"
      discard registerTorrent("busy", "", false, @[], torrentPath = "busy.torrent")
      discard gCommandQueue.drainAll()
    deliver(UiEvent(kind: uiPreview, text: source, expectedLayout: key))
    issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, source), input(fldAddPaused, paused),
      input(fldAddDownloadDir, destination), input(fldAddFilePriorities, """["high","skip"]""")])
    let id = gSelectedTorrentId
    doAssert gTorrents[^1].pieceCount == 0 and not gTorrents[^1].clientActive
    let commands = gCommandQueue.drainAll()
    doAssert commands.len == 1 and commands[0].kind == cmdReadMetadata
    doAssert commands[0].intParam == id and commands[0].magnetSource == source
    var reply = inspectPaused(commands[0])
    reply.metadataGeneration = commands[0].metadataGeneration
    doAssert reply.text.len == 0 and reply.fileInfo.len == 2
    deliver(reply)
    doAssert gTorrents[^1].paused == paused and gTorrents[^1].name == "album"
    doAssert gTorrents[^1].filePriorities == @["high", "skip"]
    doAssert gTorrents[^1].wantedBytes == 4 and gTorrents[^1].wantedRemaining == 4
    doAssert not dirExists(destination) and gCommandQueue.drainAll().len == 0
    if paused:
      library($id, "resume")
      let start = gCommandQueue.drainAll()
      doAssert start.len == 1 and start[0].priorities == @["high", "skip"]
      deliver(UiEvent(kind: uiTorrentPaused, torrentId: id))
      reply.text2 = "stale"
      deliver(reply)
      doAssert gTorrents[^1].name == "album"
  resetAdmission()
  discard registerTorrent("cold", "", true, @[], magnetUri = source, infoHash = key)
  gSelectedTorrentId = 0
  requestPausedMetadata()
  let first = gCommandQueue.drainAll()[0]
  deliver(UiEvent(kind: uiPausedMetadata, torrentId: 0, metadataGeneration: first.metadataGeneration))
  doAssert gTorrents[0].metadataRequested and gTorrents[0].fileInfo.len == 0
  doAssert addSource(source, true, destination, true, expected = key)
  let retry = gCommandQueue.drainAll()
  doAssert gTorrents.len == 1 and retry.len == 1 and retry[0].kind == cmdReadMetadata
  doAssert retry[0].metadataGeneration > first.metadataGeneration
  var current = inspectPaused(retry[0])
  current.metadataGeneration = retry[0].metadataGeneration
  deliver(current)
  doAssert gTorrents[0].name == "album" and gTorrents[0].filePriorities == @["skip", "normal"]
  echo "PASS: paused and queued magnet previews load cached file choices and discard stale replies"

const
  Mount = "/Volumes/CpsAdmissionFixture"
  Folder = Mount & "/Downloads"
  Volume = "00112233445566778899AABBCCDDEEFF"

proc volumeResult(id: int, path = Folder): UiEvent =
  UiEvent(kind: uiVolumeChecked, torrentId: id, downloadDir: path, volumeId: Volume)

when defined(macosx) and declared(storageVolumeId):
  proc driveAdmission(home: string) =
    # Run the real destination check against a local, absent child path.
    resetAdmission()
    let absent = home / "missing"
    let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 1)
    try:
      let work = readPausedMetadata(BridgeCommand(kind: cmdReadVolume, text: absent),
                                    newAsyncSemaphore(1))
      runCps(work)
      work.read()
      let checked = gEventQueue.drainAll()
      doAssert checked.len == 1 and checked[0].kind == uiVolumeChecked
      doAssert checked[0].text.len == 0 and checked[0].volumeId.len == 0 and not dirExists(absent)
    finally:
      shutdownMtRuntime(loop)
    let file = home / "not-a-folder"
    writeFile(file, "keep")
    doAssert inspectVolume(BridgeCommand(kind: cmdReadVolume, text: file)).text.len > 0
    doAssert readFile(file) == "keep"

    resetAdmission()
    let uri = "magnet:?xt=urn:btih:" & repeat("12", 20)
    issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, uri), input(fldAddPaused, true),
        input(fldAddDownloadDir, Folder)])
    let pending = gCommandQueue.drainAll()
    doAssert pending.len == 1 and pending[0].kind == cmdReadVolume
    doAssert pending[0].text == Folder and gTorrents[0].volumePending
    library("0", "resume")
    doAssert gTorrents[0].status == tsQueued and not gTorrents[0].clientActive
    doAssert gCommandQueue.drainAll().len == 0
    let interrupted = parseJson(buildSessionJson())
    doAssert interrupted["torrents"][0]["paused"].getBool
    deliver(volumeResult(0, Folder & "/other"))
    doAssert gTorrents[0].volumePending and gCommandQueue.drainAll().len == 0
    deliver(volumeResult(0))
    let start = gCommandQueue.drainAll()
    doAssert start.len == 1 and start[0].kind == cmdAddTorrentMagnet
    doAssert start[0].config.expectedVolumeId == Volume
    doAssert gTorrents[0].clientActive and not gTorrents[0].volumePending
    let saved = parseJson(buildSessionJson())
    doAssert saved["torrents"][0]["volumeId"].getStr == Volume
    doAssert not saved["torrents"][0]["paused"].getBool
    resetAdmission()
    doAssert restoreSessionFromJson(interrupted) == 0
    doAssert gTorrents[0].paused and not gTorrents[0].volumePending
    doAssert gCommandQueue.drainAll().len == 0

    resetAdmission()
    gDownloadDir = Folder
    issue(tagDropTorrentFile, [input(fldAddTorrentPath, "drop.torrent")])
    let drop = gCommandQueue.drainAll()
    doAssert drop.len == 1 and drop[0].kind == cmdReadVolume
    library("0", "pause")
    deliver(volumeResult(0))
    doAssert gRuntime.defaultVolumeId == Volume and gTorrents[0].paused
    doAssert not gTorrents[0].volumePending and gCommandQueue.drainAll().len == 0
    library("0", "resume")
    doAssert gCommandQueue.drainAll()[0].config.expectedVolumeId == Volume

    # Never parse the same file concurrently in the metadata reader and
    # the starting client. A queued file still needs one metadata read.
    for occupied in [false, true]:
      resetAdmission()
      gRuntime.maxConcurrent = "1"
      if occupied:
        discard registerTorrent("busy", "", false, @[], torrentPath = "busy.torrent")
        discard gCommandQueue.drainAll()
      gDownloadDir = Folder
      issue(tagDropTorrentFile, [input(fldAddTorrentPath, "next.torrent")])
      let probe = gCommandQueue.drainAll()
      doAssert probe.len == 1 and probe[0].kind == cmdReadVolume
      let next = ord(occupied)
      deliver(volumeResult(next))
      let actions = gCommandQueue.drainAll()
      doAssert actions.len == 1 and actions[0].intParam == next
      doAssert actions[0].kind == (if occupied: cmdReadMetadata else: cmdResumeTorrent)
      doAssert gTorrents[next].metadataRequested == occupied
      doAssert gTorrents[next].clientActive != occupied

    # A completed preview can supply a queued magnet's files from the
    # cache. An admitted magnet already reads that cache during startup.
    for slots in ["0", "1"]:
      for occupied in [false, true]:
        for preview in [false, true]:
          resetAdmission()
          gRuntime.maxConcurrent = slots
          if occupied:
            discard registerTorrent("busy", "", false, @[], torrentPath = "busy.torrent")
            discard gCommandQueue.drainAll()
          let next = ord(occupied)
          let waiting = occupied and slots == "1"
          if preview:
            deliver(UiEvent(kind: uiPreview, text: uri, expectedLayout: repeat("12", 20)))
          issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, uri), input(fldAddPaused, false),
            input(fldAddDownloadDir, Folder)])
          let probe = gCommandQueue.drainAll()
          doAssert probe.len == 1 and probe[0].kind == cmdReadVolume
          deliver(volumeResult(next))
          let actions = gCommandQueue.drainAll()
          doAssert gTorrents[next].clientActive != waiting
          if waiting and not preview:
            doAssert actions.len == 0
          else:
            doAssert actions.len == 1 and actions[0].intParam == next
            doAssert actions[0].kind == (if waiting: cmdReadMetadata else: cmdAddTorrentMagnet)
          doAssert gTorrents[next].metadataRequested == (waiting and preview)

    resetAdmission()
    importTransfers($(%*[uri]), Folder, """{"paused":true}""")
    doAssert parseJson(gRuntime.importResult)["outcomes"][0].getStr == "accepted"
    doAssert gCommandQueue.drainAll()[0].kind == cmdReadVolume
    deliver(UiEvent(kind: uiVolumeChecked, torrentId: 0, downloadDir: Folder, text: "Drive missing"))
    doAssert not gTorrents[0].volumePending and gTorrents[0].paused
    doAssert gTorrents[0].errorText == "Drive missing"
    library("0", "mount", Mount)
    doAssert gCommandQueue.drainAll().len == 0
    resetAdmission()
    importTransfers($(%*[uri]), Folder, """{"paused":false}""")
    doAssert gTorrents[0].volumePending
    reportWorkerFailure("test")
    doAssert not gTorrents[0].volumePending and gTorrents[0].paused
    doAssert gTorrents[0].errorText == gRuntime.workerError
    resetAdmission()
    importTransfers($(%*[uri]), Folder, """{"paused":false}""")
    gRuntime.shuttingDown = true
    doAssert injectEvent(gRuntime, volumeResult(0))
    saveFinalPauses()
    let quitting = parseJson(buildSessionJson())["torrents"][0]
    doAssert quitting["volumeId"].getStr == Volume and not quitting["paused"].getBool
    doAssert not gTorrents[0].clientActive and not gTorrents[0].volumePending
    echo "PASS: drive identification precedes starts and survives pause, resume, import and interruption"

proc failedMove(home: string) =
  resetAdmission()
  gRuntime.maxConcurrent = "1"
  discard registerTorrent("busy", "", false, @[], torrentPath = "busy.torrent")
  discard registerTorrent("album", "", false, @[], torrentPath = "album.torrent",
                          downloadDir = Folder, volumeId = Volume)
  discard gCommandQueue.drainAll()
  for previous in [tsQueued, tsWaiting]:
    if previous == tsWaiting: library("1", "unmount", Mount)
    doAssert gTorrents[1].status == previous
    requestLocationChange(1, LocationRequest(hasChoice: true, target: home / "occupied"))
    let cmds = gCommandQueue.drainAll()
    doAssert cmds.len == 1 and cmds[0].kind == cmdChangeLocation
    deliver(UiEvent(kind: uiTorrentPaused, torrentId: 1))
    deliver(UiEvent(kind: uiLocationFinished, torrentId: 1, text: "Target already occupied"))
    doAssert gTorrents[1].status == previous and not gTorrents[1].paused
    doAssert gTorrents[1].downloadDir == Folder and gTorrents[1].volumeId == Volume
    doAssert gTorrents[1].waitForVolume == (previous == tsWaiting)
    doAssert gCommandQueue.drainAll().len == 0
  library("1", "mount", Mount)
  doAssert gTorrents[1].status == tsQueued
  deliver(UiEvent(kind: uiTorrentPaused, torrentId: 0))
  let launch = gCommandQueue.drainAll()
  doAssert launch.len == 1 and launch[0].intParam == 1 and launch[0].kind == cmdResumeTorrent
  when declared(storageVolumeId): doAssert launch[0].config.expectedVolumeId == Volume
  echo "PASS: rejected folder changes preserve queue and original-drive retry intent"

proc runAdmissionTests() =
  let home = createTempDir("cps-admission-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  gLogFile = open(home / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  defer: gEventLoopRunning = false
  previewedMagnet(home)
  when defined(macosx) and declared(storageVolumeId): driveAdmission(home)
  failedMove(home)

runAdmissionTests()
