## Included by library_bridge.nim. All changes originate on the main thread.
## As with ordinary limits, publish a change only once the reactor accepts
## the whole batch. A clock tick retries expired limits if the mailbox is full.
proc bandwidthJson(): string =
  let choices = gRuntime.bandwidthChoices
  let config = configSnapshot()
  let percent = clamp(config.bandwidthPercent, 1, 100)
  proc scaled(rate: int): int =
    if rate == 0: return 0
    max(1, (rate div 100) * percent + (rate mod 100) * percent div 100)
  var options = newJArray()
  for key in BandwidthKeys:
    let p = choices.namedProfile(key)
    options.add(%*{"key": key, "name": p.name, "download": p.download, "upload": p.upload})
  $(%*{"selected": choices.selected, "current": choices.currentKey,
       "pauseUntil": choices.pauseUntil, "limitUntil": choices.limitUntil,
       "downloadBps": scaled(config.downloadBandwidth), "uploadBps": scaled(config.uploadBandwidth),
       "choices": options})

proc applyGlobalLimits(choices: BandwidthChoices): bool =
  let previous = gRuntime.bandwidthChoices
  if choices == previous: return true
  if choices.effectiveProfile(gRuntime.activeProfile) == previous.effectiveProfile(gRuntime.activeProfile):
    # Saving an inactive Custom profile or extending a timer needs no
    # network reconfiguration and cannot consume another mailbox slot.
    gRuntime.bandwidthChoices = choices
    markDirty(dmSchedule)
    return true
  ensureEventLoop()
  gRuntime.bandwidthChoices = choices
  if not enqueueCommand(BridgeCommand(kind: cmdSaveSettings, config: configSnapshot(),
      incomingPeersEnabled: gRuntime.incomingPeersEnabled,
      portMappingEnabled: gRuntime.portMappingEnabled,
      pauseAfterDownload: gRuntime.pauseAfterDownload)):
    gRuntime.bandwidthChoices = previous
    return false
  markDirty(dmSchedule or dmStatus)
  true

proc setTemporaryPause(ids: HashSet[int], all: bool, deadline: int): bool =
  # A timed pause leaves the original queue intent in the session. A held
  # row cannot start during restore, a reconnect or a new queue admission.
  # An existing manual pause, seed goal or error never gains restart intent.
  var stops: seq[int]
  if deadline > 0:
    for ts in gTorrents:
      if (all or ts.id in ids) and ts.clientActive and not ts.pausePending and
          not ts.paused and not ts.removalPending and ts.location == nil:
        stops.add(ts.id)
  if stops.len > 0:
    ensureEventLoop()
    if not queuePause(stops, forQueue = true): return false
  if all:
    gRuntime.bandwidthChoices.pauseUntil = deadline
    # Undo can restore a transfer that was absent for the second pause.
    # Two distinct pauses may have identical "until tomorrow" deadlines.
    for edit in gRuntime.edits.stack:
      if edit.kind == editRemove: edit.pauseReset = true
    markDirty(dmSchedule)
  var eligible = all
  for ts in gTorrents.mitems:
    if all:
      # Two "until tomorrow" commands can have exactly the same timestamp.
      ts.policy.resumedDuringPause = 0
    elif ts.id in ids and not ts.paused and not ts.removalPending and ts.location == nil and
        ts.status notin {tsPaused, tsError} and (not ts.pausePending or ts.queueAfterPause):
      eligible = true
      ts.policy.temporaryPauseUntil = deadline
      gRuntime.nextTemporaryDeadline.rememberDeadline(deadline)
  if not eligible:
    if stops.len > 0:
      # Each selected worker already committed to a final goal stop. Do
      # not promise a timed restart or leave the pause intent uncommitted.
      markDirty(dmTorrents or dmActivity or dmStatus)
      saveSession()
      showNotice("Seeding target reached. Resume manually to keep sharing.")
    else:
      showNotice("Choose a running or queued transfer to pause temporarily.")
    return false
  reconcileQueue()
  markDirty(dmTorrents or dmActivity or dmStatus)
  true

proc setTemporaryRates(ids: HashSet[int], all: bool, deadline: int, key: string): bool =
  var choices = gRuntime.bandwidthChoices
  let profile = if deadline > 0: choices.namedProfile(key) else: BandwidthProfile()
  if all:
    choices.limitUntil = deadline
    choices.temporary = if deadline > 0: key else: ""
    return applyGlobalLimits(choices)
  var updates: seq[PolicyChange]
  for id in ids:
    let index = findTorrentIdx(id)
    if index < 0: continue
    var policy = gTorrents[index].policy
    policy.temporaryLimitUntil = deadline
    policy.temporaryDownload = profile.download
    policy.temporaryUpload = profile.upload
    updates.add((index, policy))
  if not applyPolicies(updates): return false
  gRuntime.nextTemporaryDeadline.rememberDeadline(deadline)
  markDirty(dmTorrents or dmActivity or dmStatus)
  true

