import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Link with the generated Swift files, replacing only the app entry point.
// No GUI session, networking, or Finder/clipboard effects are started.
@main
struct TorrentLibraryTests {
    static func testTransferContrast() {
        func luminance(_ color: Color) -> Float {
            let value = color.resolve(in: EnvironmentValues())
            return 0.2126 * value.linearRed + 0.7152 * value.linearGreen + 0.0722 * value.linearBlue
        }
        for dark in [true, false] {
            // Check the lightest dark and darkest light neutral surfaces.
            let background = dark ? Color(white: 0.27) : Color(white: 0.90)
            let b = luminance(background)
            for state in ["downloading", "working", "selected", "paused", "checking", "moving", "error"] {
                let f = luminance(transferLabelColor(state, dark))
                precondition((max(f, b) + 0.05) / (min(f, b) + 0.05) >= 4.5, state)
            }
        }
        print("PASS: transfer text contrast on light and dark selections")
    }

    static func testTransferStatus() {
        precondition(formatPercent(0) == "0%")
        precondition(formatPercent(0.732) == "73.2%")
        precondition(formatPercent(0.9999) == "99.9%")
        precondition(formatPercent(15564.0 / 15566.0) == "99.9%")
        precondition(formatPercent(Double(1).nextDown) == "99.9%")
        precondition(formatPercent(1) == "100%")
        precondition(formatPercent(.nan) == "—")
        precondition(formatBytes(1023) == "1023 B")
        precondition(formatBytes(1024) == "1.0 KiB")
        precondition(formatBytes(1_048_576) == "1.0 MiB")
        precondition(formatBytes(1_073_741_824) == "1.00 GiB")
        precondition(formatBytes(1_099_511_627_776) == "1.00 TiB")
        precondition(formatRate(0) == "0 B/s")
        precondition(formatRate(1536) == "1.5 KiB/s")
        precondition(formatRate(1_048_576) == "1.0 MiB/s")
        let peer = PeerInfo(address: "127.0.0.1:5000", downloadRate: 1536, uploadRate: 0,
                            progress: 1, flags: "SEu", source: "DHT", transport: "uTP")
        precondition(peer.accessibilityTitle == "127.0.0.1:5000, uTP, DHT")
        precondition(peer.accessibilityStatus == "100% complete, Download 1.5 KiB/s, Upload 0 B/s, Seed, Upload choked, Encrypted")
        var capable = peer
        capable.flags = "HT"
        precondition(!capable.holepunched && capable.accessibilityStatus.contains("Hole punching supported"))
        capable.source = "Holepunch"
        capable.flags = "T"
        precondition(capable.holepunched && capable.accessibilityStatus.contains("Connected through a hole punch"))
        capable.transport = "TCP"
        capable.source = "Incoming"
        capable.flags = "HPU"
        precondition(!capable.holepunched)
        precondition(capable.accessibilityTitle.hasSuffix("TCP, Incoming IPv4"))
        precondition(capable.accessibilityStatus.contains("Uploading"))
        precondition(capable.accessibilityStatus.contains("Hole punching supported"))
        precondition(capable.accessibilityStatus.contains("Peer exchange supported"))

        var torrent = Torrent(state: "downloading", progress: 0.25, totalSize: 4096,
                              peerCount: 2, seedCount: -1, protocolPexEnabled: true)
        precondition(!torrent.showsSelectionProgress) // awaiting first update
        precondition(torrent.showsProtocolFlags && torrent.trackerSeedLabel == "—")
        torrent.seedCount = 0
        precondition(torrent.trackerSeedLabel == "0")
        torrent.seedCount = 83
        precondition(torrent.trackerSeedLabel == "83" && torrent.peerCount == 2)
        torrent.wantedBytes = torrent.totalSize
        torrent.eta = "4m 20s"
        torrent.pieceCount = 4
        precondition(torrent.ringCaption == torrent.eta && torrent.selectionETA.isEmpty)
        precondition(!torrent.showsSelectionProgress)
        torrent.wantedBytes = 2048
        torrent.wantedRemaining = 1024
        torrent.wantedProgress = 0.5
        precondition(torrent.ringCaption == "All files" && torrent.selectionETA == torrent.eta)
        precondition(torrent.sidebarShowsSelection && torrent.sidebarProgress == 0.5)
        precondition(torrent.sidebarLabel == "50.0% selected")
        precondition(torrent.showsSelectionProgress)
        torrent.state = "selected"
        torrent.wantedRemaining = 0
        torrent.wantedProgress = 1
        precondition(torrent.ringCaption == "All files" && torrent.selectionETA.isEmpty)
        precondition(torrent.sidebarLabel == "100%" && torrent.overallProgressLabel == "25.0%")
        precondition(torrent.showsSelectionProgress && torrent.showsProtocolFlags)
        precondition(stateLabel(torrent.state) == "Selection complete")
        precondition(formatPercent(torrent.progress) != formatPercent(torrent.wantedProgress))
        torrent.protocolPexEnabled = false
        precondition(!torrent.showsProtocolFlags)
        torrent.protocolUtpEnabled = true
        torrent.state = "paused"
        precondition(!torrent.showsProtocolFlags)
        precondition(torrent.emptyPeerNotice.contains("Resume"))
        torrent.state = "idle"
        torrent.wantedBytes = 0
        precondition(torrent.showsSelectionProgress && !torrent.showsProtocolFlags)
        precondition(stateLabel(torrent.state) == "No files selected")
        var tracker = TrackerInfo(status: "working", lastAnnounce: "10:00", nextAnnounce: "10:30",
                                  errorText: "Scrape failed")
        precondition(tracker.hasProblem && tracker.announceTiming.contains("Next announce 10:30"))
        tracker.status = "disabled"
        precondition(!tracker.hasProblem && tracker.announceTiming == "Last announce 10:00")

        testPortMapping()
        print("PASS: transfer progress, selection, swarm counts, protocol flags and port mapping")
    }

