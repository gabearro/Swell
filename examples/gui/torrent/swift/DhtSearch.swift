import Combine
import SwiftUI

private typealias CatalogState = SwiftUI.State

/// A DHT sample identifies a swarm. Only metadata verified against that
/// identifier reaches this view. The catalog never supplies executable links,
/// peer addresses or alternate sources.
struct DhtSearchHit: Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int64
    let files: Int
    let indexed: Date
    let magnet: URL

    init?(_ row: [String: Any]) {
        guard let hash = row["infoHash"] as? String, Self.valid(hash, bytes: 20),
              let name = row["name"] as? String, !name.isEmpty,
              let size = (row["size"] as? NSNumber)?.int64Value, size >= 0,
              let files = row["files"] as? Int, files > 0 else { return nil }
        let v2 = row["v2Hash"] as? String ?? ""
        guard v2.isEmpty || Self.valid(v2, bytes: 32) else { return nil }
        id = hash.lowercased()
        self.name = name
        self.size = size
        self.files = files
        indexed = Date(timeIntervalSince1970: (row["indexed"] as? NSNumber)?.doubleValue ?? 0)
        var topics = [String]()
        // A DHT routing key for a pure v2 swarm is a truncated SHA-256,
        // never a v1 exact topic. A verified hybrid can advertise both.
        if !v2.lowercased().hasPrefix(id) { topics.append("xt=urn:btih:" + id) }
        if !v2.isEmpty { topics.append("xt=urn:btmh:1220" + v2.lowercased()) }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        if let label = name.addingPercentEncoding(withAllowedCharacters: allowed) { topics.append("dn=" + label) }
        guard let link = URL(string: "magnet:?" + topics.joined(separator: "&")) else { return nil }
        self.magnet = link
    }

    private static func valid(_ text: String, bytes: Int) -> Bool {
        text.utf8.count == bytes * 2 && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    var description: String {
        let count = files == 1 ? "1 file" : "\(files.formatted()) files"
        return "\(formatBytes(Double(size))) · \(count) · \(id.prefix(12))…"
    }
}

struct DhtIndexStatus: Equatable {
    var enabled = false
    var running = false
    var count = 0
    var sampled = 0
    var pending = 0
    var resolving = 0
    var nodes = 0
    var nodes4: Int?
    var nodes6: Int?
    var recentContacts: Int?
    var sampleReplies: Int?
    var sampleFailures: Int?
    var message = ""
    var unavailable = ""
    var revision = ""

    init(_ fields: [String: Any] = [:]) {
        enabled = fields["enabled"] as? Bool ?? false
        running = fields["running"] as? Bool ?? false
        count = fields["count"] as? Int ?? 0
        nodes = fields["nodes"] as? Int ?? 0
        nodes4 = fields["nodes4"] as? Int
        nodes6 = fields["nodes6"] as? Int
        recentContacts = fields["recentContacts"] as? Int
        sampleReplies = fields["sampleReplies"] as? Int
        sampleFailures = fields["sampleFailures"] as? Int
        sampled = fields["sampled"] as? Int ?? 0
        pending = fields["pending"] as? Int ?? 0
        resolving = fields["resolving"] as? Int ?? 0
        message = fields["message"] as? String ?? ""
        unavailable = fields["unavailable"] as? String ?? ""
        revision = fields["revision"] as? String ?? ""
    }

    var title: String {
        if enabled && !running { return "Index waiting" }
        if running { return nodes == 0 ? "Connecting to DHT" : "Indexing" }
        return count == 0 ? "Index off" : "Index paused"
    }

    var detail: String {
        if !unavailable.isEmpty { return unavailable }
        if !message.isEmpty { return message }
        if !running { return "Searches stay on this Mac." }
        let routes = nodes == 1 ? "1 route" : "\(nodes.formatted()) routes"
        let activity: String
        if let recentContacts {
            activity = (recentContacts == 1 ? "1 contact" : "\(recentContacts.formatted()) contacts") + " in 15 min"
        } else {
            activity = sampled == 1 ? "1 hash sampled" : "\(sampled.formatted()) hashes sampled"
        }
        return "\(routes)  ·  \(activity)  ·  \(pending.formatted()) pending"
    }

