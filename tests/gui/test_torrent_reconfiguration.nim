## An isolated library with real network-worker and disk-worker lifetimes.
## All payloads are private, with no trackers, discovery or router access.
import std/tempfiles
include ../../examples/gui/torrent/bridge
import std/net as blockingNet
include "bridge_actions.nim.inc"

const loopback = "127.0.0.1"

proc metadata(name: string): string =
  "d4:infod6:lengthi1e4:name" & $name.len & ":" & name &
    "12:piece lengthi16384e6:pieces20:" & repeat('x', 20) & "7:privatei1eee"

proc command(token, operation: string, data = newJObject(), id = -1) =
  handleConnectionCommand($(%*{"operation": operation, "token": token, "id": id, "data": data}))

template eventually(condition: untyped, message: string) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while not (condition):
      discard processUiEvents()
      doAssert gRuntime.workerError.len == 0, gRuntime.workerError
      doAssert getMonoTime() < deadline, message & " " & gRuntime.networkIssue
      sleep(4)

proc reply(token: string, success = true): JsonNode =
  eventually(token notin gRuntime.connectionRequests, "Missing reply to " & token)
  var found = 0
  for item in gRuntime.connectionReplies:
    let response = parseJson(item)
    if response["token"].getStr == token:
      result = response
      inc found
  doAssert found == 1, "Expected exactly one reply to " & token & ", got " & $found
  doAssert (result["error"].getStr.len == 0) == success, $result

proc running(id: int): bool =
  let ts = findTorrentById(id)
  ts != nil and ts.clientActive and not ts.openingSource and not ts.pausePending and
    ts.status == tsDownloading

proc holdReader(path: string): cint =
  let deadline = getMonoTime() + initDuration(seconds = 5)
  while true:
    let fd = posix.open(path.cstring, O_WRONLY or O_NONBLOCK)
    if fd >= 0: return fd
    doAssert osLastError().int in [ENXIO.int, EINTR.int]
    doAssert getMonoTime() < deadline, "Expected a blocked file read"
    sleep(5)

proc releaseReader(fd: cint, content: string) =
  doAssert posix.write(fd, content.cstring, content.len) == content.len
  doAssert posix.close(fd) == 0

proc profileEdits() =
  let saved = parseConnectionProfile(%*{"proxyHost": loopback, "proxyKind": 1,
    "proxyPort": 1001, "proxyUsername": "local", "proxyPassword": "test-token",
    "bindAddress": loopback, "blocklistPath": "fixture-list"}, fromUI = true)
  let edited = parseConnectionProfile(%*{"writeWorkers": 2}, saved, fromUI = true)
  doAssert edited.proxyPassword == "test-token" and edited.proxyKind == 1
  doAssert edited.blocklistPath == "fixture-list" and edited.bindAddress == loopback
  doAssert edited.writeWorkers == 2 and "test-token" notin $edited.profileJson
  for field in [%*{"proxyPort": 1002}, %*{"proxyKind": 2},
                %*{"proxyUsername": "new"}, %*{"proxyHost": "::1"}]:
    doAssert parseConnectionProfile(field, saved, fromUI = true).proxyPassword.len == 0
  var malformed = defaultConnectionProfile()
  malformed.error = "Unreadable settings"
  try:
    discard parseConnectionProfile(%*{"writeWorkers": 2}, malformed, fromUI = true)
    doAssert false, "A partial change must not silently recover to direct networking"
  except ValueError: discard
  let repaired = parseConnectionProfile(%*{"proxyKind": 0, "bindInterface": "",
    "bindAddress": loopback, "blocklistPath": ""}, malformed, fromUI = true)
  doAssert repaired.error.len == 0 and repaired.bindAddress == loopback
  echo "PASS: partial edits retain restrictions and credentials only for an unchanged identity"

proc workerFailure() =
  # Reserve two reply tokens without creating a thread. A stopped service
  # must resolve both requests and release the pending settings change.
  bridgeResetForTest()
  gEventLoopRunning = true
  command("failed-apply", "apply-profile", %*{"bindAddress": loopback})
  command("failed-get", "get-profile")
  doAssert gRuntime.connectionRequests.len == 2
  reportWorkerFailure("fixture worker stopped")
  doAssert gRuntime.pendingNetwork.len == 0 and not gRuntime.networkChanging
  for token in ["failed-apply", "failed-get"]:
    doAssert "fixture worker stopped" in reply(token, success = false)["error"].getStr
  gEventLoopRunning = false
  bridgeResetForTest()
  echo "PASS: worker failures resolve pending connection and profile requests"

