## Run Swell's main-thread queue and real mailboxes with a deterministic clock.
## No worker, app session, sockets or actual payloads.
import std/[monotimes, times, tempfiles]

var queueClock {.threadvar.}: MonoTime
proc getMonoTime(): MonoTime = queueClock

include ../../examples/gui/torrent/bridge

proc observeQueue(line, home: string): string =
  let words = line.splitWhitespace()
  let count = parseInt(words[0])
  queueClock = default(MonoTime) + initDuration(seconds = 1000)
  bridgeResetForTest()
  gEventLoopRunning = true # Keep ensureEventLoop from starting a real worker.
  gRuntime.shuttingDown = false
  gRuntime.workerError = ""
  gRuntime.portMappingEnabled = false
  gRuntime.maxConcurrent = words[1]
  gDownloadDir = home
  gShutdownComplete.store(false)
  for i in 0 ..< count:
    doAssert registerTorrent("item " & $i, "2024-01-01", false, @[],
      torrentPath = home / ($i & ".torrent"), downloadDir = home) == i
    gTorrents[i].pieceCount = 32
    gTorrents[i].wantedBytes = 512 * 1024
    gTorrents[i].wantedRemaining = gTorrents[i].wantedBytes

  var replies: seq[UiEvent]
  proc collect() =
    # Starting a client immediately opens the synthetic source. Only explicit
    # replies acknowledge payload-gate changes or release a stopped client.
    for cmd in gCommandQueue.drainAll():
      case cmd.kind
      of cmdAddTorrentFile, cmdResumeTorrent:
        gTorrents[cmd.intParam].openingSource = false
      of cmdStandby:
        replies.add(UiEvent(kind: uiStandby, torrentId: cmd.intParam, intParam: cmd.intParam2,
                            boolParam: cmd.boolParam, intParam2: 1))
      of cmdPauseTorrent:
        for id in cmd.pauseIds: replies.add(UiEvent(kind: uiTorrentPaused, torrentId: id))
      else: discard

  proc tick(delta: int, ready: string) =
    queueClock = queueClock + initDuration(seconds = delta)
    let stamp = peerSampleTime()
    for i, t in gTorrents.mpairs:
      if t.clientActive and not t.pausePending:
        let useful = ord($i in ready)
        var sample = UiEvent(kind: uiProgress, torrentId: i, peerSnapshotTime: stamp,
          seed: SeedInsights(sampled: true, knownPeers: 4, connected: 4,
                             usefulPeers: useful, readyPeers: useful))
        discard applyPeerRead(t, sample)
    discard processUiEvents(seedClock = stamp)

  collect()
  tick(0, "")
  collect()
  for word in words[2..^1]:
    if word[0] == '+':
      let args = word[1..^1].split('.')
      tick(parseInt(args[0]), if args.len > 1: args[1] else: "")
    elif word in ["ack", "no"]:
      if replies.len == 0: return "no-pending-command"
      var evt = replies[0]
      replies.delete(0)
      if word == "no":
        if evt.kind != uiStandby: return "cannot-refuse-stop"
        evt.intParam2 = 0
      doAssert injectEvent(gRuntime, move evt)
      discard processUiEvents(seedClock = peerSampleTime())
    elif word in ["off", "on"]:
      gRuntime.automaticQueue = word == "on"
      discard reconcileQueue()
    elif word.startsWith("cap"):
      gRuntime.maxConcurrent = word[3..^1]
      discard reconcileQueue()
    elif word.startsWith("pause") or word.startsWith("resume"):
      requestActivity(toHashSet([parseInt($word[^1])]), word[0..^2])
    elif word.startsWith("seed") or word.startsWith("subset"):
      let ts = addr gTorrents[parseInt($word[^1])]
      ts.wantedRemaining = 0
      ts.wantedProgress = 1
      if word.startsWith("seed"):
        ts.progress = 1
        ts.status = tsSeeding
      discard reconcileQueue()
    else: raise newException(ValueError, "unknown queue input " & word)
    collect()

  for t in gTorrents:
    result.add(if t.pausePending: (if t.queueAfterPause: 'X' else: 'P')
               elif t.paused: 'p'
               elif t.status == tsQueued: 'q'
               elif not t.clientActive: '?'
               elif t.standby.yielded: (if t.standby.request != 0: 'W' else: 'b')
               elif t.standby.request != 0: 'Y'
               elif t.status == tsSeeding or t.wantedRemaining == 0: 's'
               else: 'd')

proc main() =
  let home = createTempDir("swell-queue-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  for line in stdin.lines:
    echo observeQueue(line, home)

main()
