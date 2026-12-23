import AppKit
import SwiftUI

struct PeerActivity {
    struct Event {
        let when: Date
        let endpoint, detail, via, context: String
        let generation: Int

        init?(_ data: [String: Any]) {
            guard let stamp = data["timestamp"] as? Double, stamp > 0, stamp.isFinite,
                  let address = data["endpoint"] as? String, let text = data["detail"] as? String else { return nil }
            when = Date(timeIntervalSince1970: stamp)
            endpoint = address
            detail = Self.reason(text, endpoint: address)
            via = data["via"] as? String ?? ""
            context = ["source", "transport", "phase"].compactMap { data[$0] as? String }
                .filter { !$0.isEmpty }.joined(separator: " · ")
            generation = data["generation"] as? Int ?? 0
        }

        private static func reason(_ text: String, endpoint: String) -> String {
            // Older engines embedded the address and low-level parser errors
            // in the reason. The history row already shows the address.
            let prefix = endpoint + ": "
            let message = !endpoint.isEmpty && text.hasPrefix(prefix)
                ? String(text.dropFirst(prefix.count)) : text
            let lengthPrefix = "invalid pstrlen: "
            if message.hasPrefix(lengthPrefix), let size = UInt8(message.dropFirst(lengthPrefix.count)) {
                return "Peer sent an invalid BitTorrent handshake (protocol name length \(size), expected 19)"
            }
            if message.hasPrefix("invalid protocol string:") {
                return "Peer sent an unrecognized BitTorrent handshake"
            }
            if message == "Read failed: Connection reset by peer" {
                return "Connection reset by peer"
            }
            return message
        }
    }

    let events: [Event]
    let limit, nodes4, nodes6, seeds, peers, responses: Int
    let dhtAttempts, dhtHandshakes: Int
    let dhtErrorSummary: String?
    let ready: Bool

    private static func count(_ value: Int, _ noun: String, plural: String? = nil) -> String {
        "\(value) \(value == 1 ? noun : (plural ?? noun + "s"))"
    }

    var limitSummary: String { "Current limit · " + Self.count(limit, "peer") }
    var dialSummary: String {
        "DHT peers · " + Self.count(dhtAttempts, "attempt") + " · " +
            Self.count(dhtHandshakes, "successful handshake")
    }
    var swarmSummary: String {
        "Swarm estimate · " + Self.count(seeds, "seed") + " · " + Self.count(peers, "peer") +
            " from " + Self.count(responses, "DHT reply", plural: "DHT replies")
    }

    private static func errors(_ counts: [String: Int]?) -> String? {
        guard let counts, let endpoints = counts["endpoints"], endpoints > 0 else { return nil }
        let labels = ["reset", "timeout", "refusal"].compactMap { key -> String? in
            guard let value = counts[key + "s"], value > 0 else { return nil }
            return count(value, key)
        }
        guard !labels.isEmpty else { return nil }
        return "Recent DHT errors on " + count(endpoints, "endpoint") + " · " + labels.joined(separator: " · ")
    }

    init(_ data: [String: Any]) {
        events = (data["history"] as? [[String: Any]] ?? []).compactMap(Event.init)
        limit = data["limit"] as? Int ?? 0
        let dht = data["dht"] as? [String: Any]
        nodes4 = dht?["nodes4"] as? Int ?? 0
        nodes6 = dht?["nodes6"] as? Int ?? 0
        ready = dht?["ready"] as? Bool ?? false
        let dials = data["dhtDials"] as? [String: Any]
        dhtAttempts = dials?["attempts"] as? Int ?? 0
        dhtHandshakes = dials?["handshakes"] as? Int ?? 0
        dhtErrorSummary = Self.errors(data["recentDhtFailures"] as? [String: Int])
        let swarm = data["swarm"] as? [String: Any]
        seeds = swarm?["seeds"] as? Int ?? 0
        peers = swarm?["peers"] as? Int ?? 0
        responses = swarm?["responses"] as? Int ?? 0
    }
}

