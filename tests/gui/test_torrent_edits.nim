## Exercise duplicate reviews and undo using the same serialized actions as
## the windows. The command mailbox stays local and has no network worker.
import std/[tempfiles, uri]
include ../../examples/gui/torrent/bridge
include "bridge_actions.nim.inc"

const
  firstTracker = "https://one.example.org/announce"
  anotherTracker = "udp://two.example.org:6969/announce"
  webTracker = "wss://web.example.org/"
  fixedHash = "ab".repeat(20)
  link = "magnet:?xt=urn:btih:" & fixedHash

proc reset() =
  bridgeResetForTest()
  gEventLoopRunning = true
  gRuntime.shuttingDown = false
  gRuntime.portMappingEnabled = false
  gRuntime.workerError = ""
  gRuntime.maxConcurrent = "0"
  gShutdownComplete.store(false)
  gDownloadDir = getEnv("HOME")
  gDirtyMask = 0

proc addFixture(paused = true, privateSource = false, magnet = false): int {.discardable.} =
  let n = gNextTorrentId
  let key = if n == 0: fixedHash else: n.toHex(40).toLowerAscii
  let path = if magnet: "" else: getEnv("HOME") / ("source-" & $n & ".torrent")
  let source = if magnet: "magnet:?xt=urn:btih:" & key else: ""
  let id = registerTorrent("demo-" & $n, "", paused, @["normal", "high"],
    torrentPath = path, magnetUri = source, infoHash = key, hashV1 = key,
    privateTorrent = privateSource, downloadDir = gDownloadDir)
  doAssert id == n
  let ts = addr gTorrents[^1]
  ts.fileInfo = @[(path: "one", length: 64'i64), (path: "two", length: 64'i64)]
  ts.openingSource = false
  ts.pieceLength = 64
  ts.pieceCount = 2
  ts.totalSize = 128
  ts.wantedBytes = 128
  ts.wantedRemaining = 128
  ts.trackerTiers = @[@[firstTracker]]
  ts[].refreshTrackerList()
  gSelectedTorrentId = id
  discard gCommandQueue.drainAll()
  id

proc propose(urls: varargs[string]): DuplicateOffer =
  var source = link
  for url in urls: source.add("&tr=" & encodeUrl(url))
  let reply = issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, source)])
  result = gRuntime.duplicate
  doAssert result != nil and gShowAddTorrent and result.id == 0
  let raw = reply.stringValue(fldDuplicateInfo)
  doAssert parseJson(raw)["ticket"].getInt == result.ticket
  for key in ["passkey", "secret", "announce", "127.0.0.1", "://", fixedHash]:
    doAssert key notin raw

proc answer(ticket: int, choice: string, parent = "") =
  library("", "duplicate", $(%*{"ticket": ticket, "choice": choice, "folder": parent}))

proc reviewTests() =
  reset()
  addFixture()
  let offer = propose(firstTracker, "https://ONE.example.org/announce", anotherTracker,
      "udp://TWO.example.org:6969/announce", webTracker, "https://127.0.0.1/announce",
      "https://private.internal/announce", "https://foo.example.org/secret/announce",
      "https://foo.example.org/announce?passkey=secret")
  doAssert offer.verified and not offer.privateSource
  doAssert offer.hosts == @["two.example.org", "web.example.org"], $offer.hosts
  doAssert offer.merged == @[@[firstTracker], @[anotherTracker], @[webTracker]]
  doAssert gTorrents[0].paused and not gTorrents[0].connections.overrideTrackers
  doAssert gCommandQueue.drainAll().len == 0
  let old = offer.ticket
  # The user or a different window edited the original list mid-review.
  gTorrents[0].trackerTiers = @[@[firstTracker], @[webTracker]]
  answer(old, "merge")
  doAssert gShowAddTorrent and gRuntime.addError.len > 0
  doAssert old != offer.ticket and offer.hosts == @["two.example.org"]
  answer(old, "resume")
  doAssert gTorrents[0].paused and gCommandQueue.drainAll().len == 0
  answer(offer.ticket, "merge")
  doAssert not gShowAddTorrent and gRuntime.duplicate == nil and gDetailTab == 3
  doAssert gTorrents.len == 1 and gTorrents[0].paused
  doAssert gTorrents[0].connections.tiers == @[@[firstTracker], @[webTracker], @[anotherTracker]]
  doAssert gTorrents[0].trackerCount == 3 and gTrackers.len == 3
  answer(offer.ticket, "resume")
  doAssert gTorrents[0].paused and gCommandQueue.drainAll().len == 0
  let again = propose(anotherTracker)
  doAssert again.hosts.len == 0
  answer(again.ticket, "resume")
  doAssert not gTorrents[0].paused and not gShowAddTorrent
  doAssert gCommandQueue.drainAll().len == 1
  echo "PASS: public, distinct tracker tiers require fresh explicit approval, protected URLs stay hidden"

