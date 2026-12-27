## Included by bridge.nim. A route is captured once for each new torrent.
## No polling, filesystem probes or allocation per idle transfer.
proc requestLocationChange(id: int, request: LocationRequest)
proc ensureEventLoop()
proc cancelSeedCheck(ts: var TorrentState): bool

proc sameParent(a, b: string): bool =
  a.len > 0 and b.len > 0 and a.expandTilde.normalizedPath == b.expandTilde.normalizedPath

proc automaticFolders(): bool =
  gRuntime.incompleteDir.len > 0 or gRuntime.completedDir.len > 0

proc folderRoute(): FolderCheck =
  result = FolderCheck(working: gDownloadDir, completed: gDownloadDir,
    workingVolume: gRuntime.defaultVolumeId, completedVolume: gRuntime.defaultVolumeId)
  if gRuntime.incompleteDir.len > 0:
    result.working = gRuntime.incompleteDir
    result.workingVolume = gRuntime.incompleteVolumeId
  if gRuntime.completedDir.len > 0:
    result.completed = gRuntime.completedDir
    result.completedVolume = gRuntime.completedVolumeId

proc unpinnedDrive(path, volume: string): bool =
  when defined(macosx):
    return volume.len == 0 and path.expandTilde.normalizedPath.startsWith("/Volumes/")
  else:
    return false

proc downloadRoute(folder, seedSource: string): tuple[working, workingVolume, issue: string,
                                                     completion: CompletionMove] =
  result.working = folder
  if not automaticFolders() or seedSource.len > 0 or not sameParent(folder, gDownloadDir): return
  let route = folderRoute()
  if folderSyntaxProblem(route.working).len > 0 or folderSyntaxProblem(route.completed).len > 0 or
      sameParent(route.working, route.completed) or
      unpinnedDrive(route.working, route.workingVolume) or
      unpinnedDrive(route.completed, route.completedVolume):
    result.issue = "Check your incomplete and completed download folders in Settings."
    return
  result.working = route.working
  result.workingVolume = route.workingVolume
  if driveBlocked(route.completed, route.completedVolume):
    result.issue = "The completed download drive is being prepared for ejection."
    return
  result.completion = CompletionMove(target: route.completed.expandTilde.normalizedPath,
                                     volumeId: route.completedVolume)

proc checkCompletionFolders(draft: FolderCheck): FolderCheck {.gcsafe.} =
  ## Run only for a changed route on a blocking worker. In particular a
  ## disconnected drive never prevents an unrelated bandwidth settings edit.
  proc check(path, expected, label: string): tuple[parent, volumeId: string] =
    result = inspectDestination(path)
    if not dirExists(result.parent):
      raise newException(ValueError, "Choose an existing folder for " & label & ".")
    if (expected.len > 0 and result.volumeId != expected) or
        unpinnedDrive(result.parent, result.volumeId):
      raise newException(ValueError, "Cannot confirm the original drive for " & label & ".")
  let source = check(draft.working, draft.workingVolume, "incomplete downloads")
  let target = check(draft.completed, draft.completedVolume, "completed downloads")
  if source.parent == target.parent or getFileInfo(source.parent).id == getFileInfo(target.parent).id:
    raise newException(ValueError, "Choose different folders for incomplete and completed downloads.")
  result = FolderCheck(working: source.parent, completed: target.parent,
    workingVolume: source.volumeId, completedVolume: target.volumeId)

type LibraryPreferences = object
  queue, indexing: bool
  checks: int
  seeds: SeedingDefaults
  bandwidth: BandwidthChoices

proc currentPreferences(): LibraryPreferences =
  LibraryPreferences(queue: gRuntime.automaticQueue, indexing: gRuntime.indexEnabled,
                     checks: gRuntime.indexChecksPerMinute, seeds: gRuntime.seedingDefaults,
                     bandwidth: gRuntime.bandwidthChoices)

proc installPreferences(value: LibraryPreferences) =
  gRuntime.automaticQueue = value.queue
  gRuntime.indexEnabled = value.indexing
  gRuntime.indexChecksPerMinute = value.checks
  gRuntime.seedingDefaults = value.seeds
  gRuntime.bandwidthChoices = value.bandwidth