proc protocolCommands(home: string) =
  # Capture the exact commands emitted by the generated Settings action.
  # No listener, discovery service or mapping controller runs in this test.
  bridgeResetForTest()
  gEventLoopRunning = true
  gSessionLoaded = true
  gDownloadDir = home
  defer:
    gEventLoopRunning = false
    bridgeResetForTest()
  issue(tagSaveSettings, [input(fldPortMappingEnabled, false), input(fldMaxPeers, "42"),
    input(fldPauseAfterDownload, true), input(fldBandwidthPercent, "90")])
  let limits = gCommandQueue.drainAll()
  doAssert limits.len == 1 and limits[0].kind == cmdSaveSettings and not gRuntime.networkChanging
  doAssert not limits[0].portMappingEnabled and limits[0].pauseAfterDownload
  for field in [input(fldDhtEnabled, false), input(fldPexEnabled, false),
                input(fldLsdEnabled, false), input(fldHolepunchEnabled, false),
                input(fldUtpEnabled, false), input(fldWebSeedEnabled, false),
                input(fldTrackerScrapeEnabled, false), input(fldEncryptionMode, "require_encrypted"),
                input(fldListenPort, "41000"),
                input(fldSuperSeedingDefault, true), input(fldShareModeDefault, true),
                input(fldShareTargetDefault, "7"), input(fldTrackerExchangeDefault, true),
                input(fldMagnetPeersEnabled, false), input(fldHttpSeedsEnabled, false),
                input(fldUrlSeedsEnabled, false), input(fldTrackerIpHintsEnabled, false),
                input(fldTrackerUrlDataEnabled, false), input(fldDhtScrapeEnabled, false),
                input(fldDhtItemsEnabled, false), input(fldDhtSampleRepliesEnabled, false),
                input(fldOptimisticVerificationEnabled, false), input(fldBlockRacingEnabled, false)]:
    issue(tagSaveSettings, [field])
    let changes = gCommandQueue.drainAll()
    doAssert changes.len == 1 and changes[0].kind == cmdApplyNetwork, $field.fieldId
    doAssert changes[0].connectionTask.network == nil and changes[0].config.maxPeers == 42
    doAssert changes[0].config.bandwidthPercent == 90 and changes[0].pauseAfterDownload
    doAssert not changes[0].portMappingEnabled and gRuntime.networkChanging
    doAssert injectEvent(gRuntime, UiEvent(kind: uiConnection, connectionTask: changes[0].connectionTask))
    discard processUiEvents()
    doAssert not gRuntime.networkChanging
    issue(tagSaveSettings, [field])
    let unchanged = gCommandQueue.drainAll()
    doAssert unchanged.len == 1 and unchanged[0].kind == cmdSaveSettings
  let id = registerTorrent("example", "", false, @[], torrentPath = "example.torrent")
  let paused = registerTorrent("second", "", false, @[], torrentPath = "second.torrent")
  discard gCommandQueue.drainAll()
  issue(tagSaveSettings, [input(fldPortMappingEnabled, true)])
  doAssert gCommandQueue.drainAll()[0].kind == cmdSaveSettings
  let original = settingsJson()
  for i in 1..MailboxMaxCapacity:
    doAssert gCommandQueue.send(BridgeCommand(kind: cmdReadMetadata))
  issue(tagSaveSettings, [input(fldListenPort, "41001"), input(fldPortMappingEnabled, false)])
  doAssert settingsJson() == original and "retry" in gRuntime.settingsError
  doAssert not gRuntime.networkChanging and not gTorrents[id].pausePending
  doAssert gCommandQueue.drainAll().len == MailboxMaxCapacity
  issue(tagSaveSettings, [input(fldListenPort, "41001"), input(fldPortMappingEnabled, false)])
  issue(tagSaveSettings, [input(fldListenPort, "41002")])
  let changes = gCommandQueue.drainAll()
  doAssert changes.len == 2 and changes[0].pauseIds == @[id, paused] and changes[1].pauseIds.len == 0
  doAssert not changes[0].portMappingEnabled and not changes[1].portMappingEnabled
  requestActivity([paused].toHashSet, "pause")
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: paused, boolParam: true))
  doAssert injectEvent(gRuntime, UiEvent(kind: uiTorrentPaused, torrentId: id, boolParam: true))
  doAssert injectEvent(gRuntime, UiEvent(kind: uiConnection, connectionTask: changes[0].connectionTask))
  discard processUiEvents()
  doAssert gRuntime.networkChanging and gTorrents[id].status == tsQueued
  doAssert gCommandQueue.drainAll().len == 0
  doAssert injectEvent(gRuntime, UiEvent(kind: uiConnection, connectionTask: changes[1].connectionTask))
  discard processUiEvents()
  let launch = gCommandQueue.drainAll()
  doAssert launch.len == 1 and launch[0].kind == cmdResumeTorrent
  doAssert launch[0].intParam == id and gTorrents[paused].paused
  doAssert launch[0].config.listenPort == 41002 and not gRuntime.networkChanging
  echo "PASS: protocol changes reconnect once after final admission, rejected and unchanged saves leave transfers alone"

