## Compact monitoring. Collect bounded scalar history for each running
## transfer, rendering JSON only for the selected Overview. Request records
## and maps beyond the background budget require a visible Pieces tab.
const
  ActivityLimit = 120
  ActivityGapSeconds = 2.5 # Match the chart's break between independent samples.
  EventLimit = 64

type
  RequestRecord = object
    index, count, received, total: int
    peers, contributors: seq[string]
    checked: bool
    verifyMs: float
  RequestSnapshot = object
    availability: string
    entries: seq[RequestRecord]

func matchesSelection(ts: TorrentState, selected: openArray[bool]): bool =
  ## An older asynchronous scan can finish after an edit or a second start.
  ## A matching folder and byte count alone cannot identify the chosen files.
  if selected.len > 0 and selected.len != ts.fileInfo.len: return false
  for i, priority in ts.filePriorities:
    let wanted = selected.len == 0 or (i < selected.len and selected[i])
    if wanted != (priority != "skip"): return false
  for i in ts.filePriorities.len ..< selected.len:
    if not selected[i]: return false
  true

proc allocationRevision(tc: TorrentClient): uint64 =
  when declared(selectionRevision):
    if tc.storageMgr != nil: return tc.storageMgr.selectionRevision

when declared(allocatedForSelection):
  proc measureAllocation(id: int, tc: TorrentClient, mask: seq[bool]): CpsVoidFuture {.cps.} =
    let sm = tc.storageMgr
    let volume = tc.config.expectedVolumeId
    try:
      let bytes = await spawnBlocking(proc(): int64 {.gcsafe.} =
        sm.allocatedForSelection(mask, volume))
      if not gClosingNetwork and gClients.getOrDefault(id) == tc:
        pushEvent(UiEvent(kind: uiAllocation, torrentId: id,
          downloadDir: tc.config.downloadDir, intParam: bytes.int, allocationMask: mask))
    except CatchableError as err:
      logBridge "[DISK] Allocation estimate unavailable: " & err.msg

  proc refreshAllocation(id: int, tc: TorrentClient): CpsVoidFuture =
    # Called on the reactor under tc.mtx. Give the worker its own mask and
    # immutable layout. Do not retain client.mtx for the filesystem scan.
    var mask: seq[bool]
    if tc.filePriorities.len > 0 or tc.selectedFiles.len > 0:
      mask = newSeq[bool](tc.metainfo.info.files.len)
      for i in 0 ..< mask.len: mask[i] = tc.effectiveFilePriority(i) != "skip"
    measureAllocation(id, tc, mask)
else:
  proc refreshAllocation(id: int, tc: TorrentClient): CpsVoidFuture = completedVoidFuture()

var archiveInterval: ArchiveInterval

proc requestActivityArchive(value: string) =
  # Swift owns the local recording preference. Nothing is written to the
  # torrent session or returned in ordinary detail and status patches.
  case value
  of "start", "stop":
    archiveInterval.setRecording(value == "start")
    markDirty(dmArchive)
  of "sample":
    if recordingActivity(): markDirty(dmArchive)
  else: discard

proc activityArchiveJSON(): string =
  if recordingActivity(): result = $(%archiveInterval.takeReport())

proc captureMetrics(tc: TorrentClient, sampledAt: float, interim: bool): ActivityMetrics =
  result.available = true
  # recordActivity still needs interim tracker events. Only a heartbeat
  # consumes request, disk and resume statistics. readPeerCounters tracks
  # short payload bursts independently between those samples.
  if interim: return
  result.archive = captureBreakdown(sampledAt)
  when declared(requestStats):
    let stats = tc.requestStats()
    result.requests = stats.pendingRequests
    result.requestTarget = stats.targetRequests
    result.spacing = stats.sampleSpacing
    result.sampled = stats.sampleRequests
    result.sampledBytes = stats.sampledBytes
    result.duplicateBytes = stats.duplicateBytes
  when declared(diskStats):
    let disk = tc.diskStats()
    result.queueDepth = disk.queueDepth
    result.queueBytes = disk.queueBytes
    result.queueLimit = disk.queueLimit
    result.hashRate = disk.hashBytesPerSec
    result.readRate = disk.readBytesPerSec
    result.writeRate = disk.writeBytesPerSec
    result.waitMs = disk.waitMs
    if result.archive != nil:
      let hits = when compiles(disk.cacheHits): disk.cacheHits else: 0'i64
      let misses = when compiles(disk.cacheMisses): disk.cacheMisses else: 0'i64
      result.archive.diskSample(result.readRate, result.writeRate, result.hashRate, hits, misses)
  when declared(resumeStats):
    if tc.storageMgr != nil:
      let scan = tc.storageMgr.resumeStats()
      result.resumeHits = scan.hits
      result.resumeMisses = scan.misses
      when compiles(scan.fallbackReason):
        result.resumeReason = scan.fallbackReason