    static func testPortMapping() {
        var state = GUIState()
        state.utpEnabled = false
        precondition(state.holepunchNotice.contains("Enable uTP"))
        state.utpEnabled = true
        state.pexEnabled = false
        state.dhtEnabled = true
        precondition(state.holepunchNotice.contains("public DHT peers"))
        state.dhtEnabled = false
        precondition(state.holepunchNotice.contains("Enable PEX"))
        state.pexEnabled = true
        precondition(state.holepunchNotice.contains("Private torrents"))
        precondition(state.mappingStatus == .discovering)
        // A draft toggle or stale mapping flags must not override discovery.
        state.portMappingEnabled = false
        state.natPortsForwarded = true
        state.natActiveMappings = 2
        state.natDoubleNat = true
        for (name, status) in [("", PortMappingStatus.unavailable), ("Not available", .unavailable),
                               ("No NAT", .unavailable), ("Disabled", .disabled),
                               ("Closing...", .closing), ("Discovering...", .discovering)] {
            state.natProtocol = name
            precondition(!gatewayDetected(name) && state.mappingStatus == status)
            precondition(!state.mappingNotice.isEmpty && !state.mappingLabel.contains("2×"))
        }
        state.natDoubleNat = false
        for name in ["NAT-PMP", "PCP", "UPnP IGD", "PCP + NAT-PMP"] {
            state.natProtocol = name
            state.natActiveMappings = 0
            state.natTcpMapping = "Pending"
            state.natUdpMapping = "Disabled"
            precondition(gatewayDetected(name) && state.mappingStatus == .pending)
            state.natPortsForwarded = false
            state.natTcpMapping = "Failed"
            precondition(state.mappingStatus == .inactive)
            state.natTcpMapping = "6881 → 49000"
            state.natActiveMappings = 1
            state.natPortsForwarded = true
            precondition(state.mappingStatus == .complete) // Only TCP was requested.
        }

        // Exercise the generated field IDs with a partial, double-NAT grant.
        let detail = "The outer router declined one mapping. Check the router settings."
        for (id, value) in [(UInt16(54), detail), (55, "6881 → 49001"), (56, "Failed"),
                            (108, "Pinholes prohibited"), (109, "TCP and UDP unverified"),
                            (110, "TCP confirmed · UDP off")] {
            precondition(guiBridgeApplyPatchField(state: &state, fieldId: id,
                                                  valueType: guiBridgeValueTypeString, payload: Data(value.utf8)))
        }
        precondition(state.natIpv6Firewall == "Pinholes prohibited")
        precondition(state.natInbound4 == "TCP and UDP unverified")
        precondition(state.natInbound6 == "TCP confirmed · UDP off")
        precondition(state.mappingHelp.contains("IPv6 firewall · Pinholes prohibited"))
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 57,
                                              valueType: guiBridgeValueTypeString, payload: Data("Checking…".utf8)))
        precondition(state.routerCheck == "Checking…")
        state.natPortsForwarded = false
        precondition(state.mappingStatus == .partial && state.mappingNotice == detail)
        precondition(state.mappingHelp.contains("TCP 6881 → 49001") && state.mappingHelp.contains("UDP Failed"))
        state.natDoubleNat = true
        state.natUdpMapping = "6881 → 49002"
        state.natActiveMappings = 2
        precondition(state.mappingStatus == .partial && state.mappingLabel.contains("2× NAT"))
        state.natPortsForwarded = true
        state.natDetail = ""
        precondition(state.mappingStatus == .complete && state.mappingLabel.contains("2× NAT"))
        precondition(state.mappingHelp.contains("UDP 6881 → 49002") && !state.mappingHelp.contains(detail))

        // Encode Save without dispatching it. Only incoming status patches can
        // change the live badge, including while a second toggle is pending.
        func checkDraft(_ enabled: Bool) {
            state.portMappingEnabled = enabled
            let fields = guiBridgeEncodeRequestFields(actionTag: guiActionTag(.saveSettings), state: state)
            let preference = fields.first { $0.fieldId == 49 }
            precondition(preference?.valueType == guiBridgeValueTypeBool)
            precondition(preference?.payload == Data([enabled ? 1 : 0]))
        }
        func patch(_ id: UInt16, _ value: String) {
            precondition(guiBridgeApplyPatchField(state: &state, fieldId: id,
                                                  valueType: guiBridgeValueTypeString, payload: Data(value.utf8)))
        }
        checkDraft(false)
        precondition(state.mappingPreferenceHint.contains("Save") && state.mappingStatus == .complete)
        patch(38, "Closing...")
        precondition(state.mappingStatus == .closing && !state.mappingHelp.contains("49002"))
        patch(54, "Waiting for the previous router session to close.")
        let closing = state.mappingHelp
        checkDraft(true)
        precondition(state.mappingStatus == .closing && state.mappingHelp == closing)
        precondition(closing.contains(state.natDetail) && !closing.contains("2× NAT"))
        patch(38, "Disabled")
        patch(54, "The router did not confirm removal.")
        precondition(state.mappingStatus == .cleanupWarning && state.mappingPreferenceHint.contains("Save"))
        precondition(state.mappingLabel == PortMappingStatus.disabled.label)
        precondition(state.mappingStatus.symbol == "exclamationmark.triangle")
        precondition(state.mappingHelp.contains(state.mappingLabel) && state.mappingHelp.contains(state.natDetail))
        patch(54, "")
        precondition(state.mappingStatus == .disabled && state.mappingStatus.symbol == "minus")
        patch(38, "Discovering...")
        precondition(state.mappingStatus == .discovering && state.portMappingEnabled)
        precondition(!state.mappingHelp.contains("49002") && !state.mappingHelp.contains("removal"))
        state.incomingPeersEnabled = false
        state.utpEnabled = true
        precondition(state.mappingPreferenceHint.contains("UDP"))
        state.utpEnabled = false
        precondition(state.mappingPreferenceHint.contains("No ports"))
    }

    static func testOverview() {
        var torrent = Torrent(id: 5, state: "paused", downloadDir: "/tmp/Original folder")
        precondition(!torrent.hasMetadata && !torrent.hasTransferTotals)
        precondition(torrent.overallProgressLabel == "—" && !torrent.hasProtocolDetails)
        precondition(!torrent.protocolNotice.isEmpty && !torrent.metadataNotice.isEmpty)
        precondition(torrent.fileListNotice.contains("Resume"))
        torrent.errorText = "Could not read the file"
        precondition(torrent.fileListNotice == torrent.errorText)
        torrent.errorText = ""
        torrent.state = "error"
        precondition(!torrent.hasMetadata && !torrent.hasProtocolDetails)
        torrent.state = "downloading"
        torrent.openingSource = true
        precondition(torrent.metadataStage == "Opening torrent")
        precondition(torrent.fileListNotice.contains("disk"))
        precondition(torrent.emptyPeerNotice.contains("Opening"))
        torrent.openingSource = false
        precondition(torrent.awaitingMetadata && torrent.metadataStage == "Finding peers")
        torrent.progress = 0.9 // preserved history during a fresh magnet lookup
        precondition(torrent.sidebarProgress == 0 && torrent.sidebarLabel == "—")
        torrent.progress = 0
        torrent.peerCount = 1
        precondition(torrent.metadataStage == "Requesting metadata" && torrent.metadataProgress == 0)
        torrent.metadataPieces = 20
        torrent.metadataReceived = 3
        precondition(torrent.metadataProgress == 0.15 && torrent.metadataNotice.contains("3 of 20"))
        precondition(torrent.fileListNotice.contains("3 of 20"))
        precondition(torrent.sidebarLabel == "3 of 20" && torrent.sidebarProgress == 0.15)
        precondition(torrent.overallProgressLabel == "—")
        torrent.totalSize = 4096
        torrent.pieceCount = 4
        precondition(!torrent.awaitingMetadata)
        precondition(torrent.hasMetadata && torrent.overallProgressLabel == "0%")
        var noTrackers = torrent
        noTrackers.protocolPrivate = true
        noTrackers.peerCount = 0
        precondition(noTrackers.hasNoTrackers)
        precondition(noTrackers.emptyTrackerNotice.contains("disabled for private torrents"))
        precondition(noTrackers.emptyPeerNotice.contains("incoming"))
        noTrackers.trackerCount = 1
        precondition(!noTrackers.hasNoTrackers && !noTrackers.emptyPeerNotice.contains("incoming"))
        noTrackers.trackerCount = 0
        noTrackers.trackerHosts = "tracker.example"
        precondition(!noTrackers.hasNoTrackers)
        noTrackers.trackerHosts = ""
        noTrackers.protocolPrivate = false
        precondition(noTrackers.emptyTrackerNotice.contains("no tracker URLs"))
        noTrackers.openingSource = true
        precondition(!noTrackers.hasNoTrackers && noTrackers.emptyTrackerNotice.contains("Opening"))
        var checking = torrent
        checking.progress = 1
        checking.state = "checking"
        precondition(checking.ringCaption == "Opening files" && checking.activityLabel == "Opening files")
        precondition(checking.displayProgressLabel == "…" && checking.progressDescription == "Opening files")
        checking.piecesToCheck = 4
        precondition(checking.ringCaption == "Disk check" && checking.progressDescription == "Disk check")
        checking.checkedPieces = 1
        precondition(checking.displayProgressLabel == "25.0%" && checking.displayProgress == 0.25)
        checking.state = "paused"
        precondition(checking.displayProgressLabel == "100%" && checking.displayProgress == 1)
        precondition(!torrent.hasProtocolDetails)
        torrent.protocolEncryptionMode = "prefer_encrypted"
        precondition(torrent.hasProtocolDetails && torrent.encryptionLabel == "Prefer encrypted")
        precondition(torrent.enabledProtocolsLabel == "None")
        var local = torrent
        local.name = "Focused transfer"
        precondition(local.lsdStatusLabel == "Off in Settings" && !local.showsLsdFlag)
        local.protocolLsdRestriction = "Off while using a proxy"
        precondition(local.lsdStatusLabel == local.protocolLsdRestriction && local.showsProtocolFlags)
        precondition(local.lsdBadge == "LSD off" && local.lsdHelp.contains(local.name))
        local.protocolLsdRestriction = ""
        local.protocolLsdEnabled = true
        local.pieceCount = 0
        precondition(local.lsdBadge == "LSD…" && local.lsdHelp.contains("metadata"))
        local.pieceCount = 4
        local.protocolLsdLastError = "Interface unavailable"
        precondition(local.lsdBadge == "LSD !" && local.lsdHelp.contains(local.protocolLsdLastError))
        local.protocolLsdLastError = ""
        local.protocolLsdAnnounces = 1
        precondition(local.lsdStatusLabel == "1 announcement sent · 0 peers found")
        precondition(local.lsdHelp.contains("same public torrent"))
        local.protocolLsdPeers = 1
        precondition(local.lsdBadge == "LSD" && local.lsdStatusLabel.hasSuffix("1 peer found"))
        local.protocolPrivate = true
        precondition(!local.showsLsdFlag && !local.lsdHelp.contains("1 peer"))
        torrent.protocolDhtEnabled = true
        torrent.protocolUtpEnabled = true
        precondition(torrent.enabledProtocolsLabel == "DHT · uTP")
        torrent.protocolHolepunchEnabled = true
        precondition(torrent.enabledProtocolsLabel == "DHT · uTP · Hole punching")
        precondition(torrent.holepunchStatusLabel == "No attempts yet")
        precondition(torrent.holepunchErrorLabel.isEmpty)
        torrent.introductions.successes = 1
        precondition(torrent.holepunchStatusLabel == "1 connection") // older client
        torrent.introductions.attempts = 1
        precondition(torrent.holepunchStatusLabel == "1 connection from 1 attempt")
        torrent.introductions.attempts = 4
        torrent.introductions.successes = 2
        precondition(torrent.holepunchStatusLabel == "2 connections from 4 attempts")
        precondition(torrent.holepunchActiveLabel == "0 active peers")
        torrent.introductions.active = 1
        precondition(torrent.holepunchActiveLabel == "1 active peer")
        torrent.introductions.dhtProbes = 5
        torrent.introductions.dhtDeclines = 2
        torrent.introductions.dhtConnects = 1
        precondition(torrent.dhtRelayLabel == "5 requests · 2 declined · 0 connected")
        precondition(torrent.dhtRelayHelp.contains("1 CONNECT reply"))
        torrent.introductions.dhtIntroduced = 1
        precondition(torrent.dhtRelayLabel.hasSuffix("1 connected"))
        precondition(torrent.holepunchStatusLabel == "2 connections from 4 attempts")
        torrent.introductions.lastError = "NoSupport"
        precondition(torrent.holepunchErrorLabel == "Peer does not support hole punching")

        // A paused snapshot keeps its counters and folder, while previously enabled
        // protocols and peers no longer describe current connections.
        torrent.state = "paused"
        precondition(torrent.hasMetadata && !torrent.hasTransferTotals)
        torrent.progress = 0.5
        torrent.downloaded = 2048
        torrent.uploaded = 512
        var state = GUIState()
        state.downloadDir = "/tmp/New default"
        let snapshot = try! JSONEncoder().encode([torrent])
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 1,
                                              valueType: guiBridgeValueTypeJSON, payload: snapshot))
        let paused = state.torrents[0]
        precondition(paused.hasTransferTotals && paused.overallProgressLabel == "50.0%")
        precondition(!paused.hasProtocolDetails && !paused.showsProtocolFlags)
        precondition(paused.downloadDir == torrent.downloadDir && paused.downloadDir != state.downloadDir)
        print("PASS: missing metadata, live protocols and saved transfer details")
    }

    @MainActor static func testChangeLocation() {
        var state = GUIState()
        state.selectedTorrentId = 12 // A context menu can target a different row.
        state.downloadDir = "/Default"
        state.addDownloadDir = "/Add"
        precondition(state.locationPath.isEmpty && state.locationMove)
        var row = Torrent(id: 9, name: "Archive #1", infoHash: String(repeating: "ab", count: 20), state: "error", totalSize: 1024,
                          pieceCount: 1, downloadDir: "/Volumes/Detached")
        let parent = URL(fileURLWithPath: "/Volumes/New Drive/Été", isDirectory: true)
        let choice = TorrentLocationChoice(torrent: row, parent: parent)
        precondition(!choice.sameFolder && !choice.wouldNest && choice.destination == parent.path + "/Archive #1")
        precondition(choice.preview == parent.path + "/Archive #1" && choice.id == row.id && choice.canMove)
        var v2 = row
        v2.infoHash = String(repeating: "ab", count: 32)
        precondition(TorrentLocationChoice(torrent: v2, parent: parent).canMove)
        var original = row
        original.seedSource = "folder"
        precondition(!choice.matches(original))
        precondition(!TorrentLocationChoice(torrent: original, parent: parent).canMove)
        v2.id += 1
        v2.name = "Readme"
        let sources = TorrentLocationPlan(rows: [original, v2], parent: parent)
        precondition(sources.includesOriginals && !sources.duplicateDestination && !sources.canMove)
        let current = TorrentLocationChoice(torrent: row,
            parent: URL(fileURLWithPath: row.downloadDir + "/", isDirectory: true))
        precondition(current.sameFolder && !current.canMove && current.matches(row))
        precondition(guiActionTag(current.action(moveData: false)) == 37)
        var fresh = row
        fresh.progress = 0.9
        precondition(choice.matches(fresh))
        fresh.downloadDir = "/Changed"
        precondition(!choice.matches(fresh))
        let nested = TorrentLocationChoice(torrent: row,
            parent: parent.appendingPathComponent("Archive #1", isDirectory: true))
        precondition(nested.wouldNest && nested.preview.contains("/Archive #1/Archive #1"))

        for move in [false, true] {
            let action = choice.action(moveData: move)
            let tag = guiActionTag(action)
            precondition(tag == 37)
            _ = guiReduce(state: &state, action: action)
            precondition(state.actionTorrentId == 9 && state.selectedTorrentId == 12)
            precondition(state.locationPath == parent.path && state.locationMove == move)
            precondition(state.downloadDir == "/Default" && state.addDownloadDir == "/Add")
            let fields = guiBridgeEncodeRequestFields(actionTag: tag, state: state)
            let idBytes = withUnsafeBytes(of: Int64(9).littleEndian) { Data($0) }
            precondition(fields.first { $0.fieldId == 37 }?.payload == idBytes)
            precondition(fields.first { $0.fieldId == 58 }?.payload == Data(parent.path.utf8))
            precondition(fields.first { $0.fieldId == 59 }?.payload == Data([move ? 1 : 0]))
        }
        row.name = "file.bin"
        precondition(TorrentLocationChoice(torrent: row, parent: parent).destination == parent.path + "/file.bin")
        row.pieceCount = 0
        let provisional = TorrentLocationChoice(torrent: row, parent: parent)
        precondition(!provisional.canMove && provisional.destination == nil && provisional.preview == parent.path)
        row.state = "moving"
        row.openingSource = true
        precondition(row.changingLocation && !row.canPause && !row.showsMetadataStage)
        precondition(!row.hasProtocolDetails && !row.showsSelectionProgress && row.sidebarLabel.isEmpty)
        precondition(stateLabel(row.state).contains("folder") && stateIcon(row.state) == "folder")
        precondition(row.emptyPeerNotice.contains("folder") && row.fileListNotice.contains("folder"))
        row.progress = 1
        row.locationPhase = "copying"
        row.locationProgress = 0.55
        precondition(row.measuringLocation && row.displayProgress == 0.55 && row.progress == 1)
        precondition(row.sidebarLabel == formatPercent(0.55) && row.ringCaption == "Copy")
        row.locationPhase = "checking"
        row.locationProgress = 0.25
        precondition(row.measuringLocation && row.progressDescription == row.activityLabel)
        precondition(row.displayProgress == 0.25 && row.ringCaption == "Disk check")
        row.locationPhase = "saving"
        precondition(!row.measuringLocation && row.sidebarLabel.isEmpty && row.activityLabel.contains("Saving"))
        row.locationPhase = "comparing"
        row.locationProgress = 0.8
        precondition(row.measuringLocation && row.displayProgress == 0.8 && row.ringCaption == "Compare")
        precondition(row.activityLabel.contains("before removing originals"))
        row.state = "paused"
        precondition(row.displayProgress == 1 && row.activityLabel == stateLabel("paused"))
        print("PASS: location preview, parent folder encoding, transfer targeting and moving state")
    }

    static func testLibraryStates() {
        let active = ["downloading", "seeding", "selected", "idle", "checking"]
        let states = active + ["error", "paused", "moving"]
        let entries = states.enumerated().map { index, state in
            Torrent(id: index, name: "Transfer " + state, state: state)
        }
        precondition(entries.filter(\.canPause).map(\.state) == active)
        var index = LibraryIndex()
        for (filter, expected) in [(LibraryFilter.idle, "idle"), (.selected, "selected"), (.moving, "moving")] {
            let matches = index.rows(entries, order: .added, query: "transfer", filter: filter)
            precondition(matches.map { entries[$0.offset].state } == [expected])
            precondition(index.rows(entries, order: .name, query: "unrelated", filter: filter).isEmpty)
        }
        var live = [
            Torrent(id: 5, name: "Linux 1", state: "seeding", uploadRate: 42),
            Torrent(id: 6, name: "Linux 2", state: "seeding", uploadRate: 17),
            Torrent(id: 7, name: "Other", state: "seeding", uploadRate: 91),
            Torrent(id: 8, name: "Linux 4", state: "paused", uploadRate: 99)
        ]
        func speedMatches() -> [Int] {
            index.rows(live, order: .speed, query: "linux", filter: .seeding).map(\.id)
        }
        precondition(speedMatches() == [5, 6])
        precondition(speedMatches() == [5, 6]) // Exact same array and query
        precondition(index.rows(live, order: .speed, query: "Other", filter: .seeding).map(\.id) == [7])
        precondition(index.rows(live, order: .speed, query: "linux", filter: .paused).map(\.id) == [8])
        precondition(speedMatches() == [5, 6])
        live[2].uploadRate = 100
        live[3].state = "checking"
        precondition(speedMatches() == [5, 6])
        live[1].uploadRate = 70
        precondition(speedMatches() == [6, 5])
        live[2].name = "Linux 3"
        live[3].state = "seeding"
        precondition(speedMatches() == [7, 8, 6, 5])
        live[0].state = "paused"
        precondition(speedMatches() == [7, 8, 6])
        print("PASS: pause eligibility and selection filters")
    }

    @MainActor static func testLibrarySelection() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        store.state.torrents = [
            Torrent(id: 5, name: "First transfer", state: "paused"),
            Torrent(id: 8, name: "Second transfer", state: "downloading")
        ]
        controls.order = .name
        func reconcile() {
            let state = store.state
            let rows = controls.index.rows(state.torrents, order: controls.order,
                                           query: controls.query, filter: controls.filter)
            let selection = LibrarySelection(id: state.selectedTorrentId, rows: rows, total: state.torrents.count)
            controls.reconcile(selection, store: store)
        }

        store.state.selectedTorrentId = 5
        store.state.detailTab = 1
        reconcile()
        store.selectLibraryRow(5)
        precondition(store.state.detailTab == 1) // Clicking the same row keeps Files open.
        controls.query = "Second"
        reconcile()
        precondition(!store.state.hasSelection && store.state.detailTab == 0)
        precondition(controls.query == "Second" && controls.order == .name)

        store.state.selectedTorrentId = 8
        controls.filter = .downloading
        reconcile()
        store.send(.toggleSidebar)
        store.send(.toggleSidebar)
        reconcile()
        precondition(controls.query == "Second" && controls.filter == .downloading && controls.order == .name)
        store.state.torrents[1].state = "seeding"
        reconcile()
        precondition(!store.state.hasSelection && controls.filter == .downloading)

        // An external selection (for example, Add) wins over old filters.
        store.state.selectedTorrentId = 5
        reconcile()
        precondition(controls.query.isEmpty && controls.filter == .all && controls.order == .name)
        precondition(store.state.selectedTorrentId == 5)
        // The context menu can target a different row from the detail pane.
        store.send(.showRemoveConfirm(torrentId: 8))
        let state = store.state
        let question = removalPrompt(state.torrents, state.actionTorrentId, state.showRemoveConfirm)
        precondition(question.contains("Second transfer") && !question.contains("First transfer"))
        store.send(.hideRemoveConfirm)

        // The store already published the owner switch. A range collapsing
        // onto that same owner still needs a separate list update.
        var updates = 0
        let token = controls.objectWillChange.sink { _ in updates += 1 }
        defer { token.cancel() }
        store.state.selectedTorrentId = 8
        reconcile()
        precondition(controls.selected == [8] && updates == 0)
        let rows = controls.index.rows(store.state.torrents, order: .name, query: "", filter: .all)
        controls.select([5, 8], rows: rows, store: store)
        precondition(controls.selected == [5, 8] && store.state.selectedTorrentId == 5)
        updates = 0
        controls.select([5], rows: rows, store: store)
        precondition(controls.selected == [5] && store.state.selectedTorrentId == 5 && updates == 1)

        // A state change can enable or disable a global command while row
        // ordering stays identical, even if the transfer is filtered out.
        var index = LibraryIndex()
        var values = store.state.torrents
        let first = index.rows(values, order: .queue, query: "Second", filter: .all)
        precondition(first.count == 1 && index.canPause && index.canResume)
        values[0].state = "downloading"
        let second = index.rows(values, order: .queue, query: "Second", filter: .all)
        precondition(LibraryIndex.sharesStorage(first, second) && index.canPause && !index.canResume)
        values[0].state = "paused"
        values[1].state = "paused"
        _ = index.rows(values, order: .queue, query: "Second", filter: .all)
        precondition(!index.canPause && index.canResume)
        print("PASS: filtered selection, same-row clicks, external selection and removal target")
    }

    @MainActor static func testPieceMap() {
        precondition(Torrent().optimisticSummary == nil)
        // One accepted check was canceled, so deriving pending from the other
        // three counters would overstate the queue by one.
        let run = Torrent(id: 5, optimisticAccepted: 10, optimisticConfirmed: 6,
                          optimisticRejected: 1, optimisticPending: 2)
        var state = GUIState()
        let payload = try! JSONEncoder().encode([run])
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 1,
                                              valueType: guiBridgeValueTypeJSON, payload: payload))
        var sampled = state.torrents[0]
        precondition(sampled.optimisticSummary ==
                     "Optimistic checks this run · 10 accepted · 6 verified · 2 pending · 1 rejected")
        precondition(sampled.optimisticHelp.contains("hash") && sampled.optimisticHelp.contains("disk"))
        sampled.optimisticConfirmed = 8
        sampled.optimisticPending = 0
        precondition(sampled.optimisticSummary?.contains("8 verified · 0 pending") == true)
        sampled.pieceCount = 8
        sampled.recentChecks = "3,2,3"
        precondition(sampled.optimisticSummary?.contains("2 recent in amber") == true)
        precondition(sampled.optimisticSummary?.contains("0 pending") == true)
        precondition(recentCheckIndices("3,-1,2,3,garbage,,8", pieceCount: 8) == [2, 3])
        precondition(recentCheckIndices("0", pieceCount: 0).isEmpty)
        let many = (0..<200).map(String.init).joined(separator: ",")
        precondition(recentCheckIndices(many, pieceCount: 200).count == 128)
        let pending = PieceMapView(data: "5", pieceCount: 1, isDark: false).breakdown
        precondition(pending.pending == 1 && pending.verified == 0 && pending.optimisticVerified == 0)
        let verified = PieceMapView(data: "3", pieceCount: 1, isDark: false).breakdown
        precondition(verified.verified == 1 && verified.pending == 0 && verified.optimisticVerified == 0)
        let finished = PieceMapView(data: "636", pieceCount: 3, isDark: true).breakdown
        precondition(finished.verified == 3 && finished.standardVerified == 1 && finished.optimisticVerified == 2)
        precondition(finished.empty == 0 && finished.pending == 0)

        let count = 100_003
        let columns = 100
        let capacity = PieceMapView.tileRows * columns
        let last = (count - 1) / capacity
        let data = "0123456" + String(repeating: "3", count: count - 7)
        let map = PieceMapView(data: data, pieceCount: count, isDark: false)
        let breakdown = map.breakdown
        precondition(breakdown.verified == count - 5 && breakdown.empty == 1)
        precondition(breakdown.downloading == 2 && breakdown.failed == 1 && breakdown.pending == 1)
        precondition(breakdown.optimisticVerified == 1 && breakdown.standardVerified == count - 6)
        let first = map.tile(0, columns: columns)
        precondition(first.cells.count == capacity)
        precondition(first.cells.prefix(7).elementsEqual("0123456".utf8))
        precondition(first.colors[6] != first.colors[3] && first.colors[6] != first.colors[5])
        precondition(first.colors[5] == PiecePalette.pending && first.colors[6] == PiecePalette.optimistic)
        var recent = map
        recent.recentChecks = "3,4,5,6,6"
        precondition(recent.tile(0, columns: columns).recentOffsets == [6])
        precondition(first != recent.tile(0, columns: columns))
        precondition(map.tile(last, columns: columns) == recent.tile(last, columns: columns))
        precondition(recent.breakdown.verified == breakdown.verified && recent.breakdown.pending == 1)
        let atBoundary = PieceMapView(data: String(repeating: "0", count: capacity) + "6",
                                      pieceCount: capacity + 1, isDark: true, recentChecks: String(capacity))
        precondition(atBoundary.tile(0, columns: columns).recentOffsets.isEmpty)
        precondition(atBoundary.tile(1, columns: columns).recentOffsets == [0])
        precondition(map.tile(last, columns: columns).cells.count == count - last * capacity)
        let changed = PieceMapView(data: data.dropLast() + "4", pieceCount: count, isDark: false)
        precondition(first == changed.tile(0, columns: columns))
        precondition(map.tile(last, columns: columns) != changed.tile(last, columns: columns))
        let dark = PieceMapView(data: data, pieceCount: count, isDark: true)
        precondition(first != dark.tile(0, columns: columns))

        // The tile image must be sparse in display pixels, retain the
        // palette's alpha and never paint past a partial final row.
        let env = EnvironmentValues()
        let bitmap = first.backgroundCells.raster(in: env)!
        precondition(bitmap.width == columns && bitmap.height == PieceMapView.tileRows)
        precondition(bitmap.bytesPerRow == 4 * columns && !bitmap.shouldInterpolate)
        let pixels = bitmap.dataProvider!.data! as Data
        precondition(pixels[3] > 0 && pixels[3] < 64)
        precondition(pixels[15] == 255 && pixels[13] > pixels[12])
        precondition(pixels[20..<24] != pixels[24..<28])
        let end = map.tile(last, columns: columns).backgroundCells
        let tail = end.raster(in: env)!.dataProvider!.data! as Data
        precondition(tail[end.cells.count * 4 - 1] == 255)
        precondition(tail.dropFirst(end.cells.count * 4).allSatisfy { $0 == 0 })
        let unknown = PieceMapView.CellLayer(columns: 3, cells: [0, 0x30, 0xff], colors: first.colors, pitch: 8)
        let fallback = unknown.raster(in: env)!.dataProvider!.data! as Data
        precondition(fallback[0..<4] == fallback[4..<8] && fallback[0..<4] == fallback[8..<12])
        for pitch: CGFloat in [6, 8, 10, 12, 16, 20, 24] {
            let layer = PieceMapView.CellLayer(columns: columns, cells: first.cells,
                                               colors: first.colors, pitch: pitch)
            for scale: CGFloat in [1, 2] {
                let mask = layer.silhouette(scale: scale)!
                let bytes = mask.dataProvider!.data! as Data
                let side = Int(pitch * scale)
                precondition(mask.width == side && mask.height == side)
                let centerRow = side / 2 * mask.bytesPerRow
                let centerAlpha = side / 2 * 4 + 3
                precondition(bytes[centerRow + centerAlpha] == 255)
                precondition(bytes[centerRow + side * 4 - 1] == 0)
                precondition(bytes[(side - 1) * mask.bytesPerRow + centerAlpha] == 0)
            }
        }
        precondition(first.backgroundCells.silhouette(scale: 1.07) == nil)

        let short = PieceMapView(data: "3", pieceCount: 3, isDark: false)
        precondition(short.breakdown.empty == 2)
        precondition(short.tile(0, columns: columns).cells.elementsEqual("300".utf8))
        let long = PieceMapView(data: "033", pieceCount: 1, isDark: false)
        precondition(long.breakdown.empty == 1 && long.breakdown.verified == 0)
        precondition(long.tile(0, columns: columns).cells.elementsEqual("0".utf8))
        let large = PieceMapView(data: "", pieceCount: 25_390, isDark: true)
        let gutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        for width: CGFloat in [300, 372.5, 561, 563, 600, 800] {
            let size = CGSize(width: width, height: 374)
            let columns = large.gridColumns(in: size)
            precondition(CGFloat(columns * 8) <= width - gutter)
            precondition(CGFloat((columns + 1) * 8) > width - gutter)
            precondition(short.gridColumns(in: size) == Int(width / 8))
        }
        precondition(large.gridColumns(in: .zero) == 1)
        let threshold = PieceMapView(data: "", pieceCount: 140, isDark: false)
        precondition(threshold.gridColumns(in: CGSize(width: 560, height: 16)) == 70)
        precondition(threshold.gridColumns(in: CGSize(width: 560, height: 15)) < 70)
        let sparse = PieceMapView.Breakdown(empty: 1, partial: 1, verified: 99_996,
                                            failed: 1, pending: 1, optimisticVerified: 1)
        precondition(sparse.segmentWidths(in: 200) == [190, 2, 2, 2, 2, 2])
        precondition(sparse.segmentWidths(in: 6) == [1, 1, 1, 1, 1, 1])
        precondition(sparse.segmentWidths(in: 0).allSatisfy { $0 == 0 })
        precondition(PieceMapView.Breakdown(empty: 1, verified: 3).segmentWidths(in: 100) ==
                     [75, 0, 0, 0, 0, 25])
        print("PASS: large piece grids, changed tile detection and short snapshots")
    }

    @MainActor static func testPieceSwitching() {
        var navigation = PieceMapView.Navigation()
        let a = PieceMapView(data: "33333333", pieceCount: 8, isDark: false, transferID: 1)
        var b = PieceMapView(data: "33333333", pieceCount: 8, isDark: false, transferID: 2)
        precondition(a != b)
        navigation.pitch = 16
        navigation.layer = .requests
        navigation.select(6, on: a.transferID, reveal: true, unavailable: false)
        precondition(navigation.jump == 1)
        precondition(navigation.pin?.index(on: 1, count: 8) == 6)
        precondition(navigation.pin?.index(on: 1, count: 6) == nil)
        // The new snapshot must immediately hide the old pin, including the
        // interval before SwiftUI sends the change notification.
        precondition(navigation.pin?.index(on: 2, count: 8) == nil)
        navigation.switchTransfer()
        precondition(navigation.pin == nil && navigation.layer == .requests && navigation.pitch == 16)
        navigation.layer = .availability
        navigation.switchTransfer()
        precondition(navigation.layer == .availability && navigation.pitch == 16)
        navigation.select(4, on: b.transferID, reveal: true, unavailable: true)
        precondition(navigation.layer == .state && navigation.pin?.owner == 2)
        precondition(navigation.pin?.index(on: 2, count: 8) == 4)
        navigation.switchTransfer()
        precondition(navigation.pin == nil && navigation.pitch == 16)
        let draft = PieceMapView.JumpDraft(owner: a.transferID, text: " 8 ")
        precondition(draft.target(on: a.transferID, count: 8) == 7)
        precondition(draft.target(on: a.transferID, count: 7) == nil)
        precondition(draft.target(on: b.transferID, count: 8) == nil)
        let large = PieceMapView(data: "", pieceCount: 1_000_000, isDark: false)
        precondition(large.visibleGrid(in: CGSize(width: 0, height: 600), pitch: 0) == nil)
        precondition(large.visibleGrid(in: CGSize(width: 400, height: 1), pitch: 6) == nil)
        precondition(large.visibleGrid(in: CGSize(width: 400, height: 600), pitch: 16)?.pitch == 16)

        // Initial exact states and later overlay/file snapshots arrive
        // independently. Only the transfer that owns a hit may name its file.
        let initial = b
        b.requests = "4:2:1:3:peer"
        let idle = initial.tile(0, columns: 8)
        let active = b.tile(0, columns: 8)
        precondition(initial != b && active.activeOffsets == [4])
        precondition(idle != active && idle.backgroundCells == active.backgroundCells)
        let requests = PieceActivity(b.requests, pieceCount: 8)
        let pinned = b.tile(0, columns: 8, recent: [], activity: requests, selected: 4)
        precondition(active != pinned && active.backgroundCells == pinned.backgroundCells)
        let teal = PieceMapView(data: "33336333", pieceCount: 8, isDark: false)
        let recent = teal.tile(0, columns: 8, recent: [4], activity: requests)
        let expired = teal.tile(0, columns: 8, recent: [], activity: requests)
        precondition(recent != expired && recent.backgroundCells == expired.backgroundCells)
        precondition(recent.backgroundCells != active.backgroundCells)
        let busy = b
        b.availability = "BBBBCCCC"
        precondition(busy != b && b.copies(4) == 2)
        b.pieceLength = 4
        b.totalSize = 31
        b.torrentFormat = "v1"
        let cache = PieceFileIndex.Cache()
        let waiting = b
        precondition(b.byteRange(0, in: cache.index(for: b.files, on: b.transferID)) == nil)
        b.files = [TorrentFile(index: 0, path: "B", size: 3, padLength: 1),
                   TorrentFile(index: 1, path: "C", size: 28)]
        precondition(waiting != b)
        let index = cache.index(for: b.files, on: b.transferID)
        precondition(b.byteRange(0, in: index) == 0..<3)
        precondition(b.byteRange(7, in: index) == 28..<32)
        precondition(index.matches(0..<4).first?.path == "B")
        b.files[1].progress = 0.6
        precondition(index === cache.index(for: b.files, on: b.transferID))
        var other = b.files
        other[0].path = "A"
        let previous = cache.index(for: other, on: a.transferID)
        precondition(previous !== index && previous.matches(0..<4).first?.path == "A")
        cache.discardUnlessOwned(by: b.transferID)
        precondition(b.byteRange(0, in: cache.index(for: [], on: b.transferID)) == nil)
        print("PASS: piece map preferences survive switches while pins and file metadata stay local")
    }

    private struct IndexedRows<Item: Encodable>: Encodable {
        let previousCount: Int
        let indices: [Int]
        let items: [Item]
    }

    private static func replaceRow<Item: Encodable>(_ item: Item, at index: Int, field: UInt16,
                                                    count: Int, state: inout GUIState) throws -> Bool {
        let patch = IndexedRows(previousCount: count, indices: [index], items: [item])
        let data = try JSONEncoder().encode(patch)
        return guiBridgeApplyPatchField(state: &state, fieldId: field,
            valueType: guiBridgeValueTypeIndexedArrayUpdate, payload: data)
    }

    @MainActor static func testPaneInputs() throws {
        let rows = [Torrent(id: 5, name: "One", state: "downloading", totalSize: 64, pieceCount: 2)]
        let files = [TorrentFile(path: "One/1", size: 3), TorrentFile(path: "One/2", size: 61)]
        let store = GUIStore()
        func sidebar(_ snapshot: [Torrent], id: Int = 5) -> TorrentLibrary {
            TorrentLibrary(store: store, isDark: false, torrents: snapshot, selectedID: id)
        }
        func list(_ snapshot: [TorrentFile], _ torrent: Torrent) -> TorrentFiles {
            TorrentFiles(store: store, isDark: false, files: snapshot, transferID: 5, torrent: torrent)
        }
        let original = sidebar(rows)
        let table = list(files, rows[0])
        store.state.pieceRequests = "0:1:0:1"
        precondition(original == sidebar(rows) && original != sidebar(rows, id: -1))
        var edited = rows
        edited[0].downloadRate = 100
        precondition(original != sidebar(edited) && table == list(files, edited[0]))
        edited[0].openingSource = true
        precondition(table != list(files, edited[0]))
        var changed = files
        changed[0].priority = "skip"
        precondition(table != list(changed, rows[0]))
        var state = GUIState()
        state.files = files
        state.peers = [PeerInfo(address: "A"), PeerInfo(address: "B", source: "Incoming")]
        let updatedFile = try replaceRow(changed[0], at: 0, field: 3, count: state.files.count, state: &state)
        let updatedPeer = try replaceRow(PeerInfo(address: "B", source: "Holepunch", transport: "uTP"), at: 1, field: 4,
                                         count: state.peers.count, state: &state)
        precondition(updatedFile && state.files[0].priority == "skip" && state.files[1].size == 61)
        precondition(updatedPeer && state.peers[0].address == "A" && state.peers[1].holepunched)
        let invalid = try replaceRow(PeerInfo(address: "C"), at: 2, field: 4, count: state.peers.count, state: &state)
        precondition(!invalid && state.peers[1].address == "B")
        let json = #"[[3,1,"A/\"item\""],[0,0,"empty"],[4,0,"B"]]"#
        let index = try JSONDecoder().decode(PieceFileIndex.self, from: Data(json.utf8))
        precondition(index.hasPadding && index.payload == 7 && index.entries.count == 2)
        precondition(index.matches(2..<3).first?.path == "A/\"item\"" && index.matches(3..<4).isEmpty)
        precondition(index.matches(4..<8).first?.path == "B")
        for bad in [#"[[1,-1,"a"]]"#, #"[[9223372036854775807,1,"a"]]"#, #"[[3,0,"a",4]]"#] {
            precondition((try? JSONDecoder().decode(PieceFileIndex.self, from: Data(bad.utf8))) == nil)
        }
        print("PASS: pane inputs isolate unrelated updates and deferred layouts preserve aligned offsets")
    }

    @MainActor static func testPieceStrip() {
        let exact = PieceStrip.columns("0123456", pieceCount: 7, recentChecks: "6", pixelWidth: 450)
        precondition(exact.count == 7 && exact[0] == PieceStrip.Column())
        precondition(exact[1].partial == 1 && exact[2].partial == 1)
        precondition(exact[3].verified == 1 && exact[3].optimistic == 0)
        precondition(exact[4].failed && exact[5].pending && exact[5].verified == 0)
        precondition(exact[6].recent && exact[6].optimistic == 1 && exact[6].verified == 1)
        let one = PieceStrip.columns("3600", pieceCount: 4, pixelWidth: 1)
        precondition(one.count == 1 && one[0].verified == 0.5 && one[0].optimistic == 0.25)
        let split = PieceStrip.columns("030", pieceCount: 3, pixelWidth: 2)
        precondition(split.count == 2 && split.allSatisfy { abs($0.verified - 1.0 / 3) < 1e-8 })
        // The same triples as the Nim fixture. At 769 pieces the first bin
        // contains two pieces. Others contain one, including the final bin.
        let payload = "ggQ/AAAAPAAPAAgAAQ//AAAA" + String(repeating: "AAA", count: 759) + "AAg"
        let large = PieceStrip.columns(payload, pieceCount: 769, recentChecks: "0,7", pixelWidth: 900)
        precondition(large.count == 768 && large[0].pending && large[0].recent)
        precondition(large[0].verified == 32.0 / 63 && large[0].optimistic == large[0].verified)
        precondition(large[1].verified == 1 && large[2].partial == 1 && large[3].partial == 1)
        precondition(large[4].failed && large[5].pending && large[6].recent && large[6].optimistic == 1)
        precondition(large[767].failed && large[766] == PieceStrip.Column())
        let dense = String(repeating: "QQ0", count: 768)
        let mixed = PieceStrip.columns(dense, pieceCount: 1_000_000, recentChecks: "999999", pixelWidth: 519)
        precondition(mixed.count == 519 && mixed[518].recent && !mixed[0].recent)
        precondition(mixed.allSatisfy { $0.pending && $0.failed && $0.partial > 0 && $0.optimistic > 0 })
        for invalid in ["", "3", "123", "3X", "é"] {
            precondition(PieceStrip.columns(invalid, pieceCount: 2, pixelWidth: 10).isEmpty)
        }
        precondition(PieceStrip.columns("30", pieceCount: 2, pixelWidth: 0).isEmpty)
        precondition(PieceStrip.columns("30", pieceCount: -1, pixelWidth: 1).isEmpty)
        for invalid in ["?AA", "A?A", "AA?", "ABA"] {
            precondition(PieceStrip.columns(invalid + dense.dropFirst(3), pieceCount: 769, pixelWidth: 1).isEmpty)
        }
        var row = Torrent(id: 1, name: "test", state: "downloading")
        row.totalSize = 400
        row.pieceCount = 4
        row.wantedBytes = 200
        row.wantedProgress = 1
        row.pctVerified = 0.5
        row.pieceStrip = "0603"
        row.recentChecks = "1"
        let initial = TorrentProgressBar(torrent: row, isDark: false)
        precondition(row.pieceMapNotice == "Loading piece map…")
        precondition(initial.selection && initial.pieceStrip == "0603" && initial.recentChecks == "1")
        precondition(row.sidebarProgress == 1 && initial.help.contains("selected"))
        row.downloadRate += 1
        precondition(initial == TorrentProgressBar(torrent: row, isDark: false))
        row.recentChecks = ""
        precondition(initial != TorrentProgressBar(torrent: row, isDark: false))
        row.pieceCount = 0
        row.metadataPieces = 4
        row.metadataReceived = 3
        let metadata = TorrentProgressBar(torrent: row, isDark: false)
        precondition(metadata.metadata && metadata.pieceStrip.isEmpty && metadata.pctPartial == 0.75)
        precondition(row.pieceMapNotice == "Waiting for torrent information")
        row.state = "paused"
        precondition(row.pieceMapNotice == "Piece map unavailable")
        print("PASS: exact and compressed piece positions, amber markers and selection progress")
    }

    @MainActor static func testSheets(file: URL, magnet: String) {
        // Use the generated store for both directions of the bridge. No StartPoll or
        // valid add/save action is sent, so this never starts a download or saves a session.
        let store = GUIStore()
        store.send(.showAddTorrent)
        let defaultDir = store.state.downloadDir
        precondition(store.state.addDownloadDir == defaultDir && !store.state.addPaused)
        let override = URL(fileURLWithPath: "/tmp/One torrent", isDirectory: true)
        DownloadFolderPicker.applySelection(override, to: &store.state, perTransfer: true)
        precondition(store.state.addDownloadDir == override.path && store.state.downloadDir == defaultDir)
        store.state.addPaused = true
        store.state.addMagnetLink = "magnet:?xt=invalid"
        store.send(.addTorrentFromMagnet)
        precondition(store.state.showAddTorrent && !store.state.addError.isEmpty)
        precondition(store.state.addPaused && store.state.addDownloadDir == override.path)
        store.state.addMagnetLink = magnet
        store.send(.torrentFileSelected(path: file.path))
        precondition(store.state.addTorrentPath == file.path)
        precondition(store.state.addMagnetLink.isEmpty && store.state.addError.isEmpty)
        store.send(.torrentFileSelected(path: ""))
        precondition(store.state.addTorrentPath.isEmpty)
        store.state.addMagnetLink = magnet
        store.send(.hideAddTorrent)
        store.send(.showAddTorrent)
        precondition(store.state.addMagnetLink.isEmpty && store.state.addTorrentPath.isEmpty)
        precondition(store.state.addDownloadDir == defaultDir && !store.state.addPaused)
        store.send(.hideAddTorrent)

        store.send(.showSettings)
        let original = store.state
        precondition(original.showSettings && original.portMappingEnabled && !original.pauseAfterDownload)
        store.state.portMappingEnabled = false
        store.state.pauseAfterDownload = true
        store.state.downloadDir = "relative/path"
        store.state.listenPort = "70000"
        store.send(.saveSettings)
        precondition(store.state.showSettings && !store.state.settingsError.isEmpty)
        precondition(!store.state.portMappingEnabled && store.state.downloadDir == "relative/path")
        precondition(store.state.mappingStatus == original.mappingStatus)
        precondition(store.state.pauseAfterDownload)
        let folder = URL(fileURLWithPath: "/tmp/Downloads with spaces", isDirectory: true)
        DownloadFolderPicker.applySelection(folder, to: &store.state)
        precondition(store.state.downloadDir == folder.path && store.state.settingsError.isEmpty)
        store.send(.saveSettings)
        precondition(store.state.showSettings && !store.state.settingsError.isEmpty)
        store.send(.hideSettings)
        precondition(!store.state.showSettings)
        precondition(store.state.portMappingEnabled == original.portMappingEnabled)
        precondition(store.state.mappingStatus == original.mappingStatus)
        store.send(.showSettings)
        precondition(store.state.settingsError.isEmpty && store.state.portMappingEnabled)
        precondition(!store.state.pauseAfterDownload)
        precondition(store.state.downloadDir == original.downloadDir && store.state.listenPort == original.listenPort)
        store.send(.hideSettings)
        print("PASS: add source selection, folder draft, validation and settings cancellation")
    }

    @MainActor static func testExternalOpens(file: URL, magnet: String) {
        let store = GUIStore()
        let pending = TorrentOpenQueue()
        let link = URL(string: magnet + "&dn=Example%20file&so=0-2")!
        let second = URL(fileURLWithPath: "/tmp/über #2.torrent")
        pending.enqueue(URL(fileURLWithPath: "/tmp/notes.txt"))
        pending.enqueue(URL(string: "https://example.invalid/ignore.torrent")!)
        pending.enqueue(file)
        pending.presentNext(in: store)
        precondition(!store.state.showAddTorrent) // Wait for restored settings on launch.
        store.state.downloadDir = "/tmp/Default folder"
        store.state.pollActive = true
        pending.presentNext(in: store)
        precondition(store.state.showAddTorrent && store.state.addTorrentPath == file.path)
        precondition(store.state.addMagnetLink.isEmpty && store.state.addDownloadDir == store.state.downloadDir)
        precondition(store.state.torrents.isEmpty)

        store.state.addDownloadDir = "/tmp/Existing draft"
        store.state.addPaused = true
        store.state.addError = "Choose another folder"
        pending.enqueue(link)
        pending.enqueue(second)
        pending.presentNext(in: store)
        precondition(store.state.addTorrentPath == file.path && store.state.addMagnetLink.isEmpty)
        precondition(store.state.addPaused && store.state.addDownloadDir == "/tmp/Existing draft")
        precondition(store.state.addError == "Choose another folder")
        store.send(.hideAddTorrent)

        store.state.showSettings = true
        pending.presentNext(in: store)
        precondition(!store.state.showAddTorrent)
        store.state.showSettings = false
        store.state.showRemoveConfirm = true
        pending.presentNext(in: store)
        precondition(!store.state.showAddTorrent)
        store.state.showRemoveConfirm = false
        pending.presentNext(in: store)
        precondition(store.state.showAddTorrent && store.state.addMagnetLink == link.absoluteString)
        precondition(store.state.addTorrentPath.isEmpty && store.state.addError.isEmpty)
        precondition(!store.state.addPaused && store.state.addDownloadDir == store.state.downloadDir)
        store.send(.hideAddTorrent)
        pending.presentNext(in: store)
        precondition(store.state.showAddTorrent && store.state.addTorrentPath == second.path)
        precondition(store.state.addMagnetLink.isEmpty)
        store.send(.hideAddTorrent)
        precondition(!pending.ready(in: store.state) && store.state.torrents.isEmpty)
        print("PASS: file and magnet confirmations, preserved drafts and queued external opens")
    }

    @MainActor static func testLibraryPresentation() {
        let suite = "dev.cps.cpstorrent.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controls = TorrentLibraryControls(defaults: defaults)
        let store = GUIStore()
        let location = TorrentLocationFlow()
        let before = TransferSnapshot(store: store, controls: controls, location: location).context
        let summary = LibrarySummary(before, total: 0)
        precondition(!before.compactRows)
        controls.reversed = true
        precondition(TorrentLibraryControls(defaults: defaults).reversed)
        for order in LibraryOrder.allCases {
            for reverse in [true, false] {
                controls.sort(by: order, reversed: reverse)
                let restored = TorrentLibraryControls(defaults: defaults)
                precondition(restored.order == order && restored.reversed == reverse)
            }
        }
        defaults.set(["order": "Obsolete", "reversed": true], forKey: "library.sort")
        let fallback = TorrentLibraryControls(defaults: defaults)
        precondition(fallback.order == .queue && !fallback.reversed)
        controls.sort(by: .queue)
        controls.compactRows = true
        precondition(TorrentLibraryControls(defaults: defaults).compactRows)
        precondition(before != before.current)
        precondition(summary != LibrarySummary(before.current, total: 0))
        controls.compactRows = false
        precondition(!TorrentLibraryControls(defaults: defaults).compactRows)
        // The layout can change without changing any selection or counters.
        // The split view must replace its sidebar on that change alone.
        controls.tableLayout = true
        precondition(before != before.current)
        precondition(summary != LibrarySummary(before.current, total: 0))
        var previous = LibrarySummary(before.current, total: 0)
        func changesToolbar(_ change: () -> Void) {
            change()
            let next = LibrarySummary(before.current, total: 0)
            precondition(previous != next)
            previous = next
        }
        // The toolbar changes even when both filters show zero transfers.
        changesToolbar { controls.filter = .paused }
        changesToolbar { controls.filter = .seeding }
        changesToolbar { controls.group = .tag("Linux") }
        changesToolbar { controls.group = .tag("Images") }
        changesToolbar { controls.presentation = .list }
        changesToolbar { controls.sort(by: .download) }
        changesToolbar { controls.reversed.toggle() }
        controls.clearFilters()
        controls.sort(by: .queue)
        controls.tableLayout = false
        precondition(summary == LibrarySummary(before.current, total: 0))
        typealias Artwork = TransferArtwork
        precondition(Artwork(name: "directory/Install.ISO") == .disk)
        precondition(Artwork(name: "Image.img.xz") == .archive)
        precondition(Artwork(name: "Demo.mov") == .film)
        precondition(Artwork(name: "README") == .document)
        precondition(Artwork(name: "Release", fallback: .package) == .package)
        precondition(Artwork.disk.image === Artwork(name: "Other.iso").image)
        precondition(Artwork.disk.image.size.width >= 32)
        print("PASS: row density persistence, toolbar updates and file artwork reuse")
    }

    @MainActor static func testTransferTable() {
        // Partial bytes can advance without changing the piece strip. The
        // same cell must still show changed checks and fall back on bad data.
        var partial = Torrent(state: "downloading", progress: 0.25, totalSize: 1024, pieceCount: 4,
                              pctVerified: 0.25, pctPartial: 0.01, pieceStrip: "3100")
        let sampleCell = TransferTable.ProgressCell()
        func painted() -> TransferTable.Progress {
            sampleCell.update(TransferTable.Progress(partial, dark: false))
            return (sampleCell.subviews.first as! NSHostingView<TransferTable.Progress>).rootView
        }
        let first = painted()
        partial.pctPartial = 0.02
        precondition(painted() == first)
        partial.recentChecks = "0"
        precondition(painted().bar.recentChecks == "0")
        partial.recentChecks = ""
        partial.pieceStrip = "3010"
        precondition(painted() != first)
        for fallback in ["3?00", ""] {
            partial.pieceStrip = fallback
            let before = painted()
            partial.pctPartial += 0.01
            precondition(painted() != before)
        }

        var state = GUIState()
        var a = Torrent(id: 12, name: "Linux 12", state: "downloading", progress: 0.3,
                        downloadRate: 1_000, uploadRate: 70, totalSize: 2_000, peerCount: 6, eta: "2s")
        a.wantedRemaining = 1_400
        a.queuePosition = 1
        a.tags = "Linux, Installers"
        var b = Torrent(id: 20, name: "Alpine", state: "seeding", progress: 1,
                        uploadRate: 400, totalSize: 500, peerCount: 3)
        b.queuePosition = 2
        b.tags = "linux"
        var c = Torrent(id: 31, name: "Archive", state: "error", totalSize: 700)
        c.queuePosition = 3
        state.torrents = [a, b, c]
        state.selectedTorrentId = 12
        let store = GUIStore(initial: state)
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        func browser(sidebar: Bool = false) -> TransferTable {
            let transfers = store.state.torrents
            let rows = controls.index.rows(transfers, order: controls.order, query: controls.query,
                                           filter: controls.filter, group: controls.group,
                                           reversed: controls.reversed)
            let selection = LibrarySelection(id: store.state.selectedTorrentId, rows: rows,
                                             total: transfers.count, selected: controls.selected)
            let library = LibraryCommandContext(store: store, controls: controls, location: location,
                                                rows: rows, ids: selection.visible, torrents: transfers)
            return TransferTable(library: library, torrents: transfers, isDark: false, sidebar: sidebar)
        }

        let initial = browser()
        var initiallyHidden = initial
        initiallyHidden.obscured = true
        let deferred = initiallyHidden.makeCoordinator()
        let dormant = deferred.create()
        let lazyTable = dormant.documentView as! TransferTable.Table
        precondition(lazyTable.numberOfRows == 0)
        precondition(deferred.tableView(lazyTable, viewFor: lazyTable.tableColumns.first, row: 0) == nil)
        deferred.update(initial, table: lazyTable)
        precondition(lazyTable.numberOfRows == 3 && lazyTable.selectedRow == 0)
        print("PASS: a transfer table created while hidden waits for reveal before populating cells")
        precondition(initial.library.canReorder && initial.library.canRemove && initial.library.canToggle)
        precondition(controls.index.groupCounts[.untagged] == 1 && controls.index.groupCounts[.tag("Linux")] == 2)
        precondition(controls.index.stateCounts["error"] == 1)
        let coordinator = initial.makeCoordinator()
        let scroll = coordinator.create()
        let table = scroll.documentView as! TransferTable.Table
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }
        scroll.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func cell(_ field: TransferTable.Column, _ row: Int) -> NSTableCellView {
            let index = table.column(withIdentifier: field.identifier)
            return table.view(atColumn: index, row: row, makeIfNecessary: true) as! NSTableCellView
        }
        let name = cell(.name, 0), strip = cell(.progress, 0)
        precondition(table.numberOfRows == 3 && table.selectedRow == 0)
        precondition(name.textField?.stringValue == a.name)
        precondition(table.style == .inset && !table.usesAlternatingRowBackgroundColors)
        precondition(table.rowHeight == 48)
        precondition((name as? TransferTable.ValueCell)?.subtitle?.stringValue.contains(formatBytes(a.totalSize)) == true)
        // A window can cross the rate-column boundary without changing
        // the transfer snapshot. Existing cells must update immediately.
        window.setContentSize(NSSize(width: 560, height: 300))
        scroll.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        precondition(table.tableColumn(withIdentifier: TransferTable.Column.down.identifier)?.isHidden == true)
        let line = (cell(.name, 0) as! TransferTable.ValueCell).subtitle!
        let originalRate = "↓ " + formatRate(a.downloadRate) + "   ↑ " + formatRate(a.uploadRate)
        precondition(line.stringValue == originalRate)
        store.state.torrents[0].uploadRate = 3_072
        var obscured = browser()
        obscured.obscured = true
        coordinator.update(obscured, table: table)
        coordinator.setInlineRates(false, table: table)
        coordinator.setInlineRates(true, table: table)
        precondition(line.stringValue == originalRate)
        coordinator.update(browser(), table: table)
        precondition(line.stringValue == "↓ " + formatRate(a.downloadRate) + "   ↑ " + formatRate(3_072))
        store.state.torrents[0].uploadRate = 5_120
        coordinator.update(browser(), table: table)
        precondition(line.stringValue.hasSuffix(formatRate(5_120)))
        store.state.torrents[0].peerCount = 9
        coordinator.update(browser(), table: table)
        precondition(cell(.name, 0).toolTip?.contains("9 peers") == true)
        store.state.torrents[0] = a
        coordinator.update(browser(), table: table)
        precondition(table.selectedRow == 0)
        window.setContentSize(NSSize(width: 900, height: 300))
        scroll.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        precondition(table.tableColumn(withIdentifier: TransferTable.Column.down.identifier)?.isHidden == false)
        precondition((cell(.name, 0) as? TransferTable.ValueCell)?.subtitle?.stringValue.contains(formatBytes(a.totalSize)) == true)
        let menu = coordinator.contextMenu(IndexSet(integer: 0))!
        let sub = menu.item(withTitle: "Tags")!.submenu!
        let tag = sub.indexOfItem(withTitle: "Add Tag…")
        precondition(tag >= 0)
        table.sortDescriptors = [NSSortDescriptor(key: TransferTable.Column.down.rawValue, ascending: false)]
        precondition(controls.order == .download && !controls.reversed)
        let sorted = browser()
        coordinator.update(sorted, table: table)
        precondition(!sorted.library.canReorder)
        precondition(coordinator.tableView(table, pasteboardWriterForRow: 0) == nil)
        store.state.torrents[1].downloadRate = 3_000
        let newOrder = browser()
        coordinator.update(newOrder, table: table)
        precondition(newOrder.library.rows.map(\.id) == [20, 12, 31] && table.selectedRow == 1)
        precondition(cell(.name, 0) === name && cell(.progress, 0) === strip)
        precondition(name.textField?.stringValue == b.name && cell(.name, 1).textField?.stringValue == a.name)
        precondition(cell(.down, 0).textField?.stringValue == formatRate(3_000))
        precondition(cell(.down, 1).textField?.stringValue == formatRate(1_000))
        precondition(menu.item(withTitle: "Tags")?.submenu === sub)
        sub.performActionForItem(at: tag)
        guard case .tag(let targets) = controls.editor else { preconditionFailure("Missing tag editor") }
        precondition(targets == [12], "A live sort must not retarget a menu to the new occupant of its row")
        controls.editor = nil
        for column in LibraryOrder.allCases {
            controls.sort(by: column)
            let forward = browser().library.rows.map(\.id)
            controls.sort(by: column, reversed: true)
            let reverse = browser().library.rows.map(\.id)
            if column == .eta { precondition(forward.first == 12 && reverse.first == 12) }
            else { precondition(forward == Array(reverse.reversed()), column.rawValue) }
        }
        controls.sort(by: .queue)
        controls.compactRows = true
        coordinator.update(browser(), table: table)
        scroll.layoutSubtreeIfNeeded()
        precondition(table.rowHeight == 28 && table.selectedRow == 0)
        precondition((cell(.name, 0) as? TransferTable.ValueCell)?.subtitle?.isHidden == true)
        controls.compactRows = false
        coordinator.update(browser(), table: table)
        scroll.layoutSubtreeIfNeeded()
        precondition(table.rowHeight == 48 && table.selectedRow == 0)
        precondition((cell(.name, 0) as? TransferTable.ValueCell)?.subtitle?.isHidden == false)
        controls.filter = .error
        let filtered = browser()
        precondition(filtered.library.rows.map(\.id) == [31])
        coordinator.update(filtered, table: table)
        precondition(table.numberOfRows == 1 && cell(.name, 0).textField?.stringValue == c.name)
        precondition(table.selectedRow == -1)
        controls.filter = .all
        controls.group = .tag("linux")
        precondition(browser().library.rows.map(\.id) == [12, 20])
        controls.clearFilters()
        controls.select([12, 20], rows: browser().library.rows, store: store)
        let batch = browser()
        precondition(!batch.library.canRemove && batch.library.canPause)
        coordinator.update(batch, table: table)
        precondition(table.selectedRowIndexes == IndexSet([0, 1]))
        precondition(table.numberOfRows == 3 && cell(.name, 2).textField?.stringValue == c.name)
        store.state.torrents[0].state = "moving"
        let moving = browser()
        coordinator.update(moving, table: table)
        precondition(coordinator.tableView(table, pasteboardWriterForRow: 0) == nil)
        precondition(coordinator.contextMenu(IndexSet(integer: 0))?.item(withTitle: "Remove…")?.isEnabled == false)
        store.state.showSettings = true
        // A toolbar action created before the settings editor opened still
        // must not use a destination the user has not saved yet.
        initial.library.add()
        initial.library.search()
        precondition(!store.state.showAddTorrent && !controls.showSearch)
        store.state.showSettings = false
        initial.library.search()
        precondition(controls.showSearch)
        controls.showSearch = false
        store.state.torrents.removeFirst()
        sub.performActionForItem(at: tag)
        precondition(controls.editor == nil)
        print("PASS: native transfer table sorting, selection, menu targets, drag guards and settings drafts")

        let sidebar = browser(sidebar: true).makeCoordinator()
        let sidebarScroll = sidebar.create()
        let sidebarTable = sidebarScroll.documentView as! TransferTable.Table
        window.contentView = sidebarScroll
        precondition(window.makeFirstResponder(sidebarTable))
        sidebar.update(browser(sidebar: true), table: sidebarTable)
        precondition(window.firstResponder === sidebarTable)
        store.send(.toggleSidebar)
        sidebar.update(browser(sidebar: true), table: sidebarTable)
        precondition(window.firstResponder === window)
        print("PASS: the torrent sidebar releases keyboard focus only on collapse")
    }


    @MainActor static func testTransferSelectionPixels() {
        let row = Torrent(id: 1, name: "Linux.iso", state: "seeding", progress: 1)
        // The native table owns selection. The progress cell must not add
        // another background when a row gains focus.
        for dark in [true, false] {
            for scale: CGFloat in [1, 2] {
                let view = TransferTable.Progress(row, dark: dark)
                    .frame(width: 160, height: 28)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let renderer = ImageRenderer(content: view)
                renderer.scale = scale
                let bitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
                let x = bitmap.pixelsWide / 2
                for y in [0, Int(4 * scale), bitmap.pixelsHigh - 1] {
                    precondition(bitmap.colorAt(x: x, y: y)!.alphaComponent == 0,
                                 "A second selection background or border covers the list highlight")
                }
            }
        }
        print("PASS: native table owns the only transfer highlight in light and dark mode")
    }

    @MainActor static func testPiecePixels() {
        // Inspect the native canvases at both display scales. Shape tests
        // alone miss disappearing edge columns and overpainted centers.
        func render<V: View>(_ view: V, scale: CGFloat) -> NSBitmapImageRep {
            let renderer = ImageRenderer(content: view.environment(\.displayScale, scale))
            renderer.scale = scale
            return NSBitmapImageRep(cgImage: renderer.cgImage!)
        }
        func pixel(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> NSColor {
            bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        }
        func isAmber(_ c: NSColor) -> Bool {
            c.alphaComponent > 0.5 && c.redComponent > 0.8 && c.greenComponent > 0.4 && c.blueComponent < 0.3
        }
        func isTeal(_ c: NSColor) -> Bool {
            c.alphaComponent > 0.5 && c.redComponent < 0.4 && c.greenComponent > 0.6 && c.blueComponent > 0.6
        }
        var row = Torrent(state: "downloading", totalSize: 1_000_000)
        for scale: CGFloat in [1, 2] {
            let factor = Int(scale)
            row.pieceCount = 100_000
            row.pieceStrip = String(repeating: "BAA", count: 384) + String(repeating: "/AABAA", count: 192)
            row.recentChecks = ""
            let bar = render(TorrentProgressBar(torrent: row, isDark: false).frame(width: 256), scale: scale)
            let w = bar.pixelsWide, h = bar.pixelsHigh
            precondition(w == 256 * factor && h == 7 * factor)
            func density(_ x: Int) -> Int {
                (0..<h).filter { pixel(bar, x, $0).alphaComponent > 0.5 }.count
            }
            precondition(density(0) >= 1 && density(w - 1) >= 1 && density(w / 4) == 1)
            precondition(density(w * 3 / 4) > 1 && density(w * 3 / 4) < h)

            row.pieceCount = 4
            row.pieceStrip = "3566"
            row.recentChecks = "2"
            let detail = PieceMapView(data: row.pieceStrip, pieceCount: 4, isDark: true, recentChecks: "2")
            let grid = render(detail.tile(0, columns: 4).frame(width: 32, height: 8), scale: scale)
            let strip = render(TorrentProgressBar(torrent: row, isDark: true).frame(width: 64), scale: scale)
            let lastCheck = PieceMapView.Breakdown(verified: 25_389, pending: 1)
            let summary = render(detail.segmentBar(lastCheck).frame(width: 240), scale: scale)
            precondition(isAmber(pixel(summary, 239 * factor, summary.pixelsHigh / 2)))
            for (image, pitch) in [(grid, 8), (strip, 16)] {
                func center(_ i: Int) -> NSColor {
                    pixel(image, (i * pitch + pitch / 2) * factor, image.pixelsHigh / 2)
                }
                func amberColumn(_ i: Int) -> Bool {
                    (0..<image.pixelsHigh).contains { y in
                        isAmber(pixel(image, (i * pitch + pitch / 2) * factor, y))
                    }
                }
                precondition(isAmber(center(1)) && isTeal(center(2)) && isTeal(center(3)))
                precondition(!amberColumn(0) && amberColumn(1) && amberColumn(2) && !amberColumn(3))
            }
        }
        print("PASS: native canvases render pending, recent, verified and sparse edge pixels at 1× and 2×")
    }

    @MainActor static func testPieceMapSizing() {
        let measurements = [72, 96, 68, 64, 53, 65].map { CGSize(width: $0, height: 14) }
        let legend = PieceMapView.LegendLayout.Metrics(measurements)
        // The labels and five gaps need exactly 488 points. The next update
        // may add a digit or arrive while probing a zero-width split pane.
        precondition(legend.size(in: nil) == CGSize(width: 488, height: 14))
        precondition(legend.size(in: 488) == legend.size(in: 900))
        precondition(legend.size(in: 487) == CGSize(width: 487, height: 36))
        precondition(legend.size(in: 0) == CGSize(width: 0, height: 36))
        var larger = measurements
        larger[0].width += 7
        precondition(PieceMapView.LegendLayout.Metrics(larger).size(in: 488).height == 36)
        var state = GUIState()
        var sample = Torrent(id: 1, name: "Test", state: "downloading")
        sample.pieceCount = 2904
        sample.optimisticAccepted = 121
        sample.optimisticConfirmed = 121
        sample.recentChecks = "0,24,48"
        state.torrents = [sample]
        state.selectedTorrentId = sample.id
        state.pieceMapData = String(repeating: "633314010031300100300000", count: 121)
        let store = GUIStore(initial: state)
        // HSplitView measures its children at a very narrow width when a
        // tab changes. Reserve space for the toolbar, tab bar and status.
        var rows = PaneRows(id: sample.id, torrent: sample)
        rows.details.map = state.pieceMapData
        let host = NSHostingController(rootView: Component_DetailPieces(store: store, isDark: false, rows: rows))
        for width: CGFloat in [0, 360, 640] {
            let minimum = host.sizeThatFits(in: CGSize(width: width, height: 0))
            precondition(minimum.height <= 380, "Pieces cannot shrink at width \(width): \(minimum)")
        }
        print("PASS: optimistic summary fits the minimum window on tab changes")
    }

    // Exercise AppKit's key-view fallback without presenting or activating
    // a real window. A non-key window skips this behavior when a view hides.
    private final class PaneFocusWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @MainActor private final class FocusProbe: ObservableObject {
        @Published var text = "Swell"
        @Published var editing = false
        var selected: Int?
    }

    private struct FocusContent: View {
        @ObservedObject var probe: FocusProbe
        @FocusState private var selected: Int?

        var body: some View {
            VStack(alignment: .leading) {
                // Both targets participate even with Keyboard Navigation off.
                Text(probe.text).focusable(true, interactions: .edit).focused($selected, equals: 1)
                Text("Manage…").focusable(true, interactions: .edit).focused($selected, equals: 2)
            }
            .padding().frame(width: 336, height: 150, alignment: .topLeading)
            .onChange(of: selected) { _, value in probe.selected = value }
            .neutralInitialFocus(!probe.editing)
        }
    }

    @MainActor static func testPresentationFocus() {
        func present(_ root: some View) -> PaneFocusWindow {
            let host = NSHostingView(rootView: root)
            let frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = PaneFocusWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host

            // AppKit runs initial key-view selection when a window is ordered.
            // Keep the fixture invisible and leave the active app alone.
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.recalculateKeyViewLoop()
            window.orderBack(nil)
            return window
        }
        func render(_ window: NSWindow) {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        func firstTab(_ window: NSWindow, backwards: Bool) {
            let chars = backwards ? "\u{19}" : "\t"
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: backwards ? .shift : [],
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         characters: chars, charactersIgnoringModifiers: chars,
                                         isARepeat: false, keyCode: 48)!
            window.firstResponder?.keyDown(with: event)
        }
        for (backwards, editing) in [(false, false), (true, false), (false, true)] {
            let probe = FocusProbe()
            probe.editing = editing
            let window = present(FocusContent(probe: probe))
            defer { window.contentView = nil; window.close() }
            render(window)
            let initial = editing ? 1 : nil
            precondition(probe.selected == initial, "Only an explicit editor should take initial focus")
            // A blank editor can gain a source, and a review can lose it.
            // Neither should restart focus selection while the sheet is open.
            probe.editing.toggle()
            probe.text = "Refresh"
            render(window)
            precondition(probe.selected == initial, "A new snapshot must preserve the initial choice")
            func move() {
                if probe.selected == nil { firstTab(window, backwards: backwards) }
                else if backwards { window.selectPreviousKeyView(nil) }
                else { window.selectNextKeyView(nil) }
                render(window)
            }
            move()
            let first = backwards || editing ? 2 : 1
            precondition(probe.selected == first, "Keyboard navigation must enter the presentation")
            probe.text = "Updated"
            render(window)
            precondition(probe.selected == first, "Updates must preserve intentional focus")
            move()
            precondition(probe.selected == (first == 2 ? 1 : 2))
            move()
            precondition(probe.selected == first, "The starting position must not add an empty Tab stop")
        }
        print("PASS: presentations start neutral and keep keyboard navigation across updates")

        // A popover without any controls would otherwise share the main
        // window's first responder. Tab then highlights a tab behind it.
        let network = TransferNetworkButton(store: GUIStore(), isDark: false)
        let panel = present(network.details)
        defer { panel.contentView = nil; panel.close() }
        func checkLocalFocus() {
            render(panel)
            guard let responder = panel.firstResponder as? NSView, responder.window === panel else {
                preconditionFailure("Network status must own focus even with no buttons")
            }
        }
        checkLocalFocus()
        firstTab(panel, backwards: false)
        checkLocalFocus()
        firstTab(panel, backwards: true)
        checkLocalFocus()
        print("PASS: read-only DHT details keep focus local in both directions")
    }

    @MainActor static func testLibraryLaunchFocus() {
        // A flat stack of controls doesn't exercise NavigationSplitView's
        // separate key loops or the toolbar installed by NSHostingController.
        let rows = [Torrent(id: 1, name: "One", state: "downloading", progress: 0.4,
                            totalSize: 64, pieceCount: 2),
                    Torrent(id: 2, name: "Two", state: "seeding", progress: 1, totalSize: 80, pieceCount: 3)]
        for restored in [false, true] {
            var state = GUIState()
            state.sidebarVisible = !restored
            if restored {
                state.selectedTorrentId = 1
                state.torrents = rows
            }
            let store = GUIStore(initial: state)
            let host = NSHostingController(rootView: Component_TorrentBrowser(store: store, isDark: false)
                .environmentObject(TorrentLocationFlow()).modifier(TorrentLibraryScope()))
            let frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
            let window = PaneFocusWindow(contentRect: frame, styleMask: [.titled, .resizable, .fullSizeContentView],
                                         backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentViewController = host
            defer { window.contentViewController = nil; window.close() }
            window.setContentSize(frame.size)
            window.recalculateKeyViewLoop()
            window.orderBack(nil)
            func render() {
                host.view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
            }
            render()
            guard let start = window.firstResponder as? NSView, start === window.initialFirstResponder,
                  start.window === window, !start.canBecomeKeyView, start.focusRingType == .none else {
                preconditionFailure("A library launch must not select an action, tab or search field")
            }
            store.state.torrents = rows
            store.state.selectedTorrentId = 1
            store.state.files = [TorrentFile(index: 0, path: "A", size: 3), TorrentFile(index: 1, path: "B", size: 61)]
            for tab in TransferTab.allCases {
                store.state.detailTab = tab.rawValue
                render()
                precondition(window.firstResponder === start, "A loaded pane took focus without input")
            }
            store.state.sidebarVisible.toggle()
            render()
            precondition(window.firstResponder === start, "A restored sidebar took focus")
        }
        print("PASS: empty and restored libraries launch without a focused control across all five panes")
    }

    @MainActor static func testPaneFocus() {
        let store = GUIStore()
        let rows = [Torrent(id: 5, name: "One", state: "downloading", totalSize: 64, pieceCount: 2),
                    Torrent(id: 6, name: "Two", state: "downloading", totalSize: 64, pieceCount: 2)]
        let files = [TorrentFile(index: 0, path: "A", size: 3), TorrentFile(index: 1, path: "B", size: 61)]
        let frame = NSRect(x: 0, y: 0, width: 824, height: 420)
        let window = PaneFocusWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: frame)
        window.contentView = content
        defer { window.contentView = nil; window.close() }
        let search = NSSearchField(frame: NSRect(x: 0, y: 375, width: 250, height: 24))
        content.addSubview(search)
        let panes = TransferPanes.Container(frame: NSRect(x: 0, y: 0, width: 824, height: 360))
        content.addSubview(panes)
        func present(_ tab: TransferTab, id: Int = 5) {
            panes.present(TransferPanes(store: store, tab: tab.rawValue, isDark: false, selectedID: id,
                                        torrents: rows, files: files, peers: [PeerInfo(address: "192.0.2.1:1234")],
                                        trackers: [], exchange: ""))
            panes.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        func findTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews where !child.isHidden {
                if let table = findTable(child) { return table }
            }
            return nil
        }
        present(.files)
        window.recalculateKeyViewLoop()
        guard let table = findTable(panes) else { preconditionFailure("Missing Files table") }
        precondition(window.makeFirstResponder(table))
        present(.files)
        precondition(window.firstResponder === table, "A refresh must preserve keyboard navigation")
        present(.peers)
        precondition(window.firstResponder === window, "Hiding Files must not focus another control")
        precondition(window.makeFirstResponder(search))
        let editor = window.firstResponder
        precondition(editor === search || editor === search.currentEditor())
        present(.files)
        precondition(window.firstResponder === editor, "Changing tabs must preserve external editing")
        precondition(window.makeFirstResponder(table))
        present(.files, id: 6)
        precondition(window.firstResponder === window, "A reused pane must not carry focus to another torrent")
        print("PASS: pane focus stays local to the active tab and transfer")
    }

    @MainActor static func testMountedPeerUpdates() throws {
        // Keep both panes mounted on one transfer. No click, sort, resize or
        // change of selection should be needed to make a bridge tick visible.
        let store = GUIStore()
        var live = Torrent(id: 4, name: "Linux.iso", state: "downloading", progress: 0.5,
                           downloadRate: 1_048_576, totalSize: 1_073_741_824, peerCount: 2,
                           pieceCount: 1024, verifiedPieces: 512, queuePosition: 1)
        var peers = [
            PeerInfo(address: "192.0.2.1:6881", downloadRate: live.downloadRate, progress: 0.9,
                     flags: "D", transport: "uTP", connectionID: "one"),
            PeerInfo(address: "192.0.2.2:6881", progress: 0.1, transport: "TCP", connectionID: "two")
        ]
        store.state.torrents = [Torrent(id: 3, name: "Other", state: "paused", queuePosition: 0), live]
        store.state.selectedTorrentId = live.id
        store.state.detailTab = TransferTab.peers.rawValue
        store.state.peers = peers
        let activity = TorrentLocationFlow()
        let browser = Component_TorrentBrowser(store: store, isDark: false)
            .environmentObject(TorrentLibraryControls())
            .environmentObject(activity)
        let host = NSHostingView(rootView: browser)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews where !child.isHidden {
                if let match = find(type, in: child) { return match }
            }
            return nil
        }
        layout()
        guard let sidebar = find(TransferTable.Table.self, in: host),
              let row = sidebar.view(atColumn: 0, row: 1, makeIfNecessary: true) as? TransferTable.SidebarCell,
              let content = find(NSHostingView<TransferTable.SidebarRow>.self, in: row),
              let rateField = find(TransferTable.StatusField.self, in: content),
              let table = find(PeerTable.Table.self, in: host) else { preconditionFailure("Missing live tables") }
        precondition(table.numberOfRows == 2 && sidebar.selectedRow == 1)
        precondition(row.accessibilityLabel()?.contains(formatRate(live.downloadRate)) == true)
        precondition(rateField.bounds.width > 40 && rateField.bounds.height >= 13)
        precondition(rateField.text == content.rootView.status)

        // Publish the indexed library row and any peer changes in one state
        // assignment, as the bridge does. A size change sends all peer rows.
        func tick() throws {
            var next = store.state
            live.peerCount = peers.count
            let changed = try replaceRow(live, at: 1, field: 1, count: next.torrents.count, state: &next)
            precondition(changed)
            if peers.count != next.peers.count {
                let payload = try JSONEncoder().encode(peers)
                precondition(guiBridgeApplyPatchField(state: &next, fieldId: 4,
                    valueType: guiBridgeValueTypeJSON, payload: payload))
            } else if !peers.isEmpty {
                let updated = try replaceRow(peers[0], at: 0, field: 4, count: next.peers.count, state: &next)
                precondition(updated)
            }
            store.state = next
            layout()
            precondition(store.state.selectedTorrentId == live.id && store.state.detailTab == TransferTab.peers.rawValue)
            precondition(find(TransferTable.Table.self, in: host) === sidebar && sidebar.selectedRow == 1)
            precondition(sidebar.view(atColumn: 0, row: 1, makeIfNecessary: false) === row)
            let label = content.rootView.status
            precondition(find(TransferTable.StatusField.self, in: content) === rateField)
            precondition(rateField.text == label)
            precondition(row.accessibilityLabel() == content.rootView.description)
            let seeding = live.state == "seeding"
            let rate = seeding ? live.uploadRate : live.downloadRate
            if rate > 0 { precondition(label.contains(formatRate(rate)), label) }
            if peers.isEmpty {
                precondition(find(PeerTable.Table.self, in: host) == nil)
                precondition(!label.contains("peer") && !label.contains("B/s"), label)
                return
            }
            if seeding { precondition(label.contains(peers.count == 1 ? "1 peer" : "\(peers.count) peers"), label) }
            precondition(find(PeerTable.Table.self, in: host) === table && table.numberOfRows == peers.count)
            let field: PeerTable.Column = seeding && !table.mode.combinedRates ? .up : .down
            let column = table.column(withIdentifier: field.identifier)
            let cell = table.view(atColumn: column, row: 0, makeIfNecessary: true) as! PeerTable.TextCell
            let peerRate = seeding ? peers[0].uploadRate : peers[0].downloadRate
            precondition(cell.lines.contains { $0.text.contains(formatRate(peerRate)) })
        }

        // Per-peer rates use their own smoothing. Display each supplied
        // rate even if the transfer aggregate differs from the peer total.
        live.downloadRate = 3_145_728
        peers[0].downloadRate = 2_621_440
        try tick()
        live.state = "seeding"
        live.progress = 1
        live.verifiedPieces = live.pieceCount
        live.downloadRate = 0
        live.uploadRate = 524_288
        peers[0].downloadRate = 0
        peers[0].uploadRate = 458_752
        peers[0].flags = "U"
        try tick()
        live.uploadRate = 786_432
        peers[0].uploadRate = 720_896
        try tick()
        // Occlusion suspends drawing only. The store, selection and live
        // command state continue advancing. Reveal publishes just the latest.
        store.libraryWindow.setCovered(true, in: store)
        layout()
        let lastRate = rateField.text
        let heading: PeerTable.Column = table.mode.combinedRates ? .down : .up
        let rateColumn = table.column(withIdentifier: heading.identifier)
        let oldPeer = table.view(atColumn: rateColumn, row: 0, makeIfNecessary: true) as! PeerTable.TextCell
        let priorLine = oldPeer.lines.map(\.text)
        for extra in 1...4 {
            var next = store.state
            live.uploadRate += Double(extra * 65536)
            peers[0].uploadRate += Double(extra * 32768)
            next.torrents[1] = live
            next.peers = peers
            store.state = next
            layout()
            precondition(rateField.text == lastRate, "Sidebar drew a covered status")
            precondition(oldPeer.lines.map(\.text) == priorLine, "Peer pane updated under another window")
        }
        store.libraryWindow.setCovered(false, in: store)
        layout()
        precondition(rateField.text.contains(formatRate(live.uploadRate)), "Sidebar hasn't caught up")
        precondition(oldPeer.lines.contains { $0.text.contains(formatRate(peers[0].uploadRate)) }, "Late peer row")
        print("PASS: obscured rows skip redraws and catch up in the first visible frame")
        peers.removeLast()
        try tick()
        peers.append(PeerInfo(address: "192.0.2.3:6881", transport: "uTP", connectionID: "three"))
        live.uploadRate = 1_048_576
        peers[0].uploadRate = 917_504
        try tick()
        peers.removeAll()
        live.uploadRate = 0
        try tick()
        print("PASS: live sidebar and Peers refresh rates, counts and disconnects without reselection")
    }

    @MainActor static func testMountedLibrary() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let flow = TorrentLocationFlow()
        store.state.torrents = [
            Torrent(id: 3, name: "One", state: "downloading", downloadRate: 42, totalSize: 1048576, pieceCount: 64, queuePosition: 0),
            Torrent(id: 4, name: "Two", state: "downloading", downloadRate: 16, totalSize: 1048576, pieceCount: 64, queuePosition: 1)
        ]
        store.state.selectedTorrentId = 3
        store.state.detailTab = 4
        let browser = Component_TorrentBrowser(store: store, isDark: false)
            .environmentObject(controls)
            .environmentObject(flow)
        let host = NSHostingView(rootView: browser)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        func findTable(_ view: NSView) -> TransferTable.Table? {
            if let table = view as? TransferTable.Table { return table }
            for child in view.subviews {
                if let table = findTable(child) { return table }
            }
            return nil
        }
        layout()
        precondition(!controls.tableLayout)
        guard let sidebar = findTable(host) else { preconditionFailure("Missing torrent sidebar") }
        precondition(sidebar.headerView == nil && sidebar.numberOfColumns == 1)
        precondition(sidebar.selectedRow == 0 && sidebar.numberOfRows == 2)
        precondition(sidebar.rowHeight == 64)
        precondition(sidebar.superview?.bounds.width ?? 0 >= 250)
        if #available(macOS 15, *) {
            // A presentation flag can remain true without focusing the field
            // after resizing. Each ⌘F must issue a fresh focus request.
            for width: CGFloat in [720, 1200] {
                window.setContentSize(NSSize(width: width, height: 600))
                layout()
                _ = window.makeFirstResponder(sidebar)
                controls.searchFocus = true
                layout()
                precondition(!controls.searchFocus, "Filter Torrents did not consume the focus request")
                precondition(findTable(host) === sidebar)
            }
            _ = window.makeFirstResponder(sidebar)
        }
        store.state.torrents[0].tags = "Linux, Installers"
        layout()
        let tagged = sidebar.view(atColumn: 0, row: 0, makeIfNecessary: true) as! TransferTable.SidebarCell
        precondition(sidebar.rowHeight == 64 && tagged.accessibilityLabel()?.contains("Linux, Installers") == true)
        precondition(tagged.accessibilityLabel()?.contains("Downloading") == true)
        precondition(sidebar.selectedRow == 0)
        store.state.torrents[0].tags = ""
        layout()
        sidebar.selectRowIndexes([1], byExtendingSelection: false)
        layout()
        precondition(store.state.selectedTorrentId == 4 && store.state.detailTab == 4)
        store.state.torrents[1].downloadRate = 131_072
        layout()
        let live = sidebar.view(atColumn: 0, row: 1, makeIfNecessary: true) as! TransferTable.SidebarCell
        precondition(live.accessibilityLabel()?.contains(formatRate(131_072)) == true)
        controls.compactRows = true
        layout()
        precondition(sidebar.rowHeight == 40 && sidebar.selectedRow == 1)
        controls.compactRows = false
        store.state.torrents[1].downloadRate = 16
        store.state.selectedTorrentId = 3
        controls.tableLayout = true
        layout()
        guard let table = findTable(host) else { preconditionFailure("Missing native library table") }
        precondition(table.numberOfRows == 2 && table.selectedRow == 0)
        // These transfers share a toolbar state. The independent subscription
        // below it must still move the selection and update the visible cells.
        store.state.selectedTorrentId = 4
        layout()
        precondition(findTable(host) === table && table.selectedRow == 1)
        store.state.torrents[1].downloadRate = 131_072
        layout()
        let column = table.column(withIdentifier: TransferTable.Column.down.identifier)
        let cell = table.view(atColumn: column, row: 1, makeIfNecessary: true) as? NSTableCellView
        precondition(cell?.textField?.stringValue == formatRate(131_072))
        controls.sort(by: .download)
        layout()
        precondition(table.selectedRow == 0)
        table.selectRowIndexes([1], byExtendingSelection: false)
        layout()
        precondition(store.state.selectedTorrentId == 3 && store.state.detailTab == 4)
        controls.query = "Two"
        layout()
        precondition(store.state.selectedTorrentId == -1 && table.numberOfRows == 1 && table.selectedRow == -1)
        // Both collections are empty. Their titles must still follow View.
        for filter in [LibraryFilter.paused, .seeding] {
            controls.filter = filter
            layout()
            precondition(window.title == filter.rawValue)
        }
        controls.filter = .all
        layout()
        controls.tableLayout = false
        layout()
        precondition(findTable(host)?.numberOfColumns == 1 && controls.query == "Two")
        let suite = "SidebarTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = TorrentLibraryControls(defaults: defaults)
        precondition(!preferences.tableLayout)
        preferences.tableLayout = true
        precondition(TorrentLibraryControls(defaults: defaults).tableLayout)
        print("PASS: torrent sidebar preserves live rates, selection, filters and layout preference")
        print("PASS: live table tracks selection, rates, sorting and filtering below a stable toolbar")
    }


    @MainActor static func testToolbarTargets() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let flow = TorrentLocationFlow()
        store.state.torrents = [
            Torrent(id: 3, name: "One", state: "downloading"),
            Torrent(id: 4, name: "Two", state: "downloading")
        ]
        store.state.selectedTorrentId = 3
        let first = TransferSnapshot(store: store, controls: controls, location: flow).context
        let summary = LibrarySummary(first, total: 2)
        // The toolbar remains mounted across two equally capable selections.
        // Its commands and the next Actions opening must use the new ID.
        store.state.selectedTorrentId = 4
        store.state.torrents[0].downloadRate = 3_000
        precondition(summary == LibrarySummary(first.current, total: 2))
        precondition(first != first.current && first.current.ids == [4])
        first.current.togglePause()
        precondition(store.state.libraryIds == "4" && store.state.libraryOperation == "pause")
        first.current.remove()
        precondition(store.state.showRemoveConfirm && store.state.actionTorrentId == 4)
        store.send(.hideRemoveConfirm)
        let button = LibraryActionsMenu.PullDown(frame: .zero, pullsDown: true)
        button.addItem(withTitle: "Actions")
        button.source = first
        button.prepareMenu()
        let tags = button.menu!.item(withTitle: "Tags")!.submenu!
        tags.performActionForItem(at: tags.indexOfItem(withTitle: "Add Tag…"))
        guard case .tag([4]) = controls.editor else { preconditionFailure("Stale toolbar target") }
        controls.editor = nil
        store.state.torrents[1].state = "paused"
        precondition(summary != LibrarySummary(first.current, total: 2))
        controls.query = "One"
        precondition(first.current.ids.isEmpty)
        button.prepareMenu()
        precondition(button.menu?.numberOfItems == 1)
        print("PASS: live toolbar targets across equal selections, rate changes and filtering")
    }

    @MainActor static func testMenuBarTracking() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        store.state.torrents = [
            Torrent(id: 3, name: "One", state: "downloading", downloadRate: 1_000, totalSize: 1048576, pieceCount: 64),
            Torrent(id: 4, name: "Two", state: "paused"),
            Torrent(id: 5, name: "Three", state: "downloading", totalSize: 1048576, pieceCount: 64)
        ]
        store.state.selectedTorrentId = 3
        store.state.torrents[1].tags = "Linux"
        store.state.torrents[2].tags = "Linux"
        controls.sort(by: .download)
        let initial = TransferSnapshot(store: store, controls: controls, location: location)
        controls.reconcile(initial.selection, store: store)
        let source = LibraryMenuSource()
        var updates = 0
        let token = source.objectWillChange.sink { _ in updates += 1 }
        defer { token.cancel() }
        source.update(initial.context)
        precondition(updates == 1 && source.value?.pauseTitle == "Pause")

        // Even a rate-driven re-sort must leave the commands alone.
        for i in 1...8 {
            store.state.torrents[0].verifiedPieces = i
            store.state.torrents[2].downloadRate += 4096
            source.update(initial.context.current)
        }
        precondition(initial.context.current.rows.first?.id == 5 && updates == 1)

        // Exercise the same notifications AppKit sends during tracking, without
        // bringing up a system menu or taking focus from the user's session.
        let transfer = NSMenu(title: "Transfer")
        let tags = NSMenu(title: "Tags")
        transfer.addItem(withTitle: "Tags", action: nil, keyEquivalent: "").submenu = tags
        let view = NSMenu(title: "View")
        let center = NotificationCenter.default
        func begin(_ menu: NSMenu) { center.post(name: NSMenu.didBeginTrackingNotification, object: menu) }
        func end(_ menu: NSMenu) { center.post(name: NSMenu.didEndTrackingNotification, object: menu) }
        func drain() {
            // A sentinel after the deferred publish avoids timing-dependent sleeps.
            var finished = false
            DispatchQueue.main.async { finished = true }
            let deadline = Date().addingTimeInterval(2)
            while !finished && Date() < deadline {
                _ = RunLoop.main.run(mode: .default, before: deadline)
            }
            precondition(finished)
        }

        begin(transfer)
        begin(tags)
        controls.select([5], rows: initial.context.rows, store: store)
        source.update(initial.context.current)
        end(tags)
        drain()
        precondition(source.value == initial.context && updates == 1)
        controls.select([4], rows: initial.context.rows, store: store)
        store.state.torrents[1].queuePriority = TransferPriority.first.rawValue
        let latest = initial.context.current
        source.update(latest)
        end(transfer)
        // AppKit still needs the old target for the final menu action.
        precondition(source.value?.ids == [3] && updates == 1)
        let items = source.value!.selectedCommands.items
        let choices = items.first { $0.title == "Tags" }!.children
        choices.first { $0.title == "Add Tag…" }!.action?()
        guard case .tag([3]) = controls.editor else { preconditionFailure("Menu action changed target") }
        controls.editor = nil
        drain()
        precondition(source.value == latest && source.value?.ids == [4] && updates == 2)
        precondition(source.value?.pauseTitle == "Resume")
        precondition(source.value?.primary?.queuePriority == TransferPriority.first.rawValue)

        // Opening View before the Transfer callback runs must not leak its
        // pending selection. Reverting to the original target needs no publish.
        begin(transfer)
        controls.select([3], rows: latest.rows, store: store)
        source.update(latest.current)
        end(transfer)
        begin(view)
        drain()
        precondition(source.value == latest && updates == 2)
        controls.select([4], rows: latest.rows, store: store)
        source.update(latest.current)
        end(view)
        drain()
        precondition(source.value == latest && updates == 2)

        // Counts can change without altering labels, selected targets or the
        // two global pause/resume permissions. View still needs a fresh menu.
        let filters = NSMenu(title: "Filter and Sort")
        view.addItem(withTitle: "Filter and Sort", action: nil, keyEquivalent: "").submenu = filters
        begin(view)
        begin(filters)
        store.state.torrents[2].state = "seeding"
        source.update(latest.current)
        end(view)
        drain()
        precondition(updates == 2)
        end(filters)
        drain()
        precondition(updates == 3)
        store.state.torrents[2].tags = ""
        source.update(latest.current)
        precondition(updates == 4)
        controls.showSearch = true
        source.update(latest.current)
        precondition(updates == 5 && source.value?.canPresent == false)
        controls.showSearch = false
        source.update(latest.current)
        store.state.showRemoveConfirm = true
        source.update(latest.current)
        precondition(updates == 7 && source.value?.canPresent == false)
        store.state.showRemoveConfirm = false
        source.update(latest.current)
        precondition(updates == 8 && source.value?.canPresent == true)
        print("PASS: Transfer and View keep nested menu targets until tracking ends and publish only current commands")
    }

    @MainActor static func testActionsMenu() {
        _ = NSApplication.shared
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let flow = TorrentLocationFlow()
        let button = LibraryActionsMenu.PullDown(frame: .zero, pullsDown: true)
        button.addItem(withTitle: "Actions")
        var row = Torrent(id: 3, name: "Linux", state: "downloading", pieceCount: 100)
        row.queuePriority = "normal"
        var other = Torrent(id: 4, name: "Other", state: "paused")
        other.tags = "Linux"
        store.state.torrents = [row, other]
        store.state.selectedTorrentId = 3
        let first = TransferSnapshot(store: store, controls: controls, location: flow)
        controls.reconcile(first.selection, store: store)
        button.source = first.context
        button.prepareMenu()
        let root = button.menu!
        let priority = root.item(withTitle: "Queue Priority")!.submenu!
        let tags = root.item(withTitle: "Tags")!.submenu!
        precondition(priority.item(withTitle: "Normal")?.state == .on)
        precondition(priority.item(withTitle: "Finish First")?.state == .off)
        precondition(tags.item(withTitle: "Linux")?.state == .off)
        precondition(root.item(withTitle: "Pause") != nil && root.item(withTitle: "Resume") == nil)
        for i in 1...8 {
            store.state.torrents[0].downloadRate += 4096
            store.state.torrents[0].verifiedPieces = i
            button.source = first.context.current
        }
        controls.select([4], rows: first.context.rows, store: store)
        precondition(root.item(withTitle: "Queue Priority")?.submenu === priority)
        precondition(root.item(withTitle: "Tags")?.submenu === tags)
        tags.performActionForItem(at: tags.indexOfItem(withTitle: "Add Tag…"))
        guard case .tag([3]) = controls.editor else { preconditionFailure("An open menu changed its target") }
        controls.editor = nil
        button.prepareMenu()
        precondition(root.item(withTitle: "Resume") != nil && root.item(withTitle: "Pause") == nil)
        precondition(root.item(withTitle: "Tags")?.submenu?.item(withTitle: "Linux")?.state == .on)
        controls.select([3, 4], rows: first.context.rows, store: store)
        button.prepareMenu()
        precondition(root.item(withTitle: "Resume Selected") != nil && root.item(withTitle: "Pause Selected") != nil)
        precondition(root.item(withTitle: "Remove…") == nil)
        let batchTags = root.item(withTitle: "Tags")!.submenu!
        precondition(batchTags.item(withTitle: "Linux")?.state == .mixed)
        store.state.torrents.removeLast()
        batchTags.performActionForItem(at: batchTags.indexOfItem(withTitle: "Add Tag…"))
        precondition(controls.editor == nil)
        store.state.torrents[0].state = "moving"
        store.state.selectedTorrentId = 3
        button.prepareMenu()
        precondition(root.item(withTitle: "Queue Priority")?.isEnabled == false)
        precondition(root.item(withTitle: "Tags")?.isEnabled == false)
        print("PASS: Actions keeps submenu identity and targets until the next opening")
    }

    @MainActor static func main() {
        // A live bridge owns the transfer array. Exercise synthetic selection
        // changes against the Swift reducer before attaching the isolated
        // integration bridge, which starts with an empty library.
        precondition(unsetenv("GUI_BRIDGE_DYLIB") == 0)
        precondition(setenv("GUI_BRIDGE_ALLOW_EXTERNAL", "0", 1) == 0)
        try! testBridgeRows()
        testBridgeActionInputs()
        testActionsMenu()
        testTransferMenus()
        testSmartCollectionsAndPalette()
        try! testLibraryEdits()
        testSeedInsights()
        testBandwidthProfiles()
        testActivityArchive()
        try! testDiscovery()
        try! testLibraryBackup()
        try! testNativeActions()
        testMenuBarTracking()
        testToolbarTargets()
        testMountedLibrary()
        try! testMountedPeerUpdates()
        testPresentationFocus()
        testLibraryLaunchFocus()
        testPaneFocus()
        precondition(setenv("GUI_BRIDGE_DYLIB", CommandLine.arguments[1], 1) == 0)
        testSettingsBridge()
        testActivityBridge()
        testBridgeDialogInputs()
        testConnectionSettings()
        try! testPeerInspector()
        testTransferStatus()
        testTransferContrast()
        testOverview()
        testChangeLocation()
        testLibraryStates()
        testPieceMap()
        testPieceSwitching()
        try! testPaneInputs()
        testPieceStrip()
        testLibraryPresentation()
        testTransferTable()
        testPeerTable()
        testFileTable()
        let help = TorrentHelp.Topic.allCases
        precondition(help.allSatisfy { !$0.entries.isEmpty && $0.matches("") })
        precondition(TorrentHelp.Topic.peers.matches("HOLEPUNCH"))
        precondition(TorrentHelp.Topic.storage.matches("folder"))
        precondition(TorrentHelp.Topic.shortcuts.matches("⌘F"))
        precondition(TorrentHelp.Topic.shortcuts.matches("Swell Help"))
        precondition(!help.contains { $0.matches("nonexistent help topic") })
        testTransferSelectionPixels()
        testPiecePixels()
        testPieceMapSizing()
        testTransferActivity()
        try! testComposer()
        testTorrentDrives()
        try! testPlayback()
        try! testTorrentSources()
        var torrents = [
            Torrent(id: 1, name: "Linux 10", infoHash: "aabb", state: "paused", progress: 0.6),
            Torrent(id: 2, name: "Linux 2", state: "downloading", progress: 0.1, downloadRate: 42),
            Torrent(id: 3, name: "Other", state: "seeding", progress: 1, uploadRate: 20)
        ]
        var index = LibraryIndex()
        func ids(_ order: LibraryOrder, _ query: String = "", _ filter: LibraryFilter = .all) -> [Int] {
            let rows = index.rows(torrents, order: order, query: query, filter: filter)
            precondition(rows.allSatisfy { torrents[$0.offset].id == $0.id })
            return rows.map(\.id)
        }
        precondition(ids(.added) == [3, 2, 1])
        precondition(ids(.progress) == [3, 1, 2])
        torrents[1].totalSize = 4096
        torrents[1].pieceCount = 4
        torrents[1].wantedBytes = 2048
        torrents[1].wantedProgress = 0.8
        precondition(ids(.progress) == [3, 2, 1])
        torrents[1].wantedProgress = 0.5
        precondition(ids(.progress) == [3, 1, 2])
        torrents[1].wantedBytes = 4096
        precondition(ids(.speed) == [2, 3, 1])
        precondition(ids(.name, " LINUX ") == [2, 1])
        precondition(ids(.name, "AaBb", .paused) == [1])
        precondition(ids(.added, "Linux", .seeding).isEmpty)
        torrents[1].state = "seeding"
        precondition(ids(.added, "Linux", .seeding) == [2])
        precondition(ids(.name) == [2, 1, 3])
        torrents[0].name = "Linux 1"
        precondition(ids(.name) == [1, 2, 3])
        precondition(ids(.added, "abc").isEmpty)
        torrents[2].infoHash = "abcd"
        precondition(ids(.added, "abc") == [3])
        precondition(ids(.progress) == [3, 1, 2])
        torrents[1].progress = 1
        precondition(ids(.progress) == [3, 2, 1])
        precondition(ids(.speed) == [2, 3, 1])
        torrents[0].uploadRate = 50
        precondition(ids(.speed) == [1, 2, 3])
        torrents[0].peerCount = 15
        precondition(ids(.speed) == [1, 2, 3])
        torrents.swapAt(1, 2)
        precondition(ids(.speed) == [1, 2, 3])
        torrents.removeFirst()
        precondition(ids(.speed) == [2, 3])
        let magnet = "magnet:?xt=urn:btih:" + String(repeating: "ab", count: 20)
        let file = URL(fileURLWithPath: "/tmp/example test.TORRENT")
        precondition(TorrentDropModifier.source(file.dataRepresentation, type: .fileURL) == file.path)
        precondition(TorrentDropModifier.source(Data(magnet.utf8), type: .url) == magnet)
        precondition(TorrentDropModifier.source(Data((" " + magnet + "\n").utf8), type: .plainText) == magnet)
        precondition(TorrentDropModifier.source(Data("unrelated".utf8), type: .plainText) == nil)
        testExternalOpens(file: file, magnet: magnet)
        var dropped: [[String]] = []
        let batch = TorrentDropBatch(count: 4) { dropped.append($0) }
        batch.receive(magnet, at: 2)
        batch.receive(nil, at: 1)
        batch.receive(file.path, at: 0)
        precondition(dropped.isEmpty)
        batch.flush()
        batch.receive("duplicate callback", at: 0)
        batch.receive("/tmp/late.torrent", at: 3)
        precondition(dropped == [[file.path, magnet], ["/tmp/late.torrent"]])
        dropped.removeAll()
        let largeDrop = TorrentDropBatch(count: 300) { dropped.append($0) }
        for i in (0..<300).reversed() { largeDrop.receive(String(i), at: i) }
        precondition(dropped.map(\.count) == [128, 128, 44])
        precondition(dropped.flatMap { $0 } == (0..<300).map(String.init))

        var state = GUIState()
        _ = guiReduce(state: &state, action: .openInFinder(torrentId: 7))
        precondition(state.actionTorrentId == 7)
        precondition(guiActionTag(.openInFinder(torrentId: 7)) == 29)
        precondition(guiActionTag(.appShutdown) == 32)
        precondition(guiActionTag(.checkRouter) == 36)
        _ = guiReduce(state: &state, action: .setFilePriority(index: 3, priority: "high"))
        precondition(state.actionTorrentId == 3 && state.actionPriority == "high")
        _ = guiReduce(state: &state, action: .setAllFilePriorities(priority: "sequential"))
        precondition(state.actionPriority == "sequential")
        _ = guiReduce(state: &state, action: .downloadOnlyFile(index: 1))
        precondition(state.actionTorrentId == 1)
        let search = FileSearchIndex()
        var files = [TorrentFile(index: 0, path: "01.bin"), TorrentFile(index: 1, path: "Album/Piece.bin")]
        precondition(search.rows(files).count == 2)
        search.query = " PIECE "
        precondition(search.rows(files).map(\.index) == [1])
        files[1].progress = 0.75
        files[1].priority = "high"
        precondition(search.rows(files).first?.progress == 0.75 && search.rows(files).first?.priority == "high")
        search.query = "missing"
        precondition(search.rows(files).isEmpty)
        search.query = ""
        precondition(search.rows(files).count == 2)
        print("PASS: file search keeps original indices and reads live values")
        _ = guiReduce(state: &state, action: .dropTorrentFile(path: magnet))
        precondition(state.addTorrentPath == magnet)
        var draft = GUIState()
        let late = TorrentDropBatch(count: 2) { sources in
            _ = guiReduce(state: &draft, action: TorrentDropModifier.dropAction(sources)!)
        }
        late.receive("/tmp/batch.torrent", at: 0)
        late.flush()
        draft.showAddTorrent = true
        draft.addTorrentPath = file.path
        draft.addFilePriorities = #"["skip", "normal"]"#
        late.receive(magnet, at: 1)
        precondition(draft.showAddTorrent && draft.addTorrentPath == file.path)
        precondition(draft.addMagnetLink.isEmpty && draft.addFilePriorities == #"["skip", "normal"]"#)
        let resolved = try! JSONDecoder().decode([String].self, from: Data(draft.importSources.utf8))
        precondition(resolved == [magnet])
        _ = guiReduce(state: &state, action: .dropTorrents(sources: "files"))
        precondition(state.importSources == "files")
        _ = guiReduce(state: &state, action: .validateImports(sources: "check", token: "batch"))
        precondition(state.importSources == "check" && state.importPolicy == "batch")
        print("PASS: library search, sorting, filters, drops and generated reducers")

        let bridge = GUIBridgeRuntime()
        precondition(bridge.load(path: CommandLine.arguments[1]))
        func check(_ action: GUIAction, _ expected: String) {
            let tag = guiActionTag(action)
            let fields = guiBridgeEncodeRequestFields(actionTag: tag, state: state)
            var data = Data()
            func append<T: FixedWidthInteger>(_ number: T) {
                withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
            }
            append(tag)
            append(UInt16(fields.count))
            append(UInt16(0))
            for field in fields {
                append(field.fieldId)
                append(field.valueType)
                append(UInt8(0))
                append(UInt32(field.payload.count))
                data.append(field.payload)
            }
            let response = bridge.dispatch(payload: data)
            precondition(response.status == 0)
            precondition(String(decoding: response.diagnostics, as: UTF8.self) == expected)
        }
        state.addTorrentPath = ""
        state.addMagnetLink = "magnet:?xt=invalid"
        check(.addTorrentFromMagnet, "AddTorrentFromMagnet")
        check(.setFilePriority(index: 3, priority: "high"), "SetFilePriority")
        check(.downloadOnlyFile(index: 1), "DownloadOnlyFile")
        check(.setAllFilePriorities(priority: "skip"), "SetAllFilePriorities")
        check(.setDownloadDir, "SetDownloadDir")
        check(.torrentFileSelected(path: ""), "TorrentFileSelected")
        print("PASS: Swift request encoding and Nim bridge dispatch")
        testSheets(file: file, magnet: magnet)
        testLibrarySelection()
        testQueueAndGroups()
    }
}

