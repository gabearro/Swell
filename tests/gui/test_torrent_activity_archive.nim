## Synthetic progress events, on the ordinary binary library-action path.
## No worker, network, persistent session or personal library is opened.
import std/importutils
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

proc archiveCommand(value: string): string =
  issue(tagLibraryCommand, [input(fldLibraryIds, ""), input(fldLibraryOperation, "activity"),
    input(fldLibraryValue, value)]).stringValue(fldActivitySample)

proc main() =
  bridgeResetForTest()
  gEventLoopRunning = true
  gRuntime.shuttingDown = false
  gRuntime.portMappingEnabled = false
  gShutdownComplete.store(false)
  doAssert captureBreakdown() == nil
  doAssert archiveCommand("sample") == ""
  var ts = TorrentState(id: 47, name: "Sensitive", infoHash: repeat("52", 20),
    downloadDir: "/Volumes/Not recorded", status: tsDownloading, clientActive: true)
  let start = peerSampleTime()
  ts.recordActivity(UiEvent(metrics: ActivityMetrics(available: true),
    sampledAt: start, sampleDue: start))
  let opened = parseJson(archiveCommand("start"))
  doAssert opened["lagMs"].getFloat == -1 and opened["hits"].getInt == 0
  observeReactorCycle(peerSampleTime(), 1.125)
  observeReactorCycle(peerSampleTime(), 1.010)

  privateAccess(TorrentClient)
  let client = TorrentClient()
  var rates, liveOnly: PeerRates
  rates.beginSample(start)
  liveOnly.beginSample(start)
  for i, origin in [srcTracker, srcDht, srcPex]:
    let peer = PeerConn(source: origin, transport: TransportKind(i),
      connGeneration: uint32(i + 1), state: psActive, ip: "192.0.2.39",
      bytesDownloaded: (if i == 1: 0'i64 else: 1000'i64))
    let key = "hidden-" & $i
    client.peers[key] = peer
    client.peerKeysCached.add(key)

  # An interim tracker transition must survive without another peer scan
  # for request statistics or an extra chart sample.
  client.peers["hidden-0"].pendingRequests = 3
  let interimMetrics = captureMetrics(client, start + 0.25, true)
  doAssert interimMetrics == ActivityMetrics(available: true)
  ts.recordActivity(UiEvent(kind: uiProgress, metrics: interimMetrics, sampledAt: start + 0.25,
    interimProgress: true, trackerChanges: @[(host: "tracker.example", status: "working")]))
  doAssert ts.history.samples.len == 1 and ts.history.events.len == 1
  doAssert ts.history.events[0]["kind"].getStr == "tracker"
  when declared(requestStats):
    doAssert captureMetrics(client, start + 0.5, false).requests == 3
  client.peers["hidden-0"].pendingRequests = 0

  proc deliver(i, hits, misses, attempts, successes: int, interim = false) =
    let at = start + i.float
    var metrics = captureMetrics(client, at, interim)
    doAssert (metrics.archive == nil) == interim
    let read = readPeerCounters(rates, client, 0, false, true, metrics, at,
      (if interim: archiveSession(at) else: 0'i64))
    doAssert read.rows.len == 0 and read.tcp == 1 and read.utp == 1 and read.webTorrent == 1
    # Compare every live observation with a second, recording-off sampler.
    var ordinary: ActivityMetrics
    let control = readPeerCounters(liveOnly, client, 0, false, true, ordinary, at)
    doAssert read.down == control.down and read.up == control.up and read.seed == control.seed
    for p in client.activePeers:
      doAssert rates.currentPeer(p.connGeneration) == liveOnly.currentPeer(p.connGeneration)
    if not interim: metrics.archive.diskSample(i.float, i.float * 2, 0, hits, misses)
    let evt = UiEvent(metrics: metrics, sampledAt: at, sampleDue: (if interim: 0.0 else: at),
      protocol: ProtocolSnapshot(holepunchAttempts: attempts, holepunchSuccesses: successes),
      interimProgress: interim)
    ts.recordActivity(evt)

  deliver(1, 500, 300, 100, 40) # existing counters become the baseline
  client.peers["hidden-1"].bytesUploaded = 500
  deliver(2, 506, 302, 102, 41)
  deliver(3, 900, 600, 300, 300, interim = true)
  let text = archiveCommand("sample")
  let report = parseJson(text)
  doAssert "Sensitive" notin text and ts.infoHash notin text and ts.downloadDir notin text
  doAssert "192.0.2.39" notin text and "hidden" notin text
  doAssert report["serial"].getInt == opened["serial"].getInt + 1
  doAssert report["lagMs"].getFloat == 125
  doAssert report["read"].getFloat == 1.5 and report["write"].getFloat == 3
  doAssert report["attempts"].getInt == 2 and report["successes"].getInt == 1
  doAssert report["hits"].getInt == 6 and report["misses"].getInt == 2
  doAssert report["transports"].len == 3 and report["sources"].len == 9
  for i in 0 .. 2:
    doAssert report["sources"][i]["active"].getInt == 1
    doAssert report["transports"][i]["peers"].getInt == 2
    doAssert report["transports"][i] == report["sources"][i]
  doAssert report["transports"][1]["up"].getFloat > 0
  doAssert report["transports"][2]["down"].getFloat > 0
  for point in ts.history.samples: doAssert point.metrics.archive == nil
  deliver(4, 508, 304, 102, 41)
  doAssert parseJson(archiveCommand("sample"))["hits"].getInt == 2
  clearActivity(ts)
  deliver(5, 550, 12, 1, 0) # fresh client exceeds previous totals
  let fresh = parseJson(archiveCommand("sample"))
  doAssert fresh["hits"].getInt == 550 and fresh["lagMs"].getFloat == -1
  observeReactorCycle(peerSampleTime(), 1.0)
  let empty = parseJson(archiveCommand("sample"))
  doAssert empty["transports"][0]["peers"].getInt == 0 and empty["attempts"].getInt == 0
  doAssert empty["lagMs"].getFloat == 0

  # Only an interim update sees this bidirectional burst. A second quiet
  # interim, a report boundary and a Peers-tab peek must not consume it.
  client.peers["hidden-0"].bytesDownloaded += 65536
  client.peers["hidden-1"].bytesUploaded += 16384
  deliver(6, 551, 12, 1, 0, interim = true)
  doAssert rates.currentPeer(1).receiving and rates.currentPeer(2).sending
  deliver(7, 551, 12, 1, 0, interim = true)
  doAssert not rates.currentPeer(1).receiving and not rates.currentPeer(2).sending
  doAssert parseJson(archiveCommand("sample"))["sources"][0]["peers"].getInt == 0
  var peek = ActivityMetrics(archive: captureBreakdown())
  discard readPeerCounters(rates, client, 0, false, false, peek, start + 7.5)
  deliver(8, 553, 13, 1, 0)
  let burst = parseJson(archiveCommand("sample"))
  for i in 0..2:
    doAssert burst["sources"][i]["peers"].getInt == 1
    doAssert burst["sources"][i]["active"].getInt == ord(i != 2)
    doAssert burst["sources"][i] == burst["transports"][i]
  deliver(9, 553, 13, 1, 0)
  let quiet = parseJson(archiveCommand("sample"))
  doAssert quiet["sources"][0]["down"].getFloat > 0
  for s in quiet["sources"]: doAssert s["active"].getInt == 0

  # A socket replacement at the same endpoint cannot inherit activity.
  client.peers["hidden-2"].bytesUploaded += 2048
  deliver(10, 553, 13, 1, 0, interim = true)
  client.peers["hidden-2"].connGeneration = 103
  client.peers["hidden-2"].bytesUploaded = 0
  client.peers["hidden-2"].bytesDownloaded = 0
  deliver(11, 553, 13, 1, 0)
  let replacement = parseJson(archiveCommand("sample"))
  doAssert replacement["sources"][2]["active"].getInt == 0
  doAssert rates.currentPeer(3) == PeerTraffic()

  # A pending burst on an unchanged socket cannot cross a Clear. A
  # progress event captured before opt-in may still update live rates.
  client.peers["hidden-0"].bytesUploaded += 1024
  deliver(12, 553, 13, 1, 0, interim = true)
  let oldBeat = peerSampleTime()
  discard archiveCommand("stop")
  discard archiveCommand("start")
  doAssert archiveSession(oldBeat) == 0 and captureMetrics(client, oldBeat, false).archive == nil
  deliver(13, 553, 13, 1, 0)
  let reset = parseJson(archiveCommand("sample"))
  doAssert reset["sources"][0]["active"].getInt == 0
  doAssert reset["sources"][0]["peers"].getInt == 1
  client.peers["hidden-1"].bytesDownloaded += 4096
  deliver(14, 553, 13, 1, 0, interim = true)
  client.peers["hidden-1"].bytesUploaded += 4096
  deliver(15, 553, 13, 1, 0)
  let sustained = parseJson(archiveCommand("sample"))
  doAssert sustained["sources"][1]["peers"].getInt == 1
  doAssert sustained["sources"][1]["active"].getInt == 1
  echo "PASS: interim payload bursts counted once, live flags unchanged, replacement and recording isolation"

  let outstanding = captureBreakdown()
  doAssert archiveCommand("stop") == "" and captureBreakdown() == nil
  discard archiveCommand("start")
  outstanding.diskSample(500, 500, 500, 200, 200)
  archiveInterval.collect(47, outstanding, 25, 50, true)
  let cleared = parseJson(archiveCommand("sample"))
  doAssert cleared["hits"].getInt == 0 and cleared["read"].getFloat == 0
  doAssert archiveCommand("stop") == ""
  # A delayed reactor wake and events captured before a rapid opt-out
  # must not populate a freshly enabled recording.
  var previous = 0'i64
  for i in 0 ..< 20:
    let started = parseJson(archiveCommand("start"))
    doAssert started["session"].getBiggestInt > previous and started["serial"].getInt == 1
    let stale = captureBreakdown()
    let oldTimer = peerSampleTime()
    doAssert archiveCommand("stop") == ""
    doAssert archiveCommand("sample") == "" and captureBreakdown() == nil
    let next = parseJson(archiveCommand("start"))
    previous = next["session"].getBiggestInt
    doAssert previous > started["session"].getBiggestInt and next["serial"].getInt == 1
    observeReactorCycle(oldTimer, 30)
    stale.diskSample(4096, 2048, 1024, 99, 9)
    archiveInterval.collect(5, stale, 8, 6, true)
    let empty = parseJson(archiveCommand("sample"))
    doAssert empty["lagMs"].getFloat == -1 and empty["attempts"].getInt == 0
    doAssert empty["session"].getBiggestInt == previous and empty["serial"].getInt == 2
    doAssert archiveCommand("stop") == ""
  discard archiveCommand("start")
  # Exercise the actual mailbox consumer. A protocol change moves ownership
  # of the snapshot into the library row. An unchanged tick does not.
  gTorrents.add(TorrentState(id: 64, name: "sample", status: tsSeeding, clientActive: true))
  proc heartbeat(second, attempts, successes: int) =
    let at = start + second.float
    doAssert gEventQueue.send(UiEvent(kind: uiProgress, torrentId: 64, sampledAt: at,
      sampleDue: at, metrics: ActivityMetrics(available: true, archive: captureBreakdown()),
      protocol: ProtocolSnapshot(holepunchAttempts: attempts, holepunchSuccesses: successes)))
  heartbeat(20, 100, 30)
  discard processUiEvents()
  let first = parseJson(archiveCommand("sample"))
  doAssert first["attempts"].getInt == 100 and first["successes"].getInt == 30
  heartbeat(21, 100, 30)
  heartbeat(22, 102, 31)
  discard processUiEvents()
  heartbeat(23, 102, 31)
  discard processUiEvents()
  let delta = parseJson(archiveCommand("sample"))
  doAssert delta["attempts"].getInt == 2 and delta["successes"].getInt == 1
  echo "PASS: changed, coalesced and unchanged progress count only new hole punches"
  let pending = captureBreakdown()
  issue(tagAppShutdown)
  doAssert not recordingActivity() and captureBreakdown() == nil
  archiveInterval.collect(5, pending, 15, 10, true)
  doAssert archiveInterval.takeReport().attempts == 0
  bridgeResetForTest()
  doAssert not recordingActivity()
  echo "PASS: opt-in, background peer observations, deltas, reactor overshoot, resets and privacy"

main()
