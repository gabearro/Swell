## Included by bridge.nim. A preparation is a write barrier, never a request
## to unmount the filesystem. Only the UI owns the operation and its reports.
## The reactor checks the barrier again after resolving filesystem aliases.
type
  DriveBarrier = object
    root, volume: string
  DriveReview = object
    queue: seq[int]
    candidates: seq[string]
    priorities: seq[string]
    cursor, checked, skipped, changed, missing, moved: int
    current, sourceGeneration: int
    source, hash: string
    issues: seq[JsonNode]
    running, cancelling: bool
  DriveManagement = object
    barrier: DriveBarrier
    phase, message, remountFrom, remountTo, remountId: string
    waiting: int
    prior: HashSet[int]
    task: DriveTask
    generation, ticket, reviewTicket: int
    review: DriveReview
    report: string
    publish: bool

var
  gDrives: DriveManagement
  gDriveGuard: DriveBarrier
  gDriveHeld: Atomic[bool]
  gDriveLock: Lock
  gReviewCancelled: Atomic[bool]
initLock(gDriveLock)

proc driveRoot(path: string): string =
  if not path.startsWith("/Volumes/"): return
  let sep = path.find('/', "/Volumes/".len)
  let root = if sep < 0: path else: path[0 ..< sep]
  if root.len > "/Volumes/".len and root notin ["/Volumes/.", "/Volumes/.."] and '\0' notin root:
    result = root

proc driveId(value: string): string =
  let clean = value.replace("-", "").toUpperAscii()
  if clean.len == 32 and clean.allCharsInSet(HexDigits) and clean != repeat('0', 32):
    return clean

func matchesDriveId(value, expected: string): bool =
  # expected was validated by readDrive. Avoid allocating normalized UUIDs
  # for every library row each time we poll a draining client.
  if expected.len != 32 or value.len < 32: return false
  if value == expected: return true
  var at = 0
  for c in value:
    if c == '-': continue
    if at == expected.len or c.toUpperAscii != expected[at]: return false
    inc at
  at == expected.len

func insideDrive(path, root: string): bool {.inline.} =
  path.startsWith(root) and (path.len == root.len or path[root.len] == '/')

proc onDrive(barrier: DriveBarrier, path, volume: string): bool =
  if barrier.root.len == 0: return
  if matchesDriveId(volume, barrier.volume): return true
  if path.len == 0: return false
  # The bridge normally supplies a canonical absolute path. Still resolve
  # legacy paths, duplicate separators and dot components before checking.
  if path[0] == '/':
    for i in 1 ..< path.len:
      if path[i-1] == '/' and path[i] in {'.', '/'}:
        return insideDrive(path.normalizedPath, barrier.root)
    return insideDrive(path, barrier.root)
  insideDrive(path.expandTilde.normalizedPath, barrier.root)

proc driveBlocked(path: string, volume: string): bool {.gcsafe.} =
  if not gDriveHeld.load(moAcquire): return false
  var barrier: DriveBarrier
  {.cast(gcsafe).}:
    withLock gDriveLock: barrier = gDriveGuard
  barrier.onDrive(path, volume)

proc setBarrier(next: DriveBarrier) =
  withLock gDriveLock: gDriveGuard = next
  gDriveHeld.store(next.root.len > 0, moRelease)
  gDrives.barrier = next

proc resetDrives() =
  if gDriveHeld.load(moAcquire): setBarrier(DriveBarrier())
  gDrives = default(DriveManagement)
  gReviewCancelled.store(false, moRelease)

proc rebaseDrivePath(path, root, target: string): string =
  if root.len == 0 or root != driveRoot(root) or target.len == 0 or
      target != driveRoot(target) or path.len == 0: return
  let file = path.expandTilde.normalizedPath
  if file == root: return target
  if file.startsWith(root & "/"): return target & file[root.len .. ^1]

proc remountedTorrentPath(ts: TorrentState, destination: string): string =
  # The worker loads this candidate only with the original metadata hash.
  rebaseDrivePath(ts.torrentFilePath, driveRoot(ts.downloadDir), driveRoot(destination))

proc changedDrives() =
  gDrives.report = ""
  gDrives.publish = true
  markDirty(dmStatus)

