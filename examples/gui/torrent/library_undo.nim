## Scoped undo on the library thread. Only actions accepted by the worker
## enter the stack. Tickets bind a delayed menu or shortcut to one change.
proc rememberEdit(edit: LibraryEdit) =
  gRuntime.edits.pushEdit(edit)
  markDirty(dmLibraryState)

func fileCode(ts: TorrentState, i: int): char =
  if i >= ts.filePriorities.len: return char(0)
  char(max(0, FileLevels.find(ts.filePriorities[i])))

proc commitFileEdit(ts: var TorrentState, index: int, level: string,
                    batch: sink seq[string], remember = true, fileRows: ptr seq[int] = nil): bool =
  let many = batch.len > 0
  let count = if many: batch.len else: 1
  let edit = LibraryEdit(kind: editFiles, resolved: true, target: ts.id,
    source: ts.infoHash, fileIndex: (if many: -1 else: index), fileCount: ts.fileInfo.len,
    before: newString(count), after: newString(count))
  var changedSelection, expanded = false
  for i in 0 ..< count:
    let previous = ts.fileCode(if many: i else: index)
    let next = char(FileLevels.find(if many: batch[i] else: level))
    if (FileLevels[ord(previous)] == "skip") != (FileLevels[ord(next)] == "skip"):
      changedSelection = true
      if FileLevels[ord(previous)] == "skip": expanded = true
    edit.before[i] = previous
    edit.after[i] = next
  if edit.before == edit.after: return true
  if changedSelection and not ts.cancelSeedCheck():
    showNotice("Wait for the transfer to finish pausing before changing its files.")
    return false
  let claims = ts.needsDownloadSlot or (expanded and ts.progress < 1)
  if ts.clientActive and not ts.pausePending and expanded and not ts.needsDownloadSlot and
      ts.progress < 1 and not ts.standby.yielded:
    let limit = downloadSlots()
    if limit > 0:
      var busy = 0
      for other in gTorrents:
        if other.holdsSlot and other.needsDownloadSlot: inc busy
      if busy >= limit:
        # A partial seed has no payload slot. Let the existing client drain
        # and reopen with the new selection only after normal admission.
        if not queuePause(@[ts.id], forQueue = true): return false
  let pending = changedSelection and ts.clientActive
  let confirm = pending and not ts.pausePending
  if pending: inc gRuntime.selectionSerial
  if ts.clientActive and not ts.pausePending and
      not enqueueCommand(BridgeCommand(kind: cmdSetFilePriority, intParam: ts.id,
        intParam2: index, text: level, priorities: batch, boolParam: confirm,
        metadataGeneration: gRuntime.selectionSerial)): return false
  if changedSelection:
    if ts.completion != nil: ts.editingSelection()
    ts.healthySince = 0
    ts.lastSeedTick = 0
    if pending:
      # Even if this client is stopping, earlier snapshots still describe
      # the previous selection. Retire that ticket and recompute on stop.
      ts.selectionTicket = gRuntime.selectionSerial
      ts.selectionConfirmed = false
      ts.selectionClaimsSlot = if confirm: claims else: ts.needsDownloadSlot
      if ts.pausePending: markDirty(dmTorrents)
  if many:
    ts.filePriorities = move batch
  else:
    let start = ts.filePriorities.len
    if start < ts.fileInfo.len:
      ts.filePriorities.setLen(ts.fileInfo.len)
      for i in start ..< ts.filePriorities.len: ts.filePriorities[i] = "normal"
    ts.filePriorities[index] = level
  if changedSelection and ts.allocatedBytes > 0:
    ts.allocatedBytes = 0
    markDirty(dmTorrents)
  if changedSelection and ts.fileInfo.len == 0:
    # Offline Undo can restore the recorded priorities but cannot infer
    # their byte totals or promote skipped files before a verified read.
    ts.invalidateSelection()
    markDirty(dmTorrents)
  elif changedSelection and (ts.paused or ts.status in {tsQueued, tsWaiting}):
    ts.refreshPausedSelection()
    if ts.completion != nil and not ts.waitForVolume: ts.noteCompletion()
    if ts.status == tsQueued: reconcileQueue()
    markDirty(dmTorrents)
  if remember: rememberEdit(edit)
  if ts.fileInfo.len > 0 and ts.id == gSelectedTorrentId and gDetailTab == 1:
    # A priority edit does not touch file offsets, paths or verification.
    # Keep a visible, already-published list in sync in O(edited rows).
    if fileRows != nil and gFiles.len == ts.fileInfo.len and not ts.metadataPending:
      for i in 0 ..< count:
        let row = if many: i else: index
        let priority {.cursor.} = ts.filePriorities[row]
        if gFiles[row].priority != priority:
          gFiles[row].priority = priority
          fileRows[].add(row)
      if fileRows[].len == gFiles.len: fileRows[].setLen(0)
    else:
      updateSelectedTorrentDetail()
    markDirty(dmFiles)
  saveSession()
  true

