## Main thread half of connection management. Never read a live TorrentClient
## here. Commands carry stable transfer IDs and a unique connection token.
proc connectionReply(token: string, issue = "", data = "") =
  if token.len == 0: return
  var w = initJsonWriter(128 + data.len)
  w.beginObject()
  w.writeField("token", token)
  w.writeField("error", if issue.validateUtf8 < 0: issue else: "Could not complete the request.")
  if data.len != 0:
    w.key("data")
    w.sep()
    w.buf.add(data)
  w.endObject()
  gRuntime.connectionReplies.add(w.finish())
  markDirty(dmConnectionReply)

proc failConnectionRequests(issue: string) =
  for token in gRuntime.connectionRequests.keys: connectionReply(token, issue)
  gRuntime.connectionRequests.clear()
  gRuntime.pendingNetwork = ""
  gRuntime.pendingActivation = nil
  gRuntime.networkChanging = false

proc finishNetworkSetup(task: ConnectionTask, issue: string) =
  # A newer Save can be accepted before startup or an earlier restart is
  # acknowledged. Never launch transfers between two queued replacements.
  if gRuntime.pendingActivation != nil and gRuntime.pendingActivation != task: return
  gRuntime.pendingActivation = nil
  if task.operation != "startup":
    gRuntime.routerCheck = ""
    markDirty(dmNat)
    if issue.len > 0: showNotice(issue)
    elif task.operation == "apply-profile": showNotice("Connection settings applied")
  # A failed bind or missing proxy password blocks all admissions without
  # turning a queued transfer into a permanent error or a user's pause.
  let prior = gRuntime.networkIssue
  gRuntime.networkChanging = false
  gRuntime.networkIssue = issue
  for row in gTorrents.mitems:
    if row.status == tsQueued and row.errorText in ["", prior]:
      row.errorText = issue
  markDirty(dmStatus or dmTorrents)

proc refreshTrackerList(ts: var TorrentState) =
  ts.announceUrls.setLen(0)
  if ts.connections.overrideTrackers and not ts.protocol.isPrivate:
    for tier in ts.connections.tiers: ts.announceUrls.add(tier)
  else:
    for tier in ts.trackerTiers: ts.announceUrls.add(tier)
  ts.trackerCount = ts.announceUrls.len
  ts.trackerHosts = trackerDomains(ts.announceUrls)
  ts.trackerStates.setLen(0)
  ts.trackerExchangeReport = ""

proc setEditedTrackers(ts: var TorrentState, task: ConnectionTask) =
  ts.connections.overrideTrackers = not task.restore
  ts.connections.tiers = task.tiers
  ts.refreshTrackerList()
  if ts.id == gSelectedTorrentId and gDetailTab == 3:
    buildTrackerInfo(ts)
    markDirty(dmTrackers)

proc connectionOptions(ts: TorrentState): JsonNode =
  let p = ts.effectiveProtocolPolicy
  let defaults = TransferPolicy().applyModes(gRuntime.protocols, ts.protocol.isPrivate)
  result = %*{
    "useDefaults": not ts.policy.customProtocols,
    "defaults": {"shareMode": defaults.shareMode, "superSeeding": defaults.superSeeding,
                 "trackerExchange": defaults.trackerExchange, "shareTarget": defaults.shareTarget},
    "connectionLimit": p.connectionLimit, "shareTarget": p.shareTarget,
    "superSeeding": p.superSeeding, "shareMode": p.shareMode,
    "trackerExchange": p.trackerExchange, "bans": ts.connections.bans,
    "running": ts.clientActive, "privateTorrent": ts.protocol.isPrivate,
    "editable": not ts.protocol.isPrivate and not ts.metadataPending and ts.pieceCount > 0,
    "overrideTrackers": ts.connections.overrideTrackers}
  if not ts.protocol.isPrivate:
    var original = ts.trackerTiers
    if original.len == 0 and not ts.connections.overrideTrackers and ts.announceUrls.len > 0:
      original = @[ts.announceUrls]
    result["original"] = %original
    result["tiers"] = if ts.connections.overrideTrackers: %ts.connections.tiers else: %original