when declared(NetworkRoute):
  when defined(torrentDhtFixture) and declared(startIndex):
    proc indexRestart() =
      # For this optional run, pass the UDP port of loopback_dht_index.py
      # with -d:torrentDhtFixture -d:torrentDhtPort=<port>. The bridge
      # fixture refuses any other binding and has no DNS bootstrap path.
      doAssert gRuntime.networkProfile.bindAddress == loopback and gRuntime.indexEnabled
      var requests = 0
      proc status(): JsonNode =
        inc requests
        let token = "index-" & $requests
        command(token, "index-search", %*{"revision": "1"})
        reply(token)["data"]
      proc changeDht(enabled: bool) =
        issue(tagSaveSettings, [input(fldDhtEnabled, enabled),
          input(fldEncryptionMode, "prefer_plaintext")])
        doAssert gRuntime.networkChanging
        eventually(not gRuntime.networkChanging and running(0), "DHT setting did not activate")
        doAssert gRuntime.indexEnabled and gDhtEnabled == enabled
      proc sampleAfter(previous: int): int =
        let deadline = getMonoTime() + initDuration(seconds = 10)
        while true:
          let page = status()
          doAssert page["enabled"].getBool and page["running"].getBool, $page
          if page["sampled"].getInt > previous:
            doAssert page["nodes"].getInt > 0
            return page["sampled"].getInt
          doAssert getMonoTime() < deadline, "Expected a new loopback DHT sample. " & $page
          sleep(80)
      changeDht(true)
      let first = sampleAfter(0)
      changeDht(false)
      let suspended = status()
      doAssert suspended["enabled"].getBool and not suspended["running"].getBool
      doAssert suspended["unavailable"].getStr.len > 0
      changeDht(true)
      discard sampleAfter(first)
      changeDht(false)
      echo "PASS: disabling DHT suspends the index, re-enabling it gets new loopback samples"

  proc checkProtocolChanges(list: string) =
    let first = gTorrents[0].metadataGeneration
    let other = gTorrents[1].metadataGeneration
    command("limit", "set-options", %*{"connectionLimit": 3}, 0)
    discard reply("limit")
    # A protocol-only change must reuse the prepared blocklist, even if its
    # source is gone. Proxy credentials likewise exist only in this session.
    removeFile(list)
    issue(tagSaveSettings, [input(fldEncryptionMode, "require_encrypted"),
      input(fldMaxPeers, "42"), input(fldBandwidthPercent, "70")])
    doAssert gRuntime.networkChanging and gTorrents[0].queueAfterPause
    eventually(not gRuntime.networkChanging and running(0) and running(1),
      "Protocol change did not restart both active transfers")
    doAssert gTorrents[0].metadataGeneration == first + 1 and gTorrents[1].metadataGeneration == other + 1
    doAssert gTorrents[0].policy.connectionLimit == 3 and gTorrents[2].paused
    command("reused", "get-profile")
    let profile = reply("reused")["data"]
    doAssert profile["hasPassword"].getBool and profile["proxyKind"].getInt == 1
    doAssert profile["ranges"].getInt == 1
    issue(tagSaveSettings, [input(fldCompletedDir, "relative"),
      input(fldEncryptionMode, "prefer_plaintext")])
    eventually(gRuntime.folderDraft == nil, "A rejected folder change did not return")
    doAssert not gRuntime.networkChanging and gRuntime.settingsError.len > 0
    doAssert gEncryptionMode == "require_encrypted" and gTorrents[0].metadataGeneration == first + 1
    doAssert running(0) and running(1)
    echo "PASS: active transfers retain local limits, the imported blocklist and session-only proxy credentials"

  proc changeListener(home: string, port: int): int =
    let occupied = tcpListen(loopback, 0)
    let before = gTorrents[0].metadataGeneration
    issue(tagSaveSettings, [input(fldListenPort, $occupied.localPort)])
    doAssert gRuntime.networkChanging
    eventually(not gRuntime.networkChanging, "An occupied listener was not reported")
    doAssert gRuntime.networkIssue.len > 0 and gTorrents[0].status == tsQueued
    doAssert not gTorrents[0].paused and not gTorrents[0].clientActive
    let done = home / "done"
    createDir(done)
    result = occupied.localPort
    occupied.close()
    # Switch back to the original port in a checked Save. The index has
    # a separate control, which can be paused while validation is pending.
    issue(tagSaveSettings, [input(fldListenPort, $port), input(fldCompletedDir, done)])
    doAssert gRuntime.folderDraft != nil and gListenPort == $result and not gRuntime.networkChanging
    doAssert gRuntime.indexEnabled
    command("pause-index", "index-pause")
    discard reply("pause-index")
    eventually(gRuntime.folderDraft == nil and not gRuntime.networkChanging and running(0),
      "Checked settings did not retry the listener")
    doAssert not gRuntime.indexEnabled and gRuntime.networkIssue.len == 0
    doAssert gTorrents[0].metadataGeneration == before + 1 and gTorrents[0].completion == nil
    doAssert gTorrents[1].paused and gTorrents[2].paused
    doAssert gRuntime.completedDir.len > 0 and gListenPort == $port
    echo "PASS: a failed bind suspends admissions, a checked Save retries it without reverting the index"

  when declared(updateSharedPeerListener):
    proc checkIncomingToggle(port: int) =
      let before = gTorrents[0].metadataGeneration
      for i in 1 .. 3:
        let unfinished = blockingNet.newSocket()
        unfinished.connect(loopback, blockingNet.Port(port))
        unfinished.send("\x13")
        issue(tagSaveSettings, [input(fldIncomingPeersEnabled, false)])
        let off = "off-" & $i
        command(off, "get-profile")
        discard reply(off) # Worker barrier after the live settings command.
        doAssert not gRuntime.networkChanging and not gRuntime.incomingPeersEnabled
        doAssert configSnapshot().disableIncomingPeers
        try:
          doAssert unfinished.recv(1, timeout = 2000).len == 0
        except OSError: discard
        unfinished.close()
        # A peer seeing an immediate FIN is insufficient. The kernel
        # must actually release this address for a different TCP listener.
        let released = tcpListen(loopback, port)
        released.close()
        gRuntime.routerCheck = ""
        doAssert enqueueCommand(BridgeCommand(kind: cmdCheckRouter))
        eventually("TCP off" in gRuntime.routerCheck, "Missing local TCP status after disabling")
        doAssert "uTP off" in gRuntime.routerCheck
        doAssert running(0) and gTorrents[0].metadataGeneration == before
        issue(tagSaveSettings, [input(fldIncomingPeersEnabled, true)])
        let on = "on-" & $i
        command(on, "get-profile")
        discard reply(on)
        doAssert not gRuntime.networkChanging and gRuntime.incomingPeersEnabled
        gRuntime.routerCheck = ""
        doAssert enqueueCommand(BridgeCommand(kind: cmdCheckRouter))
        eventually(("TCP " & $port & " (IPv4)") in gRuntime.routerCheck,
          "Local status did not reflect the rebound IPv4 socket")
        doAssert running(0) and gTorrents[0].metadataGeneration == before
      echo "PASS: live settings release and rebind TCP without restarting the transfer"

  proc liveProfiles(home, path: string) =
    let reserved = tcpListen(loopback, 0)
    let port = reserved.localPort
    let auth = %*{"proxyKind": 1, "proxyHost": loopback, "proxyPort": port,
                  "proxyUsername": "local-fixture", "bindAddress": "", "bindInterface": ""}
    let bound = %*{"bindAddress": loopback, "proxyKind": 0}
    for name in ["active", "other", "paused"]:
      writeFile(home / (name & ".torrent"), metadata(name))
    let settings = %*{
      "network": auth, "listenPort": $port, "downloadDir": home,
      "portMappingEnabled": false, "utpEnabled": false, "dhtEnabled": false, "dhtIndexEnabled": true,
      "pexEnabled": false, "lsdEnabled": false, "webSeedEnabled": false,
      "trackerScrapeEnabled": false, "holepunchEnabled": false}
    writeFile(path, $(%*{"settings": settings, "torrents": [
      {"path": home / "active.torrent", "paused": false},
      {"path": home / "other.torrent", "paused": false},
      {"path": home / "paused.torrent", "paused": true}]}))
    # An early profile command must load the persisted route before network
    # startup. Also force safe defaults even if session loading regresses.
    gRuntime.networkProfile = parseConnectionProfile(auth)
    gRuntime.portMappingEnabled = false
    gUtpEnabled = false
    gDhtEnabled = false
    gPexEnabled = false
    gLsdEnabled = false
    command("startup", "get-profile")
    let initial = reply("startup")["data"]
    doAssert gSessionLoaded and gTorrents.len == 3 and not gRuntime.networkChanging
    doAssert "password" in initial["error"].getStr and "password" in gRuntime.networkIssue
    doAssert not initial["hasPassword"].getBool and not initial.hasKey("proxyPassword")
    doAssert not gRuntime.portMappingEnabled and not gUtpEnabled
    doAssert not (gDhtEnabled or gPexEnabled or gLsdEnabled or gWebSeedEnabled or
                  gTrackerScrapeEnabled or gHolepunchEnabled)
    for id in 0 .. 1:
      let row = gTorrents[id]
      doAssert not row.paused and not row.clientActive and row.status == tsQueued
    doAssert gTorrents[2].paused
    issue(tagSaveSettings, [input(fldTrackerScrapeEnabled, true)])
    doAssert gRuntime.networkChanging
    eventually(not gRuntime.networkChanging, "Settings did not return the password error")
    doAssert "password" in gRuntime.networkIssue and gTorrents[0].status == tsQueued
    doAssert not gTorrents[0].clientActive
    command("no-password", "apply-profile", auth)
    doAssert "password" in reply("no-password", false)["error"].getStr
    doAssert gRuntime.networkIssue.len > 0 and not gTorrents[0].clientActive
    auth["proxyPassword"] = %"disposable-test-value"
    let list = home / "fixture-filter.txt"
    writeFile(list, "192.0.2.0/24\n")
    auth["blocklistPath"] = %list
    command("authenticate", "apply-profile", auth)
    command("duplicate", "apply-profile", auth)
    doAssert "pending" in reply("duplicate", false)["error"].getStr
    discard reply("authenticate")
    eventually(running(0) and running(1), "Authenticated profile did not resume")
    doAssert gTorrents[2].paused and not gTorrents[2].clientActive
    command("authenticated", "get-profile")
    let active = reply("authenticated")
    doAssert active["data"]["hasPassword"].getBool and "disposable-test-value" notin $active
    doAssert flushSessionSave() == "" and "disposable-test-value" notin readFile(path)
    doAssert not parseFile(path)["torrents"][0]["paused"].getBool
    echo "PASS: saved authentication blocks starts, preserves queue intent and never stores passwords"

    checkProtocolChanges(list)
    auth["blocklistPath"] = %""
    bound["blocklistPath"] = %""
    command("missing-list", "apply-profile", %*{"bindAddress": loopback,
      "blocklistPath": home / "absent.txt"})
    doAssert "blocklist" in reply("missing-list", false)["error"].getStr
    doAssert gRuntime.networkProfile.proxyKind != 0 and gRuntime.networkIssue.len == 0
    doAssert running(0) and running(1)
    command("trackerless", "reannounce", id = 0)
    discard reply("trackerless", false)
    command("occupied", "apply-profile", bound)
    discard reply("occupied", false)
    doAssert gRuntime.networkIssue.len > 0 and gRuntime.networkProfile.bindAddress == loopback
    for row in gTorrents:
      doAssert not row.clientActive and not row.pausePending
    doAssert gTorrents[0].status == tsQueued and not gTorrents[0].paused
    doAssert gTorrents[1].status == tsQueued and not gTorrents[1].paused
    requestActivity([1].toHashSet, "pause")
    reserved.close()
    command("retry", "apply-profile", bound)
    discard reply("retry")
    eventually(running(0), "Corrected bind did not retry")
    doAssert gRuntime.networkIssue.len == 0 and gTorrents[1].paused and gTorrents[2].paused
    doAssert enqueueCommand(BridgeCommand(kind: cmdCheckRouter))
    eventually("off" in gRuntime.routerCheck, "A constrained route allowed a router check")
    echo "PASS: validation errors keep the old route, bind errors suspend starts until corrected"

    when defined(torrentDhtFixture) and declared(startIndex): indexRestart()
    when declared(checkIncomingToggle): checkIncomingToggle(port)
    let replacement = changeListener(home, port)
    let remote = blockingNet.newSocket()
    remote.connect(loopback, blockingNet.Port(port))
    remote.send("\x13")
    let preview = home / "preview.torrent"
    doAssert mkfifo(preview.cstring, Mode(0o600)) == 0
    gRuntime.previewGeneration = 3
    doAssert enqueueCommand(BridgeCommand(kind: cmdPreview, metadataGeneration: 3,
      text: preview, config: configSnapshot()))
    let previewWriter = holdReader(preview)
    issue(tagSaveSettings, [input(fldListenPort, $replacement)])
    doAssert gRuntime.networkChanging
    eventually(not gRuntime.networkChanging and running(0), "Could not move the active listener")
    doAssert "Retry" in gRuntime.addPreviewError and gRuntime.addPreviewSource == preview
    releaseReader(previewWriter, metadata("old-preview"))
    try:
      doAssert remote.recv(1, timeout = 2000).len == 0
    except OSError:
      discard  # Resetting a socket with an unread prefix is also terminal.
    remote.close()
    let fresh = blockingNet.newSocket()
    fresh.connect(loopback, blockingNet.Port(replacement))
    fresh.close()
    command("retire", "apply-profile", auth)
    discard reply("retire")
    eventually(running(0), "Active transfer was lost during listener retirement")
    let pending = home / "pending.torrent"
    doAssert mkfifo(pending.cstring, Mode(0o600)) == 0
    let id = registerTorrent("pending", "", false, @[], torrentPath = pending, downloadDir = home)
    let writer = holdReader(pending)
    removeFile(pending)
    writeFile(pending, metadata("fresh"))
    command("last", "apply-profile", bound)
    requestActivity([0].toHashSet, "pause")
    discard reply("last")
    eventually(running(id), "The pending transfer was not reopened")
    releaseReader(writer, "late invalid metadata")
    doAssert gTorrents[id].name == "fresh" and gTorrents[0].paused
    doAssert gTorrents[1].paused and gTorrents[2].paused
    doAssert "Retry" in gRuntime.addPreviewError and gRuntime.addPreviewJSON.len == 0
    echo "PASS: pending reads, late previews, partial TCP handshakes and concurrent pause"

    command("quitting", "apply-profile", auth)
    var frame: seq[byte]
    appendLeU32(frame, tagAppShutdown)
    appendLeU16(frame, 0)
    appendLeU16(frame, 0)
    doAssert dispatchTest(gRuntime, frame).status == 0
    doAssert bridgeWaitShutdown(10_000) == 0
    doAssert gClients.len == 0 and gClientRuns.len == 0 and gNetworkTasks.len == 0
    doAssert gSharedListener == nil and gSharedUtpMgr == nil and gIncomingPeers == nil
    doAssert gWorkerNetwork == nil and gPortMapping == nil and gNatMgr == nil
    doAssert gRuntime.connectionRequests.len == 0 and gRuntime.pendingNetwork.len == 0
    let saved = parseFile(path)
    doAssert saved["settings"]["network"]["bindAddress"].getStr == loopback
    doAssert "disposable-test-value" notin $saved
    for n in 0 .. 2: doAssert saved["torrents"][n]["paused"].getBool
    doAssert not saved["torrents"][id]["paused"].getBool
    echo "PASS: shutdown joins validators and transport workers without replacing the committed route"

proc exercise() =
  let home = createTempDir("cps-reconfiguration-", "")
  defer: removeDir(home)
  putEnv("HOME", home)
  let path = sessionFile.expandTilde.normalizedPath
  doAssert path.startsWith(home & DirSep), "Refusing to use a non-test session"
  createDir(path.parentDir)
  gLogFile = open(home / "test.log", fmWrite)
  gLogReady = true
  defer: gLogFile.close()
  ensureInit()
  profileEdits()
  workerFailure()
  protocolCommands(home)
  when declared(NetworkRoute): liveProfiles(home, path)
  else: echo "SKIP: live profiles require a route-aware BitTorrent engine"

exercise()
