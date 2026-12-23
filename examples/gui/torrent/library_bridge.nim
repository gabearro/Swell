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
  var changed = false
  var stops: seq[int]
  for ts in gTorrents.mitems:
    if (not all and ts.id notin ids) or ts.removalPending or ts.location != nil: continue
    if volumeChange and not (ts.downloadDir == value or ts.downloadDir.startsWith(value & "/")): continue
    if operation in ["pause", "unmount"]:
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
      elif ts.status in {tsDownloading, tsSeeding, tsIdle, tsSelected, tsChecking} or
          (volumeChange and ts.status == tsError and ts.mountFailure(ts.errorText)):
        stops.add(ts.id)
    elif operation in ["resume", "mount"]:
      if ts.pausePending:
        # A quick replug can reach the main thread while the old client is
        # draining disk writes. Keep the queue intent, then revalidate the
        # original UUID on open after the stop acknowledgement.
        if volumeChange and ts.queueAfterPause and ts.waitForVolume:
          ts.waitForVolume = false
          changed = true
        continue
      if volumeChange:
        if ts.status != tsWaiting or not ts.waitForVolume: continue
      elif not ts.paused and not (not all and ts.status in {tsError, tsWaiting}):
        continue
      ensureEventLoop()
      if ts.requestQueueStart(): changed = true
  if stops.len > 0:
    ensureEventLoop()
    if queuePause(stops, waitForVolume = volumeChange): changed = true
  if changed:
    reconcileQueue()
    markDirty(dmTorrents)
    saveSession()

type PolicyChange = tuple[index: int, policy: TransferPolicy]

proc applyPolicies(updates: openArray[PolicyChange]): bool =
  # Reserve a single mailbox entry before applying the batch. The reactor
  # references transfer IDs, never the main thread's temporary row indices.
  var cmd = BridgeCommand(kind: cmdTransferPolicy)
  for (i, policy) in updates:
    let ts = addr gTorrents[i]
    if ts.clientActive and not ts.pausePending and
        (ts.policy.downloadLimit != policy.downloadLimit or ts.policy.uploadLimit != policy.uploadLimit or
         ts.policy.priority != policy.priority):
      cmd.policies.add((ts.id, policy))
  if cmd.policies.len > 0 and not enqueueCommand(move cmd): return false
  for (i, policy) in updates:
    let ts = addr gTorrents[i]
    if ts.policy.seedMinutes != policy.seedMinutes or ts.policy.seedRatio != policy.seedRatio:
      ts.lastSeedTick = 0
    ts.policy = policy
  true

proc rearrange(ids: HashSet[int], operation, value: string): bool =
  if operation == "priority" and value notin ["first", "normal", "background"]:
    raise newException(ValueError, "Choose a transfer priority.")
  let target = if operation == "before": parseInt(value) else: -1
  if target in ids or (target != -1 and findTorrentIdx(target) < 0): return
  var picked, others: seq[int]
  var updates: seq[PolicyChange]
  for i in queueOrder():
    if gTorrents[i].id in ids:
      picked.add(i)
      if operation == "priority":
        var policy = gTorrents[i].policy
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
  for n, i in picked: gTorrents[i].policy.position = n + before
  reconcileQueue()
  true

proc handleLibraryCommand(raw, operation, value: string, indexed: bool): seq[int] =
  try:
    let ids = librarySelection(raw)
    if ids.len == 0: return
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
                   paused = false, batch = true):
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
        if ts.volumePending and not paused and downloadSlots() == 0: continue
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
