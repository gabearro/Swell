## Batch operations resolve stable library IDs. Never reorder gTorrents itself.
proc librarySelection(raw: string): HashSet[int] =
  if raw.len > 2_000_000: raise newException(ValueError, "Choose fewer torrents.")
  for value in raw.split(','):
    let id = parseInt(value)
    if id < 0: raise newException(ValueError, "Invalid torrent selection.")
    let ts = findTorrentById(id)
    if ts != nil and not ts.removalPending and ts.location == nil: result.incl(id)

proc requestActivity(ids: HashSet[int], operation: string, value = "", all = false) =
  let volumeChange = operation in ["unmount", "mount"]
  if volumeChange and (not value.startsWith("/Volumes/") or value.parentDir != "/Volumes"): return
  template target(ts: untyped): bool =
    (all or ts.id in ids) and not ts.removalPending and ts.location == nil and
      (not volumeChange or ts.downloadDir == value or ts.downloadDir.startsWith(value & "/"))
  var changed = false
  if operation in ["pause", "unmount"]:
    # Reserve the one live stop command before changing any queued row
    # or cancelling a previous timer. A full mailbox cannot split a batch.
    var stops: seq[int]
    for ts in gTorrents:
      if target(ts) and not ts.pausePending and
          (ts.status in {tsDownloading, tsSeeding, tsIdle, tsSelected, tsChecking} or
           (volumeChange and ts.status == tsError and ts.mountFailure(ts.errorText))):
        stops.add(ts.id)
    if stops.len > 0:
      ensureEventLoop()
      if not queuePause(stops, waitForVolume = volumeChange): return
      changed = true
  if all and operation in ["pause", "resume"] and gRuntime.bandwidthChoices.pauseUntil > 0:
    gRuntime.bandwidthChoices.pauseUntil = 0
    markDirty(dmSchedule or dmActivity)
    changed = true
  for ts in gTorrents.mitems:
    if all and operation == "pause" and ts.location != nil and not ts.removalPending:
      # Let the pending copy or verification finish safely. Its resume
      # flag also determines what a session saved mid-move will restore.
      if ts.location.resume or ts.policy.temporaryPauseUntil > 0:
        ts.location.resume = false
        ts.policy.temporaryPauseUntil = 0
        changed = true
      continue
    if not target(ts): continue
    if operation in ["pause", "unmount"]:
      if not volumeChange and ts.policy.temporaryPauseUntil > 0:
        ts.policy.temporaryPauseUntil = 0
        changed = true
      if ts.pausePending:
        if ts.queueAfterPause:
          ts.queueAfterPause = volumeChange
          ts.waitForVolume = volumeChange
          changed = true
        continue
      if ts.status in {tsQueued, tsWaiting}:
        if volumeChange: ts.markWaiting()
        else:
          ts.waitForVolume = false
          ts.paused = true
          ts.status = tsPaused
          ts.errorText = ""
        changed = true
    elif operation in ["resume", "mount"]:
      if not volumeChange and driveBlocked(ts):
        showNotice("This drive is being prepared for ejection. Allow writes in Download Drives first.")
        continue
      let previousPause = ts.policy.temporaryPauseUntil
      let previousException = ts.policy.resumedDuringPause
      # Resume can overtake a pending timed stop. Only an explicit user
      # action may override an app-wide hold for this particular transfer.
      let timed = not volumeChange and ts.policy.heldUntil(gRuntime.bandwidthChoices) > 0
      if timed:
        ts.policy.temporaryPauseUntil = 0
        ts.policy.resumedDuringPause = gRuntime.bandwidthChoices.pauseUntil
      if ts.pausePending:
        # A quick replug can reach the main thread while the old client is
        # draining disk writes. Keep the queue intent, then revalidate the
        # original UUID on open after the stop acknowledgement.
        if volumeChange and ts.queueAfterPause and ts.waitForVolume:
          ts.waitForVolume = false
          changed = true
        if timed:
          ts.probeRetiredAt = 0
          changed = true
        continue
      if volumeChange:
        if ts.status != tsWaiting or not ts.waitForVolume: continue
      elif not ts.paused and not (not all and ts.status in {tsError, tsWaiting}):
        if timed:
          ts.probeRetiredAt = 0
          changed = true
        continue
      ensureEventLoop()
      if ts.requestQueueStart(): changed = true
      elif timed:
        ts.policy.temporaryPauseUntil = previousPause
        ts.policy.resumedDuringPause = previousException
  if changed:
    reconcileQueue()
    markDirty(dmTorrents or dmActivity)
    saveSession()