proc enqueueNetworkChange(task: ConnectionTask): bool =
  # A rejected Save must leave even unconfirmed goal checks in flight.
  # The main thread is the only producer of commands during this call.
  if gCommandQueue.count.load(moAcquire) >= MailboxMaxCapacity:
    showNotice("Command queue is full. Please retry.")
    return
  var ids, goalStops: seq[int]
  for ts in gTorrents.mitems:
    if ts.clientActive and not ts.pausePending and not ts.removalPending and ts.location == nil:
      # Resolve the claim before sending IDs to the worker. Its stop may
      # already have finished by the time the network command is drained.
      if ts.cancelSeedCheck(): ids.add(ts.id)
      else: goalStops.add(ts.id)
  if not enqueueCommand(BridgeCommand(kind: cmdApplyNetwork, connectionTask: task,
      config: configSnapshot(), incomingPeersEnabled: gRuntime.incomingPeersEnabled,
      portMappingEnabled: gRuntime.portMappingEnabled,
      pauseAfterDownload: gRuntime.pauseAfterDownload, pauseIds: ids)):
    return
  # The worker accepted one indivisible command. Restore the user's queue
  # intent on stop and on quit, even if a slow disk delays acknowledgment.
  # Already claimed goals use the normal final-stop path without sending
  # another stop or granting a restart on the new network.
  if goalStops.len > 0: discard queuePause(goalStops, forQueue = true)
  for id in ids:
    let ts = findTorrentById(id)
    ts.pausePending = true
    ts.queueAfterPause = true
    ts.lastSeedTick = 0
  gRuntime.pendingActivation = task
  gRuntime.networkChanging = true
  true

proc submitNetwork(evt: UiEvent): bool =
  let task = evt.connectionTask
  if task == nil or task.token != gRuntime.pendingNetwork or
      gRuntime.connectionRequests.getOrDefault(task.token) != task: return
  if evt.text.len > 0 or task.network == nil or gRuntime.shuttingDown:
    gRuntime.pendingNetwork = ""
    gRuntime.connectionRequests.del(task.token)
    connectionReply(task.token, if evt.text.len > 0: evt.text else: "Could not prepare the network settings.")
    return
  if not enqueueNetworkChange(task):
    gRuntime.pendingNetwork = ""
    gRuntime.connectionRequests.del(task.token)
    connectionReply(task.token, gStatusText)
    return
  if gShowSettings and gRuntime.networkProfile.proxyKind != task.preferences.proxyKind:
    markDirty(dmSettingsOptions)
  gRuntime.networkProfile = task.preferences
  showNotice("Applying connection settings…")
  true

proc finishConnection(evt: UiEvent): uint32 =
  let task = evt.connectionTask
  if task == nil: return
  if task.operation in ["startup", "apply-protocols"]:
    finishNetworkSetup(task, evt.text)
    return
  if gRuntime.connectionRequests.getOrDefault(task.token) != task: return
  gRuntime.connectionRequests.del(task.token)
  if task.operation == "apply-profile":
    if gRuntime.pendingNetwork != task.token: return
    gRuntime.pendingNetwork = ""
    finishNetworkSetup(task, evt.text)
  if task.mergingDuplicate:
    if evt.text.len > 0: showNotice("Could not merge trackers. Try again from the Trackers tab.")
  else:
    connectionReply(task.token, evt.text, evt.text2)
  if evt.text.len > 0: return
  let ts = findTorrentById(evt.torrentId)
  if ts == nil or ts.removalPending: return
  case task.operation
  of "set-trackers":
    if ts.protocol.isPrivate or (task.editTarget >= 0 and task.editTarget != evt.torrentId): return
    ts[].setEditedTrackers(task)
    if task.mergingDuplicate: showNotice("Trackers merged")
    result = dmTorrents or dmTrackers
  of "ban":
    if evt.text3.len > 0 and evt.text3 notin ts.connections.bans:
      ts.connections.bans.add(evt.text3)
      result = dmStatus
    showNotice("Peer address banned for this torrent")
  of "unban":
    let i = ts.connections.bans.find(evt.text3)
    if i >= 0:
      ts.connections.bans.delete(i)
      result = dmStatus
  of "add-peer": showNotice("Peer queued")
  of "reannounce": showNotice("Announce requested. Tracker minimum intervals still apply.")
  of "disconnect": showNotice("Peer disconnected for one minute")
  else: discard

