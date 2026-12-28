## An unsuccessful final check invalidates pre-reply health evidence,
## without removing the last observed peer count from the display.
include ../../examples/gui/torrent/bridge

proc checkRecovery(delayed: bool) =
  bridgeResetForTest()
  gRuntime.portMappingEnabled = false
  gTorrents = @[TorrentState(id: 0, status: tsSeeding, clientActive: true, progress: 1,
    policy: TransferPolicy(seedHealthyCopies: 2))]
  let ts = addr gTorrents[0]
  var rows: seq[int]
  proc tick(t: int, report = true) =
    if report:
      var evt = UiEvent(kind: uiProgress, torrentId: 0, peerSnapshotTime: t.float,
        seed: SeedInsights(sampled: true, connected: 3, knownPeers: 3, observedCopies: 2))
      discard ts[].applyPeerRead(evt)
    discard serviceSeeding(t.float, rows)

  for t in [100, 108, 116, 124, 130]: tick(t)
  let first = gCommandQueue.drainAll()
  doAssert first.len == 1 and first[0].seedChecks.len == 1
  let rejected = first[0].seedChecks[0]
  if delayed: tick(134)
  let offset = if delayed: 4 else: 0
  doAssert not ts[].finishSeedCheck(UiEvent(kind: uiSeedCheck, torrentId: 0,
    seedCheck: rejected, boolParam: false))
  tick(131 + offset, report = false)
  doAssert ts.seed.copiesForDisplay == 2 and ts.seedSampleTime == float(130 + offset)
  # A repeat of the same snapshot is not new evidence either.
  var repeated = UiEvent(kind: uiProgress, torrentId: 0,
    peerSnapshotTime: ts.seedSampleTime, seed: ts.seed)
  discard ts[].applyPeerRead(repeated)
  tick(132 + offset, report = false)
  for t in [136, 144, 152, 160, 165]:
    tick(t + offset)
    doAssert gCommandQueue.drainAll().len == 0
    doAssert ts.goalCheck == nil and not ts.pausePending and not ts.policy.seedGoalMet
  tick(166 + offset)
  let ready = gCommandQueue.drainAll()
  doAssert ready.len == 1 and ready[0].seedChecks.len == 1
  let second = ready[0].seedChecks[0]
  doAssert second.minimum == 2 and second.full and second != rejected
  doAssert not ts[].finishSeedCheck(UiEvent(kind: uiSeedCheck, torrentId: 0,
    seedCheck: rejected, boolParam: true))
  doAssert ts[].finishSeedCheck(UiEvent(kind: uiSeedCheck, torrentId: 0,
    seedCheck: second, boolParam: true))
  doAssert ts.pausePending and ts.policy.seedGoalMet

for delayed in [false, true]:
  checkRecovery(delayed)
echo "PASS: a refused stop requires 30 seconds of fresh reports, including delayed replies"
