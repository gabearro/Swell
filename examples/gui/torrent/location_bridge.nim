## Included by bridge.nim. A location change is ordered behind that torrent's
## stop. The reactor owns the reservations, while metadata, copying, durable
## session writes and cleanup run on the blocking pool.

type LocationSource = ref object
  meta: ref TorrentMetainfo
  source, target: string
  priorities: seq[string]
  when declared(SeedSourceKind):
    seedSource: SeedSourceKind

func readOnly(layout: LocationSource): bool =
  when declared(SeedSourceKind): layout.seedSource != sskNone
  else: false

proc inspectLocation(cmd: BridgeCommand): LocationSource {.gcsafe.} =
  let request = cmd.location
  new(result)
  result.target = request.target.expandFilename
  result.source = cmd.config.downloadDir
  if request.automatic or request.relinkExisting: result.priorities = cmd.priorities
  when declared(SeedSourceKind):
    result.seedSource = cmd.config.seedSource
  if request.moveData:
    result.source = resolveDownloadParent(result.source)
    if request.automatic and (result.target != request.target.normalizedPath or
        result.source != cmd.config.downloadDir.normalizedPath):
      raise newException(ValueError, "A download folder now points to a different location.")
    if request.automatic and (unpinnedDrive(result.target, request.targetVolume) or
        unpinnedDrive(result.source, request.sourceVolume)):
      raise newException(ValueError, "Cannot confirm both download drives.")
    if result.source == result.target:
      raise newException(ValueError, "Choose a different folder to move the data.")
  # Only a layout matching the known hash can authorize moving files. A
  # missing old drive must not prevent a user from changing the parent.
  if cmd.magnetSource.len > 0:
    let magnet = parseSourceMagnet(cmd.magnetSource)
    result.meta = loadSourceMagnet(magnet, cmd.indexExclusions)
    # A tiny magnet can reach automatic pause before its first UI layout.
    if (request.automatic or request.relinkExisting) and result.meta != nil and result.priorities.len == 0:
      result.priorities = magnetPriorities(result.meta.info.files.len, magnet.selectedFiles)
  elif request.moveData or request.relinkExisting or result.readOnly or fileExists(cmd.text):
    new(result.meta)
    result.meta[] = loadMetainfo(cmd.text, cmd.expectedHash, cmd.indexExclusions)
  if request.relinkExisting:
    if result.meta == nil or request.moveData:
      raise newException(ValueError, "Verified torrent metadata is needed to relink files.")
    if request.targetVolume.len > 0 and result.target != request.target.normalizedPath:
      raise newException(ValueError, "A remounted folder now points to a different location.")

proc releaseFolders(work: LocationWork) =
  when declared(DownloadReservation):
    work.source.releaseDestination()
    work.target.releaseDestination()

proc reserveFolders(work: LocationWork, cmd: BridgeCommand, layout: LocationSource) =
  if driveBlocked(layout.source, cmd.location.sourceVolume) or
      driveBlocked(layout.target, cmd.location.targetVolume):
    raise newException(IOError, "The drive is being prepared for ejection.")
  if layout.meta == nil: return
  let info {.cursor.} = layout.meta.info
  withLock gHashLock:
    let hash = info.magnetCacheKey.toLowerAscii
    let owner = gHashOwners.getOrDefault(hash, -1)
    if owner != -1 and owner != cmd.intParam:
      raise newException(ValueError, "This torrent already has another library entry.")
    if (cmd.location.moveData or cmd.location.relinkExisting) and
        (owner != cmd.intParam or cmd.expectedHash.toLowerAscii != hash):
      raise newException(ValueError, "The torrent metadata changed. Verify this transfer before moving it.")
  when declared(DownloadReservation):
    if gDestinations == nil: gDestinations = newDownloadDestinations()
    if cmd.location.moveData:
      work.source = gDestinations.reserveDestination(layout.source / info.name)
    work.target = gDestinations.reserveDestination(layout.target / info.name)
  else:
    checkActiveTransfer(cmd.intParam, info.infoHash, layout.target, info.name)
    if cmd.location.moveData:
      checkActiveTransfer(cmd.intParam, info.infoHash, layout.source, info.name)

