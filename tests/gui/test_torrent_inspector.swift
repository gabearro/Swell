import Combine
import Foundation
import SwiftUI

extension TorrentLibraryTests {
    static func testWebTorrent() {
        let ws = "ws://[2001:db8::1]:8080/announce"
        let wss = "wss://tracker.example/Swarm?key=Token%2FSecret"
        let text = ws + "\n\n WSS://tracker.example/Swarm?key=Token%2FSecret "
        precondition(TrackerTiers.parse(text) == [[ws], [wss]])
        precondition((try? TorrentCreation.trackers(text, isPrivate: false)) == [ws, wss])
        precondition((try? TorrentCreation.trackers(text, isPrivate: false, format: .hybrid)) == [ws, wss])
        precondition((try? TorrentCreation.trackers(text, isPrivate: false, format: .v2)) == nil)
        precondition((try? TorrentCreation.trackers(text, isPrivate: true)) == nil)
        for bad in ["ws://", "wss://example.test:0", "wss://user:key@example.test", "ws://host/#tag"] {
            precondition((try? TorrentCreation.trackers(bad, isPrivate: false)) == nil)
        }
        precondition(TrackerExchangeReport.origin(ws) == "ws://[2001:db8::1]:8080")
        precondition(TrackerExchangeReport.origin(wss) == "wss://tracker.example")
        precondition(TrackerExchangeReport.origin("wss://user:key@example.test/path") == "wss://example.test")
        precondition(TrackerInfo(url: wss, status: "disabled").webTorrentHint?.contains("Settings") == true)
        precondition(TrackerInfo(url: wss, status: "working").webTorrentHint?.contains("secure") == true)
        precondition(TrackerInfo(url: ws, status: "working").webTorrentHint?.contains("unencrypted") == true)
        precondition(TrackerInfo(url: "https://example.test").webTorrentHint == nil)

        var torrent = Torrent(state: "seeding", protocolWebTorrentEnabled: true,
                              protocolUtpPeers: 1, protocolTcpPeers: 2, protocolWebTorrentPeers: 3)
        precondition(torrent.showsProtocolFlags && torrent.enabledProtocolsLabel == "WebTorrent")
        precondition(torrent.transportLabel == "uTP 1 / TCP 2 / WebRTC 3")
        torrent.protocolWebTorrentEnabled = false
        torrent.protocolWebTorrentPeers = 0
        precondition(!torrent.showsProtocolFlags && torrent.transportLabel == "uTP 1 / TCP 2")
        var peer = PeerInfo(flags: "S", source: "Incoming", transport: "WebRTC")
        precondition(peer.isEncrypted && peer.accessibilityCapabilities == "Seed, Encrypted with DTLS")
        peer.flags = "SE"
        precondition(peer.encryptionDescription == "Encrypted with DTLS and MSE")
        let inspection = PeerInspection(["direction": "Incoming", "transport": "WebRTC", "encryption": "DTLS"])
        let target = PeerTarget(peer, torrent: 7)
        precondition(!inspection.isHolepunched(target) && inspection.direction(target) == "Incoming")
        precondition(inspection.introduction(target) == "Available over uTP only")
        let web = PeerActivity(["webTorrent": ["channelsOpened": 2, "handshakes": 1],
            "history": [["timestamp": 123.0, "endpoint": "", "detail": "WebRTC connection failed",
                         "transport": "WebRTC", "phase": "Data channel setup"] as [String: Any]]])
        precondition(web.webSummary == "WebRTC · 2 data channels · 1 successful handshake")
        precondition(web.events.first?.endpoints(relativeTo: nil) == [])
        precondition(web.events.first?.context == "WebRTC · Data channel setup")
        precondition(inspection.activity.webSummary == nil)
        print("PASS: WebTorrent tracker editing, redaction, privacy, transport counts and WebRTC encryption")
    }