proc undoQueue(edit: LibraryEdit): bool =
  var updates: seq[PolicyChange]
  for rule in edit.priorities:
    let i = findTorrentIdx(rule.id)
    if i < 0: continue
    let row = addr gTorrents[i]
    if row.removalPending or row.location != nil:
      showNotice("Wait for the transfer to finish changing before undoing.")
      return
    var policy = row.policy
    policy.priority = rule.priority
    updates.add((i, policy))
  if not applyPolicies(updates): return
  for (i, _) in updates: gTorrents[i].standby.forceWake = false
  var survivors: seq[int]
  var included = initHashSet[int]()
  for id in edit.order:
    let i = findTorrentIdx(id)
    if i < 0: continue
    survivors.add(i)
    included.incl(i)
  # Restore relative order without moving rows added since the edit.
  var next = 0
  for position, i in queueOrder():
    if i in included:
      gTorrents[survivors[next]].policy.position = position
      inc next
  reconcileQueue()
  markDirty(dmTorrents)
  saveSession()
  true

proc undoFiles(edit: LibraryEdit, fileRows: ptr seq[int]): bool =
  let ts = findTorrentById(edit.target)
  if ts == nil or ts.removalPending or ts.seedSource.len > 0 or
      (edit.source.len > 0 and edit.source != ts.infoHash):
    showNotice("That file selection is no longer available.")
    return true
  let offline = ts.fileInfo.len == 0
  if ts.location != nil or ts.openingSource or ts.metadataPending or
      (offline and (ts.clientActive or ts.pausePending or ts.volumePending or ts.recheckPending)):
    showNotice("Wait for the transfer to finish changing or pause it before undoing.")
    return false
  # Undoing a removal restores the exact hash and priorities immediately.
  # A missing .torrent or magnet cache must not strand all earlier edits.
  if offline and (edit.source.len notin [40, 64] or not edit.source.allCharsInSet(HexDigits)):
    showNotice("The original torrent could not be identified. No priorities were changed.")
    return true
  if edit.fileCount != (if offline: ts.filePriorities.len else: ts.fileInfo.len):
    showNotice("The file list changed. No priorities were changed.")
    return true
  var batch: seq[string]
  let many = edit.fileIndex < 0
  if many: batch = newSeq[string](edit.before.len)
  for i, value in edit.before:
    let index = if many: i else: edit.fileIndex
    if ts[].fileCode(index) != edit.after[i]:
      showNotice("This priority has already changed.")
      return true
    if many: batch[i] = FileLevels[ord(value)]
  commitFileEdit(ts[], edit.fileIndex, FileLevels[ord(edit.before[0])], move batch,
                 remember = false, fileRows = fileRows)

