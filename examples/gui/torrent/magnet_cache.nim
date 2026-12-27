## Local BEP 9 info dictionaries. Keep the magnet URI in the session so its
## trackers and original file selection survive cache misses and eviction.

import std/[os, strutils]
import cps/bittorrent/[metainfo, metadata, sha1, utils]
import ./atomic_save
when declared(MagnetSourceHints):
  import cps/bittorrent/[bencode, magnet_sources]

const MaxCachedBytes = 64 * 1024 * 1024
const LayerHeader = "CPS52\x01"

proc magnetCacheKey*(info: TorrentInfo): string =
  ## A v2-only swarm must use the full SHA-256 digest on disk, even when
  ## that swarm resolved to a hybrid. Never persist its 20-byte routing key.
  when declared(MagnetLink):
    if info.infoHashV2 != default(Hash256) and info.infoHashV2.truncated == info.infoHash:
      return bytesToHex(info.infoHashV2)
  info.infoHashHex

when declared(MagnetLink):
  proc magnetCacheKey*(magnet: MagnetLink): string =
    ## Dual-topic links use the same entry as their v1 exact topic. Loading
    ## still authenticates both identities.
    if magnet.hasV1: bytesToHex(magnet.infoHash) else: bytesToHex(magnet.infoHashV2)

proc cachePath(root, hash: string): string =
  if hash.len in [40, 64] and hash.allCharsInSet(HexDigits):
    result = root / "Metadata" / (hash.toLowerAscii & ".info")

proc decodeEntry(hash: string, data: sink string): ref TorrentMetainfo {.gcsafe.} =
  new(result)
  when declared(MagnetLink):
    if data.startsWith(LayerHeader):
      result[] = parseTorrent(data[LayerHeader.len .. ^1])
      if result.info.metaVersion != 2 or not result.info.layersComplete or
          result.rawPieceLayers.len == 0: return nil
      if hash.len == 64:
        if cmpIgnoreCase(hash, bytesToHex(result.info.infoHashV2)) != 0: return nil
      elif not result.info.hasV1 or cmpIgnoreCase(hash, result.info.infoHashHex) != 0:
        return nil
      return
  # Older v1 cache entries contain only the original BEP 9 info bytes.
  let actual = sha1(data)
  if cmpIgnoreCase(bytesToHex(actual), hash) != 0: return nil
  when compiles((proc() {.gcsafe.} = discard parseRawInfoDict("", default(array[20, byte])))):
    result.info = parseRawInfoDict(data, actual)
  else:
    # Older bencode releases omit gcsafe on a recursive forward declaration.
    {.cast(gcsafe).}: result.info = parseRawInfoDict(data, actual)
  when declared(MagnetLink):
    if result.info.metaVersion == 2: return nil
  result.rawInfoDict = move data

proc saveEntry(path, hash, raw, layers: string): ref TorrentMetainfo {.gcsafe.} =
  ## Called once on the blocking pool after metadata exchange. Publish an
  ## atomic, owner-only file and retain any previous copy on write failure.
  if path.len == 0 or raw.len notin 1..MaxCachedBytes or layers.len > MaxCachedBytes - raw.len:
    return
  let data = if layers.len > 0: LayerHeader & "d4:info" & raw & "12:piece layers" & layers & "e"
             else: raw
  if data.len > MaxCachedBytes: return
  let parsed = decodeEntry(hash, data)
  if parsed == nil or parsed.rawInfoDict != raw: return
  savePrivateFile(path, data)
  result = parsed

when declared(MagnetSourceHints):
  const MaxSourceBytes = 160 * 1024

  proc encodedHints(hash: string, hints: MagnetSourceHints): string =
    # Never save the exact source URL, direct magnet parameters, manual
    # overrides or peer suggestions. Only the engine's public hints qualify.
    let clean = sanitizeMagnetHints(hints)
    if clean.sourceKey.len == 0 or (clean.trackerTiers.len == 0 and clean.webSeeds.len == 0):
      return
    let entry = bDict()
    entry["hash"] = bStr(hash.toLowerAscii)
    entry["source"] = bStr(clean.sourceKey)
    let tiers = bList()
    for tier in clean.trackerTiers:
      let row = bList()
      for url in tier: row.listVal.add(bStr(url))
      tiers.listVal.add(row)
    entry["trackers"] = tiers
    let seeds = bList()
    for url in clean.webSeeds: seeds.listVal.add(bStr(url))
    entry["seeds"] = seeds
    result = encode(entry)

  proc loadHints(path, key: string): MagnetSourceHints =
    # This file is optional. Bind it to the verified topic here and let
    # applyMagnetHints validate the source digest and each URL on every use.
    try:
      if not fileExists(path): return
      let file = open(path, fmRead)
      defer: file.close()
      let size = file.getFileSize()
      if size notin 1..MaxSourceBytes: return
      var data = newString(int(size))
      if file.readBuffer(addr data[0], data.len) != data.len: return
      let entry = decode(data)
      if entry.requireStr("hash") != key.toLowerAscii: return
      let tiers = entry.getOrDefault("trackers")
      let seeds = entry.getOrDefault("seeds")
      if tiers == nil or tiers.kind != bkList or tiers.listVal.len > 128 or
          seeds == nil or seeds.kind != bkList or seeds.listVal.len > 16: return
      var hints = MagnetSourceHints(sourceKey: entry.requireStr("source"))
      var remaining = 128
      for tier in tiers.listVal:
        if tier.kind != bkList or tier.listVal.len notin 1..remaining: return
        remaining -= tier.listVal.len
        var row: seq[string]
        for item in tier.listVal:
          if item.kind != bkStr or item.strVal.len notin 1..480: return
          row.add(item.strVal)
        hints.trackerTiers.add(move row)
      for item in seeds.listVal:
        if item.kind != bkStr or item.strVal.len notin 1..2048: return
        hints.webSeeds.add(item.strVal)
      result = move hints
    except CatchableError:
      discard

  proc cacheMagnetInfo*(root, hash, raw, layers: string, hints: MagnetSourceHints): bool {.gcsafe.} =
    ## Publish the authenticated metadata first. A failed supplemental
    ## write must not make the file list unavailable.
    try:
      let path = cachePath(root, hash)
      let parsed = saveEntry(path, hash, raw, layers)
      if parsed == nil: return false
      let sidecar = path.changeFileExt("sources")
      let data = if parsed.info.isPrivate: "" else: encodedHints(hash, hints)
      if data.len == 0:
        removeFile(sidecar)
      elif data.len <= MaxSourceBytes:
        savePrivateFile(sidecar, data)
      else:
        return false
      result = true
    except CatchableError:
      result = false

