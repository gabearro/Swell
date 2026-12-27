## Included by bridge.nim. All live objects belong to the network executor.
## Only an open peer inspector samples the queue, routing and disk details.

proc closeNetworkSockets() =
  gListenerEvidence = ListenerEvidence()
  closePendingIncomingPeers()
  gIncomingPeers = nil
  if gSharedListener != nil:
    gSharedListener.close()
    gSharedListener = nil
  if gSharedUtpMgr != nil:
    gSharedUtpMgr.close()
    gSharedUtpMgr = nil
  when declared(newLsdDispatcher):
    closeLocalDiscovery()
  when declared(newDiskResources): gDiskResources = nil

proc retireSockets(): CpsVoidFuture =
  let dispatcher = gIncomingPeers
  closeNetworkSockets()
  when declared(newLsdDispatcher):
    if gLocalDiscoveryJoin != nil:
      return waitAll([dispatcher.join(), move gLocalDiscoveryJoin])
  dispatcher.join()

proc startNetwork(options: NetworkOptions, prepared: PreparedNetwork = nil): PreparedNetwork =
  # Keep the validated route and imported lists across protocol-only changes,
  # including a retry on another port after a bind failure. A failed import
  # stays blocked until the user supplies a valid connection profile.
  try:
    result = if prepared != nil: prepared else: prepareNetwork(options.profile)
    gWorkerNetwork = result
    if gRuntime.shutdownRequested.load(moAcquire): return
    ensureSharedResources(options)
  except CatchableError as err:
    closeNetworkSockets()
    gWorkerNetwork = PreparedNetwork(profile: options.profile)
    gWorkerNetwork.profile.error = err.msg
    if result == nil: result = gWorkerNetwork
  startPortMapping(options)
  # Keep a dispatcher even with both listeners off so a later settings
  # change can attach TCP without restarting transfers or discovery.
  if gWorkerNetwork.profile.error.len == 0 and gWorkerNetwork.profile.proxyKind == 0:
    startSharedIncomingPeers(options.incomingPeersEnabled)

proc updatePeerListeners(cmd: BridgeCommand) =
  # Runs on the same executor as accepts and torrent startup. Only retire
  # the listener and incomplete greetings, never established peer streams.
  if gIncomingPeers != nil and cmd.incomingPeersEnabled != (gSharedListener != nil):
    if not cmd.incomingPeersEnabled:
      gIncomingPeers.setAccepting(false)
      gIncomingPeers.replaceTcpListener(nil)
      let retired = move gSharedListener
      retired.close()
    else:
      try:
        gSharedListener = openSharedTcp(cmd.config.listenPort)
        gIncomingPeers.setAccepting(true)
        gIncomingPeers.replaceTcpListener(gSharedListener)
      except CatchableError as err:
        pushEvent(UiEvent(kind: uiInfo, torrentId: -1,
          text: "Incoming connections remain off. " & err.msg))
    when declared(updateSharedPeerListener):
      for client in gClients.values:
        client.updateSharedPeerListener(gSharedListener)
  startPortMapping(NetworkOptions(listenPort: cmd.config.listenPort, utp: cmd.config.enableUtp,
    incomingPeersEnabled: cmd.incomingPeersEnabled, portMapping: cmd.portMappingEnabled))

proc stopForNetworkChange(queue: TransferCommands, requested: seq[int]) =
  # Include starts whose source has not opened and clients the UI has yet
  # to acknowledge. A pending remove or manual pause already owns its stop.
  var ids = requested.toHashSet()
  for id in queue.starts.keys: ids.incl(id)
  for id in gClients.keys:
    if id notin queue.stops or queue.stops[id].finished: ids.incl(id)
  for id in ids:
    # An earlier stop owns its acknowledgement. A newer start queued
    # behind that stop still needs cancellation and its own reply.
    if id notin queue.starts and id in queue.stops and not queue.stops[id].finished: continue
    queue.scheduleStop(id, false, "", reconfiguring = true)