proc editedPreferences(edits: JsonNode, keepProfile: bool): LibraryPreferences =
  ## Only changed keys travel with Save. In particular a folder check must
  ## not restore an expired timer, start a paused index or reset a profile.
  result = currentPreferences()
  if edits == nil: return
  if edits.kind != JObject: raise newException(ValueError, "Check your library settings.")
  for key, value in edits:
    case key
    of "automaticQueue":
      if value.kind != JBool: raise newException(ValueError, "Choose a queue setting.")
      result.queue = value.getBool
    of "seedingDefaults": result.seeds = parseSeedingDefaults(value)
    of "indexEnabled":
      if value.kind != JBool: raise newException(ValueError, "Choose whether to index public swarms.")
      result.indexing = value.getBool
      if result.indexing and not gRuntime.indexEnabled:
        if not gDhtEnabled: raise newException(ValueError, "Turn on DHT in BitTorrent before starting the index.")
        if gRuntime.networkProfile.proxyKind != 0:
          raise newException(ValueError, "DHT indexing is unavailable with a TCP proxy.")
    of "indexChecks":
      if value.kind != JInt or value.getInt notin IndexCheckRates:
        raise newException(ValueError, "Choose a background check rate in Search.")
      result.checks = value.getInt
    of "profile":
      if not keepProfile: result.bandwidth.selectProfile(%*{"key": value})
    of "custom":
      if value.kind != JObject or not value.hasKey("download") or not value.hasKey("upload"):
        raise newException(ValueError, "Check the custom profile in Bandwidth.")
      if not keepProfile:
        result.bandwidth.selectProfile(%*{"key": "custom", "saveOnly": true,
          "download": value{"download"}, "upload": value{"upload"}})
    else: raise newException(ValueError, "Unrecognized library setting.")

proc applyDownloadSettings(committed: JsonNode, checked: FolderCheck = nil, keepProfile = false,
                           edits: JsonNode = nil) =
  # An admission can pin the default while a settings check is outstanding.
  gRuntime.defaultVolumeId = if sameParent(gDownloadDir, committed["downloadDir"].getStr):
                               jStr(committed, "volumeId", "")
                             else: ""
  if checked != nil:
    # Normalize optional paths to the actual mount. Changing a symlink after
    # Save must not redirect a later automatic move to a different drive.
    if gRuntime.incompleteDir.len > 0:
      gRuntime.incompleteDir = checked.working
      gRuntime.incompleteVolumeId = checked.workingVolume
    else:
      if not sameParent(gDownloadDir, checked.working): gDownloadDir = checked.working
      gRuntime.defaultVolumeId = checked.workingVolume
    if gRuntime.completedDir.len > 0:
      gRuntime.completedDir = checked.completed
      gRuntime.completedVolumeId = checked.completedVolume
    else:
      if not sameParent(gDownloadDir, checked.completed): gDownloadDir = checked.completed
      gRuntime.defaultVolumeId = checked.completedVolume
  if gRuntime.incompleteDir.len == 0: gRuntime.incompleteVolumeId = ""
  if gRuntime.completedDir.len == 0: gRuntime.completedVolumeId = ""
  ensureEventLoop()
  # Saving new base limits or a schedule deliberately returns to them.
  # An unrelated preference change leaves a live profile alone.
  let previous = currentPreferences()
  let previousSchedule = gRuntime.activeProfile
  gRuntime.activeProfile = currentProfile(gRuntime.schedules, now())
  if not keepProfile:
    let draft = settingsJson()
    for key in ["downloadBandwidth", "uploadBandwidth", "downloadBandwidthUnit",
                "uploadBandwidthUnit", "bandwidthPercent", "scheduleRules"]:
      if committed{key} != draft{key}:
        if key == "scheduleRules":
          # Round-tripping an unchanged Swift draft can reorder JSON keys.
          try:
            if parseSchedules(committed{key}.getStr) == gRuntime.schedules: continue
          except CatchableError: discard
        gRuntime.bandwidthChoices.automaticRates()
        break
  try:
    installPreferences(editedPreferences(edits, keepProfile))
  except ValueError as err:
    installPreferences(previous)
    gRuntime.activeProfile = previousSchedule
    restoreSettings(committed, fromDraft = true)
    gRuntime.settingsError = err.msg
    gShowSettings = true
    return
  # Commit one command for the entire draft, including limits and NAT.
  # A failed validation or a full mailbox must leave running clients alone.
  let accepted = if protocolChanges(committed, settingsJson()):
    enqueueNetworkChange(ConnectionTask(operation: "apply-protocols"))
  else:
    enqueueCommand(BridgeCommand(kind: cmdSaveSettings, config: configSnapshot(),
      incomingPeersEnabled: gRuntime.incomingPeersEnabled,
      portMappingEnabled: gRuntime.portMappingEnabled, pauseAfterDownload: gRuntime.pauseAfterDownload))
  if not accepted:
    installPreferences(previous)
    gRuntime.activeProfile = previousSchedule
    restoreSettings(committed, fromDraft = true)
    gRuntime.settingsError = gStatusText
    gShowSettings = true
    return
  gRuntime.settingsError = ""
  gShowSettings = false
  if checked != nil or edits != nil: markDirty(dmSettings)
  if previous.queue != gRuntime.automaticQueue: gRuntime.lastQueueService = -1
  showNotice("Settings saved")
  gRuntime.scheduleMinute = -1
  markDirty(dmSchedule)
  reconcileQueue()
  saveSession()

