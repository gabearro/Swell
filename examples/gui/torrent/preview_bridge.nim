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
    paused: PausedMediaReader
    file, rate: int
    anchor, nextOffset: int64

  PlaybackRead = object
    paused: ref PausedMediaFile
    token, id, file, length, rate: int
    offset: int64
    binary, verifiedOnly: bool

  PausedMediaReader = ref object
    source: ref PausedMediaFile
    storage: StorageManager
    fileStart: int64
    piece: int
    buffer: string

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

proc pausedMediaForRead(text: string): ref PausedMediaFile =
  # Never read the worker's client table from the UI thread, or pass a
  # pointer into the mutable library to the disk pool. Active transfers
  # keep the normal fast path and do not parse the request here.
  let ts = findTorrentById(gSelectedTorrentId)
  if ts == nil or ts.status != tsPaused or not ts.paused or ts.clientActive or
      ts.pausePending or ts.removalPending or ts.recheckPending or ts.location != nil or
      ts.volumePending or ts.waitForVolume or ts.openingSource or ts.infoHash.len == 0: return
  var req: PlaybackRead
  try: req = playbackRead(text)
  except ValueError: return
  let i = req.file
  if req.id != ts.id or req.length == 0 or i notin 0 ..< ts.fileInfo.len or
      (i < ts.filePriorities.len and ts.filePriorities[i] == "skip") or
      (ts.progress != 1 and (i >= ts.fileProgress.len or ts.fileProgress[i] != 1)): return
  let file = ts.fileInfo[i]
  if req.offset > file.length - req.length: return
  new(result)
  result[] = PausedMediaFile(id: ts.id, file: i, generation: ts.metadataGeneration,
    hash: ts.infoHash, torrent: ts.torrentFilePath, magnet: ts.magnetUri,
    folder: ts.downloadDir, volume: ts.volumeId, seedSource: ts.seedSource,
    path: file.path, length: file.length)

proc openPausedMedia(source: PausedMediaFile): StorageManager {.gcsafe.} =
  # Use only saved metadata. No client, tracker, magnet resolution, file
  # creation, resume writes or stream deadlines are needed for a pause.
  var meta: TorrentMetainfo
  if source.magnet.len > 0:
    let cached = loadSourceMagnet(parseSourceMagnet(source.magnet))
    if cached == nil: raise newException(ValueError, "The saved torrent metadata is unavailable.")
    meta = move cached[]
  else:
    meta = loadMetainfo(source.torrent, source.hash)
  let info {.cursor.} = meta.info
  if source.hash.len == 0 or cmpIgnoreCase(source.hash, info.magnetCacheKey) != 0 or
      source.file notin 0 ..< info.files.len or info.files[source.file].path != source.path or
      info.files[source.file].length != source.length or source.folder.len == 0:
    raise newException(ValueError, "The saved file changed. Reopen this transfer before playing it.")
  let destination = inspectDestination(source.folder.expandTilde)
  if source.volume.len > 0 and source.volume != destination.volumeId:
    raise newException(StorageError, "Reconnect the original download drive before playing this file.")
  let kind = case source.seedSource
    of "file": sskFile
    of "folder": sskFolder
    of "": sskNone
    else: raise newException(StorageError, "Unrecognized read-only seed source.")
  result = newStorageManager(info, destination.parent / info.name, source.volume,
    seedSource = kind, fileCacheBudget = newFileCacheBudget(0))
  # An explicit all-false mask opens ordinary payloads read-only. Never
  # use an empty mask here (that would select and preallocate every file).
  # The zero handle budget releases every read before the worker returns.
  result.openFiles(selected = newSeq[bool](info.files.len))

