## Exercise the same mailbox and persisted policy as a GUI poll, without
## accessing user files, peers, trackers, timers or wall-clock sleeps.
import std/[importutils, tempfiles]
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

proc prepare(size = 2, limit = 1) =
  bridgeResetForTest()
  gEventLoopRunning = true
  gRuntime.shuttingDown = false
  gRuntime.portMappingEnabled = false
  gRuntime.workerError = ""
  gShutdownComplete.store(false)
  gRuntime.maxConcurrent = $limit
  for i in 0 ..< size:
    doAssert registerTorrent("item " & $i, "", false, @[],
      torrentPath = "test" & $i & ".torrent") == i
  discard gCommandQueue.drainAll()
  for ts in gTorrents.mitems:
    ts.pieceCount = 32
    ts.openingSource = false
    ts.wantedBytes = 512 * 1024
    ts.wantedRemaining = ts.wantedBytes

proc sample(i: int, stamp: float, usable = 0, copies = 0) =
  var evt = UiEvent(kind: uiProgress, torrentId: i, peerSnapshotTime: stamp,
    seed: SeedInsights(sampled: true, knownPeers: 4, connected: 4, observedCopies: copies,
                       usefulPeers: usable, readyPeers: usable))
  discard applyPeerRead(gTorrents[i], evt)

proc deliver(evt: sink UiEvent) =
  doAssert injectEvent(gRuntime, move evt)
  discard processUiEvents(seedClock = gRuntime.lastQueueService)

proc singleCommand(kind: BridgeCommandKind): BridgeCommand =
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1, $commands.len
  doAssert commands[0].kind == kind, $commands[0].kind
  commands[0]

proc acknowledge(cmd: BridgeCommand, accepted: bool) =
  deliver(UiEvent(kind: uiStandby, torrentId: cmd.intParam, intParam: cmd.intParam2,
    boolParam: cmd.boolParam, intParam2: ord(accepted)))

proc tick(t: int, sources = 0, i = 0): bool =
  sample(i, t.float, sources)
  serviceDownloadQueue(t.float)

proc testInitialSettings() =
  proc clean() =
    bridgeResetForTest()
    gEventLoopRunning = true
    gRuntime.shuttingDown = false
    gRuntime.portMappingEnabled = false
    gShutdownComplete.store(false)
    discard gCommandQueue.drainAll()

  clean()
  let base = configSnapshot()
  doAssert downloadSlots() == 4 and gRuntime.automaticQueue
  doAssert base.downloadBandwidth == 0 and base.uploadBandwidth == 0
  doAssert base.maxPeers == 100 and base.bandwidthPercent == 100
  doAssert not gRuntime.indexEnabled and gRuntime.indexChecksPerMinute == 0
  doAssert not gRuntime.networkProfile.persistPeers and gRuntime.networkProfile.uploadSlots == 0
  doAssert gRuntime.networkProfile.writeWorkers == 2
  doAssert not gRuntime.pauseAfterDownload and not gRuntime.protocols.trackerExchangeDefault
  gDownloadBandwidth = "3"
  for i in 0..4:
    doAssert registerTorrent("test", "", false, @[], torrentPath = "item" & $i & ".torrent") == i
  let started = gCommandQueue.drainAll()
  doAssert started.len == 4
  for i, cmd in started:
    doAssert cmd.intParam == i and cmd.policy.protectLastSeed
    doAssert cmd.config.downloadBandwidth == 3 * 1024 * 1024 and cmd.config.bandwidthPercent == 100
  doAssert gTorrents[4].status == tsQueued and not gTorrents[4].clientActive
  gTorrents[1].status = tsSeeding
  gTorrents[1].progress = 1
  doAssert reconcileQueue()
  doAssert singleCommand(cmdResumeTorrent).intParam == 4
  doAssert gTorrents[1].clientActive and gTorrents[4].clientActive
  for old in [%*{"torrents": []}, %*{"settings": {"downloadBandwidth": "3"}}]:
    clean()
    doAssert restoreSessionFromJson(old) == 0
    doAssert downloadSlots() == 0 and gMaxPeers == "50" and gBandwidthPercent == "80"
    doAssert gRuntime.networkProfile.writeWorkers == 1
    doAssert gRuntime.automaticQueue
  for slots in ["0", "4", "11"]:
    clean()
    let stored = %*{"settings": {"maxConcurrent": slots, "maxPeers": "27",
        "bandwidthPercent": "67", "automaticQueue": false, "network": {"writeWorkers": 3}}}
    for pass in 0..1:
      let data = if pass == 0: stored else: parseJson(buildSessionJson())
      clean()
      doAssert restoreSessionFromJson(data) == 0
      doAssert gRuntime.maxConcurrent == slots and gMaxPeers == "27" and gBandwidthPercent == "67"
      doAssert gRuntime.networkProfile.writeWorkers == 3
      doAssert not gRuntime.automaticQueue
  echo "PASS: fresh queue admission, full configured rates, seed exemption, legacy and saved preferences"