proc driveReportJson(): string =
  if gDrives.report.len == 0:
    let review {.cursor.} = gDrives.review
    gDrives.report = $(%*{
      "root": gDrives.barrier.root, "phase": gDrives.phase, "message": gDrives.message,
      "ticket": gDrives.ticket, "generation": gDrives.generation,
      "reviewTicket": gDrives.reviewTicket,
      "waiting": gDrives.waiting, "remounting": gDrives.remountTo,
      "running": review.running, "cancelling": review.cancelling,
      "total": review.queue.len, "checked": review.checked, "skipped": review.skipped,
      "missing": review.missing, "changed": review.changed, "moved": review.moved,
      "issues": review.issues
    })
  gDrives.report

proc cancelReview(): bool {.gcsafe.} =
  gReviewCancelled.load(moAcquire) or copyCancelled()

proc checkDriveFiles(cmd: BridgeCommand, meta: ref TorrentMetainfo,
                     folder: string, alternate: bool): tuple[kind, detail: string] {.gcsafe.} =
  let task = cmd.driveTask
  let resolved = inspectDestination(folder)
  if driveBlocked(resolved.parent, resolved.volumeId):
    return ("skipped", "The drive is being prepared for ejection.")
  if not alternate and task.volume.len > 0 and resolved.volumeId != task.volume:
    return ("skipped", "Reconnect the original drive.")
  if alternate and (resolved.parent != folder or resolved.volumeId != task.volume):
    return ("skipped", "The candidate belongs to a different drive.")
  let info {.cursor.} = meta.info
  let previous = unpackVerifiedPieces(cmd.verifiedSnapshot, info.pieceCount)
  let missing = missingPayload(resolved.parent, info, task.originalFile, cmd.priorities,
                               task.whole or task.completeSelection, previous, cancelReview)
  if missing.len > 0: return ("missing", "Missing file or folder — " & missing)
  when declared(inspectStoredPieces):
    let root = resolved.parent / info.name
    let storage = when declared(SeedSourceKind):
                    newStorageManager(info, root, resolved.volumeId, cmd.config.seedSource)
                  else:
                    newStorageManager(info, root, resolved.volumeId)
    let pieces = storage.inspectStoredPieces(cancelReview)
    if cancelReview() or pieces.len != info.pieceCount:
      return ("skipped", "Verification was interrupted.")
    var count = 0
    var required = 0
    for i, valid in pieces:
      if valid: inc count
      if task.whole or (i < previous.len and previous[i] in verifiedCells):
        inc required
        if not valid: return ("changed", "Piece " & $(i + 1) & " no longer matches the torrent.")
    if count < task.verified: return ("changed", "Fewer pieces match the saved transfer.")
    if task.completeSelection and not task.whole:
      var states = newString(pieces.len)
      for i, valid in pieces: states[i] = if valid: '3' else: '0'
      let files = verifiedFileProgress(info, states)
      for i, file in info.files:
        if i < cmd.priorities.len and cmd.priorities[i] == "skip": continue
        if files[i] < 1: return ("changed", "File contents changed — " & file.path)
    elif count == 0 or (required < task.verified and count < info.pieceCount):
      return ("skipped", "No complete saved piece map. Recheck the transfer first.")
    return ("checked", "")
  else:
    return ("skipped", "This engine cannot verify files without modifying them.")

proc auditDriveTask(cmd: BridgeCommand, reply: var UiEvent) {.gcsafe.} =
  reply.text2 = "skipped"
  var meta: ref TorrentMetainfo
  if cmd.magnetSource.len > 0:
    let magnet = parseSourceMagnet(cmd.magnetSource)
    meta = loadSourceMagnet(magnet, cmd.indexExclusions)
    if meta == nil:
      reply.text = "Cached torrent metadata is unavailable."
      return
  else:
    if not fileExists(cmd.text):
      reply.text = "The original torrent file is missing."
      reply.text2 = "missing"
      return
    new(meta)
    meta[] = loadMetainfo(cmd.text, cmd.expectedHash, cmd.indexExclusions)
  if cmpIgnoreCase(meta.info.magnetCacheKey, cmd.expectedHash) != 0:
    reply.text = "The source no longer matches the transfer."
    reply.text2 = "changed"
    return
  let task = cmd.driveTask
  # Only an established download counts as missing. A newly added paused
  # torrent may legitimately have no payload directory or files yet.
  if task.verified == 0 and not task.whole and not task.completeSelection:
    reply.text = "No previously verified data to compare."
    return
  let status = checkDriveFiles(cmd, meta, task.path, false)
  reply.text = status.detail
  reply.text2 = status.kind
  if status.kind != "missing": return
  # Search only a bounded set of known, same-drive library folders. No
  # recursive disk or Spotlight search. A name match is never sufficient.
  for other in task.candidates:
    if cancelReview(): return
    if other == task.path or driveRoot(other) != driveRoot(task.path) or
        not (dirExists(other / meta.info.name) or (task.originalFile and fileExists(other / meta.info.name))):
      continue
    try:
      if checkDriveFiles(cmd, meta, other, true).kind == "checked":
        reply.text = "Matching files found in another download folder."
        reply.text2 = "moved"
        reply.downloadDir = other
        return
    except CatchableError: discard