proc privateAndPending() =
  reset()
  addFixture(privateSource = true)
  let privateOffer = propose(anotherTracker)
  doAssert privateOffer.privateSource and privateOffer.proposed.len == 0 and privateOffer.hosts.len == 0
  answer(privateOffer.ticket, "merge")
  doAssert gShowAddTorrent and not gTorrents[0].connections.overrideTrackers
  answer(privateOffer.ticket, "cancel")
  doAssert not gShowAddTorrent and gTorrents[0].paused
  reset()
  addFixture()
  gTorrents[0].metadataPending = true
  let pending = propose(anotherTracker)
  let stale = pending.ticket
  doAssert not pending.verified and pending.hosts.len == 0
  answer(stale, "merge")
  doAssert gShowAddTorrent and gTorrents[0].trackerCount == 1
  gTorrents[0].metadataPending = false
  gTorrents[0].protocol.isPrivate = true
  gTorrents[0].refreshDuplicate()
  doAssert pending.verified and pending.ticket != stale
  doAssert pending.hosts.len == 0 and pending.proposed.len == 0
  answer(stale, "cancel")
  doAssert gShowAddTorrent
  issue(tagHideAddTorrent)
  doAssert not gShowAddTorrent and gRuntime.duplicate == nil
  issue(tagShowAddTorrent)
  answer(pending.ticket, "resume")
  doAssert gShowAddTorrent and gTorrents[0].paused and gRuntime.duplicate == nil
  issue(tagHideAddTorrent)
  reset()
  addFixture()
  var dup = propose(anotherTracker)
  issue(tagAddTorrentFromMagnet, [input(fldAddMagnetLink, "magnet:?xt=urn:btih:" & "de".repeat(20))])
  doAssert gRuntime.duplicate == dup and gTorrents.len == 1
  gTorrents[0].infoHash = "cc".repeat(20)
  answer(dup.ticket, "merge")
  doAssert gShowAddTorrent and not gTorrents[0].connections.overrideTrackers
  answer(dup.ticket, "cancel")
  reset()
  addFixture()
  doAssert addSource(link, true, gDownloadDir, true, background = true)
  doAssert gRuntime.duplicate == nil and gTorrents.len == 1
  # A duplicate .torrent must carry a bound preview for any endpoint merge.
  let path = gTorrents[0].torrentFilePath
  gRuntime.addPreviewSource = path
  gRuntime.previewHash = fixedHash
  gRuntime.previewTrackers = publicSuggestions(@[@[firstTracker, anotherTracker]])
  doAssert addSource(path, false, gDownloadDir, true, expected = fixedHash, reviewDuplicate = true)
  dup = gRuntime.duplicate
  doAssert dup.hosts == @["two.example.org"]
  gRuntime.previewTrackers.setLen(0)
  doAssert dup.proposed.len == 1
  answer(dup.ticket, "show")
  doAssert gDetailTab == 0 and gTorrents[0].trackerCount == 1
  echo "PASS: cancel, private metadata, repeated submission, preview binding, changed identity and background imports"

proc lateReview() =
  reset()
  addFixture(false)
  let row = addr gTorrents[0]
  row.metadataPending = true
  row.fileInfo.setLen(0)
  row.pieceCount = 0
  let review = propose(anotherTracker)
  let stale = review.ticket
  doAssert not review.verified
  var sample = UiEvent(kind: uiProgress, torrentId: 0, totalPieces: 2, pieceLength: 64,
    fileInfo: @[(path: "one", length: 64'i64), (path: "two", length: 64'i64)],
    torrentFormat: "v1", hashV1: fixedHash)
  doAssert injectEvent(gRuntime, sample)
  discard processUiEvents()
  doAssert review.verified and review.ticket != stale and review.hosts == @["two.example.org"]
  let valid = review.ticket
  # Ordinary rate changes must not dismiss a valid review or change its token.
  sample.fileInfo.setLen(0)
  for i in 1..16:
    sample.floatParam2 = i.float
    doAssert injectEvent(gRuntime, sample)
    discard processUiEvents()
    doAssert review.ticket == valid
  answer(stale, "merge")
  doAssert gShowAddTorrent and gRuntime.connectionRequests.len == 0
  sample.protocol.isPrivate = true
  doAssert injectEvent(gRuntime, sample)
  discard processUiEvents()
  doAssert review.ticket != valid and review.privateSource and review.proposed.len == 0
  answer(valid, "merge")
  doAssert gShowAddTorrent and gRuntime.connectionRequests.len == 0
  answer(review.ticket, "cancel")
  reset()
  addFixture(false)
  let hybrid = propose(anotherTracker)
  hybrid.expectedV2 = "ed".repeat(32)
  gTorrents[0].refreshDuplicate()
  doAssert not hybrid.verified and hybrid.hosts.len == 0
  answer(hybrid.ticket, "merge")
  doAssert gShowAddTorrent and gRuntime.connectionRequests.len == 0
  gTorrents[0].hashV2 = hybrid.expectedV2
  gTorrents[0].refreshDuplicate()
  doAssert hybrid.verified and hybrid.hosts.len == 1
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: 0))
  discard processUiEvents()
  doAssert gRuntime.duplicate == nil and gRuntime.addError.len > 0
  echo "PASS: metadata and privacy changes invalidate stale reviews, keep stable rates and require both hybrid identities"

