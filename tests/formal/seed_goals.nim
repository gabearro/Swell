## Exercise Swell's seeding policy and stop handshake in memory. Never start
## the worker, open a socket, load a library or write a session.
import std/importutils
include ../../examples/gui/torrent/bridge

proc seedWorker(copies: int): TorrentClient =
  privateAccess(TorrentClient)
  result = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "fixture",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  result.state = csSeeding
  result.pieceMgr.restoreVerifiedPiece(0)
  when compiles(result.initialCheckComplete): result.initialCheckComplete = true
  for i in 1..copies:
    let remote = newPeerConn("127.0.0.1", uint16(6800 + i), result.metainfo.info.infoHash,
                             result.peerId, result.peerEvents)
    remote.state = psActive
    remote.remotePeerId[0] = byte(i)
    remote.peerBitfield = @[0x80'u8]
    remote.availabilityKnown = true
    remote.pieceInventory = (1, 1)
    result.peers[remote.cachedAddr] = remote
    result.peerKeysCached.add(remote.cachedAddr)

proc outcome(ts: TorrentState): string =
  if ts.pausePending:
    result = if ts.policy.seedGoalMet: "goal" else: "manual"
  elif ts.goalCheck != nil:
    result = (if ts.goalCheck.full: "full" else: "selected") & $ts.goalCheck.minimum
  elif ts.seedProtected:
    result = "protected"
  else:
    result = if ts.policy.seedGoalMet: "override" else: "open"
  result.add("@" & $int(ts.policy.seededSeconds))

proc replaySeed(line: string): string =
  let fields = line.splitWhitespace()
  bridgeResetForTest()
  gRuntime.portMappingEnabled = false
  let full = fields[0] == "full"
  gTorrents = @[TorrentState(id: 0, clientActive: true, seedCount: 100,
    status: (if full: tsSeeding else: tsSelected), progress: (if full: 1.0 else: 0.5),
    totalSize: 200, wantedBytes: (if full: 200.0 else: 100.0), wantedProgress: 1,
    downloaded: parseFloat(fields[6]), uploaded: parseFloat(fields[7]),
    policy: TransferPolicy(seedRatio: parseFloat(fields[1]) / 4,
      seedMinutes: parseInt(fields[2]), seedHealthyCopies: parseInt(fields[3]),
      protectLastSeed: fields[4] == "1", seedGoalMet: fields[5] == "1",
      seededSeconds: parseFloat(fields[8])))]
  let ts = addr gTorrents[0]
  var pending: SeedCheck
  var rows: seq[int]
  for i in 9 ..< fields.len:
    let event = fields[i].split('/')
    case event[0]
    of "manual":
      doAssert queuePause(@[0])
    of "ratio":
      let policy = ts.policy.withLimits(%*{"seedRatio": parseFloat(event[1]) / 4})
      doAssert applyPolicies([(0, policy)])
    of "check":
      doAssert pending != nil
      # Use an explicitly live or expired ticket. Scheduling delays in this
      # process cannot affect the outcome of an injected worker response.
      pending.expires = if event[1] == "expired": 0.0 else: Inf
      let worker = seedWorker(if event[1] == "expired": 16 else: parseInt(event[1]))
      let granted = worker.claimSeedStop(pending)
      discard ts[].finishSeedCheck(UiEvent(kind: uiSeedCheck, torrentId: 0,
                                          seedCheck: pending, boolParam: granted))
      pending = nil
    else:
      let stamp = parseFloat(event[0])
      if event[1] != "-":
        var sample = UiEvent(kind: uiProgress, torrentId: 0, peerSnapshotTime: stamp)
        if event[1] != "?":
          sample.seed = SeedInsights(sampled: true, connected: 16, knownPeers: 16,
                                     observedCopies: parseInt(event[1]))
        discard ts[].applyPeerRead(sample)
      discard serviceSeeding(stamp, rows)
    for cmd in gCommandQueue.drainAll():
      doAssert cmd.kind == cmdPauseTorrent
      if cmd.seedChecks.len > 0:
        doAssert cmd.seedChecks.len == 1
        pending = cmd.seedChecks[0]
      else:
        doAssert cmd.pauseIds == @[0]
    if result.len > 0: result.add(" ")
    result.add(ts[].outcome)

for line in stdin.lines:
  echo replaySeed(line)