proc snapshotAvailability(tc: TorrentClient, count: int, budget = high(int)): string =
  when compiles(tc.availability):
    if count > 0 and tc.availability.len == count:
      return encodeAvailability(tc.availability, budget)

proc captureRequests(tc: TorrentClient, states: string): RequestSnapshot =
  if tc.pieceMgr == nil or states.len == 0: return
  result.availability = snapshotAvailability(tc, states.len)
  when declared(pieceRequests):
    var positions: Table[int, int]
    var snapshot: seq[RequestRecord]
    template includePiece(pi: int) =
      let index = pi
      if index in 0 ..< states.len and index notin positions:
        positions[index] = snapshot.len
        let stats = tc.pieceRequests(index)
        snapshot.add(RequestRecord(index: index, count: stats.requestCount,
          received: stats.receivedBlocks, total: stats.totalBlocks, peers: stats.peers))
    for peer in tc.activePeersLocked:
      for active in peer.activeRequests:
        if positions.len >= 1024: break
        includePiece(active.pieceIdx)
    # A piece might be between requests or waiting for the storage worker.
    if tc.pieceMgr.verifiedCount < states.len:
      for i, state in states:
        if positions.len >= 1024: break
        if state in {'1', '2', '5'}: includePiece(i)
    when declared(recentVerifications):
      var recent = tc.recentVerifications(128)
      for check in recent.mitems:
        let index = check.pieceIndex
        if index notin 0 ..< states.len: continue
        if index notin positions:
          positions[index] = snapshot.len
          snapshot.add(RequestRecord(index: index))
        let item = addr snapshot[positions[index]]
        if not item.checked:
          item.checked = true
          item.verifyMs = check.hashMs + check.writeMs
          item.contributors = move check.contributors
    result.entries = move snapshot

proc encodeRequests(snapshot: RequestSnapshot): string =
  template labels(values: seq[string]) =
    for i, label in values:
      if i > 0: result.add('|')
      result.add(encodeUrl(label, usePlus = false))
  for record in snapshot.entries:
    if result.len > 0: result.add(',')
    result.addInt(record.index)
    result.add(':')
    result.addInt(record.count)
    result.add(':')
    if record.total > 0: result.addInt(record.received)
    result.add(':')
    if record.total > 0: result.addInt(record.total)
    result.add(':')
    labels(record.peers)
    result.add(':')
    if record.checked: result.addFloat(record.verifyMs)
    result.add(':')
    labels(record.contributors)

proc captureTrackers(tc: TorrentClient, last: var Table[string, string]): seq[tuple[host, status: string]] =
  # Never include paths, queries, tracker identities or private passkeys in
  # the diagnostic history. Record transitions, not every heartbeat.
  var changed: seq[(string, string)]
  withSpinLock(tc.trackerLock):
    # Borrow the URL and runtime under the lock. Only changed statuses
    # need their own strings after this scan.
    for url in tc.trackerRuntime.keys:
      let tr {.cursor.} = tc.trackerRuntime[url]
      let status {.cursor.} = if tr.errorText.len > 0: "error" else: tr.status
      if last.getOrDefault(url) != status:
        last[url] = status
        if status in ["working", "error", "disabled"] and changed.len < 12:
          changed.add((url, status))
  for (url, status) in changed:
    let host = trackerDomains(@[url])
    result.add(((if host.len == 0: "Tracker" else: host), status))

proc addHistory(entries: var seq[JsonNode], kind, message: string, level = "info") =
  if message.len == 0: return
  if entries.len >= EventLimit: entries.delete(0)
  entries.add(%*{"time": epochTime(), "kind": kind, "message": message, "level": level})

proc activityEvent(ts: var TorrentState, kind, message: string, level = "info") =
  if ts.history == nil: ts.history = ActivityHistory()
  ts.history.events.addHistory(kind, message, level)
  inc ts.history.eventSerial
  if ts.id == gSelectedTorrentId and gDetailTab == 0: markDirty(dmActivity)