proc liveReview() =
  reset()
  addFixture(false)
  let ticket = propose(anotherTracker).ticket
  answer(ticket, "merge")
  doAssert gRuntime.connectionRequests.len == 1 and gTorrents[0].trackerCount == 1
  let pending = gCommandQueue.drainAll()
  doAssert pending.len == 1 and pending[0].kind == cmdConnection
  let task = pending[0].connectionTask
  let retry = propose(anotherTracker).ticket
  answer(retry, "merge")
  doAssert gShowAddTorrent and gCommandQueue.drainAll().len == 0
  discard finishConnection(UiEvent(torrentId: 0, connectionTask: task, text: "busy"))
  doAssert gTorrents[0].trackerCount == 1
  answer(retry, "merge")
  let active = gCommandQueue.drainAll()[0].connectionTask
  discard finishConnection(UiEvent(torrentId: 0, connectionTask: task))
  doAssert gTorrents[0].trackerCount == 1 and gRuntime.connectionRequests.len == 1
  discard finishConnection(UiEvent(torrentId: 0, connectionTask: active))
  doAssert gTorrents[0].trackerCount == 2 and gRuntime.connectionRequests.len == 0
  discard finishConnection(UiEvent(torrentId: 0, connectionTask: active))
  doAssert gTorrents[0].trackerCount == 2
  reset()
  addFixture()
  let locate = propose().ticket
  answer(locate, "locate", "relative")
  doAssert gTorrents[0].location == nil and gShowAddTorrent
  let destination = getEnv("HOME") / "Existing"
  createDir(destination)
  answer(locate, "locate", destination)
  doAssert gTorrents[0].location != nil and not gShowAddTorrent, gStatusText
  doAssert gTorrents[0].downloadDir != destination
  echo "PASS: active merge waits for a successful worker reply, file reuse enters the verified relink path"

proc undoToken(): string =
  let latest = gRuntime.edits.latest
  if latest != nil: result = $latest.serial

proc undo() =
  let key = undoToken()
  doAssert key.len > 0
  library("", "undo", key)
  doAssert undoToken() != key

proc editTests() =
  reset()
  for i in 0..2: addFixture()
  library("2", "priority", "first")
  doAssert queueOrder() == @[2, 0, 1]
  let first = undoToken()
  library("1", "before", "0")
  doAssert queueOrder() == @[2, 1, 0]
  addFixture()
  library("", "undo", first)
  doAssert queueOrder() == @[2, 1, 0, 3]
  undo()
  doAssert queueOrder() == @[2, 0, 1, 3] and gTorrents[2].policy.priority == "first"
  undo()
  doAssert queueOrder() == @[0, 1, 2, 3] and gTorrents[2].policy.priority == "normal"
  doAssert undoToken() == ""
  gSelectedTorrentId = 0
  issue(tagSetFilePriority, [input(fldActionTorrentId, 0), input(fldActionPriority, "high")])
  let earlier = undoToken()
  doAssert earlier.len > 0 and gTorrents[0].filePriorities == @["high", "high"]
  issue(tagSetFilePriority, [input(fldActionTorrentId, 0), input(fldActionPriority, "high")])
  doAssert undoToken() == earlier
  issue(tagDownloadOnlyFile, [input(fldActionTorrentId, 1)])
  doAssert gTorrents[0].filePriorities == @["skip", "normal"]
  gSelectedTorrentId = 3
  undo()
  doAssert gTorrents[0].filePriorities == @["high", "high"] and undoToken() == earlier
  undo()
  doAssert gTorrents[0].filePriorities == @["normal", "high"] and undoToken() == ""
  issue(tagSetAllFilePriorities, [input(fldActionPriority, "stream")])
  doAssert gTorrents[^1].filePriorities == @["stream", "stream"]
  undo()
  doAssert gTorrents[^1].filePriorities == @["normal", "high"]
  echo "PASS: undo queue and file priority changes by live identity, preserving new rows and ignoring stale commands"

