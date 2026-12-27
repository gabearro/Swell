## Network executor services for adding a torrent and verified-only playback.
## Both are cancelable. Late completions carry a generation/token, and cannot
## mutate the selected torrent or overwrite a newer sheet's file choices.
include ./swarm_preview

type
  MetadataPreview = ref object
    generation: int
    current: TorrentClient
    running: CpsVoidFuture
    latest: BridgeCommand
    swarm: SwarmPreview
    delivered: bool

  PlaybackService = ref object
    generation: int
    current: TorrentClient
    running: CpsVoidFuture
    latest: PlaybackRead
    pendingRead: CpsFuture[string]
    file, rate: int
    anchor, nextOffset: int64

  PlaybackRead = object
    token, id, file, length, rate: int
    offset: int64
    binary, verifiedOnly: bool

proc sourcePreview(cmd: BridgeCommand): PreparedSource {.gcsafe.} =
  new(result)
  if cmd.boolParam:
    result.magnet = parseSourceMagnet(cmd.text)
    result.meta = loadSourceMagnet(result.magnet, cmd.indexExclusions)
    # A cached preview reads only the verified file list. Check tracker
    # provenance before any network lookup or actual transfer admission.
    if result.meta == nil: cmd.checkMagnetSource(result.magnet)
  else:
    new(result.meta)
    result.meta[] = loadMetainfo(cmd.text, "", cmd.indexExclusions)

proc previewJSON(info: TorrentInfo, selected: seq[int]): string =
  let priorities = magnetPriorities(info.files.len, selected)
  # Emit one record at a time. Building a full JSON object graph for an
  # archive of 100k files costs far more memory than the final UTF-8 reply.
  result = "{\"name\":" & $(%info.name) & ",\"infoHash\":\"" & info.magnetCacheKey &
           "\",\"pieceLength\":" & $info.pieceLength & ",\"files\":["
  for i, f in info.files:
    if i != 0: result.add(',')
    let priority = if priorities.len == 0: "normal" else: priorities[i]
    let pad = when compiles(f.padLength): f.padLength else: 0'i64
    result.add("{\"path\":")
    result.add($(%f.path))
    result.add(",\"length\":")
    result.addInt(f.length)
    result.add(",\"padLength\":")
    result.addInt(pad)
    result.add(",\"priority\":\"")
    result.add(priority)
    result.add("\"}")
  result.add("]}")

proc swarmActive(service: MetadataPreview): bool =
  service.swarm != nil and service.swarm.running != nil and not service.swarm.running.finished

when declared(cekMetadataReady):
  proc waitForMetadata(tc: TorrentClient, service: MetadataPreview,
                       cmd: BridgeCommand): CpsVoidFuture {.cps.} =
    var failure = "Could not obtain torrent metadata. Try again or add the magnet directly."
    while true:
      let event = await tc.events.recv()
      # cekStarted follows the exact HTTPS source check, including its
      # privacy decision. A peer lookup can now proceed alongside the count.
      if event.kind == cekStarted and service.swarm == nil and
          service.generation == cmd.metadataGeneration and not gClosingNetwork:
        service.swarm = beginSwarm(cmd, tc.metainfo)
      if event.kind == cekMetadataReady: return
      if event.kind == cekError: failure = event.errMsg
      if event.kind == cekStopped: raise newException(ValueError, failure)

  proc previewMagnet(service: MetadataPreview, cmd: BridgeCommand,
                     source: PreparedSource): CpsVoidFuture {.cps.} =
    let client = discoveryClient(cmd, source.magnet, preview = true)
    client.bandwidthLimiter = transferBandwidth()
    service.current = client
    let started = client.start()
    let received = withTimeout(waitForMetadata(client, service, cmd), 45_000)
    await waitAll(received)
    # A stopped announce can take seconds. Protect both identities first.
    cmd.indexExclusions.excludeMetadata(client.metainfo.info)
    if client.metainfo.info.isPrivate and service.swarm != nil:
      service.swarm.publishSwarm("private")
      service.swarm.stop()
    client.stop()
    await waitAll(started)
    if service.current == client: service.current = nil
    if cmd.metadataGeneration != service.generation or gClosingNetwork: return
    received.read()
    new(source.meta)
    source.meta[] = client.metainfo
    let key = source.magnet.sourceKey
    await storeMagnet(key, client.metainfo.rawInfoDict, client.metainfo.rawPieceLayers,
                      client.metainfo.magnetHints)