proc rememberRemoval(ts: TorrentState) =
  # A later stop may finish first, or a queue move may overtake this stop.
  # Bind the insertion point now. Prefer stable IDs to a position that can
  # change as rows disappear. The bounded history already remaps these IDs.
  let edit = LibraryEdit(kind: editRemove, target: ts.id,
    wasPaused: ts.paused or ts.volumePending or ts.status in {tsPaused, tsWaiting, tsError} or
      (ts.pausePending and not ts.queueAfterPause))
  if ts.policy.position > 0:
    for row in gTorrents:
      if not row.removalPending and row.policy.position < ts.policy.position:
        edit.order.add(row.id)
  rememberEdit(edit)

proc undoRemoval(edit: LibraryEdit): bool =
  let entry = parseJson(edit.before)
  let path = if entry.hasKey("seedTorrentPath"): entry["seedTorrentPath"].getStr else: entry{"path"}.getStr
  let key = entry{"infoHash"}.getStr
  let aliases: VerifiedAliases = (v1: entry{"hashV1"}.getStr, v2: entry{"hashV2"}.getStr)
  if findExistingTorrentIdx(path, key, aliases) >= 0:
    showNotice("Already in the library. Your current transfer is unchanged.")
    return true
  let needsCache = edit.metadata != nil and edit.metadata.info.len > 0 and entry{"magnetUri"}.getStr.len > 0
  let wantsResume = not entry{"paused"}.getBool(true)
  if needsCache or wantsResume:
    ensureEventLoop()
    if gRuntime.workerError.len > 0 or gShutdownComplete.load(moAcquire):
      showNotice("The transfer service is unavailable. Try undo again when it recovers.")
      return false
  if not restoreTorrentEntry(entry, restoring = true):
    showNotice("Could not restore that transfer. Your library is unchanged.")
    return false
  let ts = addr gTorrents[^1]
  if edit.pauseReset: ts.policy.resumedDuringPause = 0
  # Retain exact hash, UUID and original selection, but never resurrect the
  # old client ID, in-flight work, or a stale location/peer snapshot.
  var position = 0
  for id in edit.order:
    let prior = findTorrentById(id)
    if prior != nil and not prior.removalPending:
      position = max(position, prior.policy.position + 1)
  ts.policy.position = gTorrents.high
  if needsCache:
    # A full mailbox must leave the undo entry intact for a retry.
    if not enqueueCommand(BridgeCommand(kind: cmdUndoCache, intParam: ts.id,
        expectedHash: key, undoCache: edit.metadata)):
      forgetTorrent(gTorrents.high)
      return false
  for i in 0 ..< gTorrents.high:
    if gTorrents[i].policy.position >= position: inc gTorrents[i].policy.position
  ts.policy.position = position
  if wantsResume and (driveBlocked(ts[]) or ts.volumePending):
    ts.paused = true
    ts.status = tsPaused
  gRuntime.edits.remapEdits(edit.target, ts.id)
  gSelectedTorrentId = ts.id
  gSelectedTorrentIdAtomic.store(ts.id, moRelease)
  gDetailTab = 0
  gVisibleDetails.store(0, moRelease)
  reconcileQueue()
  if not needsCache: requestPausedMetadata()
  markDirty(dmSelection or dmDetails or dmTorrents or dmStatus)
  saveSession()
  showNotice("Transfer restored")
  true

proc undoLibraryEdit(value: string, fileRows: ptr seq[int] = nil) =
  let edit = gRuntime.edits.latest
  if edit == nil or $edit.serial != value or gRuntime.shuttingDown: return
  let done = case edit.kind
    of editQueue, editPriority: undoQueue(edit)
    of editFiles: undoFiles(edit, fileRows)
    of editRemove: undoRemoval(edit)
  if done:
    gRuntime.edits.dropEdit(gRuntime.edits.stack.high)
  else:
    # Re-arm a native Undo action consumed by a transient busy response.
    inc gRuntime.edits.serial
    edit.serial = gRuntime.edits.serial
  markDirty(dmLibraryState)