proc incrementalFileEdits() =
  reset()
  addFixture()
  addFixture()
  const count = 32_768
  let transfer = addr gTorrents[1]
  for i in 2..<count:
    transfer.fileInfo.add(("part-" & $i, 64'i64))
    transfer.filePriorities.add("normal")
  transfer.pieceCount = count
  transfer.totalSize = (count * 64).float
  transfer.wantedBytes = transfer.totalSize
  transfer.wantedRemaining = transfer.totalSize
  let owner = issue(tagSelectTorrent, [input(fldSelectedTorrentId, 1), input(fldDetailTab, 1)], 3)
  doAssert owner.stringValue(fldFiles).len > 1_000_000 and gFiles.len == count
  let edit = [input(fldActionTorrentId, count-1), input(fldActionPriority, "high")]
  let updated = issue(tagSetFilePriority, edit, 3)
  doAssert updated.statePatch.len < 512 and updated.stringValue(fldTorrents).len == 0
  let files = parseJson(updated.stringValue(fldFiles, bridgeTypeIndexedUpdate))
  doAssert files["indices"].len == 1 and files["indices"][0].getInt == count-1
  doAssert files["items"][0]["priority"].getStr == "high" and gFiles[^1].priority == "high"
  let reverted = issue(tagLibraryCommand, [input(fldLibraryOperation, "undo"),
    input(fldLibraryValue, undoToken())], 3 or RowCapability)
  doAssert reverted.stringValue(fldFiles, RowValueType).len in 1..128
  doAssert gFiles[^1].priority == "normal" and undoToken() == ""
  let late = issue(tagSetFilePriority, [input(fldSelectedTorrentId, 0), input(fldDetailTab, 4),
    input(fldActionTorrentId, 0), input(fldActionPriority, "skip")], 3)
  doAssert gSelectedTorrentId == 1 and gDetailTab == 1 and late.statePatch.len == 0
  doAssert gFiles[0].priority == "normal" and gTorrents[0].filePriorities[0] == "normal"
  reset()
  addFixture(paused = false)
  doAssert issue(tagResumeAll, [], 3).stringValue(fldTorrents).len == 0
  echo "PASS: one file priority and Undo patch one of 32,768 rows, stale file actions and redundant Resume All are inert"

proc beginRemoval(id: int, delete = false) =
  issue(tagRemoveTorrent, [input(fldActionTorrentId, id), input(fldRemoveDeleteFiles, delete)])
  doAssert findTorrentById(id).removalPending
  if not delete: doAssert undoToken().len == 0
  discard gCommandQueue.drainAll()

proc acknowledgeRemoval(id: int) =
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: id))
  discard processUiEvents()
  doAssert findTorrentIdx(id) < 0

proc removeFixture(id: int, delete = false) =
  beginRemoval(id, delete)
  acknowledgeRemoval(id)

proc unavailableSourceRemoval() =
  # A missing original may be reported by the opener, a paused metadata
  # read, or drive discovery. No stop can be required for a dormant file.
  for status in [tsError, tsPaused, tsWaiting]:
    reset()
    addFixture()
    let id = addFixture()
    let missing = gTorrents[^1].torrentFilePath
    doAssert not fileExists(missing)
    gTorrents[^1].clearActivity()
    gTorrents[^1].status = status
    gTorrents[^1].paused = status == tsPaused
    gTorrents[^1].fileInfo.setLen(0)
    gTorrents[^1].errorText = "Cannot open the original torrent"
    if status == tsPaused: gRuntime.workerError = "Transfer service stopped"
    issue(tagShowRemoveConfirm, [input(fldActionTorrentId, id)])
    issue(tagConfirmRemove, [input(fldActionTorrentId, id)])
    doAssert not gShowRemoveConfirm and findTorrentIdx(id) < 0
    doAssert gTorrents.len == 1 and gSelectedTorrentId == -1
    doAssert missing notin gPathOwners and undoToken().len > 0
    for cmd in gCommandQueue.drainAll(): doAssert cmd.kind != cmdRemoveTorrent
    doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: id,
      text: "Late metadata error"))
    discard processUiEvents()
    doAssert gTorrents.len == 1 and gTorrents[0].errorText == ""
    gRuntime.workerError = ""
    undo()
    doAssert gTorrents.len == 2 and gTorrents[^1].id != id and gTorrents[^1].paused
    doAssert gTorrents[^1].torrentFilePath == missing and not fileExists(missing)
  for kind in ["active", "magnet", "delete", "pending stop"]:
    reset()
    addFixture(magnet = kind == "magnet")
    gTorrents[0].clearActivity()
    gTorrents[0].status = tsError
    gTorrents[0].clientActive = kind == "active"
    gTorrents[0].pausePending = kind == "pending stop"
    beginRemoval(0, delete = kind == "delete")
  echo "PASS: missing source is forgotten immediately without a worker, with undo and stale reply isolation"

