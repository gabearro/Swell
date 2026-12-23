## Main-thread queue. The library remains in ascending ID order for the binary
## search and indexed Swift patches. Position is an independent, stable order.
proc queueOrder(): seq[int] =
  result = newSeq[int](gTorrents.len)
  var sorted = true
  for i in 0 ..< gTorrents.len:
    result[i] = i
    if i > 0 and gTorrents[i].policy.position < gTorrents[i-1].policy.position: sorted = false
  if not sorted:
    result.sort(proc(a, b: int): int =
      result = cmp(gTorrents[a].policy.position, gTorrents[b].policy.position)
      if result == 0: result = cmp(gTorrents[a].id, gTorrents[b].id))

proc normalizePositions() =
  for n, index in queueOrder():
    gTorrents[index].policy.position = n

proc markWaiting(ts: var TorrentState) =
  ts.waitForVolume = true
  ts.paused = false
  ts.status = tsWaiting
  ts.errorText = "Waiting for the original drive to reconnect."
  ts.lastSeedTick = 0

proc mountFailure(ts: TorrentState, reason: string): bool =
  if not ts.downloadDir.startsWith("/Volumes/"): return false
  if ts.waitForVolume: return true
  let text = reason.toLowerAscii
  for marker in ["reconnect", "original drive", "no drive is mounted", "drive changed"]:
    if marker in text: return true

proc queuePause(ids: seq[int], forQueue = false, waitForVolume = false): bool =
  ## Keep the intent through a stop acknowledgment. In particular a queued
  ## preemption must never become a user's pause on disk, even during quit.
  if ids.len == 0: return
  if not enqueueCommand(BridgeCommand(kind: cmdPauseTorrent, intParam: ids[0], pauseIds: ids)):
    return
  for id in ids:
    let ts = findTorrentById(id)
    if ts == nil: continue
    ts.pausePending = true
    ts.queueAfterPause = forQueue or waitForVolume
    ts.waitForVolume = waitForVolume
    ts.lastSeedTick = 0
  result = true

func needsDownloadSlot(ts: TorrentState): bool =
  ## A restored seed still checks its storage before sharing, but doesn't
  ## wait behind unrelated downloads. If the check finds a missing piece
  ## the first verified progress sample puts it back under the slot limit.
  if ts.status notin {tsQueued, tsChecking, tsDownloading}: return false
  if ts.seedSource.len > 0: return false
  if ts.pieceCount <= 0: return true
  if ts.progress >= 1: return false
  if ts.wantedBytes > 0 and ts.wantedRemaining == 0 and ts.wantedProgress >= 1:
    return false
  true

proc queueHasRoom(): bool =
  ## A full command mailbox can delay admission, but must never strand a
  ## queued row until an unrelated transfer changes status.
  if gRuntime.networkChanging or gRuntime.networkIssue.len > 0: return false
  result = gCommandQueue.count.load(moAcquire) < MailboxMaxCapacity
  if not result: gRuntime.queueRetry = true

proc reconcileQueue(): bool {.discardable.} =
  gRuntime.queueRetry = false
  if gRuntime.shuttingDown or gRuntime.workerError.len > 0 or
      gRuntime.networkChanging or gRuntime.networkIssue.len > 0: return
  let limit = downloadSlots()
  var occupied, admitted = 0
  var preempt, launch: seq[int]
  for i in queueOrder():
    let ts = addr gTorrents[i]
    if ts.paused or ts.status == tsWaiting or ts.volumePending: continue
    if ts.location != nil or ts.pausePending or ts.removalPending:
      if ts.clientActive and ts[].needsDownloadSlot: inc occupied
      continue
    if ts.waitForVolume: continue
    if not ts[].needsDownloadSlot:
      if ts.status == tsQueued and not ts.clientActive and queueHasRoom() and resumeTransfer(ts[]):
        result = true
      continue
    if ts.clientActive: inc occupied
    elif ts.status != tsQueued: continue
    if limit == 0 or admitted < limit:
      inc admitted
      if not ts.clientActive: launch.add(i)
    elif ts.clientActive and not ts.recheckPending:
      preempt.add(ts.id)
  if preempt.len > 0 and queueHasRoom() and queuePause(preempt, forQueue = true):
    result = true
  for i in launch:
    # Old clients retain their slot until teardown finishes. This avoids
    # overlapping file handles and spurious transient peak connections.
    if limit != 0 and occupied >= limit: break
    if not queueHasRoom(): break
    if resumeTransfer(gTorrents[i]):
      inc occupied
      result = true
    else:
      break
  if result:
    inc gRuntime.queueRevision
    markDirty(dmTorrents or dmStatus)