    var queued: Int { max(0, pending - resolving) }

    var sampling: String? {
        guard let sampleReplies, let sampleFailures else { return nil }
        let total = sampleReplies + sampleFailures
        return total == 0 ? "Awaiting samples" : "\(sampleReplies.formatted()) of \(total.formatted())"
    }
}

enum DhtIndexChange: String {
    case start = "index-start", pause = "index-pause", clear = "index-clear"

    var retryTitle: String {
        switch self {
        case .start: "Retry Start"
        case .pause: "Retry Pause"
        case .clear: "Retry Clear…"
        }
    }

    // A reply can time out even though the worker completed the change.
    func isApplied(to status: DhtIndexStatus) -> Bool {
        switch self {
        case .start: status.enabled
        case .pause: !status.enabled
        case .clear: !status.enabled && status.count == 0
        }
    }
}

private struct DhtIndexActivity: View {
    let status: DhtIndexStatus

    private struct MetricStyle: LabeledContentStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline) {
                configuration.label.foregroundStyle(.secondary)
                Spacer(minLength: 8)
                configuration.content.multilineTextAlignment(.trailing)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("DHT Activity").font(.headline)
            if let nodes4 = status.nodes4, let nodes6 = status.nodes6 {
                LabeledContent("Routing table", value: "\(nodes4.formatted()) IPv4 · \(nodes6.formatted()) IPv6")
            } else {
                LabeledContent("Routing table", value: status.nodes.formatted())
            }
            if let contacts = status.recentContacts {
                LabeledContent("Contacts in 15 min", value: contacts.formatted())
                Text("The routing table keeps a subset of nodes. Contacts include up to 4,096 distinct endpoints that replied in the last 15 minutes.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if let sampling = status.sampling {
                LabeledContent("BEP 51 replies", value: sampling)
                    .help("Valid sample replies out of completed requests in this DHT session. A reply can be empty.")
            }
            LabeledContent("Hashes sampled", value: status.sampled.formatted())
            LabeledContent("Checking metadata", value: status.resolving.formatted())
            LabeledContent("Waiting to check", value: status.queued.formatted())
            LabeledContent("Verified in index", value: status.count.formatted())
        }
        .labeledContentStyle(MetricStyle()).monospacedDigit()
        .frame(width: 308).fixedSize(horizontal: false, vertical: true).padding()
    }
}

/// Keep the tracked native menu independent of progress and query refreshes.
private struct DhtIndexOptions: View, Equatable {
    let canClear: Bool
    @Binding var clearing: Bool
    @CatalogState private var explaining = false

    nonisolated static func == (left: Self, right: Self) -> Bool { left.canClear == right.canClear }

    var body: some View {
        Menu {
            Button("How DHT Search Works") { explaining = true }
            Divider()
            Button("Clear Index…", role: .destructive) { clearing = true }
                .disabled(!canClear)
        } label: { Label("Index options", systemImage: "ellipsis.circle") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
        .help("DHT index options")
        .popover(isPresented: $explaining) {
            VStack(alignment: .leading, spacing: 8) {
                Text("DHT Index").font(.headline)
                Text("This Mac asks DHT nodes for a sample of public swarms. It contacts peers to verify names and sizes. Peers can see your network address.")
                Text("Your searches stay local. The catalog holds up to 50,000 titles and grows over time. Some swarms have no reachable metadata source.")
                Text("Indexing stays on until paused. Review a result to choose files and a destination before downloading.")
            }.frame(width: 310).fixedSize(horizontal: false, vertical: true).padding()
        }
    }
}

/// Separate commands from refreshes so a delayed result can never undo a
/// user action. A closed panel stops polling. The index lives on the worker.
struct DhtSearchPane: View {
    private enum Order: String, CaseIterable {
        case ranked = "Relevance", recent = "Newest Indexed", size = "Largest First", title = "Name"
    }
    let store: GUIStore
    let review: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var resultsFocused: Bool
    // Busy changes on every poll. Observe errors and changed snapshots only.
    @CatalogState private var read = ConnectionSession()
    @CatalogState private var readIssue = ""
    @StateObject private var command = ConnectionSession()
    @CatalogState private var attempted: DhtIndexChange?
    @CatalogState private var query = ""
    @CatalogState private var lastQuery: String?
    @CatalogState private var status = DhtIndexStatus()
    @CatalogState private var hits: [DhtSearchHit] = []
    @CatalogState private var selection: String?
    @CatalogState private var order = Order.ranked
    @CatalogState private var clearing = false
    @CatalogState private var activity = false