include ./duplicate_bridge

type PolicyChange = tuple[index: int, policy: TransferPolicy]

proc applyPolicies(updates: openArray[PolicyChange], deferWhenBusy = false): bool =
  # Reserve a single mailbox entry before applying the batch. The reactor
  # references transfer IDs, never the main thread's temporary row indices.
  var cmd = BridgeCommand(kind: cmdTransferPolicy)
  for (i, policy) in updates:
    let ts = addr gTorrents[i]
    if (ts.policy.seedMinutes != policy.seedMinutes or ts.policy.seedRatio != policy.seedRatio or
        ts.policy.seedHealthyCopies != policy.seedHealthyCopies or
        ts.policy.protectLastSeed != policy.protectLastSeed) and not ts[].cancelSeedCheck():
      showNotice("Wait for the transfer to finish pausing before changing its seeding goal.")
      return false
    if ts.clientActive and not ts.pausePending and
        (ts.policy.activeRates != policy.activeRates or ts.policy.priority != policy.priority):
      if deferWhenBusy and cmd.policies.len == 0 and
          gCommandQueue.count.load(moAcquire) >= MailboxMaxCapacity: return false
      # A rate change can arrive while a source is still being opened.
      # Use the same inherited and private modes as its initial command.
      cmd.policies.add((ts.id, policy.applyModes(gRuntime.protocols, ts.protocol.isPrivate)))
  if cmd.policies.len > 0:
    if not enqueueCommand(move cmd): return false
  for (i, policy) in updates:
    let ts = addr gTorrents[i]
    if ts.policy.seedMinutes != policy.seedMinutes or ts.policy.seedRatio != policy.seedRatio or
        ts.policy.seedHealthyCopies != policy.seedHealthyCopies or
        ts.policy.protectLastSeed != policy.protectLastSeed:
      ts.lastSeedTick = 0
      ts.healthySince = 0
      ts.seedProtected = false
    ts.policy = policy
  true

include ./temporary_profiles
include ./library_undo

proc rearrange(ids: HashSet[int], operation, value: string): bool =
  if operation == "priority" and value notin ["first", "normal", "background"]:
    raise newException(ValueError, "Choose a transfer priority.")
  let target = if operation == "before": parseInt(value) else: -1
  if target in ids or (target != -1 and findTorrentIdx(target) < 0): return
  var picked, others: seq[int]
  var updates: seq[PolicyChange]
  let edit = LibraryEdit(kind: (if operation == "priority": editPriority else: editQueue),
    resolved: true, order: newSeqOfCap[int](gTorrents.len))
  for i in queueOrder():
    edit.order.add(gTorrents[i].id)
    if gTorrents[i].id in ids:
      picked.add(i)
      if operation == "priority":
        var policy = gTorrents[i].policy
        if policy.priority != value: edit.priorities.add((gTorrents[i].id, policy.priority))
        policy.priority = value
        updates.add((i, policy))
    else: others.add(i)
  if not applyPolicies(updates): return false
  var before = others.len
  if operation == "before":
    for n, i in others:
      if gTorrents[i].id == target: before = n
  elif value == "first": before = 0
  elif value == "normal":
    before = 0
    while before < others.len and gTorrents[others[before]].policy.priority == "first": inc before
  for n, i in others:
    gTorrents[i].policy.position = n + (if n < before: 0 else: picked.len)
  for n, i in picked:
    gTorrents[i].policy.position = n + before
    if operation == "priority":
      # Finish First is also a manual retry for a parked transfer. Preserve
      # it until the old worker has actually freed the slot.
      let row = addr gTorrents[i]
      row.standby.forceWake = value == "first" and (row.standby.yielded or row.standby.request != 0)
      # Dragging a row only changes queue order. It must not turn a cold
      # probe into a new download and evict a productive client on undo.
      if value == "first":
        row.probeRetiredAt = 0
        row.standby.progressAt = 0
  var changed = edit.priorities.len > 0
  for ts in gTorrents:
    if ts.id != edit.order[ts.policy.position]:
      changed = true
      break
  if changed: rememberEdit(edit)
  reconcileQueue()
  true