proc saveFolderSettings(committed: JsonNode, extra = "") =
  gRuntime.folderDraft = nil
  gDownloadDir = gDownloadDir.strip()
  let previous = committed["downloadDir"].getStr
  gRuntime.settingsError = validateSettings(previous)
  var edits: JsonNode
  if gRuntime.settingsError.len == 0 and extra.len > 0:
    try:
      edits = parseJson(extra)
      discard editedPreferences(edits, false)
    except ValueError as err: gRuntime.settingsError = err.msg
    except CatchableError: gRuntime.settingsError = "Couldn’t read these settings. Reopen Settings and try again."
  if gRuntime.settingsError.len > 0:
    restoreSettings(committed, fromDraft = true)
    gShowSettings = true
    return
  let oldWorking = jStr(committed, "incompleteDir", "")
  let oldCompleted = jStr(committed, "completedDir", "")
  if not automaticFolders() or (gRuntime.incompleteDir == oldWorking and
      gRuntime.completedDir == oldCompleted and sameParent(previous, gDownloadDir)):
    applyDownloadSettings(committed, edits = edits)
    return

  # Keep the committed settings live while the worker checks the draft.
  # A Save after Cancel gets a new generation even for the same two paths.
  let route = folderRoute()
  proc previousVolume(path: string): string =
    if sameParent(path, previous): return jStr(committed, "volumeId", "")
    if sameParent(path, oldWorking): return jStr(committed, "incompleteVolumeId", "")
    if sameParent(path, oldCompleted): return jStr(committed, "completedVolumeId", "")
  route.workingVolume = previousVolume(route.working)
  route.completedVolume = previousVolume(route.completed)
  let draft = settingsJson()
  if edits != nil: draft["settingsEdits"] = edits
  restoreSettings(committed, fromDraft = true)
  gShowSettings = true
  if sameParent(route.working, route.completed):
    gRuntime.settingsError = "Choose different folders for incomplete and completed downloads."
    return
  ensureEventLoop()
  inc gRuntime.folderGeneration
  if enqueueCommand(BridgeCommand(kind: cmdReadVolume, intParam: -1,
      folders: route, metadataGeneration: gRuntime.folderGeneration)):
    gRuntime.folderDraft = draft
    gRuntime.settingsError = "Checking download folders…"
  else:
    gRuntime.settingsError = gStatusText

proc finishFolderSettings(evt: UiEvent) =
  if gRuntime.folderDraft == nil or evt.metadataGeneration != gRuntime.folderGeneration: return
  let draft = move gRuntime.folderDraft
  markDirty(dmFolderReply)
  if evt.text.len > 0 or evt.folders == nil:
    gRuntime.settingsError = if evt.text.len > 0: evt.text else: "Could not check the download folders."
    return
  let committed = settingsJson()
  restoreSettings(draft, fromDraft = true)
  applyDownloadSettings(committed, evt.folders, keepProfile = draft{"profileEdited"}.getBool,
                        edits = draft{"settingsEdits"})

proc selectionFinished(ts: TorrentState): bool =
  ts.pieceCount > 0 and ts.verifiedPieces > 0 and
    ((ts.progress >= 1 and ts.verifiedPieces == ts.pieceCount) or
     (ts.wantedBytes > 0 and ts.wantedRemaining == 0 and ts.wantedProgress >= 1)) and
    (ts.filePriorities.len == 0 or ts.filePriorities.anyIt(it != "skip"))

