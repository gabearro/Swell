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

        // A peer's history also includes connections it helped introduce.
        // Suppress only the endpoint already named in the inspector header.
        func endpoints(relativeTo address: String?) -> [String] {
            var labels: [String] = []
            if !endpoint.isEmpty && endpoint != address {
                labels.append(address == nil ? endpoint : "Target · \(endpoint)")
            }
            if !via.isEmpty && via != address { labels.append("Introducer · \(via)") }
            return labels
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
            if message == "Relay declined — NotConnected" {
                return "Relay had no connection to the target"
            }
            if message == "Relay declined — NoSupport" {
                return "Relay reported that the target lacks hole punching"
            }
            if message == "Relay declined — NoSuchPeer" {
                return "Relay did not recognize the target"
            }
            return message
        }
    }

    let events: [Event]
    let limit, nodes4, nodes6, seeds, peers, responses: Int
    let dhtAttempts, dhtHandshakes: Int
    let dhtErrorSummary: String?
    let uploadSummary: String?
    let webSummary: String?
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
        if let slots = data["uploadSlots"] as? Int, let granted = data["uploadGrants"] as? Int {
            let mode = data["automaticSlots"] as? Bool == true ? "Automatic" : "Fixed"
            uploadSummary = "Upload slots · \(granted) of \(slots) granted · \(mode)"
        } else {
            uploadSummary = nil
        }
        if let web = data["webTorrent"] as? [String: Int] {
            webSummary = "WebRTC · " + Self.count(web["channelsOpened"] ?? 0, "data channel") +
                " · " + Self.count(web["handshakes"] ?? 0, "successful handshake")
        } else {
            webSummary = nil
        }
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

private struct PeerEmptyState: View {
    let title: String
    let icon: String
    var explanation: String? = nil

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 30)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(title).font(.headline)
            if let explanation {
                Text(explanation).font(.callout).foregroundStyle(.secondary).frame(maxWidth: 350)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 16)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