proc cacheMagnetInfo*(root, hash, raw, layers: string): bool {.gcsafe.} =
  when declared(MagnetSourceHints):
    cacheMagnetInfo(root, hash, raw, layers, MagnetSourceHints())
  else:
    try:
      result = saveEntry(cachePath(root, hash), hash, raw, layers) != nil
    except CatchableError:
      result = false

proc cacheMagnetInfo*(root, hash, raw: string): bool {.gcsafe.} =
  ## Store a v1 magnet's exact info dictionary without piece layers.
  cacheMagnetInfo(root, hash, raw, "")

proc loadEntry(root, key: string, trackers: seq[string]): ref TorrentMetainfo {.gcsafe.} =
  ## A missing or invalid cache entry is a normal magnet bootstrap. Verify
  ## the exact received bytes against the original magnet before parsing.
  let path = cachePath(root, key)
  try:
    if not fileExists(path) or getFileSize(path) notin 1..MaxCachedBytes: return
    var raw = readFile(path)
    if raw.len > MaxCachedBytes: return
    result = decodeEntry(key, move raw)
    if result == nil: return
    when compiles(result.trackersFromMagnet):
      result.trackersFromMagnet = true
    if trackers.len > 0:
      result.announce = trackers[0]
      for tracker in trackers: result.announceList.add(@[tracker])
  except CatchableError:
    result = nil

proc loadMagnetInfo*(root: string, hash: array[20, byte],
                     trackers: seq[string]): ref TorrentMetainfo {.gcsafe.} =
  ## Load metadata authenticated by a v1 exact topic, preserving trackers.
  loadEntry(root, bytesToHex(hash), trackers)

when declared(MagnetLink):
  proc loadMagnetInfo*(root: string, magnet: MagnetLink): ref TorrentMetainfo {.gcsafe.} =
    ## Require every exact topic supplied by the magnet and keep its active
    ## swarm when a v2-only link resolves to a hybrid.
    result = loadEntry(root, magnet.magnetCacheKey, magnet.trackers)
    if result == nil: return
    if magnet.infoHashV2 != default(Hash256) and result.info.infoHashV2 != magnet.infoHashV2:
      return nil
    if not magnet.hasV1:
      if result.info.metaVersion != 2 or magnet.infoHashV2.truncated != magnet.infoHash: return nil
      result.info.infoHash = magnet.infoHash
    when declared(MagnetSourceHints):
      var hints: MagnetSourceHints
      if not result.info.isPrivate and magnet.exactSources.len > 0:
        let key = magnet.magnetCacheKey
        hints = loadHints(cachePath(root, key).changeFileExt("sources"), key)
      result[].applyMagnetHints(magnet, hints)

type RemovedMagnet* = object
  info*, hints*: string

proc captureRemovedMagnet*(root, hash: string, limit: int): RemovedMagnet {.gcsafe.} =
  ## Short-lived undo only. Keep at most one bounded in-memory copy, never a
  ## second on-disk copy of a removed transfer or its tracker credentials.
  let path = cachePath(root, hash)
  if path.len == 0: return
  try:
    if not fileExists(path) or symlinkExists(path): return
    let file = open(path, fmRead)
    defer: file.close()
    let n = file.getFileSize()
    if n notin 1 .. min(limit, MaxCachedBytes): return
    var data = newString(n.int)
    if file.readBuffer(addr data[0], data.len) != data.len: return
    result.info = move data
    when declared(MagnetSourceHints):
      let sidecar = path.changeFileExt("sources")
      if not symlinkExists(sidecar):
        let safe = encodedHints(hash, loadHints(sidecar, hash))
        if safe.len <= min(limit - result.info.len, MaxSourceBytes):
          result.hints = safe
  except CatchableError: discard

proc restoreRemovedMagnet*(root, hash: string, cached: RemovedMagnet): bool {.gcsafe.} =
  ## Reauthenticate the precise topic and layers on the blocking pool.
  ## Supplemental hints are sanitized on capture and rechecked on load.
  let path = cachePath(root, hash)
  if path.len == 0 or cached.info.len notin 1 .. MaxCachedBytes: return
  try:
    let meta = decodeEntry(hash, cached.info)
    if meta == nil: return
    savePrivateFile(path, cached.info)
    result = true
    when declared(MagnetSourceHints):
      if cached.hints.len in 1 .. MaxSourceBytes and not meta.info.isPrivate:
        savePrivateFile(path.changeFileExt("sources"), cached.hints)
  except CatchableError: discard

proc removeMagnetInfo*(root, hash: string) {.gcsafe.} =
  ## Only remove this application's derived cache entry, never the payload.
  let path = cachePath(root, hash)
  if path.len == 0: return
  for file in [path, path.changeFileExt("sources")]:
    try: removeFile(file)
    except OSError: discard