proc pausedRange(reader: PausedMediaReader, offset: int64, length: int): string {.gcsafe.} =
  let source {.cursor.} = reader.source
  if length notin 1..65536 or offset < 0 or offset > source.length - length:
    raise newException(ValueError, "Invalid media range.")
  if reader.storage == nil:
    reader.storage = openPausedMedia(source[])
    reader.fileStart = reader.storage.info.fileOffset(source.file)
    reader.piece = -1
  let info {.cursor.} = reader.storage.info
  result = newString(length)
  var copied = 0
  while copied < length:
    let position = reader.fileStart + offset + copied
    let piece = int(position div info.pieceLength)
    if piece notin 0 ..< info.pieceCount:
      raise newException(StorageError, "Invalid media piece.")
    if reader.piece != piece:
      # Progress from a paused session is enough to offer Play, never
      # enough to trust disk bytes. Verify the entire covering piece,
      # including adjacent files, BEP 52 padding or saved skip fragments.
      reader.piece = -1
      reset reader.buffer
      let size = info.pieceSize(piece)
      if size notin 1 .. 64 * 1024 * 1024:
        raise newException(StorageError, "Resume this transfer to play unusually large pieces.")
      var buffer = reader.storage.readPiece(piece, size)
      if not info.pieceCheck(piece).checkPiece(buffer):
        raise newException(StorageError, "This file changed on disk. Recheck the transfer before playing it.")
      reader.buffer = move buffer
      reader.piece = piece
    let first = int(position mod info.pieceLength)
    let count = min(length - copied, reader.buffer.len - first)
    if count <= 0: raise newException(StorageError, "Invalid media piece range.")
    copyMem(addr result[copied], unsafeAddr reader.buffer[first], count)
    copied += count

proc readPausedRange(reader: PausedMediaReader, req: PlaybackRead): CpsFuture[string] =
  spawnBlocking(proc(): string {.gcsafe.} = reader.pausedRange(req.offset, req.length))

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
    if req.length == 0 or req.paused == nil or tc != nil or
        (service.paused != nil and service.paused.source[] != req.paused[]):
      service.paused = nil
    try:
      if service.current != nil and (service.current != tc or req.length == 0):
        let prior = service.current
        service.current = nil
        await prior.clearPlaybackWindow()
        if generation != service.generation or gClosingNetwork: return
      if req.length > 0:
        if req.paused != nil and tc != nil:
          raise newException(ValueError, "The transfer restarted. Reopen the preview.")
        if req.paused == nil and (tc == nil or tc.state notin {csDownloading, csSeeding}):
          raise newException(ValueError, "Resume this transfer to play its media.")
        # Quick Look samples an already verified prefix. Looking at a
        # file must not start a streaming window or reprioritize pieces.
        if req.paused == nil and not req.verifiedOnly:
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
        var bytes: string
        if req.paused != nil:
          if service.paused == nil:
            service.paused = PausedMediaReader(source: req.paused)
          # A blocking read owns the piece buffer until it completes. A
          # newer seek supersedes its reply, never reuses it concurrently.
          bytes = await service.paused.readPausedRange(req)
        else:
          let pending = tc.readPlayback(req.file, req.offset, req.length)
          service.pendingRead = pending
          bytes = await pending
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

proc schedulePlayback(service: PlaybackService, text: string, binary: bool,
                      paused: ref PausedMediaFile = nil) =
  try:
    var req = playbackRead(text)
    if paused != nil and req.id == paused.id and req.file == paused.file:
      req.paused = paused
    # A close may be superseded before the drain reaches it. Detach the
    # reader here too so reopening always verifies the current disk bytes.
    # An outstanding disk task retains its own reader until it returns.
    if req.length == 0 or req.paused == nil: service.paused = nil
    req.binary = binary
    let busy = service.running != nil and not service.running.finished
    service.latest = req
    inc service.generation
    if busy: service.withdrawRead()
    else: service.running = service.drainPlayback()
  except CatchableError as err:
    pushEvent(UiEvent(kind: uiPlayback, torrentId: -1, text: $(%*{"token": -1, "error": err.msg})))