struct PeerHistoryView: View {
    let activity: PeerActivity
    let dhtEnabled: Bool
    var address: String?
    private var singlePeer: Bool { address != nil }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(activity.limitSummary)
                Spacer()
                if dhtEnabled {
                    Text("DHT nodes · \(activity.nodes4) IPv4 · \(activity.nodes6) IPv6")
                        .help(activity.ready ? "Routing nodes shared by all torrents" : "Waiting for DHT responses")
                }
            }
            if let uploads = activity.uploadSummary {
                Text(uploads)
                    .help("A grant lets a peer request blocks. The peer may not be transferring yet. This limit only affects uploads.")
            }
            if let web = activity.webSummary {
                Text(web)
                    .help("Totals for this run. A WebRTC data channel must also complete a BitTorrent handshake to become a connected peer.")
            }
            if dhtEnabled && activity.dhtAttempts > 0 {
                Text(activity.dialSummary)
                    .help("Outbound connections to peers found through DHT for this torrent during this run. Retries count again. A switch from uTP to TCP on the same dial counts once.")
            }
            if dhtEnabled, let summary = activity.dhtErrorSummary {
                Text(summary)
                    .help("Resets, timeouts and refusals before a connection was established, from the latest 64 events. Repeated attempts to one address and port count as one endpoint.")
            }
            if dhtEnabled && activity.responses > 0 {
                Text(activity.swarmSummary).foregroundStyle(.secondary)
            }
        }
        .font(.callout).monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ event: PeerActivity.Event) -> some View {
        let endpoints = event.endpoints(relativeTo: address)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(event.when, format: .dateTime.hour().minute().second())
                .monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 86, alignment: .trailing)
                .help(event.when.formatted(date: .abbreviated, time: .standard))
            if singlePeer {
                Image(systemName: event.via.isEmpty ? "network" : "arrow.triangle.branch")
                    .foregroundStyle(event.via.isEmpty ? Color.secondary : .accentColor)
                    .frame(width: 14)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(event.detail).font(.body.weight(.medium))
                if !event.context.isEmpty {
                    Text(event.context).foregroundStyle(.secondary)
                }
                ForEach(endpoints, id: \.self) { value in
                    Text(value).fontDesign(.monospaced)
                        .foregroundStyle(value == event.endpoint ? Color.primary : .secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout).padding(.vertical, 7)
        // Text selection can prevent VoiceOver from combining child labels.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(event.detail))
        .accessibilityValue(Text([
            event.when.formatted(date: .abbreviated, time: .standard), event.context,
            endpoints.joined(separator: ", ")
        ].filter { !$0.isEmpty }.joined(separator: ", ")))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !singlePeer { summary }
            if activity.events.isEmpty {
                PeerEmptyState(title: "No Recent Events", icon: "clock",
                    explanation: "Connection activity will appear here.")
            } else {
                HStack(spacing: 12) {
                    Text("Time").frame(width: 86, alignment: .trailing)
                    Text("Event").padding(.leading, singlePeer ? 26 : 0)
                }
                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(activity.events.indices, id: \.self) { i in
                            row(activity.events[i])
                            if i != activity.events.indices.last { Divider() }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .textSelection(.enabled)
                }
                Text(singlePeer ? "Includes earlier connections at this address and introductions made by this peer." :
                        "Up to 64 events this run. A failed handshake affects only that peer connection.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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

    @MainActor @discardableResult
    func copy(to board: NSPasteboard = .general) -> Bool {
        board.clearContents()
        return board.setString(address, forType: .string)
    }
}

struct PeerInspection {
    struct Block: Identifiable {
        // Keep live queues and completed blocks distinct as a peer changes roles.
        enum ID: Hashable { case download(Int), upload(Int), sent(Int), received(Int) }
        let id: ID
        let piece, offset, length: Int
        let age: Double
        let deadline, sentAt, receivedAt: Date?
        let stage: String

        var ageText: String {
            guard age.isFinite, age > 0 else { return "—" }
            if age < 0.01 { return "<0.01 s" }
            if age >= 60 { return PeerInspection.interval(age) }
            return String(format: "%.2f s", age)
        }

        init?(_ data: [String: Any], id: ID) {
            guard let index = data["piece"] as? Int, (0...Int(Int32.max)).contains(index),
                  let start = data["offset"] as? Int, start >= 0 else { return nil }
            self.id = id
            piece = index
            offset = start
            length = data["length"] as? Int ?? 0
            age = data["age"] as? Double ?? 0
            let time = data["deadline"] as? Double ?? 0
            deadline = time > 0 && time.isFinite ? Date(timeIntervalSince1970: time) : nil
            let sent = data["sentAt"] as? Double ?? 0
            sentAt = sent > 0 && sent.isFinite ? Date(timeIntervalSince1970: sent) : nil
            let received = data["receivedAt"] as? Double ?? 0
            receivedAt = received > 0 && received.isFinite ? Date(timeIntervalSince1970: received) : nil
            stage = data["stage"] as? String ?? "Queued"
        }
    }

    private let data: [String: Any]
    let requests, uploads, recentUploads, recentDownloads: [Block]
    let activity: PeerActivity
    init(_ data: [String: Any]) {
        self.data = data
        requests = (data["requests"] as? [[String: Any]] ?? []).enumerated().compactMap {
            Block($0.element, id: .download($0.offset))
        }
        uploads = (data["uploads"] as? [[String: Any]] ?? []).enumerated().compactMap {
            Block($0.element, id: .upload($0.offset))
        }
        recentUploads = (data["recentUploads"] as? [[String: Any]] ?? []).enumerated().compactMap {
            Block($0.element, id: .sent($0.offset))
        }
        recentDownloads = (data["recentDownloads"] as? [[String: Any]] ?? []).enumerated().compactMap {
            Block($0.element, id: .received($0.offset))
        }
        activity = PeerActivity(data)
    }

    func number(_ key: String) -> Int { data[key] as? Int ?? 0 }
    func seconds(_ key: String) -> Double { data[key] as? Double ?? 0 }
    func text(_ key: String) -> String { data[key] as? String ?? "" }
    func list(_ key: String) -> [String] { data[key] as? [String] ?? [] }
    func flag(_ key: String) -> Bool { data[key] as? Bool ?? false }
    var showsDownloads: Bool {
        !flag("seeding") || !flag("uploadStatsAvailable") || !requests.isEmpty ||
            ["pending", "completed", "rejected", "timedOut", "downloaded"].contains { number($0) > 0 }
    }
    var showsUploads: Bool {
        flag("uploadStatsAvailable") && (flag("seeding") || flag("peerInterested") ||
            number("uploadRequested") > 0 || hasUploadBlocks)
    }
    var hasUploadBlocks: Bool { !uploads.isEmpty || !recentUploads.isEmpty }
    var hasDownloadBlocks: Bool { !requests.isEmpty || !recentDownloads.isEmpty }
    func isHolepunched(_ peer: PeerTarget) -> Bool {
        if text("transport") == "WebRTC" { return false }
        if let current = data["holepunched"] as? Bool { return current }
        return peer.holepunched || !text("via").isEmpty
    }

    func introduction(_ peer: PeerTarget) -> String {
        if isHolepunched(peer) {
            return text("via").isEmpty ? "Matched relay introduction" : text("via")
        }
        if text("transport") == "TCP" || text("transport") == "WebRTC" { return "Available over uTP only" }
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

    // Keep the extension name and the remote ID available verbatim,
    // including unknown or vendor-specific extensions.
    static func extensionName(_ value: String) -> String? {
        switch value.prefix(while: { $0 != " " }) {
        case "ut_pex": "Peer exchange"
        case "ut_metadata": "Metadata exchange"
        case "ut_holepunch": "Hole punching"
        case "lt_tex": "Tracker exchange"
        case "lt_donthave": "Piece unavailable"
        case "upload_only": "Upload only"
        case "share_mode": "Share mode"
        case "lt_trackers": "Tracker list"
        default: nil
        }
    }

    var latencyText: String {
        let delay = seconds("roundTripMs")
        if !delay.isFinite || delay <= 0 { return "—" }
        return delay < 0.1 ? "<0.1 ms" : String(format: "%.1f ms", delay)
    }

    var scoreText: String {
        guard number("score") >= 0, number("completed") > 0 || number("rejected") > 0 || number("timedOut") > 0
            else { return "No samples" }
        let reliability = formatPercent(seconds("reliability"))
        return "\(number("score")) / 100 · \(reliability) reliable"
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
    @LibraryState private var retrying = false

    private var canManage: Bool {
        received && !retrying && reader.error.isEmpty && commands.error.isEmpty && !commands.busy
    }

    private func refresh() {
        guard !commands.busy && !reader.busy else { return }
        reader.request(store, "inspect", id: peer.torrent, data: peer.parameters) { result in
            sample = PeerInspection(result)
            received = true
            retrying = false
        }
    }

    private func manage(_ operation: String) {
        guard canManage else { return }
        reader.cancel()
        commands.request(store, operation, id: peer.torrent, data: peer.parameters) { _ in dismiss() }
    }

    private var heading: some View {
        let client = sample.text("client").isEmpty ? peer.client : sample.text("client")
        let name = client.isEmpty || client == "Unknown" ? "Unknown Client" : client
        let punched = sample.isHolepunched(peer)
        return HStack(spacing: 12) {
            Image(systemName: "network")
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    Text(name).font(.title2.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(name)
                    if punched {
                        Label("Holepunch", systemImage: "arrow.triangle.branch")
                            .font(.callout.weight(.medium)).foregroundStyle(.tint)
                            .fixedSize().help("A peer introduced this direct uTP connection.")
                    }
                }
                Text(peer.address)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied ? "Copied" : "Copy Address", systemImage: copied ? "checkmark" : "doc.on.doc") {
                copied = peer.copy()
            }
            .fixedSize()
            .help("Copy the peer’s IP address and port")
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                copied = false
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
    }

    var body: some View {
        VStack(spacing: 14) {
            heading
            Picker("Peer details", selection: $page) {
                ForEach(Page.allCases, id: \.self) { page in Text(page.rawValue).tag(page) }
            }
            .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 430)
            Group {
                if received {
                    switch page {
                    case .connection: details
                    case .requests: outstanding
                    case .capabilities: capabilities
                    case .history: PeerHistoryView(activity: sample.activity, dhtEnabled: false, address: peer.address)
                    }
                } else if reader.error.isEmpty { ProgressView("Reading connection details…") }
                else { PeerEmptyState(title: "Peer Unavailable", icon: "network.slash") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 20)
            if !reader.error.isEmpty || !commands.error.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(commands.error.isEmpty ? reader.error : commands.error)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Reload Details") {
                        commands.error = ""
                        retrying = true
                        refresh()
                    }
                    .disabled(commands.busy || reader.busy)
                    .help("Refresh this connection without repeating a disconnect or ban.")
                }
                .font(.callout).padding(.horizontal, 20)
            }
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 10) {
                    Group {
                        Button("Disconnect") { manage("disconnect") }
                            .help("Disconnect this peer and prevent reconnection for one minute")
                        Button("Ban IP…", role: .destructive) { confirming = true }
                    }
                    .disabled(!canManage)
                    Spacer()
                    if commands.busy || retrying && reader.busy { ProgressView().controlSize(.small) }
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
            }
        }
        .frame(width: 628, height: 562)
        .task(id: store.libraryWindow.covered) {
            guard !store.libraryWindow.covered else { reader.cancel(); return }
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

    private func statistic(_ key: String, _ value: String, icon: String? = nil,
                           color: Color = .secondary, help: String = "") -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).foregroundStyle(color) }
                Text(key).foregroundStyle(.secondary)
            }
            .font(.callout)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.85)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .help(help.isEmpty ? key : help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(key))
        .accessibilityValue(Text(value == "—" ? "Unavailable" : value))
    }

    private func metric(_ key: String, _ value: String, help: String = "") -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(value.isEmpty ? "—" : value)
                .monospacedDigit().textSelection(.enabled)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help(help.isEmpty ? key : help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(key))
        .accessibilityValue(Text(value.isEmpty ? "Unavailable" : value))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            GroupBox {
                VStack(alignment: .leading, spacing: 7) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6).padding(.vertical, 4)
            }
        }
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    statistic("Downloaded", formatBytes(Double(sample.number("downloaded"))),
                              icon: "arrow.down.circle.fill", color: .accentColor)
                    statistic("Uploaded", formatBytes(Double(sample.number("uploaded"))),
                              icon: "arrow.up.circle.fill", color: .green)
                    statistic(sample.flag("proxied") ? "Proxy round trip" : "Round trip", sample.latencyText,
                              icon: "waveform.path.ecg", help: "Smoothed transport round trip when a measurement is available.")
                    statistic("Connected", PeerInspection.interval(sample.seconds("age")), icon: "clock")
                }
                section("Connection") {
                    metric("Transport", [sample.text("transport"), sample.flag("v2") ? "v2" : "v1",
                                         sample.text("encryption")].filter { !$0.isEmpty }.joined(separator: " · "))
                    let direction = sample.direction(peer)
                    if sample.isHolepunched(peer) {
                        metric("uTP handshake", direction)
                        metric("Introducer", sample.introduction(peer),
                               help: "This peer helped establish a direct uTP connection. Data flows directly between the two endpoints.")
                    } else {
                        let incoming = peer.address.first == "[" ? "Incoming IPv6" : "Incoming IPv4"
                        metric("Direction", direction == "Incoming" ? incoming : direction)
                        if sample.text("transport") == "WebRTC" {
                            metric("Peer setup", "WebTorrent · ICE",
                                   help: "A WebSocket tracker introduced these peers. WebRTC uses ICE to select a route and DTLS to encrypt data, independently of BitTorrent MSE.")
                        } else {
                            metric("Hole punching", sample.introduction(peer),
                                   help: "A hole punch requires a matching introduction. An incoming connection can arrive with Auto-NAT off.")
                        }
                    }
                    if sample.number("introductions") > 0 {
                        metric("Successful introductions", String(sample.number("introductions")))
                    }
                    if sample.number("remotePort") > 0 {
                        metric("Advertised port", String(sample.number("remotePort")))
                    }
                    if !sample.location.isEmpty { metric("Local address lookup", sample.location) }
                }
                section("Performance") {
                    if sample.showsUploads {
                        metric("Blocks sent", sample.number("uploadSent").formatted())
                        if let last = sample.recentUploads.first {
                            metric("Last upload response", last.ageText,
                                   help: "Time from the peer’s request to our completed write, including local queues. This does not measure delivery to the peer.")
                        }
                    }
                    if sample.showsDownloads {
                        let response = sample.number("responseMs")
                        metric("Download response", response > 0 ? "\(response) ms" : "—",
                               help: "Smoothed request to block time, including the peer’s queue.")
                        metric("Delivery score", sample.scoreText,
                               help: "A scheduling estimate based on useful transfer rate, response time and reliability.")
                    }
                    if sample.number("bytesPerSecond") > 0 {
                        metric("Recent delivery rate", formatRate(Double(sample.number("bytesPerSecond"))),
                               help: "Rate during the most recent burst of useful downloads.")
                    }
                    metric("Peer idle time", PeerInspection.interval(sample.seconds("idle")),
                           help: "Excludes time waiting on local bandwidth or processing capacity.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private enum Queue: String {
        case upload = "Uploading", download = "Downloading", sent = "Recently sent", received = "Recently received"
        var outbound: Bool { self == .upload || self == .sent }
        var lastColumn: String {
            switch self {
            case .download: "Deadline"
            case .upload: "Stage"
            case .sent: "Sent at"
            case .received: "Received at"
            }
        }
    }

    private func blockRow(_ block: PeerInspection.Block, in queue: Queue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Piece \(block.piece + 1)").frame(maxWidth: .infinity, alignment: .leading)
            Text(block.offset, format: .number).frame(width: 124, alignment: .trailing)
                .accessibilityLabel("Offset \(block.offset) bytes")
            Text(queue == .download ? block.ageText : formatBytes(Double(block.length)))
                .frame(width: 90, alignment: .trailing)
            Group {
                if queue == .upload {
                    Text(block.stage).help("Requested \(block.ageText) ago")
                } else if let date = block.sentAt ?? block.receivedAt ?? block.deadline {
                    Text(date, format: .dateTime.hour().minute().second())
                        .help(queue == .sent ? "Request to write · \(block.ageText)" : date.formatted())
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            .frame(width: 112, alignment: .trailing)
        }
        .monospacedDigit().textSelection(.enabled).padding(.vertical, 4)
    }

    @ViewBuilder private func queue(_ kind: Queue, blocks: [PeerInspection.Block]) -> some View {
        if !blocks.isEmpty {
            Section {
                ForEach(blocks) { block in blockRow(block, in: kind) }
            } header: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label("\(kind.rawValue) (\(blocks.count))", systemImage: kind.outbound ? "arrow.up" : "arrow.down")
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Offset (bytes)").frame(width: 124, alignment: .trailing)
                    Text(kind == .download ? "Age" : "Size").frame(width: 90, alignment: .trailing)
                    Text(kind.lastColumn).frame(width: 112, alignment: .trailing)
                }
                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                .padding(.vertical, 6)
                .background(.regularMaterial)
            }
        }
    }

    private var uploadStats: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Uploads").font(.headline).foregroundStyle(.primary).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(sample.flag("peerInterested") ? "Peer interested" : "Peer not interested")
                Divider().frame(height: 12)
                Text(sample.flag("choking") ? "Upload choked" : "Upload open")
            }
            .font(.callout).foregroundStyle(.secondary)
            if sample.flag("uploadStatsAvailable") {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    statistic("Requested", sample.number("uploadRequested").formatted(),
                              help: "Block requests from this peer during this connection, including retries.")
                    statistic("Sent", sample.number("uploadSent").formatted(),
                              help: "Blocks written to this connection.")
                    statistic("Cancelled", sample.number("uploadCancelled").formatted(),
                              help: "Requests the peer cancelled before they were sent.")
                    statistic("Declined", sample.number("uploadDeclined").formatted(),
                              help: "Requests we could not serve.")
                }
            }
        }
    }

    private var downloadStats: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Downloads").font(.headline).foregroundStyle(.primary).accessibilityAddTraits(.isHeader)
                Spacer()
                let limit = sample.number("queueLimit")
                Text("Peer limit \u{2002}\(limit > 0 ? String(limit) : "Not advertised")")
                Divider().frame(height: 12)
                Text(sample.flag("choked") ? "Download choked" : "Download open")
            }
            .font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if sample.flag("seeding") {
                    statistic("In flight", sample.number("pending").formatted())
                } else {
                    statistic("In flight / target", "\(sample.number("pending")) / \(sample.number("target"))")
                }
                statistic("Received", sample.number("completed").formatted())
                statistic("Rejected", sample.number("rejected").formatted())
                statistic("Timed out", sample.number("timedOut").formatted())
            }
        }
    }

    private func blockList(upload: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                queue(upload ? .upload : .download, blocks: upload ? sample.uploads : sample.requests)
                queue(upload ? .sent : .received, blocks: upload ? sample.recentUploads : sample.recentDownloads)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .accessibilityLabel(upload ? "Upload blocks" : "Download blocks")
    }

    private var outstanding: some View {
        VStack(alignment: .leading, spacing: 8) {
            uploadStats
            if sample.hasUploadBlocks { blockList(upload: true) }
            Divider()
            downloadStats
            if sample.hasDownloadBlocks { blockList(upload: false) }
            if !sample.hasUploadBlocks && !sample.hasDownloadBlocks {
                PeerEmptyState(title: "No Outstanding Blocks", icon: "square.stack.3d.up")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var capabilities: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                section("Peer identity") {
                    metric("Advertised client", sample.flag("advertised") ? sample.text("client") : "Not reported")
                    metric("Peer ID family", sample.text("idClient"))
                    if !sample.text("idVersion").isEmpty {
                        metric("Peer ID version code", sample.text("idVersion"),
                               help: "Clients encode versions differently. This is the original code.")
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Protocol features").font(.headline)
                    Text(sample.extensions.isEmpty ? "No capabilities reported." : sample.extensions.joined(separator: " · "))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                extensions("Shared extensions", sample.list("negotiated"))
                let other = sample.list("supported")
                if !other.isEmpty { extensions("Other advertised extensions", other) }
                if !other.isEmpty || !sample.list("negotiated").isEmpty {
                    Text("Numbers in parentheses are the extension IDs assigned by this peer.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func extensions(_ title: String, _ values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if values.isEmpty { Text("None negotiated.").foregroundStyle(.secondary) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: 2),
                      alignment: .leading, spacing: 7) {
                ForEach(values.indices, id: \.self) { i in
                    let name = values[i]
                    let description = PeerInspection.extensionName(name)
                    VStack(alignment: .leading, spacing: 2) {
                        if let description { Text(description) }
                        Text(name).font(.system(.callout, design: .monospaced))
                            .foregroundStyle(description == nil ? Color.primary : .secondary)
                            .textSelection(.enabled)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text([description, name].compactMap { $0 }.joined(separator: ", ")))
                }
            }
        }
    }
}