proc retirePreview(preview: MetadataPreview, source: string) =
  # A lookup still on the disk pool must not start a metadata client on
  # the old profile after the current client and DHT have been stopped.
  let generation = preview.generation
  preview.generation = -1
  if source.len > 0 and preview.running != nil and not preview.running.finished:
    if not preview.delivered:
      pushEvent(UiEvent(kind: uiPreview, torrentId: -1, metadataGeneration: generation,
        text: source, text3: "Connection settings changed. Retry the preview."))
    if preview.swarmActive:
      preview.swarm.publishSwarm("interrupted")
  preview.swarm.stop()
  if preview.current != nil: preview.current.stop()

proc applyRuntimeLimits(queue: TransferCommands, cmd: BridgeCommand) =
  queue.updatePendingLimits(cmd.config)
  gWorkerPauseAfterDownload = cmd.pauseAfterDownload
  if gSharedBandwidthLimiter != nil:
    gSharedBandwidthLimiter.updateLimits(
      uploadBps = if cmd.config.uploadBandwidth > 0: cmd.config.uploadBandwidth else: -1,
      downloadBps = if cmd.config.downloadBandwidth > 0: cmd.config.downloadBandwidth else: -1,
      percent = cmd.config.bandwidthPercent)
  gPeerBudget.setRequestedPeers(cmd.config.maxPeers)

proc activateProfile(cmd: BridgeCommand, current: PreparedNetwork): PreparedNetwork =
  let prepared = if cmd.connectionTask.operation == "apply-protocols": current
                 else: cmd.connectionTask.network
  let refreshed = NetworkOptions(profile: prepared.profile, listenPort: cmd.config.listenPort,
    utp: cmd.config.enableUtp, portMapping: cmd.portMappingEnabled,
    incomingPeersEnabled: cmd.incomingPeersEnabled,
    pauseAfterDownload: cmd.pauseAfterDownload)
  startNetwork(refreshed, prepared)

proc checkProfileAsync(profile: ConnectionProfile): CpsFuture[PreparedNetwork] =
  spawnBlocking(proc(): PreparedNetwork {.gcsafe.} = prepareNetwork(profile))

proc validateProfile(task: ConnectionTask): CpsVoidFuture {.cps.} =
  var resultEvent = UiEvent(kind: uiNetworkReady, connectionTask: task)
  try:
    let checking = checkProfileAsync(task.preferences)
    await waitAll(checking)
    task.network = checking.read()
  except CatchableError as err:
    resultEvent.text = err.msg
  if not gClosingNetwork and not gRuntime.shutdownRequested.load(moAcquire):
    pushEvent(move resultEvent)

proc networkReport(): JsonNode =
  let p = if gWorkerNetwork != nil: gWorkerNetwork.profile else: defaultConnectionProfile()
  result = p.profileJson
  result["hasPassword"] = %(p.proxyPassword.len > 0)
  result["bindings"] = newJArray()
  when declared(availableBindings):
    for item in availableBindings():
      result["bindings"].add(%*{"interface": item.interfaceName, "address": item.address})
  when declared(PeerIpFilter):
    if gWorkerNetwork != nil: result["ranges"] = %gWorkerNetwork.filter.rangeCount()
  when declared(newDiskResources):
    if gDiskResources != nil: result["disk"] = %gDiskResources.diskResourceStats()
  when declared(dhtHealth):
    if gDht != nil: result["dht"] = %gDht.dhtHealth()