proc testStandby() =
  prepare()
  doAssert gRuntime.automaticQueue and gTorrents[0].policy.protectLastSeed
  doAssert not tick(100) and not tick(189)
  # While data are moving, progress and current useful peers reset the grace interval.
  doAssert not tick(190, 1)
  doAssert not tick(230)
  doAssert tick(280)
  when declared(setDownloadStandby):
    let cmd = singleCommand(cmdStandby)
    doAssert cmd.intParam == 0 and cmd.boolParam
    doAssert not gTorrents[0].standby.yielded and not gTorrents[1].clientActive
    doAssert not reconcileQueue() and gCommandQueue.drainAll().len == 0
    acknowledge(cmd, false)
    doAssert not gTorrents[1].clientActive
    doAssert tick(281)
    let retry = singleCommand(cmdStandby)
    acknowledge(cmd, true) # stale ack must not release the reserved slot
    doAssert not gTorrents[1].clientActive
    acknowledge(retry, true)
    doAssert singleCommand(cmdResumeTorrent).intParam == 1
    doAssert gTorrents[0].standby.yielded and not gTorrents[0].holdsSlot
    doAssert gTorrents[1].clientActive and gTorrents[1].holdsSlot
    doAssert not tick(282, 1) and not tick(284)
    doAssert not tick(285, 1) and not tick(287, 1)
    doAssert tick(288, 1)
    doAssert singleCommand(cmdPauseTorrent).pauseIds == @[1]
    doAssert gTorrents[0].standby.request == 0 and gTorrents[1].pausePending
    deliver(UiEvent(kind: uiTorrentPaused, torrentId: 1))
    let wake = singleCommand(cmdStandby)
    doAssert not wake.boolParam and wake.intParam == 0
    doAssert gTorrents[0].holdsSlot and not gTorrents[1].clientActive
    acknowledge(wake, true)
    doAssert not gTorrents[0].standby.yielded and gTorrents[0].clientActive
    doAssert queueOrder() == @[0, 1]
    doAssert gCommandQueue.drainAll().len == 0
    echo "PASS: stale, refused and delayed acknowledgments cannot oversubscribe a slot, ready peers restore queue order"
  else:
    doAssert singleCommand(cmdPauseTorrent).pauseIds == @[0]
    deliver(UiEvent(kind: uiTorrentPaused, torrentId: 0))
    doAssert singleCommand(cmdResumeTorrent).intParam == 1
    echo "PASS: older engines use bounded ordinary queue preemption"

proc testSafeguards() =
  prepare()
  library("", "automaticQueue", "off")
  doAssert not gRuntime.automaticQueue and not parseJson(buildSessionJson())["settings"]["automaticQueue"].getBool
  doAssert not tick(10) and not tick(120)
  library("", "automaticQueue", "on")
  gTorrents[1].policy.temporaryPauseUntil = int(epochTime()) + 600
  doAssert not tick(121) and not tick(240)
  gTorrents[1].policy.temporaryPauseUntil = 0
  gTorrents[0].status = tsChecking
  doAssert not tick(241) and not tick(341)
  gTorrents[0].status = tsDownloading
  doAssert not serviceDownloadQueue(500) # no recent peer observation
  doAssert not tick(501)
  library("1", "pause")
  doAssert gTorrents[1].paused and not tick(610)
  prepare(2, 0)
  doAssert not tick(1000) and not tick(1500)
  library("", "automaticQueue", "invalid")
  doAssert gRuntime.automaticQueue
  echo "PASS: automatic admission respects unlimited slots, checks, old snapshots, manual and temporary pauses"

proc testRotation() =
  when declared(setDownloadStandby):
    prepare(4)
    doAssert not tick(1) and tick(91)
    acknowledge(singleCommand(cmdStandby), true)
    doAssert singleCommand(cmdResumeTorrent).intParam == 1
    gTorrents[0].standby.since = 91
    gTorrents[1].openingSource = false
    doAssert not tick(92, i = 1) and tick(182, i = 1)
    doAssert singleCommand(cmdPauseTorrent).pauseIds == @[0]
    doAssert not tick(183, i = 1)
    deliver(UiEvent(kind: uiTorrentPaused, torrentId: 0))
    doAssert gCommandQueue.drainAll().len == 0
    doAssert tick(184, i = 1)
    acknowledge(singleCommand(cmdStandby), true)
    doAssert singleCommand(cmdResumeTorrent).intParam == 2
    doAssert not gTorrents[0].clientActive and gTorrents[0].status == tsQueued
    doAssert gTorrents[1].standby.yielded and gTorrents[2].clientActive
    doAssert queueOrder() == @[0, 1, 2, 3]
    library("1", "pause")
    doAssert singleCommand(cmdPauseTorrent).pauseIds == @[1]
    deliver(UiEvent(kind: uiTorrentPaused, torrentId: 1))
    doAssert gTorrents[1].paused and not gTorrents[1].standby.yielded
    doAssert tick(185, i = 2)
    let probe = singleCommand(cmdResumeTorrent)
    doAssert probe.intParam == 0 and probe.startInStandby
    doAssert gTorrents[0].clientActive and not gTorrents[0].holdsSlot
    echo "PASS: a long queue rotates one live probe, preserves manual pauses and retries retired discoveries without a payload slot"

proc testSeedGoals() =
  prepare(1)
  let ts = addr gTorrents[0]
  ts.status = tsSeeding
  ts.progress = 1
  ts.downloaded = 100
  ts.uploaded = 200
  ts.seedCount = 105 # A tracker estimate is not an observed copy.
  library("0", "limits", """{"seedRatio":1.5}""")
  var rows: seq[int]
  sample(0, 100)
  doAssert not serviceSeeding(100, rows)
  doAssert ts.seedProtected and not ts.pausePending
  ts.seed = default(SeedInsights)
  doAssert not serviceSeeding(101, rows)
  doAssert ts.seedProtected
  library("0", "pause")
  doAssert singleCommand(cmdPauseTorrent).pauseIds == @[0]
  doAssert not ts.policy.seedGoalMet
  prepare(1)
  gTorrents[0].status = tsSeeding
  gTorrents[0].progress = 1
  library("0", "limits", """{"seedHealthyCopies":2}""")
  library("0", "limits", """{"seedHealthyCopies":17,"protectLastSeed":false}""")
  doAssert gTorrents[0].policy.seedHealthyCopies == 2 and gTorrents[0].policy.protectLastSeed
  for t in 100 .. 126:
    sample(0, t.float, copies = 2)
    doAssert not serviceSeeding(t.float, rows)
  doAssert not serviceSeeding(140, rows)
  for t in 141 .. 170:
    sample(0, t.float, copies = (if t == 149: 1 else: 2))
    doAssert not serviceSeeding(t.float, rows)
  for t in 171 .. 179:
    sample(0, t.float, copies = 2)
    doAssert not serviceSeeding(t.float, rows)
  sample(0, 180, copies = 2)
  doAssert not serviceSeeding(180, rows)  # Pending checks are not yet durable.
  let check = singleCommand(cmdPauseTorrent).seedChecks[0]
  doAssert check.minimum == 2 and check.full
  doAssert not gTorrents[0].pausePending and not gTorrents[0].policy.seedGoalMet
  deliver(UiEvent(kind: uiSeedCheck, torrentId: 0, seedCheck: check, boolParam: true))
  doAssert gTorrents[0].policy.seedGoalMet
  let saved = parseJson(buildSessionJson())
  let restored = parsePolicy(saved["torrents"][0]["policy"], 3)
  doAssert restored.seedHealthyCopies == 2 and restored.protectLastSeed and restored.seedGoalMet
  doAssert parsePolicy(newJObject(), 4).protectLastSeed
  doAssert not parsePolicy(%*{"protectLastSeed":false}, 5).protectLastSeed
  echo "PASS: observed independent copies, sustained health, last-seed protection, old libraries and manual override"