extension TorrentLibraryTests {
    @MainActor static func testQueueAndGroups() {
        let hash = String(repeating: "ab", count: 20)
        var torrents = [
            Torrent(id: 5, name: "Linux", infoHash: hash, state: "queued", totalSize: 64,
                    pieceCount: 1, downloadDir: "/A", queuePosition: 2, tags: "ISOs,OS",
                    trackerHosts: "one.example.org", downloadLimit: 80, uploadLimit: 40),
            Torrent(id: 12, name: "Manual", infoHash: hash, state: "waiting", totalSize: 64,
                    pieceCount: 1, downloadDir: "/B", queuePosition: 0,
                    trackerHosts: "notexample.org", downloadLimit: 90, uploadLimit: 40),
            Torrent(id: 4, name: "Notes", state: "paused", downloadDir: "/B", queuePosition: 1)
        ]
        let rules = [
            LibraryRule(label: "Host", field: .tracker, pattern: "Example.org"),
            LibraryRule(label: "os", field: .name, pattern: "linux"),
            LibraryRule(label: "Books", field: .folder, pattern: "/b")
        ].compactMap(\.normalized)
        precondition(LibraryGroup.labels(torrents[0], rules: rules) == ["ISOs", "OS", "Host"])
        precondition(LibraryGroup.labels(torrents[1], rules: rules) == ["Books"])
        precondition(LibraryGroup.cleanLabel("One,Two") == nil && LibraryGroup.cleanLabel("  ") == nil)
        precondition(LibraryGroup.cleanLabel(String(repeating: "A", count: 65)) == nil)
        precondition(LibraryGroup.tag("Isos").includes(["ISOs"]))
        precondition(LibraryGroup.tag("Isos").available(in: ["ISOs"]) == .tag("ISOs"))
        precondition(LibraryGroup.tag("Isos").available(in: ["Books"]) == .all)
        precondition(LibraryGroup.untagged.available(in: []) == .untagged)
        precondition(LibraryRule(label: "Test", field: .tracker, pattern: "https://host/path").normalized == nil)

        var index = LibraryIndex()
        func rows(_ tag: LibraryGroup = .all, _ filter: LibraryFilter = .all) -> [LibraryIndex.Row] {
            index.rows(torrents, order: .queue, query: "", filter: filter, group: tag, rules: rules)
        }
        let order = rows()
        precondition(order.map(\.id) == [12, 4, 5])
        precondition(rows(.tag("Books")).map(\.id) == [12, 4])
        torrents[2].downloadDir = "/A"
        precondition(rows(.tag("Books")).map(\.id) == [12])
        precondition(rows(.untagged).map(\.id) == [4])
        torrents[2].tags = "OS"
        precondition(rows(.untagged).isEmpty)
        torrents[2].trackerHosts = "example.org"
        precondition(rows(.tag("Host")).map(\.id) == [4, 5])
        torrents[2].trackerHosts = ""
        precondition(rows(.tag("Host")).map(\.id) == [5])
        precondition(rows(.all, .queued).map(\.id) == [5] && torrents[0].canPause)
        precondition(rows(.all, .waiting).map(\.id) == [12] && torrents[1].canPause)
        precondition(torrents.filter(\.canResumeFromMenu).map(\.id) == [12, 4])
        _ = rows()
        torrents[0].queuePosition = 0
        torrents[1].queuePosition = 2
        precondition(rows().map(\.id) == [5, 4, 12])

        let controls = TorrentLibraryControls()
        let store = GUIStore()
        store.state.torrents = torrents
        controls.select([5, 12], rows: order, store: store)
        precondition(controls.selected == [5, 12] && store.state.selectedTorrentId == 12)
        store.state.detailTab = 4
        controls.select([5], rows: order, store: store)
        precondition(store.state.selectedTorrentId == 5 && store.state.detailTab == 4)
        controls.select([5, 12, 4], rows: order, store: store)
        let filtered = LibrarySelection(id: 12, rows: Array(order.dropFirst()), total: torrents.count,
                                        selected: controls.selected)
        precondition(filtered.hidden && filtered.visible == [4, 5])
        controls.reconcile(filtered, store: store)
        precondition(store.state.selectedTorrentId == 4 && store.state.detailTab == 4)
        let restored = LibrarySelection(id: 4, rows: order, total: torrents.count, selected: controls.selected)
        precondition(restored.visible == [4, 5]) // A hidden row cannot rejoin a batch on its own.
        var state = GUIState()
        precondition(queueMove(order, from: IndexSet(integer: 1), to: 2) == nil)
        let move = queueMove(order, from: IndexSet([0, 2]), to: 0)!
        _ = guiReduce(state: &state, action: move)
        precondition(state.libraryIds == "12,5" && state.libraryOperation == "before" && state.libraryValue == "4")
        let append = queueMove(order, from: IndexSet(integer: 0), to: order.count)!
        _ = guiReduce(state: &state, action: append)
        precondition(state.libraryIds == "12" && state.libraryValue == "-1")
        let fields = guiBridgeEncodeRequestFields(actionTag: guiActionTag(append), state: state)
        precondition(fields.contains { $0.payload == Data("before".utf8) })
        _ = guiReduce(state: &state, action: .library([5, 12], "priority", "first"))
        precondition(state.libraryIds == "5,12" && state.libraryValue == "first")

        var limits = TransferLimitDraft(Array(torrents.prefix(2)))
        var goal = torrents[0]
        goal.seedRatio = 2
        goal.seedMinutes = 45
        goal.seededMinutes = 12
        precondition(goal.seedingSummary == "Ratio 2 or 12 of 45 min")
        goal.seedGoalMet = true
        precondition(goal.limitSummary.contains("Reached"))
        precondition(limits.download.isEmpty && limits.upload == "40")
        limits.ratio = "1,5"
        let values = try! JSONSerialization.jsonObject(with: Data(limits.payload!.utf8)) as! [String: NSNumber]
        precondition(values["downloadLimit"] == nil && values["seedRatio"]?.doubleValue == 1.5)
        limits.ratio = "NaN"
        precondition(limits.payload == nil)
        limits.ratio = "0"
        limits.minutes = "5256001"
        precondition(limits.payload == nil)
        limits.minutes = "0"
        limits.download = "-1"
        precondition(limits.payload == nil)

        let parent = URL(fileURLWithPath: "/New", isDirectory: true)
        let plan = TorrentLocationPlan(rows: Array(torrents.prefix(2)), parent: parent)
        precondition(plan.canMove && plan.matches(torrents))
        for moveData in [true, false] {
            _ = guiReduce(state: &state, action: plan.action(moveData: moveData))
            precondition(state.libraryIds == "5,12" && state.libraryValue == parent.path)
            precondition(state.libraryOperation == (moveData ? "move" : "locate"))
        }
        torrents[1].name = "Linux"
        precondition(!plan.matches(torrents))
        let conflict = TorrentLocationPlan(rows: Array(torrents.prefix(2)), parent: parent)
        precondition(conflict.duplicateDestination && !conflict.canMove && !conflict.matches(torrents))
        for pair in [("Linux", "LINUX"), ("Straße", "STRASSE"), ("café", "cafe\u{301}")] {
            torrents[0].name = pair.0
            torrents[1].name = pair.1
            let duplicate = TorrentLocationPlan(rows: Array(torrents.prefix(2)), parent: parent)
            precondition(duplicate.duplicateDestination && !duplicate.canMove)
        }
        print("PASS: queue order, batches, limits, tag rules and reviewed destinations")
    }
}