proc copyCancelled(): bool {.gcsafe.} =
  gCancelRelocations.load(moAcquire)

type LocationCopy = ref object
  prepared: PreparedRelocation
  reply: UiEvent

proc sampleLocation(queue: TransferCommands) =
  let finalizing = queue.committing
  if finalizing != nil:
    let compared = finalizing.comparison.fractionCopied()
    if compared >= 0:
      pushEvent(UiEvent(kind: uiLocationProgress, torrentId: finalizing.id,
        metadataGeneration: finalizing.ticket,
        text: "comparing", floatParam: compared))
  let work = queue.copying
  if work == nil: return
  let position = work.checkPosition.load(moRelaxed)
  let checking = position > 0 and work.pieceCount > 0
  let fraction = if checking: (position - 1).float / work.pieceCount.float
                 else: work.copyProgress.fractionCopied()
  if fraction >= 0:
    pushEvent(UiEvent(kind: uiLocationProgress, torrentId: work.id,
      metadataGeneration: work.ticket,
      text: if checking: "checking" else: "copying", floatParam: fraction))

proc inspectCopy(layout: LocationSource, prepared: PreparedRelocation,
                 work: LocationWork, check: bool, staging = ""): UiEvent {.gcsafe.} =
  result = UiEvent(kind: uiLocationPrepared, downloadDir: prepared.downloadDir,
                   volumeId: prepared.volumeId)
  when declared(inspectStoredPieces):
    # Active clients verify on restart. A paused torrent needs a read-only
    # scan here, including when a user already moved the data in Finder.
    if not (check or layout.readOnly) or layout.meta == nil: return
    let info {.cursor.} = layout.meta.info
    let root = if staging.len > 0: staging else: prepared.downloadDir / info.name
    if not layout.readOnly and not dirExists(root): return
    let storage = when declared(SeedSourceKind):
                    newStorageManager(info, root, prepared.volumeId, layout.seedSource)
                  else:
                    newStorageManager(info, root, prepared.volumeId)
    proc cancelled(): bool {.gcsafe.} =
      let scan = storage.verificationProgress()
      work.checkPosition.store(scan.checked + 1, moRelaxed)
      copyCancelled()
    let pieces = storage.inspectStoredPieces(cancelled)
    if pieces.len != info.pieceCount:
      raise newException(IOError, "Checking the new download folder was interrupted.")
    result.text2 = info.name
    result.pieceLength = info.pieceLength
    result.totalPieces = info.pieceCount
    result.floatParam6 = info.totalLength.float
    result.pieceMapData = newString(pieces.len)
    var bytes = 0'i64
    for i, valid in pieces:
      result.pieceMapData[i] = if valid: '3' else: '0'
      if valid:
        inc result.intParam3
        bytes += info.pieceSize(i)
    result.transfer.stored = bytes.float
    result.floatParam = if info.totalLength == 0: 1.0 else: bytes.float / info.totalLength.float
    if result.intParam3 > 0 and result.intParam3 < pieces.len:
      result.verifiedSnapshot = packVerifiedPieces(result.pieceMapData)
    result.fileProgress = verifiedFileProgress(info, result.pieceMapData)
    result.setLayout(info)
    result.pieceStrip = stripFromMap(result.pieceMapData)
    for file in info.files: result.fileInfo.add((file.path, file.length))