proc observation(t: float, copies = 0, ready = 0): UiEvent =
  UiEvent(kind: uiProgress, torrentId: 0, peerSnapshotTime: t,
    seed: SeedInsights(sampled: true, connected: 4, knownPeers: 4,
      observedCopies: copies, usefulPeers: ready, readyPeers: ready))

proc testContinuity() =
  var rows: seq[int]
  for merged in [true, false]:
    prepare(1)
    gTorrents[0].status = tsSeeding
    gTorrents[0].progress = 1
    gTorrents[0].policy.seedHealthyCopies = 2
    for t in 100..129:
      sample(0, t.float, copies = 2)
      discard serviceSeeding(t.float, rows)
    doAssert injectEvent(gRuntime, observation(129.4, 1))
    if not merged: discard processUiEvents(seedClock = 129.4)
    doAssert injectEvent(gRuntime, observation(130, 2))
    discard processUiEvents(seedClock = 130)
    doAssert gTorrents[0].healthySince == 130 and gTorrents[0].goalCheck == nil
    doAssert gCommandQueue.drainAll().len == 0
    # Regular UI service cannot hide a gap between accepted samples.
    discard serviceSeeding(138, rows)
    sample(0, 146, copies = 2)
    discard serviceSeeding(146, rows)
    doAssert gTorrents[0].healthySince == 146
    # A single snapshot at the end of a streak must not be extrapolated.
    for t in 147..174:
      sample(0, t.float, copies = 2)
      discard serviceSeeding(t.float, rows)
    discard serviceSeeding(176, rows)
    doAssert gTorrents[0].goalCheck == nil
    sample(0, 177, copies = 2)
    discard serviceSeeding(177, rows)
    let check = singleCommand(cmdPauseTorrent).seedChecks[0]
    sample(0, 177.1, copies = 1)
    sample(0, 177.2, copies = 2)
    doAssert check.claimed.load(moAcquire) and gTorrents[0].goalCheck == nil
    deliver(UiEvent(kind: uiSeedCheck, torrentId: 0, seedCheck: check, boolParam: true))
    doAssert not gTorrents[0].policy.seedGoalMet and not gTorrents[0].pausePending
  echo "PASS: coalesced dips, gaps and changes during the worker check reset the full health interval"