proc lateDuplicateTests() =
  const alias = "de".repeat(32)
  let session = sessionFile.expandTilde.normalizedPath
  doAssert session.startsWith(getEnv("HOME") & DirSep)
  proc copySource(name: string, paused = false): int =
    result = registerTorrent(name, "", paused, @["skip", "normal"],
      torrentPath = getEnv("HOME") / (name & ".torrent"), downloadDir = gDownloadDir)
    gSelectedTorrentId = result
    discard gCommandQueue.drainAll()
  proc collision(id: int, stopping = false): UiEvent =
    let layout = UiEvent(hashV1: fixedHash, hashV2: alias, protocol: ProtocolSnapshot(isPrivate: true),
      trackerTiers: @[@["https://tracker.invalid/private"]])
    result = duplicateEvent(id, 0, fixedHash, layout, stopping)
    doAssert result.trackerTiers.len == 0 and result.announceUrls.len == 0
  proc drain(closing: bool) =
    if closing: saveFinalPauses()
    else: discard processUiEvents()
  for closing in [false, true]:
    for order in ["stable", "paused", "removed", "duplicate", "separate"]:
      reset()
      addFixture(privateSource = true)
      let id = copySource("incoming", paused = order == "paused")
      if order notin ["stable", "paused"]: beginRemoval(0)
      let removed = UiEvent(kind: uiTorrentRemoved, torrentId: 0)
      if closing: issue(tagAppShutdown)
      discard gCommandQueue.drainAll()
      if order == "removed": doAssert injectEvent(gRuntime, removed)
      var report = collision(id)
      if order == "paused":
        report.kind = uiPausedMetadata
        report.intParam = 2
        report.metadataGeneration = 1
        doAssert injectEvent(gRuntime, report)
        drain(closing)
        doAssert gTorrents.len == 2
        report.metadataGeneration = 0
      doAssert injectEvent(gRuntime, report)
      if order == "separate":
        drain(closing)
        doAssert findTorrentById(id).paused and gRuntime.pendingDuplicates[0] == id
        doAssert claimHash(fixedHash, 99) == 0
      if order in ["duplicate", "separate"]: doAssert injectEvent(gRuntime, removed)
      drain(closing)
      doAssert gTorrents.len == 1 and gRuntime.pendingDuplicates.len == 0
      doAssert gCommandQueue.drainAll().len == 0
      doAssert flushSessionSave().len == 0
      let entries = parseFile(session)["torrents"]
      doAssert entries.len == 1 and entries[0]["paused"].getBool
      let row = addr gTorrents[0]
      if order in ["stable", "paused"]:
        doAssert row.id == 0 and row.filePriorities == @["normal", "high"]
        doAssert entries[0]["path"].getStr.endsWith("source-0.torrent")
      else:
        doAssert row.id == id and not row.clientActive and not row.openingSource
        doAssert row.paused and not row.pausePending and row.errorText.len > 0
        doAssert row.filePriorities == @["skip", "normal"] and row.protocol.isPrivate
        doAssert entries[0]["path"].getStr.endsWith("incoming.torrent")
        doAssert entries[0]["private"].getBool and entries[0]["hashV2"].getStr == alias
        doAssert claimHash(fixedHash, 99) == id and claimHash(alias, 99) == id
        if not closing:
          undo()
          doAssert gTorrents.len == 1 and gTorrents[0].id == id
  echo "PASS: duplicate ownership survives both removal orders and split polls, including the final session drain"

  for failure in [false, true]:
    reset()
    addFixture(privateSource = true)
    let id = copySource("first")
    let later = copySource("later", paused = true)
    beginRemoval(0)
    doAssert injectEvent(gRuntime, collision(id))
    var offline = collision(later)
    offline.kind = uiPausedMetadata
    offline.intParam = 2
    doAssert injectEvent(gRuntime, offline)
    discard processUiEvents()
    doAssert findTorrentIdx(later) == -1 and gSelectedTorrentId == id
    doAssert gRuntime.pendingDuplicates.len == 1
    if failure:
      reportWorkerFailure("interrupted stop")
    else:
      acknowledgeRemoval(0)
    doAssert 0 notin gOwnerKeys
    doAssert gRuntime.pendingDuplicates.len == 0 and claimHash(fixedHash, 99) == id
    doAssert claimHash(alias, 99) == id
  reset()
  addFixture(privateSource = true)
  let paused = copySource("paused", paused = true)
  beginRemoval(0)
  var offline = collision(paused)
  offline.kind = uiPausedMetadata
  offline.intParam = 2
  gDirtyMask = 0
  doAssert injectEvent(gRuntime, offline)
  discard processUiEvents()
  doAssert (gDirtyMask and dmTorrents) != 0 and findTorrentById(paused).protocol.isPrivate
  acknowledgeRemoval(0)
  doAssert claimHash(fixedHash, 99) == paused
  reset()
  addFixture(privateSource = true)
  let first = copySource("first")
  let second = copySource("second")
  beginRemoval(0)
  doAssert injectEvent(gRuntime, collision(first))
  discard processUiEvents()
  beginRemoval(first)
  doAssert injectEvent(gRuntime, collision(second))
  discard processUiEvents()
  acknowledgeRemoval(first)
  acknowledgeRemoval(0)
  doAssert gTorrents.len == 1 and gTorrents[0].id == second
  doAssert claimHash(fixedHash, 99) == second and gRuntime.pendingDuplicates.len == 0
  echo "PASS: a later paused copy, cancelled replacement or failed stop cannot strand the retiring owner’s hashes"

  reset()
  let owner = registerTorrent("v2", "", true, @[], torrentPath = getEnv("HOME") / "v2.torrent",
    infoHash = alias, hashV2 = alias, privateTorrent = true)
  let resolving = registerTorrent("resolving", "", false, @[], magnetUri = link, infoHash = fixedHash)
  beginRemoval(owner)
  doAssert injectEvent(gRuntime, collision(resolving, stopping = true))
  discard processUiEvents()
  let stop = gCommandQueue.drainAll()
  doAssert stop.len == 1 and stop[0].kind == cmdPauseTorrent and stop[0].intParam == resolving
  issue(tagResumeTorrent, [input(fldActionTorrentId, resolving)])
  doAssert gCommandQueue.drainAll().len == 0 and findTorrentById(resolving).pausePending
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: resolving))
  acknowledgeRemoval(owner)
  issue(tagResumeTorrent, [input(fldActionTorrentId, resolving)])
  let start = gCommandQueue.drainAll()
  doAssert start.len == 1 and start[0].kind == cmdAddTorrentMagnet and start[0].originalPrivateMagnet
  echo "PASS: a late hybrid duplicate joins its old client stop before a restricted resume"