proc handleProfileCommand(operation, raw: string, ids: HashSet[int], clock: DateTime) =
  if raw.len > 1024: raise newException(ValueError, "Check the bandwidth settings.")
  let value = parseJson(raw)
  if value.kind != JObject: raise newException(ValueError, "Check the bandwidth settings.")
  if operation == "profile":
    var choices = gRuntime.bandwidthChoices
    choices.selectProfile(value)
    if choices.currentKey == "automatic" and gRuntime.bandwidthChoices.currentKey != "automatic":
      scheduleTick(clock)
    if not applyGlobalLimits(choices): return
    if gRuntime.folderDraft != nil:
      # A profile editor may change only the saved custom rates. Keep the
      # draft's choice of profile in that case, but use the newer rates.
      if not value{"saveOnly"}.getBool:
        gRuntime.folderDraft["profileEdited"] = %true
      elif value{"key"}.getStr == "custom" and gRuntime.folderDraft{"settingsEdits", "custom"} != nil:
        gRuntime.folderDraft["settingsEdits"].delete("custom")
    showNotice(if value{"saveOnly"}.getBool: "Custom profile saved"
               elif choices.selected == "automatic": "Following Settings and Schedule"
               else: choices.namedProfile(choices.selected).name & " bandwidth profile")
  else:
    let action = value{"action"}.getStr
    let all = operation == "temporaryAll"
    let deadline = if action in ["pause", "limit"]: deadlineFor(value{"duration"}.getStr, clock) else: 0
    case action
    of "pause", "endPause":
      if not setTemporaryPause(ids, all, deadline): return
    of "limit", "endLimit":
      if all and action == "endLimit": scheduleTick(clock)
      if not setTemporaryRates(ids, all, deadline, value{"key"}.getStr): return
      if all and gRuntime.folderDraft != nil: gRuntime.folderDraft["profileEdited"] = %true
    else: raise newException(ValueError, "Choose a pause or a speed limit.")
    if deadline == 0:
      showNotice(if action == "endPause": "Temporary pause ended" else: "Previous speed limits restored")
    else:
      let until = fromUnix(deadline.int64).local.format("ddd HH:mm")
      var longer = false
      if action == "pause" and not all and gRuntime.bandwidthChoices.pauseUntil > deadline:
        for id in ids:
          let ts = findTorrentById(id)
          if ts != nil and ts[].temporaryPause > deadline:
            longer = true
            break
      if longer: showNotice("Pause saved. Transfers under the longer app-wide pause will stay paused.")
      else: showNotice(if action == "pause": "Paused until " & until else: "Temporary limits until " & until)
  saveSession()

proc serviceTemporary(clock: DateTime): bool =
  ## The idle poll is constant time, even with thousands of transfers.
  ## Once the earliest timer fires, clear all overdue rows in one pass.
  if gRuntime.shuttingDown: return
  let current = clock.toTime.toUnix.int
  var changed, reconcile: bool
  if gRuntime.bandwidthChoices.limitUntil in 1..current:
    if gRuntime.workerError.len > 0:
      # No active limiter remains after worker teardown. Retire the timer
      # without continually trying to send work to a stopped reactor.
      gRuntime.bandwidthChoices.limitUntil = 0
      gRuntime.bandwidthChoices.temporary = ""
      markDirty(dmSchedule)
      changed = true
    elif gCommandQueue.count.load(moAcquire) < MailboxMaxCapacity:
      changed = setTemporaryRates(initHashSet[int](), true, 0, "")
  if gRuntime.bandwidthChoices.pauseUntil in 1..current:
    gRuntime.bandwidthChoices.pauseUntil = 0
    markDirty(dmSchedule)
    reconcile = true
    result = true
  # A global rate update above may have consumed the last slot. While the
  # mailbox is full, an overdue live cap alone must not rescan the library
  # on each progress wake. New timers still run on their own deadline.
  let room = gCommandQueue.count.load(moAcquire) < MailboxMaxCapacity
  let retry = gRuntime.deferredRateDeadline in 1..current and (room or gRuntime.workerError.len > 0)
  if retry or gRuntime.nextTemporaryDeadline in 1..current:
    when declared(torrentTimerScanFixture): torrentTimerScanFixture()
    var updates: seq[PolicyChange]
    var next, deferred: int
    for i, ts in gTorrents.mpairs:
      if ts.policy.temporaryPauseUntil in 1..current:
        ts.policy.temporaryPauseUntil = 0
        reconcile = true
        result = true
      else: next.rememberDeadline(ts.policy.temporaryPauseUntil)
      let deadline = ts.policy.temporaryLimitUntil
      if deadline notin 1..current:
        next.rememberDeadline(deadline)
      elif not ts.clientActive or ts.pausePending or gRuntime.workerError.len > 0 or
          (ts.policy.downloadLimit == ts.policy.temporaryDownload and
           ts.policy.uploadLimit == ts.policy.temporaryUpload):
        # No worker change is needed for this row. Its next start uses
        # the restored limits even if another transfer is still waiting.
        ts.policy.clearTemporaryLimit()
        result = true
      else:
        # Remember only a deadline. Rows may move, disappear or receive
        # another limit before the worker can accept the batch.
        deferred.rememberDeadline(deadline)
        if room:
          var policy = ts.policy
          policy.clearTemporaryLimit()
          updates.add((i, policy))
    if updates.len > 0 and applyPolicies(updates, deferWhenBusy = true):
      deferred = 0
      result = true
    gRuntime.nextTemporaryDeadline = next
    gRuntime.deferredRateDeadline = deferred
  if reconcile: reconcileQueue()
  if result: markDirty(dmTorrents or dmActivity or dmStatus)
  if result or changed: saveSession()
