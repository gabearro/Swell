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

proc queuePause(ids: seq[int], forQueue = false, waitForVolume = false, critical = false): bool =
  ## Keep the intent through a stop acknowledgment. In particular a queued
  ## preemption must never become a user's pause on disk, even during quit.
  if ids.len == 0: return
  var pending = newSeqOfCap[int](ids.len)
  for id in ids:
    let ts = findTorrentById(id)
    if ts == nil or ts[].cancelSeedCheck(): pending.add(id)
    # Otherwise the worker already owns this stop. A user's pause still
    # wins, but sending a second command would double the acknowledgement.
  if pending.len > 0 and not enqueueCommand(BridgeCommand(kind: cmdPauseTorrent,
      intParam: pending[0], pauseIds: move pending), critical = critical):
    return
  for id in ids:
    let ts = findTorrentById(id)
    if ts == nil: continue
    # A worker claim that won the race with a temporary hold is already
    # an approved final goal. A later timer must not restart that seed.
    let completed = ts.goalCheck != nil and (forQueue or waitForVolume)
    if completed:
      ts.policy.seedGoalMet = true
      gRuntime.checkpointPending = true
    ts.goalCheck = nil
    ts.pausePending = true
    ts.queueAfterPause = not completed and (forQueue or waitForVolume)
    ts.waitForVolume = not completed and waitForVolume
    ts.lastSeedTick = 0
  result = true

func needsDownloadSlot(ts: TorrentState): bool =
  ## A restored seed still checks its storage before sharing, but doesn't
  ## wait behind unrelated downloads. If the check finds a missing piece
  ## the first verified progress sample puts it back under the slot limit.
  if ts.selectionClaimsSlot and ts.clientActive: return true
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