proc queuedFixtures(): seq[int] =
  for n, i in queueOrder():
    doAssert gTorrents[i].policy.position == n
    if not gTorrents[i].removalPending:
      result.add(parseInt(gTorrents[i].name[5..^1]))

proc removalOrderTests() =
  for reversed in [false, true]:
    for first in [0, 1]:
      reset()
      for _ in 1..4: addFixture()
      beginRemoval(first)
      beginRemoval(1 - first)
      if reversed:
        acknowledgeRemoval(1 - first)
      else:
        acknowledgeRemoval(first)
        doAssert undoToken().len == 0
      acknowledgeRemoval(if reversed: first else: 1 - first)
      undo()
      doAssert queuedFixtures() == @[1 - first, 2, 3], $queuedFixtures()
      undo()
      doAssert queuedFixtures() == @[0, 1, 2, 3], $queuedFixtures()
  reset()
  for _ in 1..4: addFixture()
  beginRemoval(0)
  removeFixture(2)
  undo()
  doAssert queuedFixtures() == @[1, 2, 3] and undoToken() == ""
  acknowledgeRemoval(0)
  undo()
  doAssert queuedFixtures() == @[0, 1, 2, 3]
  for undoWhileStopping in [false, true]:
    reset()
    for _ in 1..4: addFixture()
    library("2", "before", "0")
    beginRemoval(0)
    library("3", "before", "2")
    if not undoWhileStopping: acknowledgeRemoval(0)
    doAssert queuedFixtures() == @[3, 2, 1]
    undo()
    doAssert queuedFixtures() == @[2, 1, 3]
    if undoWhileStopping: acknowledgeRemoval(0)
    undo()
    doAssert queuedFixtures() == @[2, 0, 1, 3]
    undo()
    doAssert queuedFixtures() == @[0, 1, 2, 3]
  reset()
  for _ in 1..5: addFixture()
  removeFixture(2)
  removeFixture(0, delete = true)
  addFixture()
  undo()
  doAssert queuedFixtures() == @[1, 2, 3, 4, 5]
  echo "PASS: removal order survives both stop orders, overlapping Undo, queue moves, permanent deletes and additions"