proc checkCompletedCopy(layout: LocationSource, sample: UiEvent,
                        priorities: seq[string]) {.gcsafe.} =
  if layout.meta == nil or sample.fileProgress.len != layout.meta.info.files.len:
    raise newException(IOError, "Could not verify the completed files.")
  var hasData = false
  for i, file in layout.meta.info.files:
    if i < priorities.len and priorities[i] == "skip": continue
    if sample.fileProgress[i] < 1:
      raise newException(IOError, "The completed files no longer verify. Recheck this transfer.")
    if file.length > 0: hasData = true
  if not hasData:
    raise newException(IOError, "No selected download data to move.")

proc checkRelink(layout: LocationSource, request: LocationRequest, sample: UiEvent) =
  # A folder name alone never authorizes switching the library to a writable
  # destination. Keep every previously verified piece, including the edges of
  # skipped files. With no saved map require a verified complete selection.
  if sample.intParam3 == 0 or sample.intParam3 < request.expectedPieces:
    raise newException(IOError, "The files are missing or contain fewer verified pieces.")
  let required = unpackVerifiedPieces(request.verified, sample.totalPieces)
  var requiredCount = 0
  if required.len > 0:
    for i, state in required:
      if state notin verifiedCells: continue
      inc requiredCount
      if sample.pieceMapData[i] notin verifiedCells:
        raise newException(IOError, "A previously verified piece has changed.")
  if request.completeSelection or requiredCount < request.expectedPieces or request.expectedPieces == 0:
    checkCompletedCopy(layout, sample, layout.priorities)

proc checkFinalRelink(ts: TorrentState, sample: UiEvent): string =
  # A live download can finish another piece between requesting the relink
  # and acknowledging its stop. Compare the later verified map as well before
  # authorizing the session update. The worker checked the original map.
  if not ts.location.relinkExisting or not ts.location.wasActive: return
  if ts.clientActive or ts.pausePending or sample.intParam3 < ts.verifiedPieces:
    return "The transfer changed while stopping. Check the existing files again."
  for i, cell in ts.pieceMapData:
    if cell in verifiedCells and (i >= sample.pieceMapData.len or sample.pieceMapData[i] notin verifiedCells):
      return "The destination lacks a piece saved during the final writes. The original files were kept."

proc inspectAsync(cmd: BridgeCommand, stopped: CpsVoidFuture): CpsFuture[LocationSource] =
  try:
    if stopped != nil: stopped.read()
    result = spawnBlocking(proc(): LocationSource {.gcsafe.} = inspectLocation(cmd))
  except CatchableError as err:
    result = failedFuture[LocationSource](err)

proc copyAsync(cmd: BridgeCommand, work: LocationWork,
               inspecting: CpsFuture[LocationSource]): CpsFuture[LocationCopy] =
  try:
    let layout = inspecting.read()
    work.reserveFolders(cmd, layout)
    let request = cmd.location
    if layout.meta != nil: work.pieceCount = layout.meta.info.pieceCount
    result = spawnBlocking(proc(): LocationCopy {.gcsafe.} =
      let copy = LocationCopy()
      var verify: StagedCheck
      if request.automatic:
        verify = proc(root, volume: string) {.gcsafe.} =
          copy.reply = inspectCopy(layout, PreparedRelocation(volumeId: volume), work, true, root)
          checkCompletedCopy(layout, copy.reply, layout.priorities)
      copy.prepared = prepareRelocation(layout.source, layout.target, request.sourceVolume,
        layout.meta, request.moveData, request.occupied, copyCancelled, work.copyProgress,
        readOnly = layout.readOnly, stagedCheck = verify, expectedTargetVolumeId = request.targetVolume,
        priorities = layout.priorities)
      if request.automatic:
        copy.reply.filePriorities = layout.priorities
        copy.reply.downloadDir = copy.prepared.downloadDir
      else:
        copy.reply = inspectCopy(layout, copy.prepared, work, request.inspect)
        if request.relinkExisting:
          checkRelink(layout, request, copy.reply)
          copy.reply.filePriorities = layout.priorities
      result = copy
    )
  except CatchableError as err:
    result = failedFuture[LocationCopy](err)