proc requestStandby(ts: var TorrentState, enabled: bool, drainRetries = false): bool =
  # A silent-source handoff may have stopped refilling old requests without
  # yielding a slot yet. Turning that off also uses the worker's wake path.
  let cancelDrain = not enabled and not ts.standby.yielded and ts.standby.draining
  if ts.standby.request != 0 or (ts.standby.yielded == enabled and not cancelDrain) or
      not queueHasRoom(): return
  let payload = ts.downloaded - ts.downloadedAtStart
  if enabled and not (payload >= 0 and payload < high(int64).float): return
  inc gRuntime.standbySerial
  let ticket = gRuntime.standbySerial
  if enqueueCommand(BridgeCommand(kind: cmdStandby, intParam: ts.id,
      intParam2: ticket, boolParam: enabled, drainRetries: drainRetries,
      expectedPayload: (if enabled: int64(payload) else: -1'i64))):
    ts.standby.request = ticket
    ts.standby.cancellingDrain = cancelDrain
    if enabled and drainRetries: ts.standby.draining = true
    if enabled: ts.standby.lastAttempt = gRuntime.lastQueueService
    result = true

func freshObservation(ts: TorrentState, stamp: float): bool =
  ts.seedSampleTime > 0 and stamp - ts.seedSampleTime in -1.0..ObservationLifetime

func sourceReady(ts: TorrentState, stamp: float): bool =
  ts.freshObservation(stamp) and ts.seed.sampled and
    ((ts.seed.readyPeers > 0 and ts.standby.readySince > 0 and
      ts.seedSampleTime - ts.standby.readySince >= ReadyAfter) or
     ((ts.seed.usableWebSeed or ts.seed.retryPeers > 0) and stamp - ts.standby.since >= ProbeInterval))

proc admissionOrder(limit: int, stamp: float): seq[int] =
  ## Do not rewrite the user's queue when an idle source goes into standby.
  ## Fresh work gets a chance before retired probes. A ready source regains
  ## its normal priority, including when a lower-priority download is busy.
  result = queueOrder()
  if limit == 0 or not gRuntime.automaticQueue: return
  var probes, idle: seq[int]
  var write = 0
  for i in result:
    let ts = addr gTorrents[i]
    if ts.standby.yielded and ts.standby.ready and not ts[].sourceReady(stamp):
      # Stop acknowledgements may arrive well after the decision. Recheck
      # even on a poll that has not reached the next one-second queue tick.
      ts.standby.ready = false
      ts.standby.readySince = 0
    if ts.standby.yielded and not ts.standby.ready and not ts.standby.forceWake and ts.standby.request == 0:
      idle.add(i)
    elif ts.probeRetiredAt > 0 and not ts.clientActive:
      probes.add(i)
    else:
      result[write] = i
      inc write
  result.setLen(write)
  if probes.len > 1:
    probes.sort(proc(a, b: int): int =
      cmp(gTorrents[a].probeRetiredAt, gTorrents[b].probeRetiredAt))
  result.add(probes)
  result.add(idle)

func holdsSlot(ts: TorrentState): bool =
  # Admission and release are asymmetric. Reserve immediately when waking.
  # Release only when the worker has closed the payload gate.
  ts.clientActive and (not ts.standby.yielded or ts.standby.request != 0)

proc queueRowChanged(index: int, updates: ptr seq[int]) =
  # Queue operations never reorder the actual backing array. Record only
  # complete, visible changes. Waiting for an acknowledgement stays private.
  if updates == nil or index < 0: markDirty(dmTorrents)
  else: updates[].add(index)

proc reconcileQueue(observedAt = -1.0, updates: ptr seq[int] = nil): bool {.discardable.} =
  gRuntime.queueRetry = false
  if gRuntime.shuttingDown or gRuntime.workerError.len > 0 or
      gRuntime.networkChanging or gRuntime.networkIssue.len > 0: return
  let limit = downloadSlots()
  var occupied, admitted = 0
  var preempt, launch: seq[int]
  let stamp = if observedAt >= 0: observedAt else: peerSampleTime()
  for i in admissionOrder(limit, stamp):
    let ts = addr gTorrents[i]
    if ts.paused or ts.status == tsWaiting or ts.volumePending or ts.location != nil or
        ts.pausePending or ts.removalPending or ts.waitForVolume or driveBlocked(ts[]) or
        ts[].temporaryPause > 0:
      # Starting drive preparation blocks new admissions immediately.
      # A busy worker can still own the old slot until its stop drains.
      if ts[].holdsSlot and ts[].needsDownloadSlot: inc occupied
      continue
    if not ts[].needsDownloadSlot:
      if ts.status == tsQueued and not ts.clientActive and queueHasRoom() and resumeTransfer(ts[]):
        queueRowChanged(i, updates)
        result = true
      elif ts.clientActive and ts.standby.yielded and ts[].requestStandby(false):
        result = true
      continue
    if ts[].holdsSlot: inc occupied
    elif not ts.clientActive and ts.status != tsQueued: continue
    if limit == 0 or admitted < limit:
      inc admitted
      if not ts[].holdsSlot: launch.add(i)
    elif ts.clientActive and not ts.recheckPending and
        (not ts.standby.yielded or not gRuntime.automaticQueue):
      preempt.add(ts.id)
  if preempt.len > 0 and queueHasRoom() and queuePause(preempt, forQueue = true):
    if updates == nil: markDirty(dmTorrents)
    else:
      for id in preempt: queueRowChanged(findTorrentIdx(id), updates)
    result = true
  for i in launch:
    # Old clients retain their slot until teardown finishes. This avoids
    # overlapping file handles and spurious transient peak connections.
    if limit != 0 and occupied >= limit: break
    if not queueHasRoom(): break
    let waking = gTorrents[i].standby.yielded
    let started = if waking: requestStandby(gTorrents[i], false)
                  else: resumeTransfer(gTorrents[i])
    if started:
      if not waking: queueRowChanged(i, updates)
      inc occupied
      result = true
    else:
      break
  if result:
    inc gRuntime.queueRevision
    markDirty(dmStatus)

proc retireProbe(i: int, nowSeconds: float, updates: ptr seq[int] = nil): bool =
  if i < 0 or not queueHasRoom(): return
  if queuePause(@[gTorrents[i].id], forQueue = true):
    gTorrents[i].probeRetiredAt = nowSeconds
    queueRowChanged(i, updates)
    result = true

proc serviceDownloadQueue(nowSeconds: float, updates: ptr seq[int] = nil): bool =
  ## A bounded number of idle clients continue ordinary, policy-controlled
  ## discovery. No additional tracker/DHT loop, polling of disk or unbounded
  ## population of live clients for a long queue.
  if nowSeconds >= gRuntime.lastQueueService and nowSeconds - gRuntime.lastQueueService < 1:
    return
  gRuntime.lastQueueService = nowSeconds
  if gRuntime.shuttingDown or gRuntime.workerError.len > 0 or
      gRuntime.networkChanging or gRuntime.networkIssue.len > 0: return
  let limit = downloadSlots()
  let enabled = gRuntime.automaticQueue and limit > 0
  let budget = min(limit, 2)
  var stalled, oldest, excess, cold = -1
  var waiting, warm, busy, retiring, transitioning, pendingYields = 0
  var pendingDrains: seq[int]
  var recheck = false
  template candidate(i: int) =
    # A worker may legitimately refuse a handoff, for example while
    # locally rate-limited. Never let it mask another eligible candidate.
    let a = addr gTorrents[i]
    if stalled < 0 or a.standby.lastAttempt < gTorrents[stalled].standby.lastAttempt or
        (a.standby.lastAttempt == gTorrents[stalled].standby.lastAttempt and
         a.policy.position > gTorrents[stalled].policy.position):
      stalled = i
  for i, ts in gTorrents.mpairs:
    let parked = ts.standby.yielded
    let transitioningGate = ts.standby.request != 0 and not ts.standby.cancellingDrain
    if parked or transitioningGate: inc warm
    if transitioningGate: inc transitioning
    if parked and (ts.pausePending or ts.removalPending): inc retiring
    if ts.pausePending or ts.removalPending or ts.location != nil or ts.paused or ts.temporaryPause > 0 or
        ts.volumePending or ts.waitForVolume or ts.status == tsWaiting: continue
    if ts.standby.draining and ts.standby.request == 0 and ts.clientActive:
      pendingDrains.add(i)
    if not enabled:
      ts.probeRetiredAt = 0
      ts.standby.progressAt = 0
      if parked and ts.standby.request == 0: recheck = true
      continue
    if not ts.needsDownloadSlot:
      if parked and ts.standby.request == 0: recheck = true
      continue
    if not ts.clientActive:
      if ts.status == tsQueued and not driveBlocked(ts):
        inc waiting
        if ts.probeRetiredAt > 0 and (cold < 0 or ts.probeRetiredAt < gTorrents[cold].probeRetiredAt):
          cold = i
      continue
    if ts.holdsSlot: inc busy
    if ts.standby.request != 0:
      if transitioningGate and not parked: inc pendingYields
      continue
    let fresh = ts.freshObservation(nowSeconds)
    let available = fresh and ts.seed.sampled and ts.seed.readyPeers > 0
    if parked:
      if not ts.openingSource and not ts.recheckPending and ts.status == tsDownloading and
          (excess < 0 or ts.policy.position > gTorrents[excess].policy.position):
        excess = i
      if available:
        if ts.standby.readySince <= 0: ts.standby.readySince = ts.seedSampleTime
      else:
        ts.standby.readySince = 0
      # Retry web sources too. Standby cannot learn of an HTTP recovery
      # through an unchoke or a peer's newly advertised piece.
      let ready = ts.sourceReady(nowSeconds)
      if ready != ts.standby.ready:
        ts.standby.ready = ready
        recheck = true
      if ready or ts.standby.forceWake:
        inc waiting
        if ts.standby.forceWake: recheck = true
      elif not ts.openingSource and not ts.recheckPending and ts.status == tsDownloading and
          (oldest < 0 or ts.standby.since < gTorrents[oldest].standby.since or
           (ts.standby.since == gTorrents[oldest].standby.since and
            ts.policy.position > gTorrents[oldest].policy.position)):
        oldest = i
    elif ts.status != tsDownloading or ts.openingSource or ts.recheckPending or
        ts.selectionTicket != 0 or not fresh or
        ts.standby.progressAt <= 0 or nowSeconds < ts.standby.progressAt:
      ts.standby.progressAt = nowSeconds
      ts.standby.grantedGrace = available
    elif available:
      # A first grant deserves a full turn. Repeated grants with zero
      # payload must not reset that turn on every timeout/retry cycle.
      if not ts.standby.grantedGrace:
        ts.standby.progressAt = nowSeconds
        ts.standby.grantedGrace = true
      when declared(tryYieldStalledDownload):
        # Two failing peers can alternate grants and never have a common
        # quiet interval. Only the worker can tell when they can drain.
        if ts.seed.retryPeers == ts.seed.readyPeers and not ts.seed.diskPressure and
            nowSeconds - ts.standby.progressAt >= SilentAfter:
          candidate(i)
    elif nowSeconds - ts.standby.progressAt >= YieldAfter:
      candidate(i)
  if not enabled or waiting == 0 or busy < limit:
    # If the waiter was paused or a slot opened, let the old owner refill
    # immediately instead of waiting up to a full drain window. A refusal
    # (e.g. client mutex busy) keeps this pending for the next queue tick.
    for i in pendingDrains:
      if gTorrents[i].requestStandby(false): result = true
  if recheck or (enabled and busy < limit and (waiting > 0 or warm > 0)):
    if reconcileQueue(nowSeconds, updates): return true
  if not enabled: return
  if warm - retiring - transitioning > budget and excess >= 0:
    return retireProbe(if oldest >= 0: oldest else: excess, nowSeconds, updates)
  # A proposed yield still occupies its slot, but already covers one waiter.
  # A delayed reply must not park a second owner or evict a discovery probe
  # for the same demand. A refusal frees that waiter on the next service tick.
  if waiting <= pendingYields: return
  if stalled >= 0 and busy >= limit:
    when declared(setDownloadStandby):
      let draining = gTorrents[stalled].seed.readyPeers > 0
      if warm < budget: return requestStandby(gTorrents[stalled], true, draining)
      if retiring > 0: return
      if oldest >= 0: return retireProbe(oldest, nowSeconds, updates)
      # All probes are ready. Hand the slot to an existing probe without
      # opening another client. The old owner keeps its reservation until
      # the worker confirms its gate is closed. If demand vanishes while
      # waiting for the reply, the excess probe retires on the next tick.
      if transitioning > 0 or warm > budget or excess < 0: return
      return requestStandby(gTorrents[stalled], true, draining)
    else:
      return retireProbe(stalled, nowSeconds, updates)
  when declared(setDownloadStandby):
    if cold >= 0 and busy >= limit:
      if warm < budget and queueHasRoom() and resumeTransfer(gTorrents[cold], standby = true):
        queueRowChanged(cold, updates)
        return true
      let rotate = if oldest >= 0: oldest else: excess
      if retiring == 0 and rotate >= 0 and nowSeconds - gTorrents[rotate].standby.since >= ProbeInterval:
        return retireProbe(rotate, nowSeconds, updates)

proc requestQueueStart(ts: var TorrentState): bool =
  if driveBlocked(ts):
    showNotice("This drive is being prepared for ejection. Allow writes in Download Drives first.")
    return false
  if ts.torrentFilePath.len == 0 and ts.magnetUri.len == 0: return
  ts.probeRetiredAt = 0
  if downloadSlots() == 0 and not ts.volumePending and
      ts.policy.heldUntil(gRuntime.bandwidthChoices) == 0 and queueHasRoom(): return ts.resumeTransfer()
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
  let today = calendarDay(now())
  var finished: seq[int]
  var checks: seq[SeedCheck]
  for i, ts in gTorrents.mpairs:
    if ts.uploadCalendar.week > 0 and ts.uploadCalendar.rollTo(today):
      rows.add(i)
      gRuntime.checkpointPending = true
    let expired = not ts.freshObservation(nowSeconds)
    if expired and ts.seed.sampled:
      if ts.seed.copiesForDisplay >= 0: rows.add(i)
      ts.seed = default(SeedInsights)
      if ts.id == gSelectedTorrentId and gDetailTab == 0: markDirty(dmSeedingReport)
    let timed = ts.policy.seedMinutes > 0 or ts.policy.seedRatio > 0
    let copies = ts.policy.seedHealthyCopies
    if not timed and copies == 0: continue
    if not ts.clientActive or ts.pausePending or ts.removalPending or ts.selectionTicket != 0 or ts.recheckPending or
        ts.location != nil or ts.status notin {tsSeeding, tsSelected}:
      discard ts.cancelSeedCheck()
      ts.lastSeedTick = 0
      ts.healthySince = 0
      if ts.seedProtected:
        ts.seedProtected = false
        rows.add(i)
      continue
    let minutes = int(ts.policy.seededSeconds / 60)
    let wasMet = ts.policy.seedGoalMet
    let wasProtected = ts.seedProtected
    let elapsed = nowSeconds - ts.lastSeedTick
    if ts.lastSeedTick > 0 and elapsed > 0 and elapsed <= 30:
      ts.policy.seededSeconds += elapsed
      gRuntime.checkpointPending = true
    ts.lastSeedTick = nowSeconds
    let basicGoal = not timed or ts.policy.seedRatio > 0 and ts.ratio >= ts.policy.seedRatio or
      ts.policy.seedMinutes > 0 and ts.policy.seededSeconds >= ts.policy.seedMinutes.float * 60
    # A tracker count or a collection of partial peers cannot substitute for
    # another complete copy. Require current observations across the interval.
    let observed = not expired and ts.seed.sampled and ts.seed.knownPeers > 0
    let protected = ts.policy.protectLastSeed and ts.status == tsSeeding
    let otherCopies = if observed: ts.seed.observedCopies else: 0
    if copies == 0 or otherCopies < copies or ts.seedSampleTime <= ts.seedRejectedThrough:
      ts.healthySince = 0
    elif ts.healthySince <= 0 or elapsed < 0 or elapsed > ObservationLifetime:
      ts.healthySince = ts.seedSampleTime
    let healthy = copies == 0 or (ts.healthySince > 0 and ts.seedSampleTime - ts.healthySince >= HealthyAfter)
    ts.seedProtected = basicGoal and not wasMet and protected and otherCopies == 0
    if not basicGoal:
      ts.policy.seedGoalMet = false
      if wasMet: gRuntime.checkpointPending = true
    elif healthy and not ts.policy.seedGoalMet and not ts.seedProtected and ts.goalCheck == nil:
      let minimum = max(copies, ord(protected))
      if minimum > 0 or ts.status == tsSelected:
        checks.add(SeedCheck(id: ts.id, minimum: minimum, full: ts.status == tsSeeding,
          expires: peerSampleTime() + ObservationLifetime))
      else:
        finished.add(ts.id)
    # A quiet seed may receive no other events for hours. Publish what the
    # row displays once a minute, without invalidating the entire library.
    if (ts.policy.seedMinutes > 0 and int(ts.policy.seededSeconds / 60) != minutes) or
        wasMet != ts.policy.seedGoalMet or wasProtected != ts.seedProtected:
      rows.add(i)
      if ts.id == gSelectedTorrentId and (wasMet or wasProtected != ts.seedProtected):
        markDirty(dmActivity)
  if checks.len > 0 and enqueueCommand(BridgeCommand(kind: cmdPauseTorrent, seedChecks: checks)):
    for check in checks:
      let ts = findTorrentById(check.id)
      if ts != nil: ts.goalCheck = check
    # The unconfirmed check is deliberately absent from the saved session.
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
  # Match local clock changes immediately, including a time zone change
  # within an unchanged UTC minute after a Mac wakes.
  let minute = (clock.toTime.toUnix - clock.utcOffset.int64) div 60
  if minute == gRuntime.scheduleMinute or gRuntime.shuttingDown: return
  let active = currentProfile(gRuntime.schedules, clock)
  if gRuntime.activeProfile != active:
    let previous = gRuntime.activeProfile
    gRuntime.activeProfile = active
    # Keep tracking schedule boundaries during a profile override. A
    # single worker update at expiry applies the then-current schedule.
    if gRuntime.bandwidthChoices.currentKey != "automatic" or gRuntime.workerError.len > 0:
      gRuntime.scheduleMinute = minute
      return
    if not enqueueCommand(BridgeCommand(kind: cmdSaveSettings, config: configSnapshot(),
          incomingPeersEnabled: gRuntime.incomingPeersEnabled,
          portMappingEnabled: gRuntime.portMappingEnabled,
          pauseAfterDownload: gRuntime.pauseAfterDownload)):
      gRuntime.activeProfile = previous
      return
    markDirty(dmSchedule or dmStatus)
  gRuntime.scheduleMinute = minute