proc requestQueueStart(ts: var TorrentState): bool =
  if ts.torrentFilePath.len == 0 and ts.magnetUri.len == 0: return
  if downloadSlots() == 0 and not ts.volumePending and queueHasRoom(): return ts.resumeTransfer()
  ts.status = tsQueued
  ts.paused = false
  ts.errorText = gRuntime.networkIssue
  ts.waitForVolume = false
  true

func ratio(ts: TorrentState): float =
  ## Derive this at the point of use. Transfer counters, verification and
  ## file selection can arrive in different events and in any order.
  if ts.downloaded > 0: return ts.uploaded / ts.downloaded
  if ts.progress >= 1 and ts.totalSize > 0: return ts.uploaded / ts.totalSize
  if ts.wantedBytes > 0 and ts.wantedProgress >= 1 and ts.wantedRemaining == 0:
    return ts.uploaded / ts.wantedBytes

proc serviceSeeding(nowSeconds: float, rows: var seq[int]): bool =
  ## Count only time actually spent sharing. Use a monotonic clock and drop
  ## long gaps so a sleeping Mac cannot consume a seeding target overnight.
  if nowSeconds >= gRuntime.lastSeedService and nowSeconds - gRuntime.lastSeedService < 1:
    return
  gRuntime.lastSeedService = nowSeconds
  var finished: seq[int]
  for i, ts in gTorrents.mpairs:
    if ts.policy.seedMinutes == 0 and ts.policy.seedRatio == 0: continue
    if not ts.clientActive or ts.pausePending or ts.removalPending or
        ts.location != nil or ts.status notin {tsSeeding, tsSelected}:
      ts.lastSeedTick = 0
      continue
    let minutes = int(ts.policy.seededSeconds / 60)
    let wasMet = ts.policy.seedGoalMet
    let elapsed = nowSeconds - ts.lastSeedTick
    if ts.lastSeedTick > 0 and elapsed > 0 and elapsed <= 30:
      ts.policy.seededSeconds += elapsed
      gRuntime.checkpointPending = true
    ts.lastSeedTick = nowSeconds
    let targetReached = ts.policy.seedRatio > 0 and ts.ratio >= ts.policy.seedRatio or
      ts.policy.seedMinutes > 0 and ts.policy.seededSeconds >= ts.policy.seedMinutes.float * 60
    if not targetReached:
      ts.policy.seedGoalMet = false
      if wasMet: gRuntime.checkpointPending = true
    elif not ts.policy.seedGoalMet:
      finished.add(ts.id)
    # A quiet seed may receive no other events for hours. Publish what the
    # row displays once a minute, without invalidating the entire library.
    if (ts.policy.seedMinutes > 0 and int(ts.policy.seededSeconds / 60) != minutes) or
        wasMet != ts.policy.seedGoalMet:
      rows.add(i)
      if wasMet and ts.id == gSelectedTorrentId: markDirty(dmActivity)
  if finished.len > 0 and queuePause(finished):
    for id in finished:
      let i = findTorrentIdx(id)
      if i < 0: continue
      gTorrents[i].policy.seedGoalMet = true
      rows.add(i)
      if id == gSelectedTorrentId: markDirty(dmActivity)
    showNotice(if finished.len == 1: "Seeding target reached" else: $finished.len & " seeding targets reached")
    markDirty(dmStatus)
    return true

proc scheduleTick(clock: DateTime) =
  let minute = clock.toTime.toUnix div 60
  if minute == gRuntime.scheduleMinute or gRuntime.shuttingDown: return
  let active = currentProfile(gRuntime.schedules, clock)
  if gRuntime.activeProfile != active:
    let previous = gRuntime.activeProfile
    gRuntime.activeProfile = active
    if not enqueueCommand(BridgeCommand(kind: cmdSaveSettings, config: configSnapshot(),
          incomingPeersEnabled: gRuntime.incomingPeersEnabled,
          portMappingEnabled: gRuntime.portMappingEnabled,
          pauseAfterDownload: gRuntime.pauseAfterDownload)):
      gRuntime.activeProfile = previous
      return
    markDirty(dmSchedule or dmStatus)
  gRuntime.scheduleMinute = minute