proc networkEvent(kind, message: string, level = "info") =
  gRuntime.networkEvents.addHistory(kind, message, level)
  inc gRuntime.networkSerial
  if gDetailTab == 0 and gSelectedTorrentId >= 0: markDirty(dmActivity)

proc recordLocalDiscovery(ts: var TorrentState, current: ProtocolSnapshot) =
  # Record transitions once, without filling the log on every multicast.
  if current.isPrivate or not current.lsdEnabled: return
  if current.lsdLastError.len > 0:
    if current.lsdLastError != ts.protocol.lsdLastError:
      ts.activityEvent("lsd", "Local discovery failed. " & current.lsdLastError, "warning")
  elif current.lsdAnnounces > ts.protocol.lsdAnnounces and
      (ts.protocol.lsdAnnounces == 0 or ts.protocol.lsdLastError.len > 0):
    ts.activityEvent("lsd", "Sent a local discovery announcement")
  if current.lsdPeers > 0 and ts.protocol.lsdPeers == 0:
    ts.activityEvent("lsd", "Found a peer through local discovery")

func discoveryHint(ts: TorrentState): string =
  if ts.trackerCount == 0 and ts.announceUrls.len == 0 and ts.trackerHosts.len == 0 and
      ts.trackerStates.len == 0 and ts.pieceCount > 0:
    if ts.protocol.isPrivate:
      return "This private torrent has no trackers. Waiting for an incoming peer."
    if ts.protocol.lsdEnabled and ts.protocol.lsdLastError.len > 0:
      return "Local discovery failed. " & ts.protocol.lsdLastError
    if ts.protocol.dhtEnabled and ts.protocol.lsdEnabled:
      return "No trackers are listed. Looking for peers through DHT and local discovery."
    if ts.protocol.dhtEnabled: return "No trackers are listed. Looking for peers through DHT."
    if ts.protocol.lsdEnabled: return "No trackers are listed. Looking for peers on the local network."
    return "No trackers are listed. DHT and local discovery are off."
  if ts.protocol.isPrivate: return "No connected peers. Check this private torrent’s trackers."
  "Looking for peers. Check discovery and tracker status."