else:
  proc previewMagnet(service: MetadataPreview, cmd: BridgeCommand,
                     source: PreparedSource): CpsVoidFuture =
    failedVoidFuture(newException(ValueError,
      "This engine needs the magnet to be added before it can load metadata."))

proc formatPreview(source: PreparedSource): CpsFuture[string] =
  spawnBlocking(proc(): string {.gcsafe.} =
    previewJSON(source.meta.info, source.magnet.selectedFiles))

proc previewTask(service: MetadataPreview, cmd: BridgeCommand): CpsVoidFuture {.cps.} =
  if service.generation != cmd.metadataGeneration or gClosingNetwork: return
  var response = UiEvent(kind: uiPreview, torrentId: -1,
                         metadataGeneration: cmd.metadataGeneration, text: cmd.text)
  try:
    let source = await spawnBlocking(proc(): PreparedSource {.gcsafe.} = sourcePreview(cmd))
    let resolvingMagnet = cmd.boolParam and source.meta == nil
    if service.generation == cmd.metadataGeneration and not gClosingNetwork and source.meta == nil:
      await previewMagnet(service, cmd, source)
    if source.meta != nil and service.generation == cmd.metadataGeneration and not gClosingNetwork:
      if service.swarm == nil: service.swarm = beginSwarm(cmd, source.meta[])
      var formatted = await formatPreview(source)
      response.text2 = move formatted
      response.expectedLayout = source.meta.info.magnetCacheKey
      response.protocol.isPrivate = source.meta.info.isPrivate
      # Only a successful first resolution establishes the exact source.
      # A cache hit verifies the file list, never a new URI's tracker.
      response.freshPrivateMagnet = response.protocol.isPrivate and resolvingMagnet and
        not cmd.originalPrivateMagnet
      if not response.protocol.isPrivate and not cmd.boolParam:
        response.trackerTiers = publicSuggestions(originalTiers(source.meta.announce, source.meta.announceList))
      (response.hashV1, response.hashV2) = verifiedAliases(source.meta.info)
  except CatchableError as err:
    response.text3 = err.msg
  if service.generation == cmd.metadataGeneration and not gClosingNetwork:
    service.delivered = true
    pushEvent(move response)
  # Files and choices are already usable while slow scrapes drain.
  if service.swarmActive: await waitAll(service.swarm.running)
  service.swarm = nil

proc drainPreviews(service: MetadataPreview): CpsVoidFuture {.cps.} =
  # Keep one worker and at most one replacement during rapid source edits.
  while not gClosingNetwork and service.latest.text.len > 0 and
      service.latest.metadataGeneration == service.generation:
    let cmd = move(service.latest)
    await service.previewTask(cmd)

proc schedulePreview(service: MetadataPreview, cmd: BridgeCommand) =
  service.generation = cmd.metadataGeneration
  service.latest = cmd
  service.delivered = false
  service.swarm.stop()
  if service.current != nil: service.current.stop()
  if cmd.text.len > 0 and (service.running == nil or service.running.finished):
    service.running = service.drainPreviews()

proc playbackRead(text: string): PlaybackRead =
  if text.len > 2048: raise newException(ValueError, "Invalid media range.")
  let data = parseJson(text)
  result.token = data{"token"}.getInt(-1)
  result.id = data{"id"}.getInt(-1)
  result.file = data{"file"}.getInt(-1)
  result.length = data{"length"}.getInt(-1)
  result.offset = data{"offset"}.getBiggestInt(-1)
  result.rate = data{"rate"}.getInt(0)
  result.verifiedOnly = data{"verifiedOnly"}.getBool(false)
  if result.token < 0 or result.id < 0 or result.file < 0 or result.length notin 0..65536 or
     result.offset < 0 or result.rate notin 0..1_000_000_000:
    raise newException(ValueError, "Invalid media range.")