proc editingSelection(ts: var TorrentState) =
  let plan = ts.completion
  plan.due = false
  if plan.skippedOnDisk.len == 0:
    plan.skippedOnDisk = newSeq[bool](max(ts.fileInfo.len, ts.filePriorities.len))
    for i, priority in ts.filePriorities:
      if i < plan.skippedOnDisk.len: plan.skippedOnDisk[i] = priority == "skip"

proc noteCompletion(ts: var TorrentState) =
  if ts.completion != nil and driveBlocked(ts):
    # Keep an explicit ejection pause durable through shutdown. A later
    # Resume re-evaluates the verified selection on its original route.
    ts.completion.due = false
    return
  if ts.completion == nil or ts.location != nil or ts.removalPending or
      ts.completion.issue.len > 0 or ts.selectionTicket != 0 or
      ts.metadataPending or ts.recheckPending: return
  # A verified shared piece can still store skipped bytes as .part files.
  # Only the active worker promotes them into newly selected files.
  if ts.clientActive:
    ts.completion.skippedOnDisk = @[]
  else:
    for i, skipped in ts.completion.skippedOnDisk:
      if skipped and (i >= ts.filePriorities.len or ts.filePriorities[i] != "skip"):
        ts.completion.due = false
        return
  ts.completion.due = ts.selectionFinished
  if ts.completion.due and not gRuntime.shuttingDown:
    gRuntime.completionQueue.add(ts.id)

proc clearSelectionTicket(ts: var TorrentState) =
  ts.selectionTicket = 0
  ts.selectionConfirmed = false
  ts.selectionClaimsSlot = false

proc selectionApplied(ts: var TorrentState, ticket: int) =
  if ticket <= 0 or ts.selectionTicket != ticket: return
  ts.selectionConfirmed = true
  if ts.completion != nil: ts.completion.skippedOnDisk = @[]

proc beginAutoPause(ts: var TorrentState) =
  # A completion for an earlier selection can be queued before the user
  # chooses more files. Reopen with the new selection unless manually paused.
  let stale = ts.selectionTicket != 0 and not ts.selectionConfirmed
  if ts.completion != nil: ts.completion.due = not stale
  if ts.location != nil: ts.location.resume = false
  ts.queueAfterPause = stale and (not ts.pausePending or ts.queueAfterPause)
  ts.pausePending = true
  ts.waitForVolume = false

proc reportCompletionIssue(ts: var TorrentState, reason: string) =
  if ts.completion == nil: return
  # Persist the failure separately from the active client's transient errors.
  # Reopening an old seed must not retry a collision every time it reports 100%.
  ts.completion.issue = "Could not move to " & ts.completion.target & ". " & reason &
    " The original location is unchanged. Use Change Download Folder to try again."
  showNotice(ts.completion.issue)

proc scheduleCompletedMoves(): bool =
  # Coalesce terminal progress, tracker completion and auto-pause events at
  # the end of one drain. Let an in-flight pause supply its final snapshot.
  let pending = move gRuntime.completionQueue
  for id in pending:
    let ts = findTorrentById(id)
    if ts == nil or ts.completion == nil or not ts.completion.due or
        ts.completion.issue.len > 0 or ts.location != nil or ts.seedSource.len > 0 or
        ts.pausePending or ts.removalPending or ts.volumePending or ts.recheckPending or
        ts.selectionTicket != 0 or ts.openingSource or ts.waitForVolume or
        ts.status notin {tsSeeding, tsSelected, tsPaused, tsQueued} or
        (not ts.paused and not ts[].selectionFinished): continue
    if driveBlocked(ts.downloadDir, ts.volumeId) or
        driveBlocked(ts.completion.target, ts.completion.volumeId): continue
    # A worker-approved seeding goal already owns the stop. Its final
    # snapshot calls noteCompletion again. An unclaimed check can yield
    # to the move before requestLocationChange validates the destination.
    if not ts[].cancelSeedCheck(): continue
    # A persisted auto-pause may precede the terminal progress event. The
    # worker rechecks every selected piece in staging before publication.
    requestLocationChange(id, LocationRequest(target: ts.completion.target, automatic: true,
      moveData: true, hasChoice: true, targetVolume: ts.completion.volumeId))
    if ts.location == nil and ts.completion.issue.len == 0:
      ts[].reportCompletionIssue(gStatusText)
      markDirty(dmTorrents)
    result = true