proc updateConnectionOptions(ts: var TorrentState, data: JsonNode) =
  let current = ts.effectiveProtocolPolicy
  var policy = ts.policy
  let editingModes = data.hasKey("superSeeding") or data.hasKey("trackerExchange") or
                     data.hasKey("shareMode") or data.hasKey("shareTarget")
  if data.hasKey("useDefaults") and data["useDefaults"].kind != JBool:
    raise newException(ValueError, "Choose whether to use the BitTorrent settings.")
  if data{"useDefaults"}.getBool:
    policy.customProtocols = false
    policy.superSeeding = false
    policy.shareMode = false
    policy.trackerExchange = false
    policy.shareTarget = 0
  elif editingModes or data.hasKey("useDefaults"):
    # A partial edit snapshots all other currently effective mode values.
    policy = current
    policy.customProtocols = true
  policy.connectionLimit = data.number("connectionLimit", 0, high(int32).int, policy.connectionLimit)
  if policy.customProtocols and data.hasKey("shareTarget"):
    policy.shareTarget = data.number("shareTarget", 2, 10000)
  for key in ["shareMode", "trackerExchange", "superSeeding"]:
    if policy.customProtocols and data.hasKey(key):
      if data[key].kind != JBool: raise newException(ValueError, "Invalid transfer option.")
      case key
      of "shareMode": policy.shareMode = data[key].getBool
      of "superSeeding": policy.superSeeding = data[key].getBool
      else: policy.trackerExchange = data[key].getBool
  if policy.trackerExchange and ts.protocol.isPrivate:
    raise newException(ValueError, "Private torrents cannot exchange trackers.")
  if policy == ts.policy: return
  let effective = policy.applyModes(gRuntime.protocols, ts.protocol.isPrivate)
  let reconnect = effective.trackerExchange != current.trackerExchange or
    effective.shareMode != current.shareMode or effective.superSeeding != current.superSeeding or
    (effective.shareMode and effective.shareTarget != current.shareTarget)
  if ts.clientActive:
    if reconnect:
      if not queuePause(@[ts.id], forQueue = true): raise newException(ValueError, gStatusText)
    elif not enqueueCommand(BridgeCommand(kind: cmdTransferPolicy, policies: @[(ts.id, effective)])):
      raise newException(ValueError, gStatusText)
  if current.trackerExchange != effective.trackerExchange:
    ts.trackerExchangeReport = ""
    if ts.id == gSelectedTorrentId and detailMask(gDetailTab) == dmTrackers:
      markDirty(dmTrackerExchange)
  ts.policy = policy
  markDirty(dmTorrents)
  saveSession()