    private struct RefreshKey: Equatable {
        let term: String
        let enabled: Bool
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var current: DhtSearchHit? {
        guard lastQuery == term else { return nil }
        return hits.first { $0.id == selection }
    }
    private var visible: [DhtSearchHit] {
        switch order {
        case .ranked: return hits
        case .recent: return hits.sorted { $0.indexed > $1.indexed }
        case .size: return hits.sorted { $0.size > $1.size }
        case .title: return hits.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                TorrentQueryField(prompt: "Indexed name or info hash", text: $query,
                                  submit: { refresh(force: true) }) {
                    guard lastQuery == term, !hits.isEmpty else { return false }
                    resultsFocused = true
                    return true
                }
                Picker("Sort results by", selection: $order) {
                    ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
            }
            indexControls
            if hits.isEmpty || lastQuery != term {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                results
            }
            Divider()
            footer
        }
        .task(id: RefreshKey(term: term, enabled: status.enabled)) {
            if lastQuery != term {
                // Typing can supersede the very first lookup. Release its read
                // slot now instead of waiting for the next polling interval.
                read.cancel()
                if lastQuery != nil || !term.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(210)) } catch { return }
                }
            }
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(for: .seconds(status.enabled ? 3 : 15)) } catch { return }
            }
        }
        .onReceive(read.$error.removeDuplicates()) { issue in
            if issue != readIssue { readIssue = issue }
        }
        .onDisappear { read.cancel(); command.cancel() }
        .alert("Clear the DHT index?", isPresented: $clearing) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Index", role: .destructive) { change(.clear) }
        } message: {
            Text("This pauses indexing and removes local search results. Your library and downloaded files stay in place.")
        }
    }

    private var indexControls: some View {
        HStack(spacing: 10) {
            Image(systemName: "network")
                .font(.title2).foregroundStyle(status.running ? Color.accentColor : .secondary)
                .frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(status.title).fontWeight(.semibold)
                    Text("·  \(status.count.formatted()) verified").foregroundStyle(.secondary)
                        .monospacedDigit()
                    if status.running {
                        Button("DHT Activity", systemImage: "info.circle") { activity.toggle() }
                            .buttonStyle(.borderless).labelStyle(.iconOnly)
                            .help("Show routes, recent contacts and sampling progress")
                            .popover(isPresented: $activity) { DhtIndexActivity(status: status) }
                    }
                }
                if status.unavailable.isEmpty {
                    Text(status.detail).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(2).help(status.detail)
                } else {
                    TorrentDiscoveryIssue(message: status.unavailable)
                }
            }
            .accessibilityElement(children: .contain)
            Spacer(minLength: 4)
            if command.busy { ProgressView().controlSize(.small).accessibilityLabel("Updating DHT index") }
            Button(status.enabled ? "Pause" : status.count == 0 ? "Start Indexing" : "Resume Indexing") {
                change(status.enabled ? .pause : .start)
            }
            .disabled(command.busy || lastQuery == nil || (!status.enabled && !status.unavailable.isEmpty))
            .help("Index public swarm metadata while the app is running. Your peers can see your network address.")
            DhtIndexOptions(canClear: !command.busy && (status.count > 0 || status.enabled),
                            clearing: $clearing).equatable()
        }
    }

    @ViewBuilder private var empty: some View {
        if term.utf8.count > 512 {
            ContentUnavailableView("Enter a Shorter Search", systemImage: "magnifyingglass")
        } else if lastQuery != term {
            if readIssue.isEmpty { ProgressView("Searching the local index…") }
            else { ContentUnavailableView("Index Unavailable", systemImage: "externaldrive.badge.exclamationmark") }
        } else if status.count == 0 {
            ContentUnavailableView {
                Label(status.enabled ? "Waiting for Verified Metadata" : "Build Your DHT Index",
                      systemImage: "circle.hexagongrid")
            } description: {
                Text(status.enabled
                     ? "Titles appear as peers share their metadata. You can close this window while the index grows."
                     : "Start indexing to discover public torrents. Peers can see your network address. Search terms stay local. No files download until you choose a result.")
            }
        } else {
            ContentUnavailableView.search(text: term)
        }
    }

    private var results: some View {
        List(visible, selection: $selection) { hit in
            TorrentSearchRow(icon: hit.files == 1 ? "doc" : "folder", title: hit.name,
                             detail: hit.description, indexed: hit.indexed)
                .tag(hit.id)
                .help(hit.name + "\n" + hit.id + "\nIndexed " +
                      hit.indexed.formatted(date: .abbreviated, time: .shortened))
        }
        .listStyle(.bordered)
        .focused($resultsFocused)
        .accessibilityLabel("Verified DHT results")
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first {
                Button("Review & Add…") { open(id) }.disabled(command.busy)
            }
        } primaryAction: { ids in
            if let id = ids.first { open(id) }
        }
        .onKeyPress(.return) {
            if let selection { open(selection) }
            return .handled
        }
    }

    private func open(_ id: String) {
        guard !command.busy, lastQuery == term, let hit = hits.first(where: { $0.id == id }) else { return }
        review(hit.magnet)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !command.error.isEmpty || !readIssue.isEmpty {
                TorrentDiscoveryIssue(message: command.error.isEmpty ? readIssue : command.error)
                if let attempted, !command.error.isEmpty {
                    Button(attempted.retryTitle) {
                        if attempted == .clear { clearing = true }
                        else { change(attempted) }
                    }
                    .disabled(command.busy || (attempted == .start && !status.unavailable.isEmpty))
                } else {
                    Button("Retry") { refresh(force: true) }
                        .disabled(command.busy || term.utf8.count > 512)
                }
            } else if lastQuery == term {
                Text(hits.count == 100 ? "Showing the first 100" :
                        (hits.count == 1 ? "1 result" : "\(hits.count) results"))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 4)
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Review & Add…") { if let selection { open(selection) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(command.busy || current == nil)
        }
    }

    private func change(_ operation: DhtIndexChange) {
        guard !command.busy else { return }
        read.cancel()
        attempted = operation
        command.request(store, operation.rawValue) { fields in
            attempted = nil
            status = DhtIndexStatus(fields)
            if operation == .clear { selection = nil; hits = [] }
            refresh(force: true)
        }
    }

    private func refresh(force: Bool = false) {
        guard !command.busy, term.utf8.count <= 512 else { return }
        let needle = term
        if force { read.cancel() }
        guard !read.busy else { return }
        let previous = lastQuery == needle && !force ? status.revision : ""
        read.request(store, "index-search", data: ["query": needle, "revision": previous]) { fields in
            guard needle == term else { return }
            let next = DhtIndexStatus(fields)
            if !command.error.isEmpty, attempted?.isApplied(to: next) == true {
                attempted = nil
                command.error = ""
            }
            if status != next { status = next }
            if let rows = fields["results"] as? [[String: Any]] {
                let updated = rows.compactMap(DhtSearchHit.init)
                if hits != updated { hits = updated }
                if lastQuery != needle || !hits.contains(where: { $0.id == selection }) {
                    selection = hits.first?.id
                }
            }
            if lastQuery != needle { lastQuery = needle }
        }
    }
}