proc inspectDriveTask(cmd: BridgeCommand): UiEvent {.gcsafe.} =
  result = UiEvent(kind: uiVolumeChecked, torrentId: DriveTaskId)
  let task = cmd.driveTask
  try:
    if task == nil: raise newException(ValueError, "The drive request expired.")
    case task.kind
    of dtPrepare, dtRemount:
      if task.kind == dtPrepare:
        if cmd.commit.revision == 0:
          raise newException(IOError, "The library could not be saved.")
        let issue = flushSessionSave(cmd.commit)
        if issue.len > 0: raise newException(IOError, issue)
      let actual = inspectDestination(task.path)
      if actual.parent != task.path or actual.volumeId != task.volume or
          (task.kind == dtRemount and actual.volumeId.len == 0):
        raise newException(IOError, "The drive identity changed. Reconnect the original drive.")
      result.volumeId = actual.volumeId
      result.downloadDir = actual.parent
    of dtAudit:
      auditDriveTask(cmd, result)
  except CatchableError as err:
    if task != nil and task.kind == dtAudit:
      # Preserve enough detail for a remedy without persisting paths,
      # tracker credentials or raw parser diagnostics in activity history.
      let reason = err.msg
      if "File size changed" in reason or ".torrent file has changed" in reason or
          "larger than the torrent" in reason or
          "does not match the torrent" in reason or "original file changed" in reason:
        result.text2 = "changed"
        result.text = "File size or contents no longer match the torrent."
      else:
        result.text2 = "skipped"
        result.text = "Check access to the drive, files and original torrent."
    else:
      result.text = err.msg

proc librarySelection(raw: string): HashSet[int]

proc submitDriveTask(task: DriveTask, cmd: var BridgeCommand): bool =
  inc gDrives.generation
  cmd.kind = cmdReadVolume
  cmd.intParam = DriveTaskId
  cmd.driveTask = task
  cmd.metadataGeneration = gDrives.generation
  cmd.indexExclusions = gRuntime.indexExclusions
  if not enqueueCommand(move cmd): return false
  gDrives.task = task
  true

proc recordDriveIssue(review: var DriveReview, id: int, kind, message: string, parent = "") =
  case kind
  of "checked": inc review.checked
  of "missing": inc review.missing
  of "moved": inc review.moved
  of "changed": inc review.changed
  else: inc review.skipped
  if kind != "checked":
    # Do not let a long list of active or unopened torrents hide files
    # needing attention. Keep reports small enough for quick UI updates.
    let issue = %*{"id": id, "kind": kind, "detail": message, "parent": parent}
    if review.issues.len < 100:
      review.issues.add(issue)
    elif kind in ["changed", "moved", "missing"]:
      for i in countdown(review.issues.high, 0):
        if review.issues[i]{"kind"}.getStr == "skipped":
          review.issues[i] = issue
          break
  changedDrives()

proc reviewOwner(review: DriveReview): ptr TorrentState =
  let ts = findTorrentById(review.current)
  if ts == nil or ts.clientActive or ts.openingSource or ts.location != nil or
      ts.removalPending or ts.pausePending or ts.recheckPending or ts.volumePending or
      ts.downloadDir != review.source or ts.infoHash != review.hash or
      ts.metadataGeneration != review.sourceGeneration: return nil
  ts