proc handleConnectionCommand(raw: string) =
  var token: string
  try:
    if raw.len == 0 or raw.len > 2 * 1024 * 1024: raise newException(ValueError, "Invalid connection request.")
    let input = parseJson(raw)
    if input.kind != JObject: raise newException(ValueError, "Expected a connection command.")
    token = input.shortString("token", 80)
    if token.len == 0: raise newException(ValueError, "Missing connection request identifier.")
    if token in gRuntime.connectionRequests: return
    let op = input.shortString("operation", 40)
    let task = ConnectionTask(token: token, operation: op)
    let data = if input.hasKey("data"): input["data"] else: newJObject()
    if data.kind != JObject: raise newException(ValueError, "Invalid connection options.")
    let id = input.number("id", -1, high(int32).int, -1)
    let indexAction = op in ["index-search", "index-start", "index-pause", "index-clear",
                             "index-budget", "index-check"]
    if indexAction:
      if id != -1: raise newException(ValueError, "Index commands apply to the entire library.")
      if op == "index-search":
        task.query = data.shortString("query", 512)
        task.revision = data.shortString("revision", 24)
        task.indexOrder = data.shortString("order", 24)
        task.includeFiles = data{"includeFiles"}.getBool
        task.prioritizeResults = data{"prioritize"}.getBool
        task.indexedSince = data.number("since", 0, high(int))
      if op == "index-budget":
        task.checksPerMinute = data.number("checksPerMinute", 0, 12)
        if task.checksPerMinute notin IndexCheckRates:
          raise newException(ValueError, "Choose an availability check budget.")
      if op == "index-check":
        task.query = data.shortString("hash", 40)
        if task.query.len != 40 or not task.query.allCharsInSet(HexDigits):
          raise newException(ValueError, "Choose a public index result.")
      if op == "index-start":
        loadSession()
        if not gDhtEnabled: raise newException(ValueError, "Enable DHT in Settings first.")
        if gRuntime.networkProfile.proxyKind != 0:
          raise newException(ValueError, "DHT is unavailable with a TCP proxy.")
    elif op in ["get-profile", "apply-profile"]:
      if op == "apply-profile":
        if gRuntime.pendingNetwork.len > 0: raise newException(ValueError, "A connection change is pending.")
        if not gSessionLoaded and not gEventLoopRunning: loadSession()
        task.preferences = parseConnectionProfile(data, gRuntime.networkProfile, fromUI = true)
    else:
      let ts = findTorrentById(id)
      if ts == nil or ts.removalPending: raise newException(ValueError, "The transfer has been removed.")
      if op == "options":
        connectionReply(token, data = $connectionOptions(ts[]))
        return
      if ts.location != nil or ts.pausePending or ts.openingSource:
        raise newException(ValueError, "Wait for this transfer to finish changing state.")
      case op
      of "set-options":
        ts[].updateConnectionOptions(data)
        connectionReply(token)
        return
      of "set-trackers":
        for pending in gRuntime.connectionRequests.values:
          if pending.operation == "set-trackers" and pending.editTarget == id:
            raise newException(ValueError, "Wait for the current tracker edit to finish.")
        task.editTarget = id
        if ts.protocol.isPrivate or ts.metadataPending or ts.pieceCount <= 0:
          raise newException(ValueError, "Wait for verified public torrent metadata before editing trackers.")
        task.restore = data{"restore"}.getBool()
        if not task.restore: task.tiers = decodeTiers(data{"tiers"})
        if not ts.clientActive:
          ts[].setEditedTrackers(task)
          markDirty(dmTorrents)
          saveSession()
          connectionReply(token)
          return
      of "add-peer":
        if ts.protocol.isPrivate: raise newException(ValueError, "Private torrents use tracker peers only.")
        task.address = data.shortString("address", 80)
        when declared(parsePeerEndpoint): discard parsePeerEndpoint(task.address)
      of "disconnect", "ban", "inspect":
        task.address = data.shortString("address", 80)
        task.connection = data.shortString("connection", 80)
        if task.connection.len == 0: raise newException(ValueError, "Missing peer identifier.")
      of "unban":
        task.address = data.shortString("address", 80)
        let i = ts.connections.bans.find(task.address)
        if i < 0: raise newException(ValueError, "This address is no longer banned.")
        if not ts.clientActive:
          ts.connections.bans.delete(i)
          saveSession()
          connectionReply(token)
          return
      of "history", "reannounce": discard
      else: raise newException(ValueError, "Unrecognized connection command.")
      if not ts.clientActive: raise newException(ValueError, "Resume this transfer first.")
    ensureEventLoop()
    if not enqueueCommand(BridgeCommand(kind: cmdConnection, intParam: id, connectionTask: task)):
      raise newException(ValueError, gStatusText)
    gRuntime.connectionRequests[token] = task
    if op == "apply-profile": gRuntime.pendingNetwork = token
    if op in ["index-start", "index-pause", "index-clear", "index-budget"]:
      if gShowSettings: markDirty(dmSettingsOptions)
      # The more recent action in Search wins over a pending folder check.
      let edits = gRuntime.folderDraft{"settingsEdits"}
      if edits != nil:
        if op != "index-budget" and edits.hasKey("indexEnabled"): edits.delete("indexEnabled")
        if op in ["index-budget", "index-clear"] and edits.hasKey("indexChecks"): edits.delete("indexChecks")
    if op == "index-budget":
      gRuntime.indexChecksPerMinute = task.checksPerMinute
      saveSession()
    if op in ["index-start", "index-pause", "index-clear"]:
      gRuntime.indexEnabled = op == "index-start"
      if op == "index-clear": gRuntime.indexChecksPerMinute = 0
      saveSession()
  except CatchableError as err:
    if token.len > 0: connectionReply(token, err.msg)
    else: showNotice("Could not read the connection request.")