proc offlineFileTests() =
  for magnet in [false, true]:
    reset()
    let target = addFixture(magnet = magnet)
    let files = gTorrents[0].fileInfo
    let other = addFixture()
    library($other, "priority", "first")
    let earlier = undoToken()
    gSelectedTorrentId = target
    issue(tagSetFilePriority, [input(fldActionTorrentId, 1), input(fldActionPriority, "stream")])
    issue(tagDownloadOnlyFile, [input(fldActionTorrentId, 1)])
    removeFixture(target)
    undo()
    let row = addr gTorrents[^1]
    let pending = gCommandQueue.drainAll()
    doAssert pending.len == 1 and pending[0].kind == cmdReadMetadata
    let missing = inspectPaused(pending[0])
    doAssert missing.fileInfo.len == 0 and (missing.text.len == 0) == magnet
    doAssert injectEvent(gRuntime, missing)
    discard processUiEvents()
    doAssert row.paused and row.fileInfo.len == 0 and row.wantedBytes == 64
    issue(tagSelectTorrent, [input(fldSelectedTorrentId, if magnet: row.id else: other),
                             input(fldDetailTab, 1)], 3)
    if magnet: doAssert gFiles.len == 0
    row.completion = CompletionMove(target: getEnv("HOME") / "done", due: true)
    row.allocatedBytes = 64
    undo()
    doAssert row.filePriorities == @["normal", "stream"] and row.allocatedBytes == 0
    doAssert row.spacePending and row.wantedBytes == 0 and row.wantedRemaining == 0
    doAssert not row.completion.due and row.completion.skippedOnDisk == @[true, false]
    undo()
    doAssert row.filePriorities == @["normal", "high"] and row.paused
    doAssert undoToken() == earlier and gCommandQueue.drainAll().len == 0
    # A late metadata result must recompute using the restored priorities.
    doAssert injectEvent(gRuntime, UiEvent(kind: uiPausedMetadata, torrentId: row.id,
      text3: row.infoHash, metadataGeneration: row.metadataGeneration, fileInfo: files,
      intParam: 2, pieceLength: 64, floatParam: 128, filePriorities: @["skip", "normal"]))
    discard processUiEvents()
    doAssert row.wantedBytes == 128 and not row.spacePending
    doAssert row.filePriorities == @["normal", "high"] and not row.completion.due
    undo()
    doAssert findTorrentById(other).policy.priority == "normal" and undoToken() == ""
  for mismatch in ["hash", "count", "priority"]:
    reset()
    addFixture()
    library("0", "priority", "background")
    let earlier = undoToken()
    issue(tagSetFilePriority, [input(fldActionTorrentId, 1), input(fldActionPriority, "stream")])
    removeFixture(0)
    undo()
    let row = addr gTorrents[0]
    row.openingSource = true
    undo()
    doAssert undoToken() != earlier and row.filePriorities[1] == "stream"
    row.openingSource = false
    case mismatch
    of "hash": row.infoHash = "ab".repeat(32)
    of "count": row.filePriorities.setLen(1)
    else: row.filePriorities[1] = "sequential"
    let before = row.filePriorities
    undo()
    doAssert row.filePriorities == before and undoToken() == earlier and gStatusText.len > 0
    undo()
    doAssert row.policy.priority == "normal" and undoToken() == ""
  echo "PASS: offline file Undo guards identities, selections and completion, retries busy rows and preserves older edits"

proc privateRemovalTest() =
  reset()
  let alias = "de".repeat(32)
  let id = registerTorrent("opening", "", false, @[], magnetUri = link,
    infoHash = fixedHash, downloadDir = gDownloadDir)
  gTorrents[0].connections.overrideTrackers = true
  gTorrents[0].connections.tiers = @[@[anotherTracker]]
  beginRemoval(id)
  # Authentication succeeded just before stop, but disk verification did
  # not finish. Only this event knows the magnet is a private hybrid.
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: id,
    text3: fixedHash, hashV1: fixedHash, hashV2: alias, protocol: ProtocolSnapshot(isPrivate: true)))
  discard processUiEvents()
  doAssert gTorrents.len == 0
  doAssert gRuntime.indexExclusions.excludes(fixedHash) and gRuntime.indexExclusions.excludes(alias)
  undo()
  doAssert gTorrents.len == 1
  let row = addr gTorrents[0]
  doAssert row.protocol.isPrivate and row.hashV1 == fixedHash and row.hashV2 == alias
  doAssert not row.connections.overrideTrackers and row.connections.tiers.len == 0
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdAddTorrentMagnet
  doAssert commands[0].originalPrivateMagnet
  echo "PASS: Undo retains private magnet restrictions and both identities before the first verified piece map"

proc undoCacheOwnership() =
  reset()
  let id = addFixture(magnet = true)
  beginRemoval(id)
  var cache: ref RemovedMagnet
  new(cache)
  cache.info = repeat('m', 131_072)
  cache.hints = "hints"
  let bytes = cast[uint](addr cache.info[0])
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: id, undoCache: move cache))
  discard processUiEvents()
  doAssert gTorrents.len == 0 and gCommandQueue.count.load() == 0
  doAssert cast[uint](addr gRuntime.edits.latest.metadata.info[0]) == bytes
  # Simulate the noncritical mailbox cap without allocating 16,384 commands.
  gCommandQueue.count.store(MailboxMaxCapacity)
  undo()
  gCommandQueue.count.store(0)
  doAssert gTorrents.len == 0 and cast[uint](addr gRuntime.edits.latest.metadata.info[0]) == bytes
  undo()
  let commands = gCommandQueue.drainAll()
  doAssert commands.len == 1 and commands[0].kind == cmdUndoCache and undoToken() == ""
  doAssert cast[uint](addr commands[0].undoCache.info[0]) == bytes and commands[0].undoCache.hints == "hints"
  echo "PASS: Undo retains one magnet cache allocation through a rejected enqueue and successful retry"

