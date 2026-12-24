## nim c -d:release --parallelBuild:2 benchmarks/shutdown.nim
## benchmarks/shutdown 15 silent
## Run once per sample. Arguments are a transfer count and one of
## paused, active, seed, fast, silent or pause-quit. The last three use a
## loopback tracker that acknowledges startup. Fast answers STOP and the
## others hold it open. Pause-quit begins quitting after the pauses started.
## This times the bridge dispatch and join, excluding AppKit and startup.
import std/tempfiles
import cps/bittorrent/sha1 as digests
include ../examples/gui/torrent/bridge

const Loopback = "127.0.0.1"
var trackerPort, stopped: Atomic[int]
var ending: Atomic[bool]

proc tracker(silent: bool) {.thread.} =
  let listener = net.newSocket()
  defer: net.close(listener)
  net.bindAddr(listener, Port(0), Loopback)
  net.listen(listener)
  trackerPort.store(net.getLocalAddr(listener)[1].int, moRelease)
  var held: seq[net.Socket]
  var started, stops: HashSet[string]
  while true:
    var sock: owned(net.Socket)
    net.accept(listener, sock)
    if ending.load(moAcquire):
      net.close(sock)
      break
    let request = net.recvLine(sock, 1000)
    while net.recvLine(sock, 1000).len > 2: discard
    let first = request.find("info_hash=")
    let last = request.find('&')
    doAssert first >= 0 and last > first
    let swarm = request[first ..< last]
    if "event=started" in request: started.incl(swarm)
    if "event=stopped" in request:
      doAssert swarm in started and not stops.containsOrIncl(swarm)
      discard stopped.fetchAdd(1, moRelease)
      if silent:
        held.add(sock)
        continue
    const reply = "d8:intervali600e5:peers0:e"
    net.send(sock, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: " &
      $reply.len & "\r\n\r\n" & reply)
    net.close(sock)
  for sock in held: net.close(sock)

proc action(tag: uint32) =
  var frame: seq[byte]
  appendLeU32(frame, tag)
  appendLeU32(frame, 0)
  doAssert dispatchTest(gRuntime, frame).status == 0

proc run(count: int, mode: string) =
  let home = createTempDir("cps-torrent-quit-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  let path = sessionFile.expandTilde.normalizedPath
  doAssert path.startsWith(home & DirSep)
  createDir(path.parentDir)
  let tracked = mode in ["fast", "silent", "pause-quit"]
  let paused = mode == "paused"
  var worker: Thread[bool]
  var announce = ""
  if tracked:
    createThread(worker, tracker, mode != "fast")
    while trackerPort.load(moAcquire) == 0: sleep(1)
    let url = "http://" & Loopback & ":" & $trackerPort.load() & "/announce"
    announce = "8:announce" & $url.len & ":" & url
  defer:
    if tracked:
      ending.store(true, moRelease)
      let wake = net.newSocket()
      net.connect(wake, Loopback, Port(trackerPort.load()))
      net.close(wake)
      joinThread(worker)

  var piece = ""
  for value in digests.sha1("a"): piece.add(char(value))
  var rows = newJArray()
  for i in 0 ..< count:
    let name = "fixture-" & $i
    let source = home / (name & ".torrent")
    let info = "d6:lengthi1e4:name" & $name.len & ":" & name &
      "12:piece lengthi16384e6:pieces20:" & piece & "7:privatei1ee"
    if mode == "seed":
      createDir(home / name)
      writeFile(home / name / name, "a")
    writeFile(source, "d" & announce & "4:info" & info & "e")
    rows.add(%*{"path": source, "paused": paused})
  let session = %*{
    "settings": {
      "downloadDir": home, "maxConcurrent": "0", "pauseAfterDownload": false,
      "portMappingEnabled": false,
      "utpEnabled": false, "dhtEnabled": false, "dhtIndexEnabled": false,
      "pexEnabled": false, "lsdEnabled": false, "webSeedEnabled": false,
      "trackerScrapeEnabled": false, "holepunchEnabled": false
    },
    "torrents": rows
  }
  writeFile(path, $session)
  gLogFile = open(home / "bridge.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  gRuntime.portMappingEnabled = false
  gUtpEnabled = false
  gSharedListener = tcpListen(Loopback, 0)
  action(tagStartPoll)
  doAssert gEventLoopRunning and gSessionLoaded and gTorrents.len == count
  doAssert not (gRuntime.portMappingEnabled or gUtpEnabled or gDhtEnabled or
    gPexEnabled or gLsdEnabled or gRuntime.indexEnabled or gWebSeedEnabled or
    gTrackerScrapeEnabled or gHolepunchEnabled)
  let deadline = getMonoTime() + initDuration(seconds = 15)
  while true:
    sleep(5)
    action(tagPoll)
    doAssert gRuntime.workerError.len == 0, gRuntime.workerError
    var ready = 0
    for row in gTorrents:
      doAssert row.errorText.len == 0, row.errorText
      if paused and row.paused: inc ready
      elif row.clientActive and row.status in {tsDownloading, tsSeeding, tsIdle} and
          (mode != "seed" or row.status == tsSeeding) and
          (not tracked or row.hasTrackerResponse): inc ready
    if ready == count: break
    doAssert getMonoTime() < deadline, "Not all fixture transfers became ready"

  if mode == "pause-quit":
    action(tagPauseAll)
    let pending = getMonoTime() + initDuration(seconds = 2)
    while stopped.load() < count:
      doAssert getMonoTime() < pending, "Missing tracker STOP on pause"
      sleep(1)
    sleep(100) # Evidence that quitting reuses the time already spent waiting.
  let waitShutdown = gui_bridge_get_table().waitShutdown
  let started = getMonoTime()
  action(tagAppShutdown)
  let dispatched = getMonoTime()
  let status = waitShutdown(3000)
  let finished = getMonoTime()
  doAssert status == 0 and not gEventLoopRunning and gShutdownComplete.load(moAcquire)
  doAssert gClients.len == 0 and gClientRuns.len == 0
  let saved = parseFile(path)["torrents"]
  doAssert saved.len == count
  for row in saved:
    doAssert row["paused"].getBool == (paused or mode == "pause-quit")
    if mode == "seed": doAssert row["verifiedPieces"].getInt == 1
  if tracked: doAssert stopped.load() == count
  echo "mode=", mode, " count=", count, " dispatch_us=", (dispatched - started).inMicroseconds,
    " join_us=", (finished - dispatched).inMicroseconds, " total_us=",
    (finished - started).inMicroseconds, " stop_requests=", stopped.load()

let count = if paramCount() > 0: parseInt(paramStr(1)) else: 15
let mode = if paramCount() > 1: paramStr(2) else: "active"
if count < 0 or mode notin ["paused", "active", "seed", "fast", "silent", "pause-quit"]:
  quit("Usage: shutdown [count] [paused|active|seed|fast|silent|pause-quit]", 1)
run(count, mode)