proc serviceReview() =
  template review: untyped = gDrives.review
  if not review.running: return
  if gDrives.task != nil:
    # Don't keep hashing a large file behind a new download or move. Only
    # one audit worker is outstanding. It must reply before we reset this
    # signal for the next transfer. Compare large priority arrays once, on
    # completion, instead of visiting every file on every UI poll.
    if gDrives.task.kind == dtAudit and review.reviewOwner == nil:
      gReviewCancelled.store(true, moRelease)
    return
  if review.cancelling or review.cursor >= review.queue.len:
    review.running = false
    review.cancelling = false
    changedDrives()
    return
  # Skip at most 64 rows per poll. Exactly one worker may hash a payload.
  for _ in 0 ..< 64:
    if review.cursor >= review.queue.len: break
    let id = review.queue[review.cursor]
    let ts = findTorrentById(id)
    if ts != nil and ts.pausePending and ts.location == nil and not ts.removalPending: return
    inc review.cursor
    if ts == nil or ts.removalPending or ts.location != nil or ts.volumePending or
        ts.pausePending or ts.clientActive or ts.openingSource or ts.recheckPending:
      review.recordDriveIssue(id, "skipped", "Pause the transfer and check again.")
      continue
    if ts.infoHash.len notin [40, 64] or ts.downloadDir.len == 0:
      review.recordDriveIssue(id, "skipped", "Open the torrent to load verified metadata.")
      continue
    if driveBlocked(ts[]):
      review.recordDriveIssue(id, "skipped", "The drive is being prepared for ejection.")
      continue
    var cmd = startCommand(ts[])
    cmd.text = ts.torrentFilePath
    cmd.magnetSource = ts.magnetUri
    cmd.verifiedSnapshot = if ts.pieceMapData.len > 0: packVerifiedPieces(ts.pieceMapData)
                           else: ts.verifiedSnapshot
    let task = DriveTask(kind: dtAudit, path: cmd.config.downloadDir.normalizedPath,
      volume: ts.volumeId, candidates: review.candidates, verified: ts.verifiedPieces,
      whole: ts.progress >= 1 or ts.seedSource.len > 0, originalFile: ts.seedSource == "file",
      completeSelection: ts[].selectionFinished)
    review.current = id
    review.source = ts.downloadDir
    review.hash = ts.infoHash
    review.sourceGeneration = ts.metadataGeneration
    review.priorities = ts.filePriorities
    gReviewCancelled.store(false, moRelease)
    if not submitDriveTask(task, cmd):
      dec review.cursor
      review.current = -1
    return

proc startReview(raw: string, pauseActive: bool) =
  if gDrives.review.running or gDrives.task != nil or gDrives.phase in ["draining", "saving"]:
    raise newException(ValueError, "Wait for the current drive operation to finish.")
  let ids = if raw.len == 0: initHashSet[int]() else: librarySelection(raw)
  if raw.len > 0 and ids.len == 0: return
  var review = DriveReview(running: true, current: -1)
  proc consider(path: string) =
    if review.candidates.len >= 32 or path.len == 0 or path in review.candidates: return
    let folder = path.expandTilde.normalizedPath
    if folder.isAbsolute and folder notin review.candidates: review.candidates.add(folder)
  consider(gDownloadDir)
  consider(gRuntime.incompleteDir)
  consider(gRuntime.completedDir)
  var stops: seq[int]
  for ts in gTorrents:
    if raw.len == 0 or ts.id in ids:
      review.queue.add(ts.id)
      if pauseActive and ts.clientActive and ts.location == nil and not ts.pausePending and
          not ts.removalPending:
        stops.add(ts.id)
    consider(ts.downloadDir)
  if review.queue.len == 0: return
  ensureEventLoop()
  if stops.len > 0 and not queuePause(stops): return
  if pauseActive:
    for ts in gTorrents.mitems:
      if raw.len > 0 and ts.id notin ids: continue
      if ts.location != nil or ts.removalPending: continue
      if ts.pausePending:
        ts.queueAfterPause = false
        ts.waitForVolume = false
      elif not ts.clientActive and ts.status in {tsWaiting, tsQueued}:
        ts.status = tsPaused
        ts.paused = true
        ts.waitForVolume = false
    markDirty(dmTorrents)
    saveSession()
  gReviewCancelled.store(false, moRelease)
  inc gDrives.reviewTicket
  gDrives.review = move review
  changedDrives()
  serviceReview()

proc validDriveRoot(root: string) =
  if root.len == 0 or root != driveRoot(root) or root.normalizedPath != root:
    raise newException(ValueError, "Choose a mounted external drive.")