proc testStopApproval() =
  privateAccess(TorrentClient)
  prepare(1)
  let tc = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "demo",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  tc.state = csSeeding
  tc.pieceMgr.restoreVerifiedPiece(0)
  when compiles(tc.initialCheckComplete): tc.initialCheckComplete = true
  let peer = newPeerConn("127.0.0.1", 6881, tc.metainfo.info.infoHash, tc.peerId, tc.peerEvents)
  peer.state = psActive
  peer.remotePeerId[0] = 4
  peer.peerBitfield = @[0x80'u8]
  peer.availabilityKnown = true
  peer.pieceInventory = (1, 1)
  tc.peers[peer.cachedAddr] = peer
  tc.peerKeysCached.add(peer.cachedAddr)
  let ts = addr gTorrents[0]
  ts.status = tsSeeding
  ts.progress = 1
  ts.uploaded = 100
  ts.downloaded = 25
  ts.policy.seedRatio = 2
  var rows: seq[int]
  proc approvedAt(t: float): SeedCheck =
    sample(0, t, copies = 1)
    discard serviceSeeding(t, rows)
    let cmd = singleCommand(cmdPauseTorrent)
    doAssert cmd.seedChecks.len == 1 and cmd.pauseIds.len == 0
    cmd.seedChecks[0]
  let first = approvedAt(10)
  doAssert not parseJson(buildSessionJson())["torrents"][0]["paused"].getBool
  peer.state = psDisconnected
  doAssert not tc.claimSeedStop(first)
  deliver(UiEvent(kind: uiSeedCheck, torrentId: 0, seedCheck: first))
  doAssert not ts.pausePending and ts.goalCheck == nil
  peer.state = psActive
  doAssert not tc.claimSeedStop(SeedCheck(id: 0, expires: peerSampleTime()+8, full: false))
  doAssert not tc.claimSeedStop(SeedCheck(id: 0, expires: peerSampleTime()-1, full: true))
  let second = approvedAt(11)
  runCps(lock(tc.mtx))
  doAssert not tc.claimSeedStop(second)
  unlock(tc.mtx)
  doAssert tc.claimSeedStop(second) and not tc.claimSeedStop(second)
  # A manual pause while the worker is already stopping cannot double-stop.
  library("0", "pause")
  doAssert ts.pausePending and ts.goalCheck == nil and gCommandQueue.drainAll().len == 0
  deliver(UiEvent(kind: uiSeedCheck, torrentId: 0, seedCheck: second, boolParam: true))
  doAssert not ts.policy.seedGoalMet
  deliver(UiEvent(kind: uiTorrentPaused, torrentId: 0))
  doAssert ts.paused
  # A timed hold arriving between worker approval and its UI event cannot
  # undo a goal stop or request a second close.
  ts.paused = false
  ts.clientActive = true
  ts.status = tsSeeding
  let third = approvedAt(12)
  doAssert tc.claimSeedStop(third)
  doAssert setTemporaryPause(initHashSet[int](), true, int(epochTime()) + 600)
  doAssert ts.pausePending and ts.policy.seedGoalMet and not ts.queueAfterPause
  doAssert gCommandQueue.drainAll().len == 0
  deliver(UiEvent(kind: uiSeedCheck, torrentId: 0, seedCheck: third, boolParam: true))
  deliver(UiEvent(kind: uiTorrentPaused, torrentId: 0))
  doAssert setTemporaryPause(initHashSet[int](), true, 0)
  doAssert ts.paused and not ts.clientActive and ts.policy.seedGoalMet
  ts.paused = false
  ts.clientActive = true
  ts.status = tsSeeding
  ts.policy.seedGoalMet = false
  let fourth = approvedAt(13)
  doAssert tc.claimSeedStop(fourth)
  let revision = gNextRevision
  library("0", "temporary", """{"action":"pause","duration":"15m"}""")
  doAssert gStatusText.contains("Seeding target reached") and gNextRevision > revision
  doAssert ts.pausePending and ts.policy.seedGoalMet and not ts.queueAfterPause
  doAssert ts.policy.temporaryPauseUntil == 0 and gCommandQueue.drainAll().len == 0
  echo "PASS: last-copy loss, partial completion, expiry, a busy worker, repeated approvals and manual pause races"

proc testConcurrentPolicies() =
  prepare()
  gTorrents[0].downloadDir = "/Volumes/Fixture"
  setBarrier(DriveBarrier(root: "/Volumes/Fixture"))
  doAssert not reconcileQueue() and not gTorrents[1].clientActive
  doAssert gCommandQueue.drainAll().len == 0
  resetDrives()
  for quitting in [false, true]:
    prepare()
    let ts = addr gTorrents[0]
    ts.pausePending = true
    ts.queueAfterPause = true
    ts.policy.temporaryPauseUntil = int(epochTime()) + 60
    doAssert injectEvent(gRuntime, UiEvent(kind: uiAutoPausing, torrentId: 0))
    if quitting: saveFinalPauses()
    else: discard processUiEvents()
    doAssert ts.pausePending and ts.queueAfterPause
    doAssert not parseJson(buildSessionJson())["torrents"][0]["paused"].getBool
  echo "PASS: a blocked drive retains its slot until drain and pending holds have the same precedence at quit"

proc testWakeGuards() =
  when declared(setDownloadStandby):
    for expired in [true, false]:
      prepare()
      doAssert not tick(1) and tick(91)
      acknowledge(singleCommand(cmdStandby), true)
      discard singleCommand(cmdResumeTorrent)
      gTorrents[1].openingSource = false
      doAssert not tick(92, 1) and not tick(94, 1)
      doAssert injectEvent(gRuntime, observation(94.4))
      discard processUiEvents(seedClock = 94.4)
      doAssert not tick(95, 1) and not gTorrents[1].pausePending
      doAssert tick(98, 1)
      discard singleCommand(cmdPauseTorrent)
      if not expired: doAssert injectEvent(gRuntime, observation(99))
      doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: 1))
      discard processUiEvents(seedClock = if expired: 200.0 else: 99.0)
      doAssert not gTorrents[0].standby.ready and gTorrents[0].standby.yielded
      doAssert singleCommand(cmdResumeTorrent).intParam == 1
    prepare()
    doAssert not tick(1) and tick(91)
    let pending = singleCommand(cmdStandby)
    library("0", "priority", "first")
    discard gCommandQueue.drainAll()
    doAssert gTorrents[0].standby.forceWake
    acknowledge(pending, false)
    doAssert not gTorrents[0].standby.forceWake
    prepare()
    var opportunity = false
    for t in 1..160:
      if tick(t, ord(t mod 35 < 30)):
        doAssert t in 91..125
        doAssert singleCommand(cmdStandby).boolParam
        opportunity = true
        break
    doAssert opportunity
    prepare(4, 2)
    for i in [2, 3]:
      gTorrents[i].clientActive = true
      gTorrents[i].status = tsDownloading
      sample(i, 12, usable = 1)
      gTorrents[i].standby = DownloadStandby(yielded: true, since: 10, readySince: 12, ready: true)
      sample(i, 20, usable = 1)
    gRuntime.maxConcurrent = "1"
    reconcileQueue(20)
    doAssert singleCommand(cmdPauseTorrent).pauseIds == @[1]
    doAssert serviceDownloadQueue(20)
    doAssert singleCommand(cmdPauseTorrent).pauseIds == @[3]
    doAssert not serviceDownloadQueue(21)
    echo "PASS: ready dips, old stop replies, manual retry refusal, silent timeouts, reduced probe limits"