proc removalTests() =
  for replaced in [false, true]:
    reset()
    addFixture(paused = false)
    let deadline = int(epochTime()) + 600
    gRuntime.bandwidthChoices.pauseUntil = deadline
    gTorrents[0].policy.resumedDuringPause = deadline
    removeFixture(0)
    if replaced: doAssert setTemporaryPause(initHashSet[int](), true, deadline)
    undo()
    doAssert gTorrents.len == 1 and gTorrents[0].clientActive != replaced
    doAssert (gTorrents[0].temporaryPause == deadline) == replaced
  echo "PASS: undo respects a new global pause with an identical deadline"
  reset()
  gRuntime.maxConcurrent = "1"
  for _ in 1..3: addFixture(paused = false)
  gTorrents[0].clientActive = false
  gTorrents[0].status = tsQueued
  gTorrents[0].probeRetiredAt = 100
  gTorrents[1].clientActive = true
  gTorrents[1].status = tsDownloading
  library("0", "before", "2")
  undo()
  doAssert queueOrder() == @[0, 1, 2] and gTorrents[0].probeRetiredAt == 100
  doAssert not gTorrents[1].pausePending and gCommandQueue.drainAll().len == 0
  echo "PASS: moving and undoing a retired probe does not preempt a busy download"
  for failure in [uiWorkerError, uiDuplicate]:
    reset()
    addFixture()
    addFixture()
    library("0", "priority", "background")
    let older = undoToken()
    doAssert older.len > 0
    issue(tagRemoveTorrent, [input(fldActionTorrentId, 1), input(fldRemoveDeleteFiles, false)])
    doAssert undoToken().len == 0
    doAssert injectEvent(gRuntime, UiEvent(kind: failure, torrentId: 1, intParam: 0))
    discard processUiEvents()
    doAssert undoToken() == older
  echo "PASS: a worker failure or duplicate cancellation cannot strand earlier undo actions"
  reset()
  addFixture()
  addFixture()
  library("0", "priority", "background")
  let before = gTorrents[0]
  removeFixture(0)
  let removed = undoToken()
  undo()
  doAssert gTorrents.len == 2 and gTorrents[1].id == 2 and gTorrents[1].paused
  doAssert gTorrents[1].infoHash == before.infoHash and gTorrents[1].policy.priority == "background"
  doAssert gTorrents[1].filePriorities == before.filePriorities
  doAssert findExistingTorrentIdx(before.torrentFilePath, before.infoHash) == 1
  library("", "undo", removed)
  doAssert gTorrents.len == 2 and gTorrents[1].policy.priority == "background"
  undo()
  doAssert gTorrents[1].policy.priority == "normal" and queueOrder() == @[1, 0]
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentRemoved, torrentId: 0))
  discard processUiEvents()
  doAssert gTorrents.len == 2
  removeFixture(2)
  let newID = registerTorrent("new", "", true, @[], torrentPath = before.torrentFilePath, infoHash = before.infoHash)
  undo()
  doAssert gTorrents.len == 2 and gTorrents[1].name == "new" and gTorrents[1].id == newID
  removeFixture(newID, delete = true)
  doAssert undoToken().len == 0
  var history: LibraryEdits
  for n in 1..8192:
    history.pushEdit(LibraryEdit(kind: editQueue, resolved: true, order: @[n, n+1]))
    doAssert history.stack.len == min(n, MaxUndoEdits)
    doAssert history.latest.serial == n
  history.pushEdit(LibraryEdit(kind: editRemove, target: 77))
  doAssert history.latest == nil
  doAssert not history.finishRemoval(77, newString(MaxUndoBytes + 1), nil)
  doAssert history.stack.len == 0
  echo "PASS: stopped removal, restored ID and ordering, stale stop, re-add collision, delete exclusion and bounded stack"

block:
  let home = createTempDir("swell-edits-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  ensureInit()
  reviewTests()
  privateAndPending()
  lateReview()
  liveReview()
  unavailableSourceRemoval()
  lateDuplicateTests()
  editTests()
  incrementalFileEdits()
  removalTests()
  removalOrderTests()
  privateRemovalTest()
  undoCacheOwnership()
  offlineFileTests()
  gEventLoopRunning = false
