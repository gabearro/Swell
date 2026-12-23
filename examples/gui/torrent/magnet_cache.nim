## Local BEP 9 info dictionaries. Keep the magnet URI in the session so its
## trackers and original file selection survive cache misses and eviction.

import std/[os, strutils]
import cps/bittorrent/[metainfo, metadata, sha1, utils]
import ./atomic_save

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

proc cacheMagnetInfo*(root, hash, raw, layers: string): bool {.gcsafe.} =
  ## Called once on the blocking pool after metadata exchange. Publish an
  ## atomic, owner-only file and retain any previous copy on write failure.
  let path = cachePath(root, hash)
  if path.len == 0 or raw.len notin 1..MaxCachedBytes or layers.len > MaxCachedBytes - raw.len:
    return false
  try:
    let data = if layers.len > 0: LayerHeader & "d4:info" & raw & "12:piece layers" & layers & "e"
               else: raw
    if data.len > MaxCachedBytes: return false
    let parsed = decodeEntry(hash, data)
    if parsed == nil or parsed.rawInfoDict != raw: return false
    savePrivateFile(path, data)
    result = true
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

proc removeMagnetInfo*(root, hash: string) {.gcsafe.} =
  ## Only remove this application's derived cache entry, never the payload.
  let path = cachePath(root, hash)
  if path.len == 0: return
  try: removeFile(path)
  except OSError: discard