proc transferDiagnosis(ts: TorrentState, metrics: ActivityMetrics,
                       remedy: ptr string = nil): string =
  # Choose the explanation and its action together. Never infer a command
  # from a translated message or offer one for a transfer mid-transition.
  template suggest(action: string) =
    if remedy != nil: remedy[] = action
  suggest("")
  if ts.removalPending: return "Finishing pending work before removal."
  if ts.pausePending: return "Finishing pending writes before pausing."
  if ts.location != nil: return "Changing the download folder."
  if ts.volumePending: return "Checking the download drive."
  if ts.status == tsDownloading and ts.standby.yielded:
    if ts.standby.request != 0 or ts.standby.forceWake:
      return "Waiting for a download slot to reopen."
    suggest("first")
    if ts.standby.ready:
      return "A source is ready. This transfer will resume in queue order."
    return "This transfer gave up its slot after a stall. Swell is still looking for sources."
  case ts.status
  of tsWaiting:
    suggest("drives")
    return "Reconnect the original drive to continue."
  of tsQueued:
    if ts.temporaryPause > 0:
      suggest("resume")
      return "Paused temporarily. Choose Resume to start sooner."
    if ts.waitForVolume or driveBlocked(ts):
      suggest("drives")
      return "This drive is unavailable for new writes."
    if gRuntime.networkIssue.len > 0:
      suggest("settings")
      return "Waiting for the configured network connection."
    if ts.policy.position == 0 and ts.policy.priority == "first":
      return "First in the queue. Waiting for a download slot."
    suggest("first")
    return "Waiting for a download slot. Choose Finish First to move up."
  of tsChecking:
    if ts.recheckPending or ts.scan.total > 0: return "Checking the existing files on disk."
    if ts.downloadDir.startsWith("/Volumes/"):
      return "Opening files on the external drive. If this takes a while, check for a macOS request to access the drive."
    return "Opening the download folder and preparing files."
  of tsPaused:
    if driveBlocked(ts):
      suggest("drives")
      return "Paused for drive preparation. Allow writes before resuming."
    suggest("resume")
    if ts.policy.seedGoalMet: return "Seeding target reached. Resume to continue sharing."
    return "Paused."
  of tsError:
    if ts.waitForVolume or ts.mountFailure(ts.errorText) or driveBlocked(ts): suggest("drives")
    else: suggest("retry")
    return ts.errorText
  of tsIdle:
    suggest("files")
    return "Choose files to download in Files."
  of tsSelected: return "All selected files have been verified."
  of tsSeeding:
    if ts.seedProtected:
      suggest("limits")
      if ts.policy.seedHealthyCopies > 0:
        let n = ts.policy.seedHealthyCopies
        return "Waiting to observe " & $n & (if n == 1: " other full copy" else: " other full copies") &
          " for 30 seconds. Swell is protecting the last known seed."
      return "The seeding goal is met. Swell will keep sharing until a connected peer reports a full copy."
    if ts.peerCount == 0: suggest(if ts.trackerCount > 0: "trackers" else: "peers")
    elif ts.seed.sampled and ts.seed.waiting > 0: suggest("peers")
    return if ts.peerCount == 0: "Seeding. Waiting for interested peers." else: "All files are verified and available to peers."
  of tsDownloading: discard
  if ts.openingSource: return "Reading the torrent and checking the download folder."
  template suggestDiscovery() =
    suggest(if ts.trackerCount > 0 or ts.announceUrls.len > 0: "trackers" else: "peers")
  if ts.metadataPending:
    suggestDiscovery()
    return "Waiting for peers to send file metadata."
  if metrics.queueLimit > 0 and metrics.queueBytes.float >= metrics.queueLimit.float * 0.9:
    suggest("drives")
    return "Disk queue is nearly full. Peer requests slow down until writes finish."
  # Rates are smoothed. A high sample can outlive the last useful peer by
  # several seconds. Prefer current work and availability when diagnosing it.
  if metrics.available and metrics.requests == 0:
    if metrics.queueDepth > 0: return "Verifying and writing received pieces."
    if ts.protocol.webSeedActiveUrl.len > 0: return "Fetching data from a web seed."
    if ts.peerCount == 0:
      suggestDiscovery()
      return ts.discoveryHint
    if metrics.interested == 0:
      suggest("pieces")
      return "Connected peers have none of the remaining pieces."
    if metrics.choked == metrics.interested:
      suggest("peers")
      return "Peers have useful pieces but have not granted an upload slot."
  let downloadLimit = ts.policy.activeRates.download
  if downloadLimit > 0 and ts.downloadRate >= downloadLimit.float * 1024 * 0.93:
    suggest("limits")
    return "Close to this torrent’s download limit."
  if ts.downloadRate > 0:
    if metrics.requests > 0: return "Downloading from peers."
    return "Receiving data and verifying pieces."
  if ts.peerCount == 0:
    suggestDiscovery()
    return ts.discoveryHint
  if metrics.requests > 0: return "Waiting for requested blocks to arrive."
  "Waiting for transfer activity."

proc reportTiming(window: var SamplingWindow, now: float): string =
  # Opt-in and short lived. Report all running transfers via the existing
  # diagnostics channel without collecting their names, paths or peers.
  if window.deadline <= 0 or now < window.deadline: return
  var active, stale: int
  for ts in gTorrents:
    if not ts.clientActive or ts.paused or ts.openingSource or
        ts.status notin {tsDownloading, tsSeeding, tsSelected, tsIdle}: continue
    inc active
    if ts.history == nil or ts.history.lastSample <= 0 or
        now - ts.history.lastSample > ActivityGapSeconds: inc stale
  result = "Sampling active=" & $active & " stale=" & $stale &
    " readings=" & $window.samples & " gaps=" & $window.gaps &
    " maxIntervalMs=" & $int(round(window.maxInterval * 1000)) &
    " maxPreparationMs=" & $int(round(window.maxPreparation * 1000)) &
    " maxDeliveryMs=" & $int(round(window.maxDelivery * 1000)) &
    " lateTimers=" & $window.lateTimers &
    " intervals=" & $window.intervals & " within50Ms=" & $window.within50 &
    " within100Ms=" & $window.within100 & " interim=" & $window.interim &
    " maxLatenessMs=" & $int(round(window.maxLateness * 1000)) &
    " longestLatenessMs=" & $int(round(window.longestLateness * 1000)) &
    " longestPreparationMs=" & $int(round(window.longestPreparation * 1000)) &
    " longestDeliveryMs=" & $int(round(window.longestDelivery * 1000))
  window = if now >= window.expires: SamplingWindow()
           else: SamplingWindow(deadline: now + 10, expires: window.expires)