proc readDrive(raw: string): DriveBarrier =
  if raw.len > 8192: raise newException(ValueError, "Choose a mounted drive.")
  let options = parseJson(raw)
  result.root = options{"path"}.getStr
  validDriveRoot(result.root)
  let id = options{"volume"}.getStr
  result.volume = driveId(id)
  if id.len > 0 and result.volume.len == 0:
    raise newException(ValueError, "Check the selected drive’s identity.")

proc requestRelinks(ids: HashSet[int], parent: string, fromRoot = "", toRoot = "", volume = "") =
  if ids.len == 0: return
  if fromRoot.len == 0 and folderSyntaxProblem(parent).len > 0:
    raise newException(ValueError, "Choose the parent folder of the existing files.")
  var stops: seq[int]
  var changes: seq[tuple[id: int, path: string]]
  var targets: HashSet[string]
  for ts in gTorrents:
    if ts.id notin ids: continue
    if ts.infoHash.len notin [40, 64] or ts.location != nil or ts.pausePending or
        ts.volumePending or ts.removalPending or ts.recheckPending:
      raise newException(ValueError, "Wait for metadata and pending transfers before relinking.")
    let path = if fromRoot.len > 0:
                 rebaseDrivePath(ts.downloadDir, fromRoot, toRoot)
               else: parent.expandTilde.normalizedPath
    if path.len == 0 or ts.name.len == 0 or ts.name in [".", ".."] or '/' in ts.name:
      raise newException(ValueError, "Check the file locations before relinking.")
    let target = path / ts.name
    let key = when defined(macosx) and declared(payloadPathKey):
                payloadPathKey(target, ignoreCase = true)
              else: target.toLowerAscii
    if targets.containsOrIncl(key):
      raise newException(ValueError, "Two transfers would use the same folder. Relink them separately.")
    changes.add((ts.id, path))
  for change in changes:
    requestLocationChange(change.id, LocationRequest(hasChoice: true, target: change.path,
      relinkExisting: true, targetVolume: volume))
    let ts = findTorrentById(change.id)
    if ts != nil and ts.location != nil and ts.location.pending != nil and ts.clientActive:
      stops.add(change.id)
  if stops.len > 0: discard queuePause(stops)

proc applyRemount(root, target, volume: string) =
  if target.len == 0 or volume.len == 0 or volume != gDrives.remountId or
      target != gDrives.remountTo or driveBlocked(target, volume):
    raise newException(ValueError, "The original drive could not be confirmed.")
  if gRuntime.sessionWriteBlocked or gRuntime.sessionSaveError.len > 0:
    raise newException(ValueError, "Resolve the library save error before reconnecting a drive.")
  if gShowSettings or gShowAddTorrent or gRuntime.folderDraft != nil:
    raise newException(ValueError, "Finish editing download folders before reconnecting this drive.")
  var ids: HashSet[int]
  for ts in gTorrents:
    if ts.location != nil or ts.clientActive or ts.removalPending or ts.pausePending or
        ts.volumePending or ts.recheckPending: continue
    if matchesDriveId(ts.volumeId, volume) and driveRoot(ts.downloadDir) == root and
        ts.infoHash.len in [40, 64]:
      ids.incl(ts.id)
  requestRelinks(ids, "", root, target, volume)
  # A captured route belongs to its own volume. Never use the current
  # location as evidence for a different, completed download destination.
  var changed = false
  template updateFolder(folder: untyped, id: string) =
    if matchesDriveId(id, volume):
      let next = rebaseDrivePath(folder, root, target)
      if next.len > 0:
        folder = next
        changed = true
  updateFolder(gDownloadDir, gRuntime.defaultVolumeId)
  updateFolder(gRuntime.incompleteDir, gRuntime.incompleteVolumeId)
  updateFolder(gRuntime.completedDir, gRuntime.completedVolumeId)
  if changed: markDirty(dmSettings)
  for ts in gTorrents.mitems:
    if ts.completion != nil and (ts.location == nil or ts.id in ids):
      updateFolder(ts.completion.target, ts.completion.volumeId)
  if changed:
    markDirty(dmTorrents)
    saveSession()
  if ids.len == 0 and not changed:
    raise newException(ValueError, "No inactive transfers match the original drive.")

