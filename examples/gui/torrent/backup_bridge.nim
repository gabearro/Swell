## Included by bridge.nim before loadSession. A restore is a one-shot request
## from the local File menu. The archive never supplies a filesystem target.
## Only a clean shutdown can approve the request for the next launch.
const
  BackupSessionLimit = 64 * 1024 * 1024
  BackupTotalLimit = 1024 * 1024 * 1024
  BackupPending = ".restore-request"
  BackupResult = ".restore-result"
  BackupStage = ".restore-stage"
  BackupReady = ".restore-ready"

var preparedBackup: string

proc checkBackup(ok: bool) =
  if not ok: raise newException(ValueError, "Invalid or incomplete library backup.")

func backupToken(token: string): bool =
  token.len == 32 and token.allCharsInSet(HexDigits)

proc backupDirectory(token: string): string =
  checkBackup(token.backupToken)
  result = sessionDir.expandTilde / ("Restored-" & token)
  var s: Stat
  checkBackup(lstat(result.cstring, s) == 0 and S_ISDIR(s.st_mode) and
              s.st_uid == geteuid() and (s.st_mode and Mode(0o077)) == 0)

proc backupFileSize(path: string, maximum = BackupSessionLimit): int =
  var s: Stat
  checkBackup(lstat(path.cstring, s) == 0 and S_ISREG(s.st_mode) and
              s.st_uid == geteuid() and (s.st_mode and Mode(0o077)) == 0 and
              s.st_size > 0 and s.st_size <= maximum)
  s.st_size.int

proc readBackupFile(path: string, maximum = BackupSessionLimit): string =
  let length = backupFileSize(path, maximum)
  let file = open(path, fmRead)
  defer: file.close()
  result = newString(length)
  checkBackup(file.readBuffer(addr result[0], length) == length and file.getFileSize() == length)

proc captureBackupSnapshot(request: string) =
  ## A fresh committed snapshot includes edits still in the coalescing writer.
  ## Do not start a restore in the middle of swapping or deleting a transfer.
  if not gSessionLoaded or gRuntime.shuttingDown or gRuntime.sessionWriteBlocked or preparedBackup.len > 0 or
      gRuntime.sessionWarning.len > 0 or gRuntime.sessionSaveError.len > 0 or
      gTorrents.anyIt(it.location != nil or it.removalPending):
    raise newException(ValueError, "Finish pending file changes and resolve any library errors first.")
  try:
    let root = sessionDir.expandTilde
    if request.startsWith("restore-"):
      # The last character is the user's explicit choice about network settings.
      checkBackup(request.len == 41 and request[^1] in {'0', '1'})
      let token = request[8 .. ^2]
      let stage = backupDirectory(token)
      discard backupFileSize(stage / "session.json")
      checkBackup(readBackupFile(stage / BackupStage, 32) == token and
                  not fileExists(stage / BackupReady) and not fileExists(stage / "Previous session.json"))
      checkBackup(not fileExists(root / BackupPending) and not symlinkExists(root / BackupPending))
      savePrivateFile(root / BackupPending, token & request[^1])
      preparedBackup = token & request[^1]
    else:
      checkBackup(request.backupToken)
      let path = root / (".backup-" & request & ".json")
      checkBackup(not fileExists(path) and not symlinkExists(path))
      let snapshot = buildSessionJson()
      checkBackup(snapshot.len <= BackupSessionLimit)
      savePrivateFile(path, snapshot)
  except CatchableError:
    raise newException(ValueError, "Could not prepare the library. Check available disk space and try again.")

proc armPendingBackup() =
  if preparedBackup.len == 0: return
  let request = move preparedBackup
  if not gRuntime.shuttingDown or gEventLoopRunning or gRuntime.sessionWriteBlocked or
      gRuntime.sessionSaveError.len > 0 or gNextRevision == 0 or
      gSavedRevision.load(moAcquire) != gNextRevision: return
  try:
    checkBackup(readBackupFile(sessionDir.expandTilde / BackupPending, 33) == request)
    let stage = backupDirectory(request[0 .. ^2])
    let previous = stage / "Previous session.json"
    checkBackup(not fileExists(previous) and not symlinkExists(previous))
    # Bind approval to the complete local choice, including the network
    # opt-in. The recovery copy alone is never permission to proceed.
    savePrivateFile(previous, readBackupFile(sessionFile.expandTilde))
    savePrivateFile(stage / BackupReady, request)
  except CatchableError:
    discard # Startup will report the cancelled restore and retain the library.