    @MainActor static func testTrackerExchangeViewModel() {
        let store = GUIStore(initial: GUIState())
        var torrent = Torrent(id: 7, state: "seeding")
        let empty = ConnectionBar(store: store, torrent: torrent, trackers: true)
        let exchanged = ConnectionBar(store: store, torrent: torrent, trackers: true, hasTrackerRows: true)
        precondition(empty != exchanged && !empty.canReannounce && exchanged.canReannounce)
        torrent.state = "paused"
        precondition(!ConnectionBar(store: store, torrent: torrent, trackers: true, hasTrackerRows: true).canReannounce)
        precondition(ConnectionBar(store: store, torrent: torrent, trackers: true).canEditConnections)
        torrent.state = "moving"
        precondition(!ConnectionBar(store: store, torrent: torrent, trackers: true).canEditConnections)
        precondition(!ConnectionBar(store: store, torrent: torrent, trackers: false).canEditConnections)
        torrent.state = "downloading"
        torrent.trackerCount = 1
        precondition(ConnectionBar(store: store, torrent: torrent, trackers: true).canReannounce)
        torrent.openingSource = true
        precondition(!ConnectionBar(store: store, torrent: torrent, trackers: true).canReannounce)
        precondition(!ConnectionBar(store: store, torrent: torrent, trackers: false).canEditConnections)

        let capable = PeerInfo(flags: "HPX")
        precondition(capable.accessibilityStatus.contains("Tracker exchange advertised"))
        precondition(capable.accessibilityStatus.contains("Peer exchange supported"))
        precondition(!PeerInfo(flags: "P").accessibilityStatus.contains("Tracker exchange"))

        let sample = #"""
        {"torrentId":7,"enabled":true,"available":true,
         "advertisedPeers":4,"negotiatedPeers":3,"shareableUrls":2,
         "activeUrls":1,"successfulUrls":1,"messagesSent":2,"messagesReceived":1,
         "urlsSent":4,"urlsReceived":3,"urlsAccepted":1,"urlsRejected":2,"invalidMessages":1,
         "lastActivity":1701010101.5,"lastPeer":"[2001:db8::1]:6881",
         "recent":[{"time":1701010101.5,"action":"rejected","peer":"127.0.0.1:8123",
                    "url":"https://example.test/secret?token=hidden","reason":"Already listed","count":2},
                   {"time":1701010100,"action":"announced","peer":"[::1]:6881",
                    "url":"https://user:pass@example.test:444/secret?token=hidden","reason":"","count":1}],
         "suggestions":[{"index":1,"peer":"[::1]:6881","verified":true}],
         "observations":[{"index":0,"address":"192.0.2.1"},{"index":1,"address":"2001:db8::42"},
                         {"index":2,"address":"fe80::1%en0"},{"index":3,"address":"user@tracker.invalid"}]}
        """#
        let report = TrackerExchangeReport.decode(sample, torrent: 7)!
        precondition(report.hasMessages && report.messagesSent == 2 && report.urlsSent == 4)
        precondition(report.advertisedPeers == 4 && report.negotiatedPeers == 3)
        precondition(report.activeUrls == 1 && report.successfulUrls == 1)
        precondition(report.rejections.count == 1 && report.rejections[0].title == "2 URLs rejected")
        precondition(report.rejections[0].detail == "127.0.0.1:8123 · Already listed")
        precondition(report.recent[1].detail == "[::1]:6881 · https://example.test:444")
        precondition(TrackerExchangeReport.endpoint(report.lastPeer) == report.lastPeer)
        precondition(TrackerExchangeReport.endpoint("user@127.0.0.1:8123").isEmpty)
        precondition(report.suggestion(at: 0, source: "Peer Exchange") == nil)
        precondition(report.suggestion(at: 1, source: "Original") == nil)
        precondition(report.suggestion(at: 1, source: "Peer Exchange")?.verified == true)
        precondition(report.observation(at: 0) == "192.0.2.1")
        precondition(report.observation(at: 1) == "2001:db8::42")
        precondition(report.observation(at: 2) == nil && report.observation(at: 3) == nil)
        precondition(report.observation(at: 4) == nil)
        precondition(TrackerExchangeReport.decode(sample, torrent: 8) == nil)
        precondition(TrackerExchangeReport.decode("{}", torrent: 7) == nil)
        precondition(TrackerExchangeReport.decode("", torrent: 7) == nil)
        print("PASS: TEX capabilities, exchange counters, contributors, rejection history and redaction")
    }

    static func testPeerHistoryMessages() {
        let endpoint = "[::1]:6991"
        let reason = "Peer sent an invalid BitTorrent handshake (protocol name length 0, expected 19)"
        let messages = ["\(endpoint): invalid pstrlen: 0", "invalid pstrlen: 0", reason,
                        "invalid protocol string: unexpected data", "\(endpoint): Connection refused",
                        "Blocked by peer policy", "Holepunch connected"]
        let history: [[String: Any]] = messages.map {
            ["timestamp": 1.0, "endpoint": endpoint, "detail": $0]
        }
        let activity = PeerActivity(["history": history])
        precondition(activity.events.map(\.detail) == [
            reason, reason, reason, "Peer sent an unrecognized BitTorrent handshake",
            "Connection refused", "Blocked by peer policy", "Holepunch connected"
        ])
        precondition(activity.events.allSatisfy { $0.endpoint == endpoint })
        precondition(activity.events.allSatisfy { $0.context.isEmpty })
        let reset = PeerActivity([
            "dht": ["nodes4": 114, "nodes6": 71],
            "swarm": ["seeds": 2, "peers": 9, "responses": 6],
            "dhtDials": ["attempts": 13, "handshakes": 3],
            "recentDhtFailures": ["endpoints": 5, "resets": 6, "timeouts": 2, "refusals": 1],
            "history": [["timestamp": 2.0, "endpoint": endpoint, "source": "DHT",
                         "detail": "\(endpoint): Read failed: Connection reset by peer",
                         "transport": "TCP", "phase": "BitTorrent handshake"]]
        ])
        precondition(reset.events.first?.detail == "Connection reset by peer")
        precondition(reset.events.first?.context == "DHT · TCP · BitTorrent handshake")
        precondition(reset.nodes4 + reset.nodes6 == 185 && reset.seeds == 2 && reset.peers == 9)
        precondition(reset.dhtHandshakes == 3 && reset.dhtAttempts == 13)
        precondition(reset.dialSummary == "DHT peers · 13 attempts · 3 successful handshakes")
        precondition(reset.dhtErrorSummary == "Recent DHT errors on 5 endpoints · 6 resets · 2 timeouts · 1 refusal")
        precondition(reset.swarmSummary == "Swarm estimate · 2 seeds · 9 peers from 6 DHT replies")
        let single = PeerActivity(["limit": 1,
            "swarm": ["seeds": 1, "peers": 0, "responses": 1],
            "dhtDials": ["attempts": 2, "handshakes": 1],
            "recentDhtFailures": ["endpoints": 1, "resets": 1, "timeouts": 0, "refusals": 0]])
        precondition(single.limitSummary == "Current limit · 1 peer")
        precondition(single.uploadSummary == nil)
        precondition(PeerActivity(["uploadSlots": 14, "uploadGrants": 13, "automaticSlots": true]).uploadSummary ==
            "Upload slots · 13 of 14 granted · Automatic")
        precondition(single.swarmSummary == "Swarm estimate · 1 seed · 0 peers from 1 DHT reply")
        precondition(single.dialSummary == "DHT peers · 2 attempts · 1 successful handshake")
        precondition(single.dhtErrorSummary == "Recent DHT errors on 1 endpoint · 1 reset")
        precondition(activity.dhtErrorSummary == nil)
        let origin = "192.0.2.1:51001"
        let decline = PeerActivity.Event(["endpoint": endpoint, "timestamp": 1.0,
            "detail": "Relay declined — NotConnected", "via": origin])!
        precondition(decline.detail == "Relay had no connection to the target")
        precondition(decline.endpoints(relativeTo: origin) == ["Target · " + endpoint])
        let intro = PeerActivity.Event(["endpoint": endpoint, "timestamp": 1.0, "detail": "Introduction", "via": origin])!
        precondition(intro.endpoints(relativeTo: nil) == [endpoint, "Introducer · " + origin])
        precondition(intro.endpoints(relativeTo: endpoint) == ["Introducer · " + origin])
        precondition(intro.endpoints(relativeTo: origin) == ["Target · " + endpoint])
        precondition(reset.events[0].endpoints(relativeTo: endpoint).isEmpty)
        print("PASS: peer history explains handshake errors and shows each address once")
    }

    @MainActor static func testPeerInspector() throws {
        testWebTorrent()
        testPeerHistoryMessages()
        testTrackerExchangeViewModel()
        let tiers = [["https://tracker.example/announce?a=1%2F2", "udp://[2001:db8::1]:80/announce"],
                     ["http://example.test/announce"]]
        let text = TrackerTiers.text(tiers)
        precondition(TrackerTiers.parse("\n \n" + text + "\n\n") == tiers)
        precondition(TrackerTiers.parse(text.replacingOccurrences(of: "\n", with: "\r\n")) == tiers)
        precondition(TrackerTiers.parse("  \n\t \n").isEmpty)
        var profile = ConnectionOptions(["privateTorrent": true, "trackerExchange": true])
        precondition(!profile.trackerExchange && profile.target == "3" && profile.limit.isEmpty)
        precondition(profile.settings?["connectionLimit"] as? Int == 0)
        profile.limit = "2147483648"
        precondition(profile.settings == nil && profile.issue != nil)
        profile.limit = "42"
        profile.target = "1"
        profile.shareMode = true
        precondition(profile.settings == nil && profile.issue != nil)
        profile.shareMode = false
        precondition(profile.settings?["shareTarget"] as? Int == 3 && profile.issue == nil)
        profile.shareMode = true
        profile.target = "2"
        precondition(profile.settings?["connectionLimit"] as? Int == 42)
        var defaults = ConnectionOptions(["useDefaults": true, "connectionLimit": 19,
            "defaults": ["shareMode": true, "shareTarget": 7, "trackerExchange": true]])
        precondition(defaults.defaultsSummary.contains("7×") && defaults.defaultsSummary.contains("Tracker exchange"))
        defaults.shareMode = true
        defaults.target = "1"
        precondition(defaults.settings?.count == 2 && defaults.settings?["useDefaults"] as? Bool == true)
        precondition(defaults.settings?["connectionLimit"] as? Int == 19)
        defaults.useDefaults = false
        precondition(defaults.issue != nil && defaults.settings == nil)
        defaults.target = "5"
        precondition(defaults.settings?["shareTarget"] as? Int == 5 && defaults.settings?["useDefaults"] as? Bool == false)

        let endpoint = "[2001:db8::1]:6881"
        let first = PeerTarget(PeerInfo(address: endpoint, source: "Holepunch", connectionID: "1-47"), torrent: 7)
        let second = PeerTarget(PeerInfo(address: endpoint, connectionID: "1-58"), torrent: 7)
        precondition(first.id != second.id && first.holepunched && !second.holepunched)
        let accepted = PeerInspection(["direction": "Incoming"])
        precondition(accepted.direction(first) == "Accepted locally")
        precondition(accepted.direction(second) == "Incoming")
        let direct = PeerInspection(["direction": "Outgoing", "via": "127.0.0.1:6881"])
        precondition(direct.isHolepunched(second) && direct.direction(second) == "Started locally")
        let incoming = PeerInspection(["direction": "Incoming", "transport": "uTP", "holepunched": false])
        precondition(incoming.introduction(second) == "No matching introduction")
        precondition(!incoming.isHolepunched(first))
        let introduced = PeerInspection(["direction": "Incoming", "transport": "uTP",
                                         "via": "[::1]:6881", "holepunched": true])
        precondition(introduced.isHolepunched(second) && introduced.direction(second) == "Accepted locally")
        precondition(introduced.introduction(second) == "[::1]:6881")
        let tcp = PeerInspection(["direction": "Incoming", "transport": "TCP", "holepunched": false])
        precondition(tcp.introduction(second) == "Available over uTP only")
        let request = try ConnectionSession.encode(token: "abc", operation: "inspect",
                                                    id: first.torrent, data: first.parameters)
        let object = try JSONSerialization.jsonObject(with: Data(request.utf8)) as! [String: Any]
        precondition(object["id"] as? Int == 7 && object["operation"] as? String == "inspect")
        precondition((object["data"] as? [String: String])?["connection"] == "1-47")
        let bytes = Data(#"[{"token":"abc","data":{"ip":"::1"}},{"token":"def","error":"Gone"}]"#.utf8)
        let matched = ConnectionSession.reply(in: bytes, token: "def")
        precondition(matched?["error"] as? String == "Gone")
        precondition(ConnectionSession.reply(in: bytes, token: "old") == nil)
        precondition(ConnectionSession.reply(in: Data([255]), token: "old") == nil)

        let model = PeerInspection([
            "requests": [["piece": 41, "offset": 64, "age": 1.5, "deadline": 123.0],
                         ["piece": -1, "offset": 0]] as [[String: Any]],
            "uploads": [["piece": 2, "offset": 0, "length": 63]],
            "history": [["timestamp": 1.0, "endpoint": endpoint, "detail": "Holepunch connected", "via": "relay"]],
            "dht": ["nodes6": 12], "swarm": ["seeds": 3], "limit": 47,
            "metadata": true, "shareMode": true, "country": "Test", "provider": "Example"
        ])
        precondition(model.requests.count == 1 && model.requests.first?.piece == 41)
        precondition(model.requests.first?.deadline == Date(timeIntervalSince1970: 123))
        let blocks = model.requests + model.uploads
        precondition(Set(blocks.map(\.id)).count == 2, "Download and upload rows need distinct SwiftUI IDs")
        precondition(model.requests.first?.ageText == "1.50 s")
        precondition(model.uploads.first?.ageText == "—")
        let duplex = PeerInspection([
            "uploadStatsAvailable": true, "seeding": false, "peerInterested": true,
            "requests": [["piece": 1, "offset": 42, "length": 256]],
            "uploads": [["piece": 8, "offset": 0, "length": 12, "stage": "Writing"] as [String: Any]],
            "recentUploads": [["piece": 4, "offset": 0, "length": 4, "sentAt": 5.0] as [String: Any]],
            "recentDownloads": [["piece": 7, "offset": 0, "length": 8, "receivedAt": 3.0] as [String: Any]]
        ])
        let allBlocks = duplex.requests + duplex.uploads + duplex.recentDownloads + duplex.recentUploads
        precondition(Set(allBlocks.map(\.id)).count == 4)
        precondition(duplex.hasDownloadBlocks && duplex.hasUploadBlocks)
        precondition(duplex.showsUploads && duplex.showsDownloads)
        precondition(duplex.uploads.first?.stage == "Writing")
        precondition(duplex.recentUploads.first?.sentAt == Date(timeIntervalSince1970: 5))
        precondition(duplex.recentDownloads.first?.receivedAt == Date(timeIntervalSince1970: 3))
        let drained = PeerInspection(["seeding": true, "uploadStatsAvailable": true, "uploadSent": 100,
            "recentUploads": [["piece": 22, "offset": 0, "length": 4]]])
        precondition(drained.uploads.isEmpty && drained.hasUploadBlocks && drained.showsUploads)
        precondition(!drained.hasDownloadBlocks && !drained.showsDownloads)
        print("PASS: live and completed blocks remain distinct in both directions after a queue drains")
        precondition(PeerInspection.extensionName("lt_tex (15)") == "Tracker exchange")
        precondition(PeerInspection.extensionName("ut_holepunch (3)") == "Hole punching")
        precondition(PeerInspection.extensionName("ut_pex_vendor (5)") == nil)
        precondition(PeerInspection(["roundTripMs": 0.02]).latencyText == "<0.1 ms")
        precondition(PeerInspection(["completed": 0, "score": 20]).scoreText == "No samples")
        precondition(PeerInspection(["score": 64, "timedOut": 1, "reliability": 0.72]).scoreText ==
                     "64 / 100 · " + formatPercent(0.72) + " reliable")
        print("PASS: concurrent download and upload rows, peer latency and extension labels")
        precondition(model.uploads.first?.length == 63)
        precondition(model.activity.events.first?.via == "relay" && model.activity.limit == 47)
        precondition(model.activity.nodes6 == 12 && model.activity.seeds == 3)
        precondition(model.location == "Test · Example")
        precondition(model.extensions == ["Metadata exchange", "Share mode"])
        precondition(PeerInspection.interval(86400 + 7200) == "1d 2h")
        precondition(PeerInspection.interval(.infinity) == "—")

        // The channel is live even for immediate validation errors. The test
        // bridge uses an empty temporary session. No workers need to start.
        let store = GUIStore()
        var replies = [Data]()
        var requestsInState = [String]()
        let observed = store.$state.dropFirst().sink {
            if !$0.connectionRequest.isEmpty { requestsInState.append($0.connectionRequest) }
        }
        let receiver = store.connectionRepliesEvents.sink { replies.append($0) }
        store.send(.connectionCommand(request: request))
        precondition(replies.count == 1)
        let failed = ConnectionSession.reply(in: replies[0], token: "abc")
        precondition((failed?["error"] as? String)?.contains("removed") == true)
        precondition(requestsInState.isEmpty && store.state.connectionRequest.isEmpty && store.state.connectionReplies.isEmpty)
        receiver.cancel()
        observed.cancel()
        print("PASS: inspector identity, tracker tiers, connection replies and transient bridge messages")
    }
    @MainActor static func testPeerTable() {
        let suite = "dev.cps.cpstorrent.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var peers = [
            PeerInfo(address: "[2001:db8::1]:6881", client: "Alpha", downloadRate: 4096,
                     progress: 0.125, flags: "HPTX", source: "Incoming", transport: "uTP",
                     connectionID: "one", inbound: true),
            PeerInfo(address: "192.0.2.4:49000", client: "Beta", downloadRate: 2048,
                     progress: 0.75, flags: "P", source: "PEX", transport: "TCP", connectionID: "two")
        ]
        let target = CurrentValueSubject<PeerTarget?, Never>(nil)
        let original = peers[0]
        var updated = original
        updated.uploadRate = 256
        func changes(_ mode: PeerTable.Layout) -> [PeerTable.Column] {
            PeerTable.Column.allCases.filter { $0.needsUpdate(from: original, to: updated, in: mode) }
        }
        precondition(changes(.standard) == [.up])
        precondition(changes(.compact).contains(.down) && changes(.medium).contains(.down))
        updated = original
        updated.progress = 0.75
        precondition(changes(.wide) == [.progress] && changes(.compact).contains(.down))
        precondition(changes(.medium) == [.progress])
        updated = original
        updated.flagsTooltip = "New capability details"
        precondition(changes(.compact) == [.signals])
        updated = original
        updated.address = "192.0.2.87:6881"
        precondition(changes(.standard) == [.address, .source, .signals])
        updated = original
        updated.connectionID = "new-generation"
        precondition(changes(.standard) == [.signals])
        let binding = Binding<PeerTarget?>(get: { target.value }, set: { target.send($0) })
        func view(_ torrent: Int = 6) -> PeerTable {
            PeerTable(peers: peers, torrent: torrent, inspector: binding, defaults: defaults)
        }
        let coordinator = view().makeCoordinator()
        let scroll = coordinator.make()
        let table = scroll.documentView as! PeerTable.Table
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 824, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }

        func resize(_ width: CGFloat, _ expected: PeerTable.Layout) {
            window.setContentSize(NSSize(width: width, height: 300))
            window.contentView!.layoutSubtreeIfNeeded()
            table.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            precondition(table.mode == expected, "Unexpected peer layout at \(width)")
            let last = table.column(withIdentifier: PeerTable.Column.signals.identifier)
            precondition(table.rect(ofColumn: last).maxX <= scroll.contentSize.width + 2,
                         "Peer controls clipped at \(width) points")
        }
        func cell(_ field: PeerTable.Column, at row: Int = 0) -> PeerTable.TextCell {
            let column = table.column(withIdentifier: field.identifier)
            precondition(column >= 0 && !table.tableColumns[column].isHidden)
            return table.view(atColumn: column, row: row, makeIfNecessary: true) as! PeerTable.TextCell
        }

        resize(824, .standard)
        table.selectRowIndexes([0], byExtendingSelection: false)
        let origin = cell(.source)
        precondition(origin.lines.first?.text == "Incoming IPv6")
        let speed = cell(.down)
        let menu = coordinator.menu(row: 0)!
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let copy = menu.item(withTitle: "Copy Address")!
        precondition(copy.action != nil && copy.target === coordinator)
        let endpoint = copy.representedObject as! PeerTarget
        precondition(endpoint.copy(to: board) && board.string(forType: .string) == peers[0].address)
        peers[0].downloadRate = 8192
        peers[0].source = "Holepunch"
        coordinator.update(view(), table: table)
        precondition(origin === cell(.source) && speed === cell(.down))
        precondition(origin.lines.first?.text == "Holepunch")
        precondition(speed.lines.first?.text == formatRate(8192))
        speed.needsDisplay = false
        peers[0].downloadRate += 1
        coordinator.update(view(), table: table)
        precondition(!speed.needsDisplay && speed.accessibilityValue() as? String == formatRate(8192),
                     "A rate tick inside the displayed rounding interval redrew the cell")

        table.sortDescriptors = [NSSortDescriptor(key: PeerTable.Column.down.rawValue, ascending: false)]
        peers[1].downloadRate = 16384
        coordinator.update(view(), table: table)
        precondition(table.selectedRow == 1)
        precondition(cell(.address).lines.first?.text == peers[1].address)
        precondition(cell(.source, at: 1).lines.first?.text == "Holepunch")
        // The menu keeps the generation clicked before the rate sort moved the row.
        menu.performActionForItem(at: 0)
        precondition(target.value?.connection == "one")
        coordinator.inspect(0)
        precondition(target.value?.connection == "two")
        resize(1200, .wide)
        precondition(cell(.client).lines.first?.text == "Beta")
        // A transport-only refresh must update the visible protocol and the
        // encryption indicator even though the MSE flag has not changed.
        peers[1].transport = "WebRTC"
        coordinator.update(view(), table: table)
        precondition(cell(.transport).lines.first?.text == "WebRTC")
        let signals = table.column(withIdentifier: PeerTable.Column.signals.identifier)
        let rtc = table.view(atColumn: signals, row: 0, makeIfNecessary: true) as! PeerTable.SignalsCell
        precondition(rtc.accessibilityLabel()?.contains("Encrypted with DTLS") == true)
        peers[1].transport = "TCP"
        coordinator.update(view(), table: table)
        precondition(rtc.accessibilityLabel()?.contains("Unencrypted") == true)
        resize(540, .compact)
        precondition(cell(.down).lines.first?.text == "↓ " + formatRate(16384))
        precondition((cell(.down).accessibilityValue() as? String)?.contains("Upload") == true)
        resize(688, .medium)
        precondition(cell(.down).lines.first?.text == "↓ " + formatRate(16384))
        precondition(cell(.progress).lines.first?.text == "75.0%")
        resize(460, .compact)
        let column = table.column(withIdentifier: PeerTable.Column.signals.identifier)
        let indicators = table.view(atColumn: column, row: 1, makeIfNecessary: true) as! PeerTable.SignalsCell
        let details = indicators.subviews.compactMap { $0 as? NSButton }.first!
        details.performClick(nil)
        precondition(target.value?.connection == "one")
        peers[0].flags = "WHPTXG"
        coordinator.update(view(), table: table)
        precondition(indicators.accessibilityLabel()?.contains("Unchoked, no outstanding requests") == true)
        precondition(indicators.accessibilityLabel()?.contains("Upload slot granted") == true)
        peers[0].flags = "QHPTX"
        coordinator.update(view(), table: table)
        precondition(indicators.accessibilityLabel()?.contains("Waiting for requested blocks") == true)
        resize(824, .standard)
        precondition(cell(.down).lines.first?.text == formatRate(16384))
        peers[0].connectionID = "reconnected"
        peers[0].source = "Incoming"
        coordinator.update(view(), table: table)
        precondition(table.selectedRow == -1, "A new peer at the same endpoint inherited selection")
        precondition(cell(.source, at: 1).lines.first?.text == "Incoming IPv6")
        peers.removeFirst()
        coordinator.update(view(), table: table)
        precondition(table.numberOfRows == 1 && coordinator.menu(row: 1) == nil)
        table.selectRowIndexes([0], byExtendingSelection: false)
        coordinator.update(view(7), table: table)
        precondition(table.selectedRow == -1)
        coordinator.inspect(0)
        precondition(target.value?.torrent == 7)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Connection Details…"))
        precondition(target.value?.torrent == 7, "An old menu reopened details from another transfer")
        peers[0].address = "[2001:0db8:fedc:ba98:7654:3210:1234:5678]:65535"
        peers[0].source = "Incoming"
        peers[0].connectionID = "full-length"
        coordinator.update(view(7), table: table)
        for (width, mode) in [(446, PeerTable.Layout.compact), (688, .medium), (800, .standard), (1200, .wide)] {
            resize(CGFloat(width), mode)
            let host = cell(.address)
            let chunks = host.lines.filter { $0.text != peers[0].client }
            precondition(chunks.map(\.text).joined() == peers[0].address)
            precondition(chunks.allSatisfy {
                ($0.text as NSString).size(withAttributes: [.font: $0.font]).width <= host.bounds.width - 4
            }, "Full IPv6 endpoint doesn't fit at \(width)")
            precondition((host.accessibilityValue() as? String)?.contains(peers[0].address) == true,
                         "Read out a complete endpoint including the port")
        }
        peers = [
            PeerInfo(address: "192.0.2.1:6881", downloadRate: 4096, flags: "X", source: "DHT", connectionID: "a"),
            PeerInfo(address: "192.0.2.2:6881", uploadRate: 8192, flags: "H", source: "DHT", connectionID: "b"),
            PeerInfo(address: "192.0.2.3:6881", uploadRate: 16384, flags: "P", source: "DHT", connectionID: "c")
        ]
        coordinator.update(view(7), table: table)
        table.sortDescriptors = [NSSortDescriptor(key: PeerTable.Column.address.rawValue, ascending: false)]
        peers[0].downloadRate += 1
        coordinator.update(view(7), table: table)
        precondition(coordinator.rows.last?.downloadRate == peers[0].downloadRate)
        peers.swapAt(0, 2)
        coordinator.update(view(7), table: table)
        precondition(coordinator.rows.map(\.connectionID) == ["c", "b", "a"])
        peers.swapAt(0, 2)
        peers[0].client = "Same"
        peers[1].client = "Other"
        peers[2].client = "Same"
        coordinator.update(view(7), table: table)
        table.sortDescriptors = [NSSortDescriptor(key: PeerTable.Column.client.rawValue, ascending: true)]
        precondition(coordinator.rows.map(\.connectionID) == ["b", "a", "c"])
        peers.swapAt(0, 2)
        coordinator.update(view(7), table: table)
        precondition(coordinator.rows.map(\.connectionID) == ["b", "c", "a"])
        peers.swapAt(0, 2)
        coordinator.update(view(7), table: table)
        table.sortDescriptors = [NSSortDescriptor(key: PeerTable.Column.signals.rawValue, ascending: true)]
        precondition(coordinator.rows.map(\.flags) == ["H", "P", "X"])
        table.sortDescriptors = [NSSortDescriptor(key: PeerTable.Column.signals.rawValue, ascending: false)]
        precondition(coordinator.rows.map(\.flags) == ["X", "P", "H"])
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.sortDescriptors = [NSSortDescriptor(key: PeerTable.Column.down.rawValue, ascending: false)]
        precondition(coordinator.rows.first?.connectionID == "a")
        resize(460, .compact)
        precondition(coordinator.rows.map(\.connectionID) == ["c", "b", "a"] && table.selectedRow == 2)
        peers[1].uploadRate = 32768
        coordinator.update(view(7), table: table)
        precondition(coordinator.rows.map(\.connectionID) == ["b", "c", "a"])
        resize(824, .standard)
        precondition(coordinator.rows.first?.connectionID == "a" && table.selectedRow == 0)
        // Switch in place, then recreate the entire table as happens when
        // selection goes through an empty peer list or a different tab.
        for ascending in [false, true] {
            let sort = NSSortDescriptor(key: PeerTable.Column.up.rawValue, ascending: ascending)
            table.sortDescriptors = [sort]
            coordinator.update(view(ascending ? 9 : 8), table: table)
            let expected = ascending ? ["a", "c", "b"] : ["b", "c", "a"]
            precondition(coordinator.rows.map(\.connectionID) == expected && table.selectedRow == -1)
            resize(460, .compact)
            let rateColumn = table.tableColumn(withIdentifier: PeerTable.Column.down.identifier)!
            let direction = ascending ? "ascending" : "descending"
            precondition(rateColumn.headerToolTip?.contains("Sorted by Upload, \(direction)") == true)
            precondition(coordinator.rows.map(\.connectionID) == expected)
            resize(824, .standard)
            precondition(rateColumn.headerToolTip == nil && table.sortDescriptors == [sort])
            let rebuilt = view(10).makeCoordinator()
            let restored = rebuilt.make().documentView as! PeerTable.Table
            precondition(restored.sortDescriptors == [sort] && rebuilt.rows.map(\.connectionID) == expected)
        }
        let nextSuite = suite + ".next"
        let nextDefaults = UserDefaults(suiteName: nextSuite)!
        defer { nextDefaults.removePersistentDomain(forName: nextSuite) }
        let nextTarget = CurrentValueSubject<PeerTarget?, Never>(nil)
        let nextBinding = Binding<PeerTarget?>(get: { nextTarget.value }, set: { nextTarget.send($0) })
        target.send(nil)
        coordinator.update(PeerTable(peers: peers, torrent: 9, inspector: nextBinding,
                                     defaults: nextDefaults), table: table)
        coordinator.inspect(0)
        precondition(nextTarget.value != nil && target.value == nil)
        table.sortDescriptors = [NSSortDescriptor(key: PeerTable.Column.down.rawValue, ascending: false)]
        precondition(nextDefaults.dictionary(forKey: "library.peerSort")?["column"] as? String == PeerTable.Column.down.rawValue)
        precondition(defaults.dictionary(forKey: "library.peerSort")?["column"] as? String == PeerTable.Column.up.rawValue)
        defaults.set(["column": "Obsolete", "ascending": true], forKey: "library.peerSort")
        let reset = view().makeCoordinator()
        let initial = reset.make().documentView as! PeerTable.Table
        precondition(initial.sortDescriptors.isEmpty && reset.rows.map(\.connectionID) == ["a", "b", "c"])
        print("PASS: live peer cell updates, responsive columns, connection identity and persistent sorting")
    }
}
