## Automatic imports have two phases. Validate files off the UI thread, then
## consume the result only if the matching feed or watch task is still active.
## A raw magnet needs no file I/O. It is parsed by addSource at admission.
proc sourceItems(node: JsonNode): seq[ImportItem] =
  if node.kind != JArray or node.len notin 1..8:
    raise newException(ValueError, "Check the automatic import batch.")
  for value in node:
    let source = value.getStr
    if source.len == 0 or source.len > 64 * 1024:
      raise newException(ValueError, "An import source is missing or too long.")
    result.add(ImportItem(source: source))

proc preferredMetadata(items: openArray[ImportItem], index: int): int =
  # A feed may present the magnet before its matching .torrent. Keep the
  # verified file at the pair's first position without changing unrelated
  # entries. An explicit magnet selection must retain its file choices.
  if not items[index].source.toLowerAscii.startsWith("magnet:"): return
  try:
    let magnet = parseSourceMagnet(items[index].source)
    if magnet.selectedFiles.len > 0: return
    let key = magnet.sourceKey
    for j in index + 1 ..< items.len:
      let candidate = addr items[j]
      if candidate.error.len > 0 or candidate.expectedHash.len == 0: continue
      if key != candidate.expectedHash and key != candidate.aliases.v2: continue
      when declared(MagnetLink):
        if magnet.infoHashV2 != default(typeof(magnet.infoHashV2)) and
            bytesToHex(magnet.infoHashV2) != candidate.aliases.v2: continue
      return j + 1
  except ValueError:
    discard  # addSource reports per-item errors during admission.

proc importOrder(items: openArray[ImportItem]): seq[int] =
  # Batches are bounded to eight entries. Return results in their original
  # order even when a checked file takes its matching magnet's queue slot.
  for i, item in items:
    let preferred = item.preferredFile - 1
    if preferred in i + 1 ..< items.len and preferred notin result: result.add(preferred)
    if i notin result: result.add(i)

proc inspectImports(batch: ImportBatch, keys: DhtExclusions = nil): UiEvent {.gcsafe.} =
  for item in batch.items.mitems:
    if item.source.toLowerAscii.startsWith("magnet:"): continue
    try:
      if item.source.splitFile.ext.toLowerAscii != ".torrent" or
          getFileSize(item.source) notin 1'i64..(16'i64 shl 20):
        raise newException(ValueError, "Expected a torrent file up to 16 MiB.")
      # Bind the later open to the same info dictionary. Keep the two
      # identities of a hybrid without retaining eight decoded piece lists.
      let meta = loadMetainfo(item.source, "", keys)
      item.privateTorrent = meta.info.isPrivate
      item.expectedHash = meta.info.magnetCacheKey
      item.aliases = verifiedAliases(meta.info)
    except CatchableError:
      item.error = "A torrent file could not be read or was invalid. It will be retried."
  for i in 0 ..< batch.items.len:
    batch.items[i].preferredFile = preferredMetadata(batch.items, i)
  UiEvent(kind: uiImportsChecked, torrentId: -1, imports: batch)

proc rememberImports(batch: ImportBatch) =
  # Up to three scans run concurrently. A cancelled task never submits its
  # receipt, so bound retained results even when a source is edited often.
  if batch == nil: return
  if gRuntime.checkedImports.len >= 8: gRuntime.checkedImports.delete(0)
  gRuntime.checkedImports.add(batch)
  markDirty(dmCheckedImports)

proc validateImports(sources, token: string) =
  if token.len notin 1..64 or not token.allCharsInSet(HexDigits + {'-'}): return
  let batch = ImportBatch(token: token)
  try:
    batch.items = sourceItems(parseJson(sources))
    if enqueueCommand(BridgeCommand(kind: cmdValidateImports, imports: batch)): return
    batch.error = "The transfer service is busy. Imports will be retried."
  except CatchableError as err:
    batch.error = err.msg
  rememberImports(batch)

proc takeImports(request: JsonNode): seq[ImportItem] =
  if request.kind == JArray:
    result = sourceItems(request)
    for item in result:
      if not item.source.toLowerAscii.startsWith("magnet:"):
        raise newException(ValueError, "Check torrent files before importing.")
    return
  let token = request{"token"}.getStr
  for i, batch in gRuntime.checkedImports:
    if token == batch.token:
      let ready = move gRuntime.checkedImports[i]
      gRuntime.checkedImports.delete(i)
      markDirty(dmCheckedImports)
      if ready.error.len > 0: raise newException(ValueError, ready.error)
      return move ready.items
  raise newException(ValueError, "The file check expired. Imports will be retried.")