proc validateBackupPaths(item: JsonNode, keys: openArray[string]) =
  for key in keys:
    if item.hasKey(key):
      let path = item.shortString(key, 4096, trim = false)
      checkBackup(path.len == 0 or ((path.isAbsolute or path == "~" or path.startsWith("~/")) and
                  ".." notin path.split('/')))

proc validateBackupSettings(settings, previous: JsonNode, restoreNetwork: bool) =
  checkBackup(settings != nil and settings.kind == JObject and previous != nil and previous.kind == JObject)
  settings.validateBackupPaths(["downloadDir", "incompleteDir", "completedDir"])
  discard parseSchedules(settings.shortString("scheduleRules", 65_536))
  if settings.hasKey("seedingDefaults"):
    discard parseSeedingDefaults(settings["seedingDefaults"])
  for (key, minimum, maximum) in [("maxConcurrent", 0, MaxQueueSize),
                                  ("maxPeers", 1, high(int32).int),
                                  ("bandwidthPercent", 1, 100)]:
    if settings.hasKey(key):
      checkBackup(parseInt(settings.shortString(key, 32)) in minimum..maximum)
  let profiles = settings{"bandwidthProfiles"}
  if profiles != nil:
    checkBackup(profiles.kind == JObject)
    if profiles.hasKey("pauseUntil"): profiles.delete("pauseUntil")
  if not restoreNetwork:
    # Preserve this Mac's route and privacy choices unless the local user
    # explicitly opted in. Hidden archive keys cannot grant permission.
    for key in ["listenPort", "dhtEnabled", "dhtIndexEnabled", "dhtIndexChecksPerMinute",
                "pexEnabled", "lsdEnabled", "utpEnabled", "webSeedEnabled", "trackerScrapeEnabled",
                "holepunchEnabled", "encryptionMode", "incomingPeersEnabled", "portMappingEnabled"]:
      if previous.hasKey(key): settings[key] = previous[key]
      elif settings.hasKey(key): settings.delete(key)
    for key, _ in fieldPairs(gRuntime.protocols):
      if previous.hasKey(key): settings[key] = previous[key]
      elif settings.hasKey(key): settings.delete(key)
    let local = parseConnectionProfile(previous{"network"}).profileJson
    for key in ["diskCacheMiB", "diskPendingMiB", "verifyWorkers", "writeWorkers", "uploadPolicy", "uploadSlots"]:
      if settings{"network", key} != nil: local[key] = settings["network"][key]
    settings["network"] = local
  if settings.hasKey("listenPort"):
    checkBackup(parseInt(settings.shortString("listenPort", 16)) in 1..65535)
  if settings.hasKey("network"):
    let network = settings["network"]
    checkBackup(network.kind == JObject and not network.hasKey("proxyPassword"))
    network.validateBackupPaths(["blocklistPath", "locationsPath"])
    settings["network"] = parseConnectionProfile(network).profileJson

type BackupContents = object
  identities: HashSet[string]
  metadata: seq[string]
  bytes: int