proc testSilentReceivers() =
  when declared(tryYieldStalledDownload):
    prepare()
    # Unchoked sources include peers which repeatedly ignored their
    # request windows. Wait for the worker to drain those specific peers.
    for t in 1..182:
      sample(0, t.float, usable = 2)
      gTorrents[0].seed.retryPeers = if t > 60: 2 else: 0
      gTorrents[0].seed.diskPressure = t == 181
      doAssert serviceDownloadQueue(t.float) == (t == 182)
    let first = singleCommand(cmdStandby)
    doAssert first.drainRetries and first.expectedPayload == 0
    acknowledge(first, false)
    doAssert gTorrents[0].holdsSlot and not gTorrents[1].clientActive
    sample(0, 183, usable = 2)
    gTorrents[0].seed.retryPeers = 2
    doAssert serviceDownloadQueue(183)
    let second = singleCommand(cmdStandby)
    doAssert second.intParam2 != first.intParam2 and second.drainRetries
    acknowledge(first, true)
    doAssert gTorrents[0].holdsSlot and not gTorrents[1].clientActive
    acknowledge(second, true)
    doAssert singleCommand(cmdResumeTorrent).intParam == 1
    for t in 184..482:
      sample(0, t.float)
      gTorrents[0].seed.retryPeers = 2
      sample(1, t.float, usable = 1)
      doAssert not serviceDownloadQueue(t.float)
    sample(0, 483)
    gTorrents[0].seed.retryPeers = 2
    doAssert serviceDownloadQueue(483)
    doAssert singleCommand(cmdPauseTorrent).pauseIds == @[1]
    prepare(3, 2)
    for i in [0, 1]:
      sample(i, 1, usable = 2)
    doAssert not serviceDownloadQueue(1)
    for i in [0, 1]:
      sample(i, 181, usable = 2)
      gTorrents[i].seed.retryPeers = 2 - i
    doAssert serviceDownloadQueue(181)
    let drain = singleCommand(cmdStandby)
    doAssert drain.intParam == 0
    acknowledge(drain, false)
    gTorrents[1].seed.retryPeers = 2
    doAssert serviceDownloadQueue(182)
    doAssert singleCommand(cmdStandby).intParam == 1
    # A ready lower-priority probe cannot preempt an active first row
    # until that row actually finishes yielding. Neither client redials.
    prepare()
    sample(0, 1, usable = 1)
    doAssert not serviceDownloadQueue(1)
    sample(0, 181, usable = 1)
    gTorrents[0].seed.retryPeers = 1
    let other = addr gTorrents[1]
    other.clientActive = true
    other.status = tsDownloading
    sample(1, 177, usable = 1)
    other.standby = DownloadStandby(yielded: true, since: 30, readySince: 177)
    sample(1, 181, usable = 1)
    doAssert serviceDownloadQueue(181)
    let handoff = singleCommand(cmdStandby)
    doAssert handoff.intParam == 0 and handoff.boolParam and handoff.drainRetries
    doAssert not serviceDownloadQueue(182)
    acknowledge(handoff, true)
    let wake = singleCommand(cmdStandby)
    doAssert wake.intParam == 1 and not wake.boolParam
    doAssert not serviceDownloadQueue(183)
    acknowledge(wake, true)
    doAssert not gTorrents[0].holdsSlot and other[].holdsSlot
    doAssert gCommandQueue.drainAll().len == 0
    echo "PASS: silent sources drain on the worker, respect disk pressure and get a bounded retry"
    for mode in 0..2:
      prepare()
      doAssert not tick(1, sources = 1)
      sample(0, 181, usable = 1)
      gTorrents[0].seed.retryPeers = 1
      doAssert serviceDownloadQueue(181)
      let proposal = singleCommand(cmdStandby)
      doAssert proposal.drainRetries
      case mode
      of 0:
        gTorrents[1].paused = true
        gTorrents[1].status = tsPaused
      of 1: gRuntime.automaticQueue = false
      else: gRuntime.maxConcurrent = "0"
      doAssert not serviceDownloadQueue(182)
      acknowledge(proposal, false)
      doAssert serviceDownloadQueue(183)
      let cancel = singleCommand(cmdStandby)
      doAssert not cancel.boolParam and gTorrents[0].standby.cancellingDrain
      doAssert gTorrents[0].holdsSlot and not gTorrents[0].standby.yielded
      acknowledge(proposal, true)
      doAssert gTorrents[0].standby.request == cancel.intParam2
      acknowledge(cancel, false)
      doAssert serviceDownloadQueue(184)
      let retry = singleCommand(cmdStandby)
      doAssert not retry.boolParam and retry.intParam2 != cancel.intParam2
      acknowledge(retry, true)
      doAssert not gTorrents[0].standby.draining and gTorrents[0].holdsSlot
      doAssert not serviceDownloadQueue(185) and gCommandQueue.drainAll().len == 0
    echo "PASS: a withdrawn waiter or disabled cap cancels a pending silent-source drain without yielding"

proc testSeedProjection() =
  prepare()
  # Publish startup state and service initial clock-driven changes before
  # isolating a change to the selected receiver's demand.
  issue(tagPoll)
  let base = peerSampleTime()
  sample(0, base, copies = 1)
  sample(1, base, copies = 2)
  let first = issue(tagSelectTorrent, [input(fldSelectedTorrentId, 0), input(fldDetailTab, 0)])
  let report = parseJson(first.stringValue(fldSeedingReport))
  doAssert report["id"].getInt == 0 and report["observedCopies"].getInt == 1
  doAssert gRuntime.publishedSeedReport
  gDirtyMask = 0
  sample(1, base + 0.1, usable = 3, copies = 2)
  doAssert gDirtyMask == 0
  sample(0, base + 0.1, usable = 2, copies = 1)
  doAssert gDirtyMask == dmSeedingReport
  let update = issue(tagPoll)
  doAssert update.stringValue(fldTorrents).len == 0
  doAssert parseJson(update.stringValue(fldSeedingReport))["readyPeers"].getInt == 2
  issue(tagSetDetailTab, [input(fldDetailTab, 1)])
  doAssert not gRuntime.publishedSeedReport
  sample(0, base + 0.2, usable = 1, copies = 1)
  doAssert (gDirtyMask and dmSeedingReport) == 0
  let second = issue(tagSelectTorrent, [input(fldSelectedTorrentId, 1), input(fldDetailTab, 0)])
  let updated = parseJson(second.stringValue(fldSeedingReport))
  doAssert updated["id"].getInt == 1 and updated["readyPeers"].getInt == 3
  echo "PASS: seeding diagnostics follow the visible Overview without republishing the sidebar"