proc finishCopy(queue: TransferCommands, id: int, work: LocationWork,
                copying: CpsFuture[LocationCopy]) =
  queue.copying = nil
  queue.copySlot.release()
  if gClosingNetwork:
    work.releaseFolders()
    return
  try:
    let copy = copying.read()
    work.prepared = copy.prepared
    # Hold the claims until the UI serializes a snapshot containing the
    # new path and a blocking worker confirms that it reached storage.
    queue.relocating[id] = work
    copy.reply.torrentId = id
    copy.reply.metadataGeneration = work.ticket
    pushEvent(move copy.reply)
  except CatchableError as err:
    work.releaseFolders()
    pushEvent(UiEvent(kind: uiLocationFinished, torrentId: id, text: err.msg,
                      metadataGeneration: work.ticket))

proc changeLocation(queue: TransferCommands, cmd: BridgeCommand,
                    stopped: CpsVoidFuture): CpsVoidFuture {.cps.} =
  if stopped != nil: await waitAll(stopped)
  if gClosingNetwork: return
  await queue.copySlot.acquire()
  if gClosingNetwork:
    queue.copySlot.release()
    return
  let work = LocationWork(id: cmd.intParam, ticket: cmd.metadataGeneration, copyProgress: CopyProgress())
  queue.copying = work
  # Like finishOpening, observe failures in a synchronous stack frame.
  let inspecting = inspectAsync(cmd, stopped)
  await waitAll(inspecting)
  let copying = copyAsync(cmd, work, inspecting)
  await waitAll(copying)
  queue.finishCopy(cmd.intParam, work, copying)

proc persistLocation(snapshot: SessionSave, prepared: PreparedRelocation,
                     meter: CopyProgress): UiEvent {.gcsafe.} =
  result.kind = uiLocationFinished
  if snapshot.revision == 0:
    result.text = "The library could not be saved. Original files were kept."
    return
  result.text = flushSessionSave(snapshot)
  if result.text.len == 0:
    result.boolParam = true
    result.text = finishRelocation(prepared, snapshot.librarySources, meter)
  elif prepared.copied:
    result.text.add ". Both copies were kept. Choose Use Existing Folder to try again."

proc persistAsync(snapshot: SessionSave, prepared: PreparedRelocation,
                  meter: CopyProgress): CpsFuture[ref UiEvent] =
  try:
    result = spawnBlocking(proc(): ref UiEvent {.gcsafe.} =
      new(result)
      result[] = persistLocation(snapshot, prepared, meter)
    )
  except CatchableError as err:
    result = failedFuture[ref UiEvent](err)

proc finishCommit(queue: TransferCommands, id: int, saving: CpsFuture[ref UiEvent]) =
  let ticket = queue.relocating[id].ticket
  queue.relocating[id].releaseFolders()
  queue.relocating.del(id)
  try:
    let reply = saving.read()
    reply.torrentId = id
    reply.metadataGeneration = ticket
    pushEvent(move reply[])
  except CatchableError as err:
    pushEvent(UiEvent(kind: uiLocationFinished, torrentId: id, text: err.msg,
                      metadataGeneration: ticket))

proc commitLocation(queue: TransferCommands, cmd: BridgeCommand): CpsVoidFuture {.cps.} =
  let work = queue.relocating.getOrDefault(cmd.intParam)
  if work == nil or work.ticket != cmd.metadataGeneration or work.committing: return
  work.committing = true
  # On a drive with coarse timestamps the final check can be another full
  # read. Bound it separately so batch moves cannot starve the disk pool.
  await queue.commitSlot.acquire()
  try:
    work.comparison = CopyProgress()
    queue.committing = work
    let saving = persistAsync(cmd.commit, work.prepared, work.comparison)
    await waitAll(saving)
    queue.finishCommit(cmd.intParam, saving)
  finally:
    queue.committing = nil
    queue.commitSlot.release()