proc validateBackupRow(row: JsonNode, index: int, stage: string, contents: var BackupContents) =
  checkBackup(row.kind == JObject)
  row.validateBackupPaths(["downloadDir", "completionDir"])
  discard loadConnections(row{"connections"})
  if row.hasKey("policy"):
    let policy = row["policy"]
    checkBackup(policy.kind == JObject)
    discard TransferPolicy().withLimits(policy)
    if policy.hasKey("temporaryPauseUntil"): policy.delete("temporaryPauseUntil")
    if policy.hasKey("resumedDuringPause"): policy.delete("resumedDuringPause")
  # Do not let an interrupted automatic move run before the user has
  # confirmed that the restored files are on the intended drive.
  row["paused"] = %true
  row["completionDue"] = %false
  if row.hasKey("filePriorities"):
    let priorities = row["filePriorities"]
    checkBackup(priorities.kind == JArray and priorities.len <= 1_000_000)
    for priority in priorities.items:
      checkBackup(priority.getStr in ["normal", "high", "stream", "sequential", "skip"])
  let count = row{"pieceCount"}.getInt
  checkBackup(count in 0..16_777_216 and row{"verifiedPieces"}.getInt in 0..count)
  let snapshot = row{"verifiedSnapshot"}.getStr
  if snapshot.len > 0: checkBackup(stripFromSnapshot(snapshot, count).len > 0)
  for key in ["downloaded", "uploaded", "totalSize", "wantedBytes", "wantedRemaining", "allocatedBytes"]:
    if row.hasKey(key):
      let value = row[key].getFloat(-1)
      checkBackup(value >= 0 and value < high(int64).float)
  let expected = row.shortString("infoHash", 64).toLowerAscii
  let magnetUri = row.shortString("magnetUri", 128 * 1024)
  var meta: ref TorrentMetainfo
  var identity: string
  if magnetUri.len > 0:
    checkBackup(row{"path"}.getStr.len == 0 and not row.hasKey("seedSource") and
                not row.hasKey("seedTorrentPath"))
    let magnet = parseSourceMagnet(magnetUri)
    row["magnetUri"] = %magnetUri
    identity = magnet.sourceKey.toLowerAscii
    let name = identity & ".info"
    let attached = row{"backupInfo"}.getBool
    let sources = row{"backupSources"}.getBool
    checkBackup(attached == fileExists(stage / "Metadata" / name))
    if row.hasKey("backupInfo"): row.delete("backupInfo")
    if row.hasKey("backupSources"): row.delete("backupSources")
    checkBackup(not sources or attached)
    if attached:
      checkBackup(not symlinkExists(stage / "Metadata"))
      contents.bytes += backupFileSize(stage / "Metadata" / name)
      let hints = identity & ".sources"
      let extra = stage / "Metadata" / hints
      checkBackup(not symlinkExists(extra) and fileExists(extra) == sources)
      if sources: contents.bytes += backupFileSize(extra, 160 * 1024)
      checkBackup(contents.bytes <= BackupTotalLimit)
      when declared(MagnetLink): meta = loadMagnetInfo(stage, magnet)
      else: meta = loadMagnetInfo(stage, magnet.infoHash, magnet.trackers)
      checkBackup(meta != nil)
      contents.metadata.add(name)
      if sources:
        # loadMagnetInfo already checks the exact source digest and
        # sanitizes the public tracker tiers and web seeds. Private
        # magnets can never inherit a supplemental list of sources.
        when compiles(meta.magnetHints.sourceKey):
          checkBackup(not meta.info.isPrivate and not row{"private"}.getBool and
                      meta.magnetHints.sourceKey.len == 64 and
                      (meta.magnetHints.trackerTiers.len > 0 or meta.magnetHints.webSeeds.len > 0))
          contents.metadata.add(hints)
        else:
          checkBackup(false)
  else:
    let seed = row.hasKey("seedSource") or row.hasKey("seedTorrentPath")
    when not declared(SeedSourceKind): checkBackup(not seed)
    let field = if seed: "seedTorrentPath" else: "path"
    if seed:
      checkBackup(row{"seedSource"}.getStr in ["file", "folder"] and
                  row{"downloadDir"}.getStr.len > 0 and row{"path"}.getStr.len == 0)
    let name = $index & ".torrent"
    checkBackup(row{field}.getStr == name)
    let path = stage / name
    contents.bytes += backupFileSize(path)
    checkBackup(contents.bytes <= BackupTotalLimit)
    new(meta)
    meta[] = parseTorrent(readBackupFile(path))
    identity = meta.info.magnetCacheKey.toLowerAscii
    row[field] = %path
  checkBackup(expected.len == 0 or expected == identity)
  row["infoHash"] = %identity
  for (field, size) in [("hashV1", 40), ("hashV2", 64)]:
    let alias = row{field}.getStr
    if alias.len > 0:
      checkBackup(alias.len == size and alias.allCharsInSet(HexDigits) and
                  (identity.len != size or cmpIgnoreCase(identity, alias) == 0))
  if meta != nil:
    if count > 0: checkBackup(meta.info.pieceCount == count)
    if row{"pieceLength"}.getInt > 0: checkBackup(row["pieceLength"].getInt == meta.info.pieceLength)
    if row{"totalSize"}.getFloat > 0: checkBackup(row["totalSize"].getFloat == meta.info.totalLength.float)
    if row.hasKey("filePriorities") and row["filePriorities"].len > 0:
      checkBackup(not row.hasKey("seedSource") and row["filePriorities"].len == meta.info.files.len)
    # Treat a stale user-facing title as display data, never an authoritative
    # file name for a drive check or a location change after restoration.
    row["name"] = %meta.info.name
    row["pieceLength"] = %meta.info.pieceLength
    row["pieceCount"] = %meta.info.pieceCount
    row["totalSize"] = %meta.info.totalLength.float
    if meta.info.isPrivate: row["private"] = %true
    let aliases = verifiedAliases(meta.info)
    for (field, alias) in [("hashV1", aliases.v1), ("hashV2", aliases.v2)]:
      let claimed = row{field}.getStr
      checkBackup(claimed.len == 0 or cmpIgnoreCase(claimed, alias) == 0 or
                  cmpIgnoreCase(claimed, identity) == 0)
      row[field] = %alias
  var owned: HashSet[string]
  for key in [identity, row{"hashV1"}.getStr.toLowerAscii, row{"hashV2"}.getStr.toLowerAscii]:
    if key.len > 0 and not owned.containsOrIncl(key):
      checkBackup(key.len in [40, 64] and key.allCharsInSet(HexDigits) and
                  not contents.identities.containsOrIncl(key))