proc startRemount(raw: string) =
  if gDrives.task != nil or gDrives.review.running or gDrives.phase in ["draining", "saving"]:
    raise newException(ValueError, "Wait for the current drive operation to finish.")
  let prior = readDrive(raw)
  let path = parseJson(raw){"to"}.getStr
  validDriveRoot(path)
  if path == prior.root or prior.volume.len == 0 or driveBlocked(path, prior.volume):
    raise newException(ValueError, "Check the original drive’s identity.")
  ensureEventLoop()
  var cmd: BridgeCommand
  if submitDriveTask(DriveTask(kind: dtRemount, path: path, volume: prior.volume), cmd):
    gDrives.remountFrom = prior.root
    gDrives.remountTo = path
    gDrives.remountId = prior.volume
    changedDrives()

proc driveFailure(message: string) =
  gDrives.phase = "failed"
  gDrives.message = message
  changedDrives()

proc drainDrive() =
  let barrier = gDrives.barrier
  var waiting = 0
  var stops: seq[int]
  var changed = false
  for ts in gTorrents.mitems:
    let affected = barrier.onDrive(ts.downloadDir, ts.volumeId) or
      (ts.completion != nil and barrier.onDrive(ts.completion.target, ts.completion.volumeId)) or
      (ts.location != nil and barrier.onDrive(ts.location.target, ""))
    if not affected:
      # An admitted worker may still be resolving an alias to this drive.
      if ts.id in gDrives.prior and (ts.openingSource or ts.location != nil):
        inc waiting
      continue
    if ts.removalPending:
      inc waiting
      continue
    if ts.completion != nil and ts.completion.due:
      ts.completion.due = false
      changed = true
    if ts.location != nil:
      if ts.location.resume: changed = true
      ts.location.resume = false
      if ts.location.pending != nil:
        # The waiting queue only retains stable IDs. Its later admission
        # skips requests dropped before a worker obtained a copy slot.
        ts.releaseRemountedSource()
        ts.location = nil
        changed = true
      else:
        inc waiting
        continue
    if ts.pausePending:
      if ts.queueAfterPause or ts.waitForVolume: changed = true
      ts.queueAfterPause = false
      ts.waitForVolume = false
      inc waiting
      continue
    if ts.clientActive or ts.openingSource:
      stops.add(ts.id)
      inc waiting
      continue
    if ts.volumePending: inc waiting
    if ts.status != tsPaused or not ts.paused:
      ts.paused = true
      ts.status = tsPaused
      ts.waitForVolume = false
      ts.queueAfterPause = false
      ts.lastSeedTick = 0
      changed = true
  if stops.len > 0 and queuePause(stops): changed = true
  if changed:
    markDirty(dmTorrents)
    reconcileQueue()
    # The final revision below already includes all changed rows. Avoid
    # serializing a second complete library if no worker remains to drain.
    if waiting > 0 or gDrives.task != nil: saveSession()
  if waiting != gDrives.waiting:
    gDrives.waiting = waiting
    changedDrives()
  if waiting > 0 or gDrives.task != nil: return
  # stopTransfer acknowledges only after the client has drained its disk jobs
  # and closed storage with a resume checkpoint. The final session revision
  # must include all those acknowledgements and reach disk before success.
  var cmd = BridgeCommand(commit: queueSessionSave())
  if cmd.commit.revision == 0:
    driveFailure("Swell could not save the library. Keep the drive connected.")
  elif submitDriveTask(DriveTask(kind: dtPrepare, path: barrier.root, volume: barrier.volume,
                                 requiredRevision: cmd.commit.revision), cmd):
    gDrives.phase = "saving"
    changedDrives()
  else:
    driveFailure("The transfer service is busy. Keep the drive connected and retry.")

proc startPreparation(target: DriveBarrier) =
  if gDrives.barrier.root.len > 0 or gDrives.remountTo.len > 0:
    raise newException(ValueError, "Finish the current drive operation first.")
  if gRuntime.sessionWriteBlocked:
    raise newException(ValueError, "Resolve the library save error before ejecting a drive.")
  ensureEventLoop()
  if gDrives.review.running:
    gReviewCancelled.store(true, moRelease)
    gDrives.review.cancelling = true
  inc gDrives.ticket
  setBarrier(target)
  gDrives.phase = "draining"
  gDrives.message = ""
  gDrives.prior.clear()
  for ts in gTorrents:
    if ts.openingSource or (ts.location != nil and ts.location.pending == nil):
      gDrives.prior.incl(ts.id)
  changedDrives()
  drainDrive()

