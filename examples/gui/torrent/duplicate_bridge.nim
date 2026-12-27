## Resolve a reviewed duplicate against the original identity. Only
## explicit approval can add endpoints or point the transfer at new data.
proc mergeDuplicate(ts: var TorrentState, offer: DuplicateOffer) =
  if not offer.verified or offer.privateSource or ts.protocol.isPrivate or
      ts.metadataPending or ts.pieceCount <= 0 or ts.fileInfo.len == 0 or
      not ts.connections.overrideTrackers and ts.trackerTiers.len == 0 and
        ts.announceUrls.len == 0 and ts.trackerCount > 0 or
      offer.hosts.len == 0 or offer.merged.len == 0:
    raise newException(ValueError, "No new public trackers are available to merge.")
  if ts.effectiveTiers != offer.baseline:
    ts.refreshDuplicate()
    raise newException(ValueError, "The tracker list changed. Review the current suggestions.")
  let token = "merge-" & $offer.ticket
  for request in gRuntime.connectionRequests.values:
    if request.token == token or
        (request.operation == "set-trackers" and request.editTarget == ts.id):
      raise newException(ValueError, "Wait for the current tracker edit to finish.")
  let task = ConnectionTask(operation: "set-trackers", token: token, editTarget: ts.id,
    mergingDuplicate: true, tiers: offer.merged)
  if ts.clientActive:
    if not enqueueCommand(BridgeCommand(kind: cmdConnection, intParam: ts.id, connectionTask: task)):
      raise newException(ValueError, "The transfer is busy. Try merging again.")
    gRuntime.connectionRequests[token] = task
    showNotice("Updating trackers…")
  else:
    ts.setEditedTrackers(task)
    markDirty(dmTorrents or dmTrackers)
    saveSession()
    showNotice("Trackers merged")

proc resolveDuplicate(value: string) =
  let offer = gRuntime.duplicate
  if offer == nil or not gShowAddTorrent or value.len > 16_384: return
  try:
    let data = parseJson(value)
    if data{"ticket"}.getInt(-1) != offer.ticket: return
    let choice = data{"choice"}.getStr
    let ts = findTorrentById(offer.id)
    if choice != "cancel":
      if ts == nil or ts.removalPending or (offer.key.len > 0 and offer.key != ts.infoHash) or
          (choice != "show" and not offer.sameDuplicate(ts[])):
        raise newException(ValueError, "The saved transfer changed. Close this review and try again.")
      if choice != "show" and (ts.location != nil or ts.pausePending or ts.recheckPending or
          ts.volumePending or ts.openingSource or gRuntime.networkChanging):
        raise newException(ValueError, "Wait for this transfer to finish changing state.")
      case choice
      of "merge": ts[].mergeDuplicate(offer)
      of "resume":
        requestActivity(toHashSet([ts.id]), "resume")
        if ts.paused or ts.status in {tsWaiting, tsError}:
          raise newException(ValueError, if gStatusText.len > 0: gStatusText else: "Could not resume this transfer.")
      of "locate":
        if not offer.verified or ts.metadataPending:
          raise newException(ValueError, "Wait for verified metadata before locating files.")
        let parent = data{"folder"}.getStr
        if parent.len == 0 or '\0' in parent or not parent.isAbsolute:
          raise newException(ValueError, "Choose the folder containing the existing files.")
        if parent.normalizedPath == ts.downloadDir.expandTilde.normalizedPath:
          raise newException(ValueError, "The transfer already uses that folder.")
        requestRelinks(toHashSet([ts.id]), parent)
        if ts.location == nil:
          raise newException(ValueError, if gStatusText.len > 0: gStatusText else: "The files could not be located.")
      of "show": discard
      else: raise newException(ValueError, "Choose an action for this transfer.")
      gSelectedTorrentId = ts.id
      gSelectedTorrentIdAtomic.store(ts.id, moRelease)
      gDetailTab = if choice == "merge": 3 else: 0
      gVisibleDetails.store(detailMask(gDetailTab), moRelease)
      updateSelectedTorrentDetail()
      markDirty(dmSelection or detailMask(gDetailTab))
    gRuntime.addError = ""
    dropDuplicate()
    gShowAddTorrent = false
  except CatchableError as err:
    gRuntime.addError = err.msg
  markDirty(dmDialogs)