proc recordActivity(ts: var TorrentState, evt: UiEvent) =
  if not evt.metrics.available: return
  let now = getMonoTime().ticks.float / 1e9
  let stamp = if evt.sampledAt > 0: evt.sampledAt
              elif evt.peerSnapshotTime > 0: evt.peerSnapshotTime
              else: now
  if ts.history == nil: ts.history = ActivityHistory()
  let h = ts.history
  let dt = stamp - h.lastSample
  for change in evt.trackerChanges:
    let failed = change.status == "error"
    ts.activityEvent("tracker", change.host & (if failed: " failed to announce" else: " · " & change.status),
                     if failed: "warning" else: "info")
  # Peer changes and metadata can refresh rows at any time. Only the engine's
  # independent heartbeat supplies chart readings. Keep the old spacing filter
  # for earlier engines that did not distinguish those two event types.
  if evt.interimProgress:
    if gRuntime.sampling.deadline > 0: inc gRuntime.sampling.interim
    return
  if h.lastSample > 0 and (dt <= 0 or (evt.sampleDue <= 0 and dt < 0.8)): return
  if gRuntime.sampling.deadline > 0:
    let window = addr gRuntime.sampling
    inc window.samples
    let late = if evt.sampleDue > 0: max(0.0, stamp - evt.sampleDue) else: 0.0
    window.maxLateness = max(window.maxLateness, late)
    if h.lastSample > 0:
      inc window.intervals
      if abs(dt - 1.0) <= 0.05: inc window.within50
      if abs(dt - 1.0) <= 0.1: inc window.within100
      if dt > window.maxInterval:
        # Keep the timings of this particular interval together. Separate
        # maxima in a ten-second report may belong to unrelated transfers.
        window.maxInterval = dt
        window.longestLateness = late
        window.longestPreparation = if evt.queuedAt > 0: max(0.0, evt.queuedAt - stamp) else: 0.0
        window.longestDelivery = if evt.queuedAt > 0: max(0.0, now - evt.queuedAt) else: 0.0
      if dt > ActivityGapSeconds: inc window.gaps
    if evt.queuedAt > 0:
      window.maxPreparation = max(window.maxPreparation, evt.queuedAt - stamp)
      window.maxDelivery = max(window.maxDelivery, now - evt.queuedAt)
  # Never draw an invented reading. Explain a gap or delayed delivery once
  # per episode, independently of the executor's network timer diagnostic.
  if evt.queuedAt > 0 and (h.lastDelayNotice == 0 or now - h.lastDelayNotice >= 10):
    let delivery = now - evt.queuedAt
    let processing = evt.queuedAt - stamp
    var reason: string
    if h.lastSample > 0 and dt > ActivityGapSeconds:
      reason = "No transfer samples for " & formatFloat(dt, ffDecimal, 1) & " s."
    elif processing > ActivityGapSeconds:
      reason = "Preparing a transfer update took " & formatFloat(processing, ffDecimal, 1) & " s."
    elif delivery > ActivityGapSeconds:
      reason = "A transfer update waited " & formatFloat(delivery, ffDecimal, 1) & " s for display."
    if reason.len > 0:
      ts.activityEvent("sampling", reason, "warning")
      h.lastDelayNotice = now
  # Coalesced samples do not pass through the row updater. Take every
  # counter from the event that produced this point, never from a later row.
  let verified = round(evt.floatParam6 * evt.floatParam5)
  let rate = if h.lastSample > 0 and dt > 0 and dt < 5: max(0.0, (verified - h.lastStored) / dt) else: 0.0
  var point = ActivityPoint(time: stamp, clockTime: epochTime() - (now - stamp),
    down: evt.floatParam, up: evt.floatParam2, verified: rate,
    received: evt.transfer.received, verifiedBytes: verified, peers: evt.intParam2,
    pending: evt.transfer.agreement.pending, metrics: evt.metrics)
  if point.metrics.archive != nil:
    archiveInterval.collect(ts.id, point.metrics.archive, evt.protocol.holepunchAttempts,
                            evt.protocol.holepunchSuccesses, h.lastSample == 0)
    # Per-source counters are consumed once. The existing per-transfer
    # Overview retains only its original scalar readings.
    point.metrics.archive = nil
  if h.samples.len < ActivityLimit: h.samples.add(point)
  else: h.samples[h.cursor] = point
  h.cursor = (h.cursor + 1) mod ActivityLimit
  inc h.sampleSerial
  h.lastSample = stamp
  h.lastStored = verified
  if ts.id == gSelectedTorrentId and gDetailTab == 0: markDirty(dmActivity)