type
  OutstandingBlock = object
    piece, offset: int
    age, deadline, sentAt, receivedAt: float
    length: int
    stage: string
  ConnectionSample = object
    client, ip, address, direction, transport, encryption, via, country, provider: string
    idVersion, idClient: string
    advertised, dhtPort, shareMode, uploadOnly, proxied, holepunched: bool
    metadata, fast, extensionProtocol, choking, choked, v2: bool
    remotePort, queueLimit, introductions, pending, target: int
    age, idle, roundTripMs: float
    uploaded, downloaded, bytesPerSecond: int64
    score, responseMs, completed, rejected, timedOut: int
    reliability: float
    supported, negotiated: seq[string]
    requests, uploads, recentUploads, recentDownloads: seq[OutstandingBlock]
    uploadRequested, uploadSent, uploadCancelled, uploadDeclined: int64
    uploadStatsAvailable, seeding, peerInterested: bool
    when declared(PeerRecord):
      history: seq[PeerRecord]

proc findConnection(client: TorrentClient, task: ConnectionTask): PeerConn =
  for peer in client.activePeers:
    if peer.cachedAddr == task.address and
        connectionToken(peer.connGeneration, peer.connectedAt) == task.connection:
      return peer
  raise newException(ValueError, "This peer has disconnected.")

proc sampleConnection(client: TorrentClient, p: PeerConn): ConnectionSample =
  result.client = peerClientLabel(p.extensions.clientName)
  result.advertised = result.client.len > 0
  let parsed = parsePeerId(p.remotePeerId)
  result.idVersion = peerClientLabel(parsed.version)
  result.idClient = peerClientLabel(parsed.clientName)
  if not result.advertised:
    result.client = if result.idClient.len > 0: result.idClient else: "Unknown"
  result.address = p.cachedAddr
  result.ip = p.ip
  result.direction = if p.inbound: "Incoming" else: "Outgoing"
  result.transport = peerTransportLabel(p.transport)
  # A late CONNECT can change the route while the inspector stays open.
  # The direction records who accepted the socket and never changes.
  result.holepunched = p.transport == ptUtp and p.livePeerSource == srcHolepunch
  result.encryption = peerEncryptionLabel(p.transport, p.mseEncrypted)
  result.remotePort = int(p.remoteListenPort)
  result.choking = p.amChoking
  result.choked = p.peerChoking
  result.seeding = client.state == csSeeding
  result.peerInterested = p.peerInterested
  result.fast = p.peerSupportsFastExt
  result.uploadOnly = p.peerUploadOnly
  when compiles(p.peerShareMode): result.shareMode = p.peerShareMode
  when compiles(p.peerSupportsDht): result.dhtPort = p.peerSupportsDht
  when compiles(p.route.isProxied): result.proxied = p.route.isProxied
  when compiles(p.roundTripMs()): result.roundTripMs = p.roundTripMs()
  result.extensionProtocol = p.peerSupportsExtensions
  result.metadata = p.extensions.supportsExtension("ut_metadata")
  when compiles(p.usingV2): result.v2 = p.usingV2
  when compiles(p.introducedBy):
    if result.holepunched: result.via = p.introducedBy
  when compiles(p.relayedConnections): result.introductions = p.relayedConnections
  when compiles(p.extensions.reqqAdvertised):
    if p.extensions.reqqAdvertised: result.queueLimit = p.extensions.reqq
  when compiles(client.config.peerLocations):
    let location = client.config.peerLocations.lookup(p.ip)
    result.country = location.country
    result.provider = location.provider
  let now = epochTime()
  if p.connectedAt > 0: result.age = max(0.0, now - p.connectedAt)
  if p.lastActivity > 0:
    when compiles(p.requestClock(now)): result.idle = max(0.0, p.requestClock(now) - p.lastActivity)
    else: result.idle = max(0.0, now - p.lastActivity)
  result.uploaded = p.bytesUploaded
  result.downloaded = p.bytesDownloaded
  result.pending = p.pendingRequests
  when declared(peerScheduling):
    let stats = client.peerScheduling(p)
    result.target = stats.target
    result.pending = stats.pending
    result.score = stats.score
    result.reliability = stats.reliability
    result.responseMs = stats.responseMs
    result.completed = stats.completed
    result.rejected = stats.rejected
    result.timedOut = stats.timedOut
    result.bytesPerSecond = stats.bytesPerSecond
  else:
    result.score = -1
    when declared(requestTarget): result.target = client.requestTarget(p)
  for id in 1 .. 255:
    let name = peerClientLabel(p.extensions.lookupRemoteName(ExtensionId(id)))
    if name.len == 0: continue
    let label = name & " (" & $id & ")"
    if p.extensions.localId(name) != 0: result.negotiated.add(label)
    else: result.supported.add(label)
  for i, req in p.activeRequests:
    var deadline = 0.0
    when declared(pieceDeadline): deadline = client.pieceDeadline(req.pieceIdx)
    var pending = OutstandingBlock(piece: req.pieceIdx, offset: req.offset, deadline: deadline)
    if client.pieceMgr != nil: pending.length = client.pieceMgr.blockLength(req.pieceIdx, req.offset)
    when compiles(p.requestAge(i, now)): pending.age = p.requestAge(i, now)
    result.requests.add(pending)
  when compiles(p.recentDownloads()):
    for req in p.recentDownloads():
      result.recentDownloads.add(OutstandingBlock(piece: req.piece, offset: req.offset,
        length: req.length, receivedAt: req.receivedAt, stage: "Received"))
  when compiles(client.peerUploadSnapshot(p)):
    let up = client.peerUploadSnapshot(p)
    result.uploadStatsAvailable = true
    result.uploadRequested = up.requested
    result.uploadSent = up.sent
    result.uploadCancelled = up.cancelled
    result.uploadDeclined = up.declined
    for req in up.pending:
      result.uploads.add(OutstandingBlock(piece: req.piece, offset: req.offset, length: req.length,
        stage: req.stage, age: if req.requestedAt > 0: max(0.0, now - req.requestedAt) else: 0.0))
    for req in up.recent:
      result.recentUploads.add(OutstandingBlock(piece: req.piece, offset: req.offset, length: req.length,
        stage: req.stage, sentAt: req.sentAt,
        age: if req.requestedAt > 0: max(0.0, req.sentAt - req.requestedAt) else: 0.0))
    result.history = client.peerEventsFor(p, up)
  else:
    when compiles(p.queuedUploadBlocks()):
      for req in p.queuedUploadBlocks():
        result.uploads.add(OutstandingBlock(piece: req.piece, offset: req.offset, length: req.length,
                                           stage: "Queued"))
    when declared(PeerRecord):
      for entry in client.recentPeerEvents():
        if p.cachedAddr in [entry.endpoint, entry.via]: result.history.add(entry)