proc testQueuePatch() =
  when declared(setDownloadStandby):
    prepare(8)
    sample(0, 100)
    doAssert not serviceDownloadQueue(100)
    sample(0, 191)
    # A worker may repeatedly decline standby while a web seed or disk
    # request is pending. This must not serialize the entire session or
    # turn an unrelated one-row rate update into a full library refresh.
    gRuntime.publishedCount = gTorrents.len
    gDirtyMask = 0
    let revision = gNextRevision
    for tick in 191..195:
      sample(0, tick.float)
      doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: 0,
        peerSnapshotTime: tick.float, liveUp: tick.float, seed: gTorrents[0].seed))
      let proposal = processUiEvents(indexedUpdates = true, seedClock = tick.float)
      doAssert proposal.changedRows == @[0] and gNextRevision == revision
      let cmd = singleCommand(cmdStandby)
      gDirtyMask = 0
      let accepted = tick == 195
      doAssert injectEvent(gRuntime, UiEvent(kind: uiStandby, torrentId: 0,
        intParam: cmd.intParam2, intParam2: ord(accepted), boolParam: true))
      let result = processUiEvents(indexedUpdates = true, seedClock = tick.float)
      if accepted:
        doAssert result.changedRows == @[0, 1]
        doAssert gTorrents[0].standby.yielded and gTorrents[1].clientActive
      else:
        doAssert result.changedRows.len == 0 and not gTorrents[0].standby.yielded
      doAssert gNextRevision == revision
      gDirtyMask = 0
    echo "PASS: queued handoffs publish only affected rows and require no session rewrites"

proc testStoredPolicies() =
  prepare(3)
  gTorrents[1].policy = TransferPolicy(priority: "background", position: 1, tags: "Linux",
    downloadLimit: 99, uploadLimit: 2, seedMinutes: 45, seedRatio: 2.5,
    seededSeconds: 72.5, seedHealthyCopies: 3, seedGoalMet: true, protectLastSeed: false,
    connectionLimit: 75, shareTarget: 3, superSeeding: true, shareMode: true,
    trackerExchange: true, customProtocols: true)
  gTorrents[2].policy.customProtocols = true
  let saved = parseJson(buildSessionJson())["torrents"]
  doAssert not saved[0]["policy"].hasKey("seedRatio")
  doAssert saved[0]["policy"]["protectLastSeed"].getBool
  for i in 0..2:
    doAssert parsePolicy(saved[i]["policy"], 180) == gTorrents[i].policy
  echo "PASS: compact session policies preserve all-on and explicit all-off overrides"

