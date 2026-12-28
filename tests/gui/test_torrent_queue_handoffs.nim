## Run Swell's queue without an event loop worker, files or network clients.
import std/tempfiles
include ../../examples/gui/torrent/bridge

proc observe(now: int, useful = -1): bool =
  for t in gTorrents.mitems:
    if t.clientActive:
      let count = ord(t.id == useful)
      var evt = UiEvent(kind: uiProgress, torrentId: t.id, peerSnapshotTime: now.float,
        seed: SeedInsights(sampled: true, connected: 1, knownPeers: 1,
                           usefulPeers: count, readyPeers: count))
      discard applyPeerRead(t, evt)
  serviceDownloadQueue(now.float)

proc prepare(size: int, home: string) =
  bridgeResetForTest()
  gEventLoopRunning = true
  gRuntime.portMappingEnabled = false
  gRuntime.workerError = ""
  gRuntime.maxConcurrent = "2"
  gDownloadDir = home
  gShutdownComplete.store(false)
  for i in 0 ..< size:
    doAssert registerTorrent("item " & $i, "", false, @[],
      torrentPath = home / ($i & ".torrent"), downloadDir = home) == i
    gTorrents[i].pieceCount = 8
    gTorrents[i].wantedBytes = 131072
    gTorrents[i].wantedRemaining = 131072
    gTorrents[i].openingSource = false
  doAssert gCommandQueue.drainAll().len == 2
  doAssert not observe(1)

proc one(kind: BridgeCommandKind, id: int): BridgeCommand {.discardable.} =
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1
  result = commands[0]
  doAssert result.kind == kind and result.intParam == id
  if kind == cmdStandby: doAssert result.boolParam
  if kind == cmdResumeTorrent: gTorrents[id].openingSource = false

proc reply(cmd: BridgeCommand, accepted: bool) =
  doAssert injectEvent(gRuntime, UiEvent(kind: uiStandby, torrentId: cmd.intParam,
    intParam: cmd.intParam2, boolParam: true, intParam2: ord(accepted)))
  discard processUiEvents(seedClock = gRuntime.lastQueueService)

proc checkHandoffs() =
  let home = createTempDir("swell-handoffs-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  prepare(3, home)
  doAssert observe(91)
  let first = one(cmdStandby, 1)
  doAssert not observe(92) and gCommandQueue.drainAll().len == 0
  doAssert not gTorrents[2].clientActive
  reply(first, false)
  doAssert observe(93)
  reply(one(cmdStandby, 0), true)
  one(cmdResumeTorrent, 2)
  doAssert gTorrents[0].standby.yielded and gTorrents[1].holdsSlot

  # With two actual waiters, both proposals may be outstanding together.
  prepare(4, home)
  doAssert observe(91)
  let a = one(cmdStandby, 1)
  doAssert observe(92)
  let b = one(cmdStandby, 0)
  doAssert not gTorrents[2].clientActive and not gTorrents[3].clientActive
  reply(a, true)
  one(cmdResumeTorrent, 2)
  reply(b, true)
  one(cmdResumeTorrent, 3)

  # A manually paused waiter no longer creates demand.
  prepare(4, home)
  doAssert observe(91)
  let pending = one(cmdStandby, 1)
  requestActivity(toHashSet([2]), "pause")
  doAssert not observe(92) and gCommandQueue.drainAll().len == 0
  reply(pending, true)
  one(cmdResumeTorrent, 3)
  doAssert gTorrents[2].paused and not gTorrents[2].clientActive

  # The first discovery-only client must not be retired to cover the same
  # remaining waiter twice while the second handoff awaits a reply.
  prepare(4, home)
  doAssert observe(91, useful = 1)
  reply(one(cmdStandby, 0), true)
  one(cmdResumeTorrent, 2)
  doAssert not observe(92)
  doAssert observe(182)
  let last = one(cmdStandby, 2)
  doAssert not observe(183) and gCommandQueue.drainAll().len == 0
  reply(last, true)
  one(cmdResumeTorrent, 3)
  doAssert gTorrents[0].standby.yielded and not gTorrents[0].pausePending
  echo "PASS: delayed queue handoffs reserve one waiter each and preserve live discovery"

checkHandoffs()