proc connectionAction(id: int, client: TorrentClient, task: ConnectionTask,
                      reply: var UiEvent, sample: var ConnectionSample) =
  if client == nil or gClients.getOrDefault(id) != client or client.state in {csStopping, csStopped}:
    raise newException(ValueError, "Resume this transfer before managing live connections.")
  when declared(disconnectPeer):
    case task.operation
    of "inspect", "ban", "disconnect":
      let p = client.findConnection(task)
      if task.operation == "inspect":
        sample = client.sampleConnection(p)
      else:
        let host = canonicalPeerIp(p.ip)
        if not client.disconnectPeer(task.address, p.connGeneration, task.operation == "ban"):
          raise newException(ValueError, "The connection has changed or the ban list is full.")
        reply.text3 = host
    of "add-peer":
      if not client.addManualPeer(task.address):
        raise newException(ValueError, "Peer is blocked, already connected or ineligible for this transfer.")
    of "unban":
      discard client.removePeerBan(task.address)
      reply.text3 = task.address
    of "set-trackers":
      when declared(replaceTrackers) and declared(restoreTrackers):
        let changed = if task.restore: client.restoreTrackers() else: client.replaceTrackers(task.tiers)
        if not changed:
          raise newException(ValueError, "Only verified public torrents allow tracker changes.")
        if not task.restore: task.tiers = client.trackerTiers()
      else: raise newException(ValueError, "Tracker editing requires an updated engine.")
    of "reannounce":
      when declared(forceReannounce):
        if not client.forceReannounce():
          raise newException(ValueError, "No active tracker can be contacted yet.")
      else: raise newException(ValueError, "Reannounce requires an updated engine.")
    of "history":
      # Handled by performConnectionTask after taking the bounded snapshot.
      discard
    else: raise newException(ValueError, "Unknown peer command.")
  else:
    raise newException(ValueError, "Peer management requires an updated engine.")