struct PeerHistoryView: View {
    let activity: PeerActivity
    let dhtEnabled: Bool
    var singlePeer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !singlePeer {
                HStack {
                    Text(activity.limitSummary)
                    Spacer()
                    if dhtEnabled {
                        Text("DHT nodes · \(activity.nodes4) IPv4 · \(activity.nodes6) IPv6")
                            .help(activity.ready ? "Routing nodes shared by all torrents" : "Waiting for DHT responses")
                    }
                }
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                if dhtEnabled && activity.dhtAttempts > 0 {
                    Text(activity.dialSummary)
                        .font(.callout).monospacedDigit()
                        .help("Outbound connections to peers found through DHT for this torrent during this run. Retries count again. A switch from uTP to TCP on the same dial counts once.")
                }
                if dhtEnabled, let summary = activity.dhtErrorSummary {
                    Text(summary)
                        .font(.callout).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                        .help("Resets, timeouts and refusals before a connection was established, from the latest 64 events. Repeated attempts to one address and port count as one endpoint.")
                }
                if dhtEnabled && activity.responses > 0 {
                    Text(activity.swarmSummary)
                        .font(.callout).foregroundStyle(.secondary)
                }
                Divider()
            }
            if activity.events.isEmpty {
                ContentUnavailableView("No Recent Events", systemImage: "clock",
                    description: Text("Failed connection attempts, hole punches and disconnects will appear here."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(activity.events.indices, id: \.self) { i in
                            let event = activity.events[i]
                            HStack(alignment: .firstTextBaseline, spacing: 14) {
                                Text(event.when, format: .dateTime.hour().minute().second())
                                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(event.detail).fontWeight(.medium)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if !event.context.isEmpty {
                                        Text(event.context).font(.callout).foregroundStyle(.secondary)
                                    }
                                    Text(event.endpoint).fontDesign(.monospaced)
                                    if !event.via.isEmpty {
                                        Text("Introducer · \(event.via)").foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            Divider()
                        }
                    }
                    .padding(.trailing, 6)
                    .textSelection(.enabled)
                }
                Text(singlePeer ? "Recent events at this address, including previous connections." :
                        "Up to 64 events this run. A failed handshake affects only that peer connection.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Keep an immutable identity through table updates. The bridge checks both
/// endpoint and connection ID again before acting on a displayed socket.
struct PeerTarget: Identifiable {
    let torrent: Int
    let address, connection, client: String
    let holepunched: Bool
    var id: String { "\(torrent)/\(address)/\(connection)" }
    var parameters: [String: Any] { ["address": address, "connection": connection] }

    init(_ remote: PeerInfo, torrent: Int) {
        self.torrent = torrent
        address = remote.address
        connection = remote.connectionID
        client = remote.client
        holepunched = remote.holepunched
    }

    @MainActor func copy() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(address, forType: .string)
    }
}

struct PeerInspection {
    struct Block {
        let piece, offset, length: Int
        let age: Double
        let deadline: Date?

        init?(_ data: [String: Any]) {
            guard let index = data["piece"] as? Int, (0...Int(Int32.max)).contains(index),
                  let start = data["offset"] as? Int, start >= 0 else { return nil }
            piece = index
            offset = start
            length = data["length"] as? Int ?? 0
            age = data["age"] as? Double ?? 0
            let time = data["deadline"] as? Double ?? 0
            deadline = time > 0 && time.isFinite ? Date(timeIntervalSince1970: time) : nil
        }
    }

    private let data: [String: Any]
    let requests, uploads: [Block]
    let activity: PeerActivity
    init(_ data: [String: Any]) {
        self.data = data
        requests = (data["requests"] as? [[String: Any]] ?? []).compactMap(Block.init)
        uploads = (data["uploads"] as? [[String: Any]] ?? []).compactMap(Block.init)
        activity = PeerActivity(data)
    }

    func number(_ key: String) -> Int { data[key] as? Int ?? 0 }
    func seconds(_ key: String) -> Double { data[key] as? Double ?? 0 }
    func text(_ key: String) -> String { data[key] as? String ?? "" }
    func list(_ key: String) -> [String] { data[key] as? [String] ?? [] }
    func flag(_ key: String) -> Bool { data[key] as? Bool ?? false }
    func isHolepunched(_ peer: PeerTarget) -> Bool {
        if let current = data["holepunched"] as? Bool { return current }
        return peer.holepunched || !text("via").isEmpty
    }

    func introduction(_ peer: PeerTarget) -> String {
        if isHolepunched(peer) {
            return text("via").isEmpty ? "Matched relay introduction" : text("via")
        }
        if text("transport") == "TCP" { return "Available over uTP only" }
        return text("transport") == "uTP" ? "No matching introduction" : "—"
    }

    func direction(_ peer: PeerTarget) -> String {
        let value = text("direction")
        guard isHolepunched(peer) else { return value }
        switch value {
        case "Incoming": return "Accepted locally"
        case "Outgoing": return "Started locally"
        default: return value
        }
    }
    var location: String { [text("country"), text("provider")].filter { !$0.isEmpty }.joined(separator: " · ") }
    var extensions: [String] {
        [("extensionProtocol", "Extension protocol"), ("fast", "Fast extension"),
         ("dhtPort", "DHT port"), ("metadata", "Metadata exchange"), ("uploadOnly", "Upload only"),
         ("shareMode", "Share mode")].compactMap { flag($0.0) ? $0.1 : nil }
    }

    static func interval(_ duration: Double) -> String {
        guard duration.isFinite, duration >= 0, duration < 1e12 else { return "—" }
        let total = Int(duration)
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        if total < 86400 { return "\(total / 3600)h \(total % 3600 / 60)m" }
        return "\(total / 86400)d \(total % 86400 / 3600)h"
    }
}

struct PeerInspector: View {
    let store: GUIStore
    let peer: PeerTarget
    private enum Page: String, CaseIterable {
        case connection = "Connection", requests = "Requests", capabilities = "Capabilities", history = "History"
    }
    @Environment(\.dismiss) private var dismiss
    @StateObject private var reader = ConnectionSession()
    @StateObject private var commands = ConnectionSession()
    @LibraryState private var page = Page.connection
    @LibraryState private var sample = PeerInspection([:])
    @LibraryState private var received = false
    @LibraryState private var confirming = false
    @LibraryState private var copied = false

    private func refresh() {
        guard !commands.busy && !reader.busy else { return }
        reader.request(store, "inspect", id: peer.torrent, data: peer.parameters) { result in
            sample = PeerInspection(result)
            received = true
        }
    }

    private func manage(_ operation: String) {
        reader.cancel()
        commands.request(store, operation, id: peer.torrent, data: peer.parameters) { _ in dismiss() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "network").font(.title).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(sample.text("client").isEmpty ? peer.client : sample.text("client"))
                            .font(.title2.bold()).lineLimit(1).textSelection(.enabled)
                        if sample.isHolepunched(peer) {
                            Text("Holepunch").font(.caption.weight(.semibold))
                                .foregroundStyle(.tint)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.tint.opacity(0.13), in: Capsule())
                                .fixedSize().help("A peer introduced this direct uTP connection.")
                        }
                    }
                    Text(peer.address).fontDesign(.monospaced).textSelection(.enabled)
                }
                Spacer()
                Button(copied ? "Copied" : "Copy Address", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    peer.copy()
                    copied = true
                }
            }
            Picker("Peer details", selection: $page) {
                ForEach(Page.allCases, id: \.self) { page in Text(page.rawValue).tag(page) }
            }
            .labelsHidden().pickerStyle(.segmented)
            Group {
                if received {
                    switch page {
                    case .connection: details
                    case .requests: outstanding
                    case .capabilities: capabilities
                    case .history: PeerHistoryView(activity: sample.activity, dhtEnabled: false, singlePeer: true)
                    }
                } else if reader.error.isEmpty { ProgressView() }
                else { ContentUnavailableView("Peer Unavailable", systemImage: "network.slash") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !reader.error.isEmpty || !commands.error.isEmpty {
                HStack {
                    Text(commands.error.isEmpty ? reader.error : commands.error).foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry") { commands.error = ""; refresh() }.controlSize(.small)
                }.font(.callout)
            }
            Divider()
            HStack {
                Group {
                    Button("Disconnect") { manage("disconnect") }
                        .help("Disconnect this peer and prevent reconnection for one minute")
                    Button("Ban IP…", role: .destructive) { confirming = true }
                }
                .disabled(!received || !reader.error.isEmpty || commands.busy)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 548, height: 520)
        .task {
            while !Task.isCancelled {
                if !confirming && reader.error.isEmpty { refresh() }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
        .onDisappear { reader.cancel(); commands.cancel() }
        .alert("Ban this IP address?", isPresented: $confirming) {
            Button("Ban IP", role: .destructive) { manage("ban") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All connections to \(sample.text("ip")) will be closed for this torrent. You can unban the address in Peers → Options.")
        }
    }

    private func metric(_ key: String, _ value: String, help: String = "") -> some View {
        LabeledContent {
            Text(value.isEmpty ? "—" : value).monospacedDigit().multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        } label: { Text(key).foregroundStyle(.secondary) }
        .help(help.isEmpty ? key : help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(key))
        .accessibilityValue(Text(value.isEmpty ? "Unavailable" : value))
    }

    private var latencyText: String {
        let delay = sample.seconds("roundTripMs")
        if delay <= 0 { return "—" }
        return delay < 0.1 ? "<0.1 ms" : String(format: "%.1f ms", delay)
    }

    private var scoreText: String {
        let count = sample.number("completed") + sample.number("rejected") + sample.number("timedOut")
        if count == 0 || sample.number("score") < 0 { return "No samples" }
        let reliability = formatPercent(sample.seconds("reliability"))
        return "\(sample.number("score")) / 100 · \(reliability) reliable"
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                metric("Transport", [sample.text("transport"),
                    sample.flag("v2") ? "v2" : "v1", sample.text("encryption")].joined(separator: " · "))
                if sample.isHolepunched(peer) {
                    metric("Introducer", sample.introduction(peer),
                           help: "This peer helped establish a direct uTP connection. Data flows directly between the two endpoints.")
                } else {
                    metric("Hole punching", sample.introduction(peer),
                           help: "A hole punch requires a matching relay introduction. H indicates support. Incoming connections can arrive with Auto-NAT off.")
                }
                let direction = sample.direction(peer)
                let incoming = peer.address.first == "[" ? "Incoming IPv6" : "Incoming IPv4"
                metric(sample.isHolepunched(peer) ? "uTP handshake" : "Direction",
                       direction == "Incoming" ? incoming : direction)
                if sample.number("introductions") > 0 {
                    metric("Successful introductions", String(sample.number("introductions")))
                }
                if !sample.location.isEmpty { metric("Local address lookup", sample.location) }
                if sample.number("remotePort") > 0 { metric("Advertised port", String(sample.number("remotePort"))) }
                metric("Connection age", PeerInspection.interval(sample.seconds("age")))
                metric("Peer idle time", PeerInspection.interval(sample.seconds("idle")),
                       help: "Excludes time waiting on local bandwidth or processing capacity.")
                Divider()
                metric("Downloaded", formatBytes(Double(sample.number("downloaded"))))
                metric("Uploaded", formatBytes(Double(sample.number("uploaded"))))
                metric(sample.flag("proxied") ? "Round trip to proxy" : "Round trip", latencyText,
                       help: "Smoothed transport round trip when a measurement is available.")
                let response = sample.number("responseMs")
                metric("Block response", response > 0 ? "\(response) ms" : "—",
                       help: "Smoothed request to block time, including the peer’s queue.")
                metric("Delivery score", scoreText,
                       help: "A scheduling estimate based on useful transfer rate, response time and reliability.")
                if sample.number("bytesPerSecond") > 0 {
                    metric("Recent delivery rate", formatRate(Double(sample.number("bytesPerSecond"))),
                           help: "Rate during the most recent burst of useful downloads.")
                }
            }
            .padding(.trailing, 8).padding(.vertical, 4)
        }
    }

    @ViewBuilder private func queue(_ title: String, blocks: [PeerInspection.Block]) -> some View {
        if !blocks.isEmpty {
            Text(title).font(.headline)
            ForEach(blocks.indices, id: \.self) { i in
                let block = blocks[i]
                HStack {
                    Text("Piece \(block.piece + 1)").frame(width: 114, alignment: .leading)
                    Text("Offset \(block.offset)")
                    Spacer()
                    if block.length > 0 { Text(formatBytes(Double(block.length))) }
                    else if let deadline = block.deadline {
                        Text("Due \(deadline, format: .dateTime.hour().minute().second())")
                            .foregroundStyle(.secondary)
                    } else if block.age > 0 {
                        Text(String(format: "%.2f s", block.age)).foregroundStyle(.secondary)
                    }
                }
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Divider()
            }
        }
    }

    private var outstanding: some View {
        VStack(spacing: 8) {
            metric("In flight / target", "\(sample.number("pending")) / \(sample.number("target"))")
            let limit = sample.number("queueLimit")
            metric("Peer request limit", limit > 0 ? String(limit) : "Not advertised")
            metric("Received / rejected / timed out",
                   "\(sample.number("completed")) / \(sample.number("rejected")) / \(sample.number("timedOut"))")
            metric("Download / upload", (sample.flag("choked") ? "Choked" : "Open") + " / " +
                    (sample.flag("choking") ? "Choked" : "Open"))
            Divider()
            if sample.requests.isEmpty && sample.uploads.isEmpty {
                ContentUnavailableView("No Outstanding Blocks", systemImage: "square.stack.3d.up")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        queue("Downloading", blocks: sample.requests)
                        queue("Queued for upload", blocks: sample.uploads)
                    }.padding(.trailing, 8)
                }
            }
        }
    }

    private var capabilities: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 11) {
                metric("Advertised client", sample.flag("advertised") ? sample.text("client") : "Not reported")
                metric("Peer ID family", sample.text("idClient"))
                if !sample.text("idVersion").isEmpty {
                    metric("Peer ID version code", sample.text("idVersion"),
                           help: "Clients encode versions differently. This is the original code.")
                }
                Divider()
                capabilityList("Protocol features", sample.extensions, empty: "No capabilities reported.")
                capabilityList("Shared extensions", sample.list("negotiated"), empty: "None negotiated.")
                if !sample.list("supported").isEmpty {
                    capabilityList("Other advertised extensions", sample.list("supported"), empty: "")
                }
                Text("Numbers in parentheses are the extension IDs assigned by this peer.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.trailing, 8)
        }
    }

    private func capabilityList(_ title: String, _ values: [String], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(values.isEmpty ? empty : values.joined(separator: " · "))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        // Selectable text uses a native text view. Combining the stack on
        // macOS can drop that view's value and announce only the heading.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(values.isEmpty ? empty : values.joined(separator: ", ")))
    }
}
