## Exercise a clean quit, migration and damaged archives in isolated HOME.
## No transport or disk worker runs. An imported download must stay paused.
import std/tempfiles
import cps/bittorrent/sha1 as digests
import ./v2_fixture
include ../../examples/gui/torrent/bridge

proc backupTests() =
  let home = createTempDir("swell-backup-", "")
  let originalHome = getEnv("HOME")
  putEnv("HOME", home)
  defer:
    putEnv("HOME", originalHome)
    removeDir(home)
  let root = sessionDir.expandTilde.normalizedPath
  doAssert root.startsWith(home & DirSep)
  createDir(root)
  let session = root / "session.json"
  let token = repeat('a', 32)
  let staged = root / ("Restored-" & token)
  let raw = "d6:lengthi8e4:name4:test12:piece lengthi4e6:pieces40:" & repeat('x', 40) & "e"
  let torrent = "d4:info" & raw & "e"
  let key = bytesToHex(digests.sha1(raw)).toLowerAscii
  let magnetInfo = "d6:lengthi8e4:name4:seed12:piece lengthi4e6:pieces40:" & repeat('y', 40) &
                   "7:privatei1ee"
  let magnetKey = bytesToHex(digests.sha1(magnetInfo)).toLowerAscii
  let magnet = "magnet:?xt=urn:btih:" & magnetKey & "&so=0"
  let bitset = packVerifiedPieces("30")
  let fixture = %*{
    "settings": {"downloadDir": "~/Downloads", "maxConcurrent": "6",
                 "dhtIndexEnabled": true, "dhtIndexChecksPerMinute": 4, "incomingPeersEnabled": true,
                 "seedingDefaults": {"protectLastSeed": false, "seedMinutes": 90,
                                     "seedRatio": 1.5, "seedHealthyCopies": 2},
                 "network": {"proxyKind": 1, "proxyHost": "backup.invalid", "proxyPort": 8080,
                             "verifyWorkers": 3}},
    "torrents": [
      {"path": "0.torrent", "infoHash": key, "paused": false, "name": "test",
       "downloadDir": "/Volumes/Media/Downloads", "volumeId": "known-drive",
       "completionDir": "/Volumes/Archive/Done", "completionVolumeId": "other-drive",
       "completionDue": true, "totalSize": 8, "uploaded": 456.0, "downloaded": 4.0,
       "progress": 0.5, "pieceCount": 2, "verifiedSnapshot": bitset, "verifiedPieces": 1,
       "policy": {"priority": "first", "tags": "Demo", "temporaryPauseUntil": 123},
       "filePriorities": ["high"]},
      {"path": "", "magnetUri": magnet, "infoHash": magnetKey, "paused": false, "backupInfo": true,
       "name": "seed", "downloadDir": "~/Downloads", "filePriorities": ["skip"]}]}

  proc stage(data: JsonNode) =
    if dirExists(staged): removeDir(staged)
    createDir(staged)
    setFilePermissions(staged, {fpUserRead, fpUserWrite, fpUserExec})
    savePrivateFile(staged / BackupStage, token)
    savePrivateFile(staged / "0.torrent", torrent)
    savePrivateFile(staged / "session.json", $data)
    doAssert cacheMagnetInfo(staged, magnetKey, magnetInfo)

  proc start() =
    bridgeResetForTest()
    gSessionLoaded = true
    gRuntime.incomingPeersEnabled = false
    gRuntime.indexEnabled = false
    gRuntime.networkProfile.bindInterface = "en-test"
    gRuntime.networkProfile.proxyPassword = "never-save-me"
    gMaxPeers = "27"
    let current = queueSessionSave()
    doAssert flushSessionSave(current) == ""

  proc request(network = false) =
    discard handleLibraryCommand("", "backupSnapshot", "restore-" & token &
                                 (if network: "1" else: "0"), false)
    doAssert fileExists(root / BackupPending)

  proc stop() =
    gRuntime.shuttingDown = true
    saveSession()
    doAssert bridgeWaitShutdown(50) == 0
    doAssert readBackupFile(staged / "Previous session.json") == readFile(session)

  start()
  let snapshot = root / (".backup-" & token & ".json")
  gMaxPeers = "57"
  captureBackupSnapshot(token)
  doAssert parseFile(snapshot)["settings"]["maxPeers"].getStr == "57"
  doAssert parseFile(session)["settings"]["maxPeers"].getStr == "27"
  doAssert "never-save-me" notin readBackupFile(snapshot)
  doAssertRaises(ValueError): captureBackupSnapshot("../outside")
  doAssertRaises(ValueError): captureBackupSnapshot(token)
  doAssert not fileExists(home / "outside")
  echo "PASS: fresh owner-only session snapshot, no proxy password or arbitrary destination"

  stage(fixture)
  request()
  doAssertRaises(ValueError): captureBackupSnapshot("restore-" & token & "1")
  doAssertRaises(ValueError): captureBackupSnapshot(repeat('c', 32))
  doAssert readBackupFile(root / BackupPending) == token & "0"
  let original = readFile(session)
  armPendingBackup() # A timeout or interrupted stop must not approve the request.
  doAssert not fileExists(staged / "Previous session.json")
  bridgeResetForTest()
  loadSession()
  doAssert readFile(session) == original and readFile(root / BackupResult) == "failed"
  doAssert gTorrents.len == 0 and not fileExists(root / BackupPending)

  for failure in ["pendingWrite", "changedConsent", "saveError", "stillRunning", "missingStage"]:
    start()
    stage(fixture)
    request()
    gRuntime.shuttingDown = true
    case failure
    of "pendingWrite": discard queueSessionSave()
    of "changedConsent": savePrivateFile(root / BackupPending, token & "1")
    of "saveError": gRuntime.sessionSaveError = "disk full"
    of "stillRunning": gEventLoopRunning = true
    of "missingStage": removeDir(staged)
    else: discard
    armPendingBackup()
    gEventLoopRunning = false  # Retire the simulated worker from the timeout case.
    doAssert not fileExists(staged / BackupReady)
    let intact = readFile(session)
    bridgeResetForTest()
    loadSession()
    doAssert readFile(session) == intact and readFile(root / BackupResult) == "failed"
    doAssert not fileExists(root / BackupPending) and gTorrents.len == 0, failure
  echo "PASS: overlap, interrupted quit, failed checkpoint and changed approval cannot activate a restore"

  for scenario in ["hash", "broken", "aliases", "duplicate", "changed", "traversal",
                   "symlink", "priority", "network", "metadata", "bitset", "ownership",
                   "missing", "collision", "bounds", "consent", "stageMarker", "approval",
                   "wrongCount", "wrongLength", "wrongSize", "wrongFileList", "seedDefaults"]:
    start()
    let data = fixture.copy()
    let row = data["torrents"][0]
    case scenario
    of "hash": row["infoHash"] = %repeat('f', 40)
    of "aliases": row["hashV2"] = %repeat('e', 64)
    of "duplicate": data["torrents"].add(data["torrents"][1].copy())
    of "traversal": row["path"] = %"../0.torrent"
    of "priority": row["filePriorities"] = %*["wrong"]
    of "network": data["settings"]["network"]["proxyKind"] = %9
    of "bounds": data["settings"]["maxPeers"] = %"-1"
    of "seedDefaults": data["settings"]["seedingDefaults"]["seedHealthyCopies"] = %17
    of "wrongCount": row["pieceCount"] = %3
    of "wrongLength": row["pieceLength"] = %8
    of "wrongSize": row["totalSize"] = %12
    of "wrongFileList": row["filePriorities"] = %*["high", "normal"]
    of "bitset": row["verifiedSnapshot"] = %"????"
    else: discard
    stage(data)
    request(network = true)
    stop()
    case scenario
    of "changed": savePrivateFile(session, original)
    of "consent": savePrivateFile(root / BackupPending, token & "0")
    of "stageMarker": savePrivateFile(staged / BackupStage, repeat('b', 32))
    of "approval": removeFile(staged / BackupReady)
    of "broken": savePrivateFile(staged / "session.json", "{")
    of "symlink":
      removeFile(staged / "0.torrent")
      createSymlink(session, staged / "0.torrent")
    of "metadata": savePrivateFile(staged / "Metadata" / (magnetKey & ".info"), "wrong")
    of "missing": removeFile(staged / "Metadata" / (magnetKey & ".info"))
    of "collision": savePrivateFile(root / "Metadata" / (magnetKey & ".info"), "preserve")
    of "ownership": setFilePermissions(staged / "session.json", {fpUserRead, fpOthersRead})
    else: discard
    if scenario == "changed":
      savePrivateFile(session, readFile(session) & " ")
    let intact = readFile(session)
    bridgeResetForTest()
    loadSession()
    doAssert readFile(root / BackupResult) == "failed", scenario
    doAssert gTorrents.len == 0 and readFile(session) == intact, scenario
    doAssert not fileExists(root / BackupPending)
    if scenario == "collision":
      let existing = root / "Metadata" / (magnetKey & ".info")
      doAssert readFile(existing) == "preserve"
      removeFile(existing)
  echo "PASS: interrupted shutdown and invalid staged restores keep the previous library intact"

  for network in [false, true]:
    start()
    let data = fixture.copy()
    data["torrents"][0]["name"] = %"../old-display-name"
    when declared(v2Fixture):
      let hybrid = v2Fixture(true)
      let hashV2 = bytesToHex(hybrid.info.infoHashV2)
      data["torrents"].add(%*{
        "seedSource": "folder", "seedTorrentPath": "2.torrent", "name": "x",
        "downloadDir": "~/Seeds", "infoHash": hybrid.info.magnetCacheKey,
        "hashV2": hashV2, "hashV1": hybrid.info.infoHashHex})
    stage(data)
    when declared(v2Fixture):
      savePrivateFile(staged / "2.torrent",
        "d4:info" & hybrid.rawInfoDict & "12:piece layers" & hybrid.rawPieceLayers & "e")
    request(network)
    gMaxPeers = "43"
    stop()
    if network:
      # Simulate the process exiting between rename and completion notice.
      publishBackup(token, true)
      doAssert not fileExists(staged / "session.json")
      doAssert fileExists(root / BackupPending)
    bridgeResetForTest()
    loadSession()
    doAssert readFile(root / BackupResult) == token
    doAssert not fileExists(staged / BackupStage) and not fileExists(staged / BackupReady)
    doAssert gRuntime.sessionWarning == "" and gTorrents.len == data["torrents"].len
    doAssert gCommandQueue.count.load(moAcquire) == 0 and gRuntime.completionQueue.len == 0
    doAssert parseFile(staged / "Previous session.json")["settings"]["maxPeers"].getStr == "43"
    doAssert gRuntime.maxConcurrent == "6" and gRuntime.indexEnabled == network
    doAssert gRuntime.indexChecksPerMinute == (if network: 4 else: 0)
    doAssert gRuntime.seedingDefaults == SeedingDefaults(protectLastSeed: false, seedMinutes: 90,
      seedRatio: 1.5, seedHealthyCopies: 2)
    doAssert gTorrents[0].policy.seedHealthyCopies == 0 and gTorrents[0].policy.protectLastSeed
    doAssert gRuntime.networkProfile.verifyWorkers == 3
    doAssert gRuntime.incomingPeersEnabled == network
    if network: doAssert gRuntime.networkProfile.proxyHost == "backup.invalid"
    else: doAssert gRuntime.networkProfile.bindInterface == "en-test"
    let row = gTorrents[0]
    doAssert row.paused and row.status == tsPaused and row.torrentFilePath == staged / "0.torrent"
    doAssert row.name == "test" and row.pieceCount == 2 and row.pieceLength == 4 and row.totalSize == 8
    doAssert row.filePriorities == @["high"] and row.policy.priority == "first"
    doAssert row.verifiedSnapshot == bitset and row.verifiedPieces == 1
    doAssert row.uploaded == 456 and row.downloaded == 4 and row.progress == 0.5
    doAssert row.volumeId == "known-drive" and row.completion.volumeId == "other-drive"
    doAssert gTorrents[1].paused and gTorrents[1].magnetUri == magnet and
             gTorrents[1].protocol.isPrivate and gTorrents[1].filePriorities == @["skip"]
    doAssert loadSourceMagnet(parseSourceMagnet(magnet)) != nil
    doAssert not parseFile(session)["torrents"][1].hasKey("backupInfo")
    doAssert not fileExists(staged / "session.json")
    doAssert not fileExists(staged / "Metadata" / (magnetKey & ".info"))
    when declared(v2Fixture):
      doAssert gTorrents[2].seedSource == "folder" and gTorrents[2].paused
      doAssert gTorrents[2].hashV2.toLowerAscii == hashV2.toLowerAscii
    doAssert not dirExists(home / "Downloads") and not dirExists(home / "Seeds")
  echo "PASS: portable paused restore preserves private magnets, metadata, priorities, volumes and totals"

  when declared(MagnetSourceHints):
    let url = "https://downloads.example.org/file.torrent"
    let address = "magnet:?xt=urn:btih:" & key & "&xs=" & encodeUrl(url)
    let hints = MagnetSourceHints(sourceKey: bytesToHex(sha256(url)),
      trackerTiers: @[@["https://tracker.example.org/announce"]])
    let portable = %*{
      "settings": {"downloadDir": "~/Downloads"},
      "torrents": [{"path": "", "magnetUri": address, "infoHash": key,
                    "backupInfo": true, "backupSources": true}]}
    for scenario in ["differentSource", "collision", "valid"]:
      start()
      stage(portable)
      doAssert cacheMagnetInfo(staged, key, raw, "", hints)
      let existing = root / "Metadata" / (key & ".sources")
      if scenario == "differentSource":
        let other = portable.copy()
        other["torrents"][0]["magnetUri"] = %(address & "changed")
        savePrivateFile(staged / "session.json", $other)
      elif scenario == "collision":
        savePrivateFile(existing, "keep this local file")
      request()
      stop()
      let before = readFile(session)
      bridgeResetForTest()
      loadSession()
      if scenario != "valid":
        doAssert readFile(root / BackupResult) == "failed"
        doAssert readFile(session) == before
        # A conflicting sidecar is noticed after linking the first file.
        # Roll that link back without removing the pre-existing file.
        doAssert not fileExists(root / "Metadata" / (key & ".info"))
        if scenario == "collision":
          doAssert readFile(existing) == "keep this local file"
          removeFile(existing)
        else:
          doAssert not fileExists(existing)
      else:
        doAssert readFile(root / BackupResult) == token
        let restored = loadSourceMagnet(parseSourceMagnet(address))
        doAssert restored != nil and restored.magnetHints == hints
    echo "PASS: supplemental public sources require the original exact source and verified metadata"

backupTests()