proc handleLibraryCommand(raw, operation, value: string, indexed: bool,
                          fileRows: ptr seq[int] = nil): seq[int] =
  try:
    if operation == "duplicate":
      if raw.len == 0: resolveDuplicate(value)
      return
    if operation == "undo":
      if raw.len == 0: undoLibraryEdit(value, fileRows)
      return
    if operation == "activity":
      requestActivityArchive(value)
      return
    if operation == "backupSnapshot":
      captureBackupSnapshot(value)
      return
    # A Shortcut can arrive before StartPoll. Read the stored profile and
    # transfer list before a global action can snapshot a default library.
    if operation in ["profile", "temporaryAll", "temporary", "automaticQueue"] and not gEventLoopRunning:
      loadSession()
    if operation == "automaticQueue":
      if raw.len > 0 or value notin ["on", "off"]: raise newException(ValueError, "Choose a queue setting.")
      gRuntime.automaticQueue = value == "on"
      if gRuntime.folderDraft{"settingsEdits", "automaticQueue"} != nil:
        gRuntime.folderDraft["settingsEdits"].delete("automaticQueue")
      gRuntime.lastQueueService = -1
      reconcileQueue()
      markDirty(dmLibraryState)
      saveSession()
      return
    if handleDriveAction(raw, operation, value): return
    if operation in ["profile", "temporaryAll"]:
      if raw.len != 0: raise newException(ValueError, "Choose an app-wide command.")
      handleProfileCommand(operation, value, initHashSet[int](), now())
      return
    let ids = librarySelection(raw)
    if ids.len == 0: return
    if operation == "temporary":
      if ids.len != raw.count(',') + 1:
        raise newException(ValueError, "The selection changed. Review the transfers again.")
      handleProfileCommand(operation, value, ids, now())
      return
    case operation
    of "pause", "resume", "unmount", "mount":
      requestActivity(ids, operation, value)
      return
    of "move", "locate":
      var stops: seq[int]
      for i in queueOrder():
        let id = gTorrents[i].id
        if id in ids:
          requestLocationChange(id, LocationRequest(hasChoice: true,
            target: value, moveData: operation == "move"))
          let change = gTorrents[i].location
          if change != nil and change.pending != nil and gTorrents[i].clientActive:
            stops.add(id)
      # Stop queued writers together instead of letting them fill the old
      # drive while earlier jobs copy. The pending location keeps resume intent.
      if stops.len > 0: discard queuePause(stops)
      return
    of "before", "priority":
      if not rearrange(ids, operation, value): return
    of "limits", "addTag", "removeTag":
      let limits = if operation == "limits": parseJson(value) else: nil
      var updates: seq[PolicyChange]
      for i, ts in gTorrents:
        if ts.id notin ids: continue
        var policy = ts.policy
        if operation == "limits": policy = policy.withLimits(limits)
        else: policy.tags = updateTags(policy.tags, value, operation == "removeTag")
        updates.add((i, policy))
      if not applyPolicies(updates): return
      if indexed and updates.len < gTorrents.len:
        for change in updates: result.add(change.index)
    else: raise newException(ValueError, "Unknown library action.")
    markDirty(dmTorrents)
    saveSession()
  except CatchableError as err:
    showNotice("Could not update the selection. " & err.msg)