proc publishBackup(token: string, restoreNetwork: bool) =
  let root = sessionDir.expandTilde
  let stage = backupDirectory(token)
  let current = readBackupFile(sessionFile.expandTilde)
  let previous = parseJson(current)
  # A crash can occur after the atomic rename and before the result is
  # delivered. Acknowledge that exact commit without publishing it again.
  if previous{"restoreReceipt"}.getStr == token:
    try: removeFile(stage / "session.json")
    except OSError: discard
    return
  checkBackup(current == readBackupFile(stage / "Previous session.json"))
  let candidate = parseJson(readBackupFile(stage / "session.json"))
  checkBackup(candidate.kind == JObject and candidate.hasKey("torrents") and
              candidate["torrents"].kind == JArray and candidate["torrents"].len <= MaxQueueSize)
  validateBackupSettings(candidate{"settings"}, previous{"settings"}, restoreNetwork)
  var contents: BackupContents
  for i, row in candidate["torrents"].getElems:
    validateBackupRow(row, i, stage, contents)
  candidate["restoreReceipt"] = %token
  let session = $candidate
  checkBackup(session.len <= BackupSessionLimit)
  # Hard links on the same volume add only verified, absent metadata. No
  # archive-controlled path, overwrite or mutable checkpoint is involved.
  var linked: seq[string]
  var committed = false
  defer:
    if not committed:
      for name in linked:
        try:
          let target = root / "Metadata" / name
          if sameFile(target, stage / "Metadata" / name): removeFile(target)
        except CatchableError: discard
  if contents.metadata.len > 0:
    let cache = root / "Metadata"
    checkBackup(not symlinkExists(cache))
    createDir(cache)
    for name in contents.metadata:
      let source = stage / "Metadata" / name
      let target = cache / name
      if link(source.cstring, target.cstring) != 0:
        checkBackup(osLastError().int == EEXIST and not symlinkExists(target) and
                    readBackupFile(target) == readBackupFile(source))
      else:
        linked.add(name)
  try:
    savePrivateFile(sessionFile.expandTilde, session)
  except CatchableError:
    # Directory fsync may report failure after the atomic rename succeeded.
    if readBackupFile(sessionFile.expandTilde) != session: raise
  committed = true
  # Keep the original .torrent files required by this new session and the
  # old library for recovery. Drop duplicate copies of sensitive state.
  for name in contents.metadata:
    try: removeFile(stage / "Metadata" / name)
    except OSError: discard
  try: removeFile(stage / "session.json")
  except OSError: discard

proc activatePendingBackup() =
  let root = sessionDir.expandTilde
  let path = root / BackupPending
  if not fileExists(path): return
  var outcome = "failed"
  var stage: string
  try:
    let request = readBackupFile(path, 33)
    checkBackup(request.len == 33 and request[^1] in {'0', '1'})
    let token = request[0 .. ^2]
    stage = backupDirectory(token)
    checkBackup(readBackupFile(stage / BackupStage, 32) == token and
                readBackupFile(stage / BackupReady, 33) == request)
    publishBackup(token, request[^1] == '1')
    outcome = token
  except CatchableError:
    showNotice("Restore did not complete. Swell kept the previous library.")
  try:
    savePrivateFile(root / BackupResult, outcome)
  except CatchableError:
    if outcome != "failed":
      showNotice("Library restored paused. Check file locations before resuming.")
  # Retire the approval after publication. A stale request alone must
  # never replay a restore over a subsequently edited library.
  try: removeFile(path)
  except OSError: return
  if stage.len > 0:
    try: removeFile(stage / BackupReady)
    except OSError: discard
    if outcome != "failed":
      try: removeFile(stage / BackupStage)
      except OSError: discard
