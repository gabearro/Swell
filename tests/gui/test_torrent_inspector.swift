import Combine
import Foundation

extension TorrentLibraryTests {
    @MainActor static func testTrackerExchangeViewModel() {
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
         "suggestions":[{"index":1,"peer":"[::1]:6881","verified":true}]}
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
        precondition(single.swarmSummary == "Swarm estimate · 1 seed · 0 peers from 1 DHT reply")
        precondition(single.dialSummary == "DHT peers · 2 attempts · 1 successful handshake")
        precondition(single.dhtErrorSummary == "Recent DHT errors on 1 endpoint · 1 reset")
        precondition(activity.dhtErrorSummary == nil)
        print("PASS: peer history explains handshake errors and shows each address once")
    }

    @MainActor static func testPeerInspector() throws {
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
}