when declared(readPlayback) and declared(setPlaybackWindow):
  proc prioritizePlayback(tc: TorrentClient, file: int, offset, span, rate: int64): CpsVoidFuture =
    when declared(setStreamingWindow):
      tc.setStreamingWindow(file, offset, span, rate)
    else:
      tc.setPlaybackWindow(file, offset, span, rate)

  proc retryablePlayback(err: ref CatchableError): bool =
    when declared(PlaybackPendingError):
      err of PlaybackPendingError
    else:
      "not been verified" in err.msg or err.msg == "Playback was interrupted"

  proc playbackTask(service: PlaybackService, req: PlaybackRead, generation: int): CpsVoidFuture {.cps.} =
    if generation != service.generation or gClosingNetwork: return
    var reply = %*{"token": req.token}
    let tc = gClients.getOrDefault(req.id)
    try:
      if service.current != nil and (service.current != tc or req.length == 0):
        let prior = service.current
        service.current = nil
        await prior.clearPlaybackWindow()
        if generation != service.generation or gClosingNetwork: return
      if req.length > 0:
        if tc == nil or tc.state notin {csDownloading, csSeeding}:
          raise newException(ValueError, "Resume this transfer to play its media.")
        # Quick Look samples an already verified prefix. Looking at a
        # file must not start a streaming window or reprioritize pieces.
        if not req.verifiedOnly:
          # Refresh the deadline once per advance through the window or on
          # seek, instead of re-running the scheduler for every 64 KiB read.
          let rate = if req.rate == 0: 1_048_576'i64 else: req.rate.int64
          let span = clamp(rate * 20, 2_097_152'i64, 33_554_432'i64)
          # A jump inside the old window (especially to a small file's
          # trailer) must not wait behind all its earlier missing pieces.
          let jumpAhead = req.offset > service.nextOffset and req.offset - service.nextOffset > 65_536
          if service.current != tc or service.file != req.file or service.rate != req.rate or jumpAhead or
              req.offset < service.anchor or req.offset - service.anchor >= span div 4:
            await tc.prioritizePlayback(req.file, req.offset, span, rate)
            service.current = tc
            service.anchor = req.offset
            service.file = req.file
            service.rate = req.rate
            if generation != service.generation or gClosingNetwork: return
          service.nextOffset = req.offset + min(req.length.int64, high(int64) - req.offset)
        let pending = tc.readPlayback(req.file, req.offset, req.length)
        service.pendingRead = pending
        let bytes = await pending
        if req.binary:
          # A fixed-size little-endian token followed by verified bytes.
          # Never publish audio or video buffers as part of the view state.
          if generation == service.generation and not gClosingNetwork:
            var packet = newString(8 + bytes.len)
            for i in 0 ..< 8: packet[i] = char((req.token.uint64 shr (8 * i)) and 255)
            if bytes.len > 0: copyMem(addr packet[8], unsafeAddr bytes[0], bytes.len)
            pushEvent(UiEvent(kind: uiPlayback, torrentId: req.id, boolParam: true, text: move packet))
          return
        reply["data"] = %b64.encode(bytes)
    except CatchableError as err:
      if retryablePlayback(err):
        reply["waiting"] = %true
      else: reply["error"] = %err.msg
    if req.length > 0 and generation == service.generation and not gClosingNetwork:
      pushEvent(UiEvent(kind: uiPlayback, torrentId: req.id, text: $reply))

else:
  proc playbackTask(service: PlaybackService, req: PlaybackRead, generation: int): CpsVoidFuture =
    pushEvent(UiEvent(kind: uiPlayback, torrentId: req.id, text: $(%*{"token": req.token,
      "error": "Playback requires a newer torrent engine."})))
    completedVoidFuture()

proc withdrawRead(service: PlaybackService) =
  # readPlayback cancels its caller's wait. The disk queue still owns any
  # in-flight filesystem operation until it has actually finished.
  let pending = service.pendingRead
  if pending != nil and not pending.finished: pending.cancel()

proc drainPlayback(service: PlaybackService): CpsVoidFuture {.cps.} =
  # One worker and one replaceable request, even while scrubbing rapidly.
  while not gClosingNetwork:
    let generation = service.generation
    let request = service.latest
    await playbackTask(service, request, generation)
    service.pendingRead = nil
    if generation == service.generation: break

proc schedulePlayback(service: PlaybackService, text: string, binary: bool) =
  try:
    var req = playbackRead(text)
    req.binary = binary
    let busy = service.running != nil and not service.running.finished
    service.latest = req
    inc service.generation
    if busy: service.withdrawRead()
    else: service.running = service.drainPlayback()
  except CatchableError as err:
    pushEvent(UiEvent(kind: uiPlayback, torrentId: -1, text: $(%*{"token": -1, "error": err.msg})))