proc performConnectionTask(id: int, client: TorrentClient, task: ConnectionTask):
    CpsVoidFuture {.cps.} =
  var reply = UiEvent(kind: uiConnection, torrentId: id, connectionTask: task)
  try:
    if task.operation == "get-profile":
      reply.text2 = $networkReport()
    elif client == nil:
      reply.text = "This transfer is not running."
    else:
      var sample: ConnectionSample
      when declared(uploadSlotLimit):
        var granted, slots: int
      when declared(PeerRecord):
        var records: seq[PeerRecord]
        when declared(olderWebRtcEvents):
          var older: seq[PeerRecord]
      when declared(DhtPeerDials):
        var dials: DhtPeerDials
      when declared(WebTorrentStats):
        var web: WebTorrentStats
      await lock(client.mtx)
      try:
        connectionAction(id, client, task, reply, sample)
        when declared(uploadSlotLimit):
          if task.operation in ["history", "inspect"]:
            granted = client.unchokedPeerCount
            slots = client.uploadSlotLimit
        when declared(PeerRecord):
          if task.operation == "history":
            records = client.recentPeerEvents()
            when declared(olderWebRtcEvents): older = client.olderWebRtcEvents()
          when declared(WebTorrentStats):
            if task.operation == "history": web = client.webTorrentStats()
          if task.operation in ["history", "inspect"]:
            when declared(DhtPeerDials): dials = client.dhtDials
      finally:
        unlock(client.mtx)
      if task.operation in ["inspect", "history"]:
        var report = if task.operation == "inspect": %sample else: newJObject()
        if task.operation == "history":
          when declared(DhtPeerDials): report["recentDhtFailures"] = %recentDhtFailures(records)
          when declared(olderWebRtcEvents): records.includeWebHistory(older)
          when declared(PeerRecord): report["history"] = %records
          else: report["history"] = newJArray()
          when declared(WebTorrentStats):
            if web.offersSent > 0 or web.offersReceived > 0 or web.channelsOpened > 0:
              report["webTorrent"] = %web
        report["limit"] = %client.config.maxPeers
        when declared(uploadSlotLimit):
          report["uploadSlots"] = %slots
          report["uploadGrants"] = %granted
          report["automaticSlots"] = %(client.config.uploadSlots == 0)
        when declared(DhtPeerDials):
          report["dhtDials"] = %dials
        when declared(dhtScrape):
          report["swarm"] = %client.dhtScrape()
          report["dht"] = %client.dhtHealth()
        reply.text2 = $report
  except CatchableError as err:
    reply.text = err.msg
  if not gClosingNetwork: pushEvent(move reply)

proc scheduleClientTask(cmd: BridgeCommand) =
  # A local in the long-lived CPS command loop would retain the last
  # inspected client's piece tables even after pause or removal.
  let client = gClients.getOrDefault(cmd.intParam)
  case cmd.kind
  of cmdConnection:
    trackNetwork(performConnectionTask(cmd.intParam, client, cmd.connectionTask))
  of cmdReadPeers:
    if client != nil: trackNetwork(readVisiblePeers(cmd.intParam, client))
  of cmdReadPieceMap:
    if client != nil: trackNetwork(readVisiblePieces(cmd.intParam, client))
  else: discard