proc releaseDrive(root: string, ticket: int) =
  if root.len == 0 or root != gDrives.barrier.root or ticket != gDrives.ticket: return
  setBarrier(DriveBarrier())
  gDrives.prior.clear()
  gDrives.phase = ""
  gDrives.waiting = 0
  gDrives.message = ""
  if gDrives.task != nil and gDrives.task.kind == dtPrepare:
    inc gDrives.generation
    gDrives.task = nil
  # Preparation is an explicit pause. Only a later Resume may start a
  # transfer, even when a cancelled Finder eject leaves the volume mounted.
  changedDrives()

proc finishDriveTask(evt: UiEvent) =
  if gRuntime.shuttingDown or gDrives.task == nil or evt.metadataGeneration != gDrives.generation: return
  let task = move gDrives.task
  case task.kind
  of dtPrepare:
    if evt.text.len > 0:
      driveFailure(evt.text)
    elif evt.downloadDir != gDrives.barrier.root or evt.volumeId != gDrives.barrier.volume:
      driveFailure("The drive changed. Keep it connected and check again.")
    elif task.requiredRevision == 0 or gSavedRevision.load(moAcquire) < task.requiredRevision:
      driveFailure("The library save could not be confirmed. Keep the drive connected.")
    else:
      gDrives.phase = "ready"
      gDrives.prior.clear()
      changedDrives()
      showNotice("Transfers paused and library saved. Eject the drive in Finder.")
  of dtRemount:
    try:
      if evt.text.len > 0: raise newException(ValueError, evt.text)
      applyRemount(gDrives.remountFrom, evt.downloadDir, evt.volumeId)
    except CatchableError as err:
      showNotice("Could not reconnect the drive. " & err.msg)
    gDrives.remountTo = ""
    gDrives.remountFrom = ""
    gDrives.remountId = ""
    changedDrives()
  of dtAudit:
    template review: untyped = gDrives.review
    let ts = review.reviewOwner
    if not review.cancelling:
      if ts == nil or gReviewCancelled.load(moAcquire) or ts.filePriorities != review.priorities:
        review.recordDriveIssue(review.current, "skipped", "The transfer changed during verification.")
      else:
        review.recordDriveIssue(review.current, evt.text2, evt.text, evt.downloadDir)
    review.current = -1
    review.priorities = @[]

proc serviceDrives() =
  if gRuntime.shuttingDown: return
  if gRuntime.workerError.len > 0:
    if gDrives.phase in ["draining", "saving"]: driveFailure(gRuntime.workerError)
    if gDrives.task != nil or gDrives.review.running:
      gDrives.task = nil
      gDrives.remountTo = ""
      gDrives.review.running = false
      changedDrives()
    return
  if gDrives.review.running: serviceReview()
  if gDrives.phase == "draining": drainDrive()

proc handleDriveAction(raw, operation, value: string): bool =
  if not operation.startsWith("drive-"): return false
  if gRuntime.shuttingDown: return true
  case operation
  of "drive-prepare": startPreparation(readDrive(value))
  of "drive-release":
    let data = parseJson(value)
    releaseDrive(data{"path"}.getStr, data{"ticket"}.getInt(-1))
  of "drive-lost":
    let data = parseJson(value)
    if gDrives.task != nil and gDrives.task.kind == dtRemount and
        data{"path"}.getStr == gDrives.remountTo and data{"ticket"}.getInt(-1) == gDrives.generation:
      inc gDrives.generation
      gDrives.task = nil
      gDrives.remountFrom = ""
      gDrives.remountTo = ""
      gDrives.remountId = ""
      changedDrives()
  of "drive-remount": startRemount(value)
  of "drive-relink":
    if raw.len > 0:
      let ids = librarySelection(raw)
      if ids.len != raw.count(',') + 1:
        raise newException(ValueError, "The selection changed. Review the files again.")
      requestRelinks(ids, value)
  of "drive-check": startReview(raw, value == "pause")
  of "drive-cancel":
    # A click can be delivered after a previous review has finished and a
    # new one has started. A worker generation would change on every row.
    if gDrives.review.running and value == $gDrives.reviewTicket:
      gReviewCancelled.store(true, moRelease)
      gDrives.review.cancelling = true
      changedDrives()
  of "drive-clear":
    if not gDrives.review.running and value == $gDrives.reviewTicket:
      gDrives.review = DriveReview()
      changedDrives()
  else: return false
  true