proc dropTorrents(sources: string) =
  ## A Finder drop delivers providers asynchronously. Commit the resolved
  ## group with a single queue pass, session snapshot and selection change.
  try:
    let items = parseJson(sources)
    if items.kind != JArray or items.len notin 1..128:
      raise newException(ValueError, "Choose up to 128 torrents in one batch.")
    let first = gTorrents.len
    var accepted = 0
    var problem: string
    for item in items:
      let source = item.getStr
      if addSource(source, source.toLowerAscii.startsWith("magnet:"), gDownloadDir,
                   paused = false, batch = true, reviewDuplicate = items.len == 1 and
                     gRuntime.duplicate == nil and not gShowAddTorrent):
        inc accepted
      elif problem.len == 0:
        problem = gStatusText
    let added = gTorrents.len - first
    if added > 0:
      if downloadSlots() > 0: reconcileQueue()
      saveSession()
    if accepted > 0:
      gSelectedTorrentIdAtomic.store(gSelectedTorrentId, moRelease)
      gDetailTab = 0
      requestPausedMetadata()
      markDirty(dmSelection)
    var notice = "Added " & $added & (if added == 1: " torrent" else: " torrents")
    if accepted > added: notice.add(" · " & $(accepted - added) & " already in library")
    if accepted < items.len:
      notice.add(" · " & $(items.len - accepted) & " skipped")
      if problem.len > 0: notice.add(" — " & problem)
    showNotice(notice)
  except CatchableError as err:
    showNotice("Could not read the dropped items. " & err.msg)

proc importTransfers(sources, destination, policy: string) =
  ## One scan produces one snapshot and one library patch. The source can
  ## advance its history only after this revision (or a newer one) is saved.
  let previous = gSelectedTorrentId
  let tab = gDetailTab
  try:
    if gRuntime.sessionWriteBlocked or gRuntime.sessionSaveError.len > 0:
      raise newException(ValueError, "Resolve the library save error to continue automatic imports.")
    let items = takeImports(parseJson(sources))
    let options = parseJson(policy)
    if items.len notin 1..8 or options.kind != JObject:
      raise newException(ValueError, "Check the source settings and import batch.")
    let paused = options{"paused"}.getBool(true)
    let tags = updateTags("", options{"tags"}.getStr)
    let folder = if destination.len == 0: gDownloadDir else: destination
    var outcomes = newSeq[string](items.len)
    let previousId = gNextTorrentId
    let first = gTorrents.len
    var acknowledged = false
    for index in importOrder(items):
      let item {.cursor.} = items[index]
      if item.error.len > 0:
        outcomes[index] = item.error
        continue
      let source = item.source
      let start = gNextTorrentId
      let accepted = addSource(source, source.toLowerAscii.startsWith("magnet:"), folder,
                               paused, tags = tags, background = true, expected = item.expectedHash,
                               batch = true, aliases = item.aliases, privateTorrent = item.privateTorrent)
      if accepted:
        acknowledged = true
        outcomes[index] = if start == gNextTorrentId: "duplicate" else: "accepted"
      else:
        outcomes[index] = if gStatusText.len > 0: gStatusText else: "Could not import this torrent."
    if first < gTorrents.len:
      if not paused and downloadSlots() > 0: reconcileQueue()
      for i in first ..< gTorrents.len:
        let ts = addr gTorrents[i]
        if ts.torrentFilePath.len == 0 or ts.status notin {tsQueued, tsPaused}: continue
        if ts.volumePending and not paused: continue
        ensureEventLoop()
        ts.metadataRequested = enqueueCommand(BridgeCommand(kind: cmdReadMetadata,
          intParam: ts.id, text: ts.torrentFilePath, expectedHash: ts.infoHash))
    var revision = 0'u64
    if acknowledged:
      # Reuse a committed snapshot for duplicate-only scans. A previous
      # failed or still-pending save must not count as a durable receipt.
      if previousId == gNextTorrentId and gRuntime.savedThroughId == gNextTorrentId and
          gNextRevision > 0 and gSavedRevision.load(moAcquire) >= gNextRevision:
        revision = gNextRevision
      else:
        revision = queueSessionSave().revision
      if revision == 0: raise newException(IOError, "Could not save these imports. They will be retried.")
      if gSavedRevision.load(moAcquire) < revision: gRuntime.importRevision = revision
    gRuntime.importResult = $(%*{"outcomes": outcomes, "revision": revision})
  except CatchableError as err:
    gRuntime.importResult = $(%*{"error": err.msg})
  gSelectedTorrentId = previous
  gSelectedTorrentIdAtomic.store(previous, moRelease)
  gDetailTab = tab
  markDirty(dmImport)