proc testRowReceipts() =
  prepare()
  let caps = RowReceiptCapability or RowCapability or 7'u16
  proc header(patch: BridgeDispatchTestResult): uint16 =
    doAssert patch.statePatch.len >= 4
    patch.statePatch[2].uint16 or (patch.statePatch[3].uint16 shl 8)
  proc poll(receipt: int): BridgeDispatchTestResult =
    issue(tagPoll, [input(fldTorrents, receipt)], caps)
  markDirty(dmTorrents)
  let initial = issue(tagPoll, capabilities = caps)
  doAssert initial.header == 1
  doAssert initial.stringValue(fldTorrents, RowValueType)[4] == char(0)
  # Discard one whole update. Even if the next tick is idle, all table
  # baselines must be recoverable without clicking another transfer.
  doAssert injectEvent(gRuntime, UiEvent(kind: uiProgress, torrentId: 0, floatParam2: 8192))
  let dropped = poll(1)
  doAssert dropped.header == 2 and dropped.stringValue(fldTorrents, RowValueType)[4] == char(2)
  let repair = poll(1)
  doAssert repair.header == (RowRepair or 3'u16)
  for field in [fldTorrents, fldFiles, fldPeers, fldTrackers]:
    doAssert repair.stringValue(field, RowValueType)[4] == char(0)
  doAssert poll(3).stringValue(fldTorrents).len == 0
  for n in [-1, 0, RowRepair.int, 65535]:
    doAssert poll(n).diagnostics.contains("malformed_request")
  doAssert issue(tagPoll, [input(fldTorrents, 3), input(fldTorrents, 3)], caps).diagnostics.contains("malformed_request")
  doAssert gRuntime.publishedRows == 3
  # Rolling sequence, including the last value just before wrap.
  gRuntime.publishedRows = RowRepair - 1
  markDirty(dmTorrents)
  doAssert poll(RowRepair.int - 1).header == 1
  # A new store without any receipts requires a new baseline.
  doAssert issue(tagPoll, capabilities = caps).header == (RowRepair or 2'u16)
  # A missed hidden update repairs the library for background actions but
  # defers display payloads until the window returns.
  issue(tagSelectTorrent, [input(fldSelectedTorrentId, 0), input(fldDetailTab, 0)])
  discard issue(tagSuspendLibraryDisplay)
  gTorrents[0].recordActivity(UiEvent(metrics: ActivityMetrics(available: true),
    sampledAt: peerSampleTime()))
  let hidden = poll(1)
  doAssert hidden.header == (RowRepair or 3'u16)
  doAssert hidden.stringValue(fldTorrents, RowValueType)[4] == char(0)
  for field in [fldFiles, fldPeers, fldTrackers]:
    doAssert hidden.stringValue(field, RowValueType).len == 0
  for field in [fldTransferActivity, fldSeedingReport, fldPieceLayout]:
    doAssert hidden.stringValue(field).len == 0
  let shown = issue(tagResumeLibraryDisplay, capabilities = caps)
  doAssert shown.header == 4
  doAssert shown.stringValue(fldTransferActivity).len > 0
  let legacy = issue(tagSelectTorrent, [input(fldSelectedTorrentId, 1)], 7'u16)
  doAssert legacy.header == 0
  echo "PASS: compact row updates recover missed replies, reject malformed receipts and wrap safely"

proc testOverviewPatches() =
  prepare()
  let ts = addr gTorrents[0]
  let start = peerSampleTime()
  let caps = TraceCapability or RowCapability
  proc add(n: int) =
    ts[].recordActivity(UiEvent(kind: uiProgress, torrentId: 0, sampledAt: start + n.float,
      floatParam: n.float, metrics: ActivityMetrics(available: true, requests: n)))
  proc poll(revision: int): JsonNode =
    let update = issue(tagPoll, [input(fldTransferActivity, revision)], capabilities = caps)
    parseJson(update.stringValue(fldTransferActivity, TraceValueType))
  for i in 1..120: add(i)
  ts[].activityEvent("network", "test event")
  let initial = issue(tagSelectTorrent, [input(fldSelectedTorrentId, 0), input(fldDetailTab, 0)], caps)
  let first = parseJson(initial.stringValue(fldTransferActivity, TraceValueType))
  doAssert first["samples"].len == 120 and first["base"].getInt == 0
  let initialRevision = first["revision"].getInt
  add(121)
  let next = poll(initialRevision)
  doAssert next["samples"].len == 1 and not next.hasKey("events")
  doAssert next["samples"][0]["requests"].getInt == 121
  doAssert next["base"].getInt == initialRevision
  # Discard this reply. Even a completely idle subsequent poll must repair
  # the store without duplicating any samples or inventing chart points.
  let full = poll(initialRevision)
  doAssert full["base"].getInt == 0 and full["samples"].len == 120
  doAssert full["events"].len == first["events"].len
  doAssert full["samples"][0]["requests"].getInt == 2
  networkEvent("network", "test boundary")
  let eventOnly = poll(full["revision"].getInt)
  doAssert eventOnly["samples"].len == 0 and eventOnly["events"].len == full["events"].len + 1
  for i in 122..245: add(i)
  let wrapped = poll(eventOnly["revision"].getInt)
  doAssert wrapped["base"].getInt == 0 and wrapped["samples"].len == 120
  doAssert wrapped["samples"][119]["requests"].getInt == 245
  let legacy = issue(tagSetDetailTab, [input(fldDetailTab, 0)])
  doAssert parseJson(legacy.stringValue(fldTransferActivity))["samples"].len == 120
  echo "PASS: incremental Overview, missing receipt, event-only update, overrun and legacy recovery"

proc testSelectionRaces() =
  for fullQueue in [false, true]:
    prepare(2, 1)
    let ts = addr gTorrents[0]
    ts.status = tsSelected
    ts.totalSize = 128
    ts.pieceLength = 4
    ts.verifiedPieces = 16
    ts.progress = 0.5
    ts.wantedBytes = 64
    ts.wantedRemaining = 0
    ts.wantedProgress = 1
    ts.uploaded = 256
    ts.policy.seedRatio = 1
    ts.fileInfo = @[(path: "a", length: 64'i64), (path: "b", length: 64'i64)]
    ts.filePriorities = @["normal", "skip"]
    if fullQueue:
      reconcileQueue()
      doAssert singleCommand(cmdResumeTorrent).intParam == 1
    doAssert ts[].commitFileEdit(1, "normal", @[])
    doAssert not parseJson(buildSessionJson())["torrents"][0].hasKey("wantedRemaining")
    if fullQueue:
      doAssert ts.pausePending and ts.queueAfterPause and ts.selectionTicket > 0
      doAssert singleCommand(cmdPauseTorrent).pauseIds == @[0]
      # The last bitset can be unavailable if shutdown or a failed drive
      # interrupted the old client's pause. A second payload cannot start.
      deliver(UiEvent(kind: uiTorrentPaused, torrentId: 0))
      doAssert ts.status == tsQueued and ts[].needsDownloadSlot and not ts.clientActive
      doAssert ts.selectionTicket == 0 and ts.wantedRemaining == 64
      doAssert singleCommand(cmdPauseTorrent).pauseIds == @[1]
      continue
    let edit = singleCommand(cmdSetFilePriority)
    doAssert edit.boolParam and edit.metadataGeneration > 0 and ts[].needsDownloadSlot
    var rows: seq[int]
    doAssert not serviceSeeding(10, rows) and ts.goalCheck == nil
    deliver(UiEvent(kind: uiSelectionApplied, torrentId: 0, intParam: edit.metadataGeneration + 1))
    doAssert not ts.selectionConfirmed
    deliver(UiEvent(kind: uiSelectionApplied, torrentId: 0, intParam: edit.metadataGeneration))
    doAssert ts.selectionConfirmed and not serviceSeeding(11, rows) and ts.goalCheck == nil
    deliver(UiEvent(kind: uiProgress, torrentId: 0, totalPieces: 32, intParam3: 16,
      floatParam5: 0.5, wantedBytes: 128, wantedRemaining: 64, wantedProgress: 0.5))
    doAssert ts.status == tsDownloading and ts.selectionTicket == 0 and not ts.pausePending
    doAssert gCommandQueue.drainAll().len == 0
  echo "PASS: a new file selection reserves its slot, waits for current progress and cannot trigger an old seeding goal"


proc testQueueMailbox() =
  ## A small independent worker tracks only whether a gate can receive
  ## bytes. Commands are drained in order, replies come back on later
  ## polls. Check the real active payload count as well as reservations.
  type Worker = enum offline, transferring, parked
  const size = 9
  var rng = 7081'u32
  proc pick(span: int): int =
    rng = rng * 1664525'u32 + 1013904223'u32
    int(rng shr 8) mod span
  var yields, wakes, refused, starts, pauses, manual = 0
  for limit in 1..3:
    prepare(size, limit)
    var workers: array[size, Worker]
    var held: array[size, bool]
    for i, row in gTorrents:
      workers[i] = if row.clientActive: transferring else: offline
    let base = peerSampleTime()
    var replies: seq[UiEvent]
    var pending: seq[BridgeCommand]
    var stale = UiEvent()
    var able: array[size, bool]
    for step in 1..4096:
      let stamp = base + step.float
      let info = "step " & $step & " limit " & $limit
      # Infrequent unchokes interrupt long stretches with no data.
      for i in 0..<size:
        if step mod 69 == 0: able[i] = pick(7) == 0
        if workers[i] != offline and gTorrents[i].clientActive:
          sample(i, stamp, ord(able[i]))
      if replies.len > 0 and pick(3) != 0:
        for event in replies: doAssert injectEvent(gRuntime, event)
        replies.setLen(0)
      if stale.kind == uiStandby and pick(11) == 1:
        doAssert injectEvent(gRuntime, stale)
      if pick(61) == 1:
        let id = pick(size)
        if gTorrents[id].paused:
          held[id] = false
          requestActivity(toHashSet([id]), "resume")
        elif not gTorrents[id].pausePending:
          held[id] = true
          inc manual
          requestActivity(toHashSet([id]), "pause")
      if pick(103) == 1:
        discard rearrange(toHashSet([pick(size)]), "priority",
          ["first", "normal", "background"][pick(3)])
      if pick(199) == 1:
        gRuntime.automaticQueue = not gRuntime.automaticQueue
        reconcileQueue()
      discard processUiEvents(indexedUpdates = true, seedClock = stamp)
      var slots = 0
      for i, row in gTorrents:
        if row.holdsSlot and row.needsDownloadSlot: inc slots
        if held[i]: doAssert row.paused or (row.pausePending and not row.queueAfterPause), info
      doAssert slots <= limit, info & " reserved " & $slots
      pending.add(gCommandQueue.drainAll())
      if pick(3) == 0: continue
      for cmd in pending:
        let id = cmd.intParam
        case cmd.kind
        of cmdStandby:
          doAssert workers[id] != offline, info
          let admitted = pick(5) != 0 and (not cmd.boolParam or not able[id])
          if admitted:
            if cmd.boolParam:
              inc yields
              workers[id] = parked
            else:
              inc wakes
              workers[id] = transferring
          else:
            inc refused
          let response = UiEvent(kind: uiStandby, torrentId: id, intParam: cmd.intParam2,
                                boolParam: cmd.boolParam, intParam2: ord(admitted))
          replies.add(response)
          if pick(7) == 0: stale = response
        of cmdPauseTorrent:
          for target in cmd.pauseIds:
            inc pauses
            workers[target] = offline
            replies.add(UiEvent(kind: uiTorrentPaused, torrentId: target))
        of cmdResumeTorrent:
          doAssert workers[id] == offline, info & " double start " & $id
          inc starts
          workers[id] = if cmd.startInStandby: parked else: transferring
          gTorrents[id].openingSource = false
          if cmd.startInStandby: gTorrents[id].standby.since = stamp
        of cmdTransferPolicy: discard
        else: doAssert false, $cmd.kind
        var downloading = 0
        for worker in workers:
          if worker == transferring: inc downloading
        doAssert downloading <= limit, info & " sending " & $downloading
      pending.setLen(0)
      gDirtyMask = 0
  doAssert manual > 0 and starts > 0 and pauses > 0
  when declared(setDownloadStandby):
    doAssert yields > 0 and wakes > 0 and refused > 0
  echo "PASS: 12,288 delayed queue polls, ", starts, " launches, ", pauses,
       " stops, ", yields, " yields, ", wakes, " wakes and ", refused, " refusals"


proc testCalendar() =
  let monday = calendarDay(dateTime(2026, mDec, 28, zone = utc()))
  var c: UploadCalendar
  c.recordUpload(120, 200, monday - 1)
  doAssert c.today == 80 and c.week == 80
  c.recordUpload(160, 200, monday)
  doAssert c.rollTo(monday)
  doAssert c.today == 0 and c.week == 0
  c.recordUpload(200, 320, monday)
  c.recordUpload(260, 340, monday)
  c.recordUpload(340, 365, monday + 1)
  doAssert c.today == 25 and c.week == 165
  let node = %*{"uploadDay":monday + 1, "uploadedToday":25, "uploadedWeek":165}
  doAssert restoreUploads(node, 365, monday + 2).week == 165
  doAssert restoreUploads(node, 365, monday + 2).today == 0
  doAssert restoreUploads(node, 365, monday + 7).week == 0
  doAssert restoreUploads(node, 125, monday + 1).week == 0
  prepare(1)
  let ts = addr gTorrents[0]
  ts.uploadedAtStart = 400
  ts.uploaded = 400
  let sample = TransferSample(sent: 55, valid: true)
  ts[].applyTransfer(sample)
  ts[].applyTransfer(sample)
  doAssert ts.uploaded == 455 and ts.uploadCalendar.today == 55
  ts.uploadedAtStart = 455
  ts[].applyTransfer(sample)
  let entry = parseJson(buildSessionJson())["torrents"][0]
  doAssert ts.uploaded == 510 and entry["uploadedToday"].getFloat == 110
  doAssert restoreUploads(entry, ts.uploaded, calendarDay(now())).week == 110
  echo "PASS: local day and Monday boundaries, idempotent final counters and no backfill of lifetime traffic"

block:
  let home = createTempDir("swell-lifecycle-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  ensureInit()
  testInitialSettings()
  testStandby()
  testSafeguards()
  testRotation()
  testQueueMailbox()
  testContinuity()
  testStopApproval()
  testConcurrentPolicies()
  testWakeGuards()
  testSilentReceivers()
  testSeedProjection()
  testQueuePatch()
  testStoredPolicies()
  testRowReceipts()
  testOverviewPatches()
  testSelectionRaces()
  testSeedGoals()
  testCalendar()
  gEventLoopRunning = false
