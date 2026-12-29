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
    let estimate: DiscoveryEstimate
    let matchingFile: String
    let pathsTruncated: Bool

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
        estimate = DiscoveryEstimate(row["estimate"] as? [String: Any] ?? [:])
        matchingFile = row["matchingFile"] as? String ?? ""
        pathsTruncated = row["pathsTruncated"] as? Bool ?? false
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

struct DhtQuery: Equatable {
    let term: String
    let order: String
    let files: Bool
}

/// Catalog replies can contain 100 long names, file paths and estimates.
/// Decode on a serial queue and move only typed results to the main actor.
/// A pending response is retired on cancellation, including after decoding.
@MainActor
final class DhtCatalogReader<Value: Sendable>: ObservableObject {
    struct Reply: Sendable {
        let value: Value?
        let issue: String
    }

    @Published private(set) var error = ""
    private let queue = DispatchQueue(label: "Swell.Discovery", qos: .utility)
    private let send: @MainActor (GUIStore, String) -> Void
    private var active = ""
    private var subscription: AnyCancellable?
    private var timer: Task<Void, Never>?
    var busy: Bool { !active.isEmpty }

    init(send: @escaping @MainActor (GUIStore, String) -> Void = { $0.send(.connectionCommand(request: $1)) }) {
        self.send = send
    }

    func cancel() {
        active = ""
        subscription = nil
        timer?.cancel()
        timer = nil
        if !error.isEmpty { error = "" }
    }

    nonisolated static func parse(_ packet: Data, token: String,
                                  transform: @Sendable ([String: Any]) -> Value) -> Reply? {
        guard !token.isEmpty, packet.range(of: Data(token.utf8)) != nil,
              let reply = ConnectionSession.reply(in: packet, token: token) else { return nil }
        let issue = reply["error"] as? String ?? "Couldn’t read the index reply."
        guard issue.isEmpty, let fields = reply["data"] as? [String: Any] else {
            return Reply(value: nil, issue: issue.isEmpty ? "Couldn’t read the index reply." : issue)
        }
        return Reply(value: transform(fields), issue: "")
    }

    func request(_ store: GUIStore, data: [String: Any],
                 transform: @escaping @Sendable ([String: Any]) -> Value,
                 success: @escaping @MainActor (Value) -> Void) {
        guard !busy, SwellStoreLifetime.active(store) else { return }
        let token = UUID().uuidString
        guard let payload = try? ConnectionSession.encode(token: token, operation: "index-search",
                                                         id: -1, data: data) else {
            error = "Check your search term and try again."
            return
        }
        active = token
        if !error.isEmpty { error = "" }
        subscription = store.connectionRepliesEvents.receive(on: queue)
            .compactMap { @Sendable in Self.parse($0, token: token, transform: transform) }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak store] reply in
                guard let self, self.active == token else { return }
                self.cancel()
                guard let store, SwellStoreLifetime.active(store) else { return }
                if let value = reply.value { success(value) }
                else { self.error = reply.issue }
            }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, self.active == token else { return }
            self.cancel()
            self.error = "The index hasn’t replied. Try again."
        }
        send(store, payload)
    }
}

struct DhtSearchResponse: Sendable {
    let status: DhtIndexStatus
    let hits: [DhtSearchHit]?
    let groups: [DiscoveryGroup<DhtSearchHit>]

    init(_ fields: [String: Any]) {
        status = DhtIndexStatus(fields)
        var unique = Set<String>()
        hits = (fields["results"] as? [[String: Any]])?.compactMap(DhtSearchHit.init)
            .filter { unique.insert($0.id).inserted }
        groups = hits.map { DiscoveryGroup.grouped($0, title: \.name, size: { $0.size }) } ?? []
    }
}

/// Keep displayed rows and the revision that produced them together.
/// A selection follows its verified hash through reordering. When it drops
/// out of a live page, never silently select a different swarm for Review.
struct DhtSearchPage: Equatable {
    private(set) var query: DhtQuery?
    private(set) var hits: [DhtSearchHit] = []
    private(set) var groups: [DiscoveryGroup<DhtSearchHit>] = []
    private(set) var revision = ""
    var selection: String?

    func selected(for current: DhtQuery) -> DhtSearchHit? {
        guard query == current, let selection else { return nil }
        return hits.first { $0.id == selection }
    }

    mutating func apply(_ response: DhtSearchResponse, requested: DhtQuery, current: DhtQuery) -> Bool {
        guard requested == current else { return false }
        let next = response.status.revision
        if let updated = response.hits {
            if query?.term != requested.term || query?.files != requested.files || hits.isEmpty {
                selection = updated.first?.id
            } else if !updated.contains(where: { $0.id == selection }) {
                selection = nil
            }
            hits = updated
            groups = response.groups
        } else if query != requested || next.isEmpty || next != revision {
            // A status-only reply may refresh an identical page only.
            return false
        }
        query = requested
        revision = next
        return true
    }
}

struct DhtIndexStatus: Equatable {
    var enabled = false
    var running = false
    var count = 0
    var sampled = 0
    var pending = 0
    var resolving = 0
    var admitted = 0
    var metadataAttempts = 0
    var metadataVerified = 0
    var addedToday = 0
    var addedWeek = 0
    var checks = 0
    var estimates = 0
    var contactsOnly = 0
    var checksPerMinute = 0
    var canCheck = false
    var checking = ""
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
        admitted = fields["admitted"] as? Int ?? 0
        metadataAttempts = fields["metadataAttempts"] as? Int ?? 0
        metadataVerified = fields["metadataVerified"] as? Int ?? 0
        addedToday = fields["addedToday"] as? Int ?? 0
        addedWeek = fields["addedWeek"] as? Int ?? 0
        checks = fields["checks"] as? Int ?? 0
        estimates = fields["estimates"] as? Int ?? 0
        contactsOnly = fields["contactsOnly"] as? Int ?? 0
        checksPerMinute = fields["checksPerMinute"] as? Int ?? 0
        canCheck = fields["canCheck"] as? Bool ?? false
        checking = fields["checking"] as? String ?? ""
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

    var success: String {
        guard metadataAttempts > 0 else { return "No completed checks" }
        let fraction = Double(metadataVerified) / Double(metadataAttempts)
        return "\(metadataVerified.formatted()) of \(metadataAttempts.formatted()) · \(fraction.formatted(.percent.precision(.fractionLength(0))))"
    }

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

struct DhtCheckBudget: View {
    @Binding var rate: Int

    var body: some View {
        Picker("Background checks", selection: $rate) {
            Text("Off").tag(0)
            Text("1 per minute").tag(1)
            Text("4 per minute").tag(4)
            Text("12 per minute").tag(12)
        }
    }
}

private struct DhtIndexActivity: View {
    let status: DhtIndexStatus
    let busy: Bool
    let updateBudget: (Int) -> Void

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
        VStack(alignment: .leading, spacing: 8) {
            Text("DHT Activity").font(.headline)
            if let nodes4 = status.nodes4, let nodes6 = status.nodes6 {
                LabeledContent("Routing table", value: "\(nodes4.formatted()) IPv4 · \(nodes6.formatted()) IPv6")
            } else {
                LabeledContent("Routing table", value: status.nodes.formatted())
            }
            if let contacts = status.recentContacts {
                LabeledContent("Contacts in 15 min", value: contacts.formatted())
                Text("Swell counts up to 4,096 distinct endpoints that replied. Only some join the routing table.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if let sampling = status.sampling {
                LabeledContent("BEP 51 replies", value: sampling)
                    .help("Valid sample replies out of completed requests in this DHT session. A reply can be empty.")
            }
            LabeledContent("Hashes sampled", value: status.sampled.formatted())
            LabeledContent("Queued for discovery", value: status.admitted.formatted())
                .help("Hashes admitted to the queue this session after excluding known and pending results.")
            LabeledContent("Checking metadata", value: status.resolving.formatted())
            LabeledContent("Waiting to check", value: status.queued.formatted())
            LabeledContent("Metadata verified", value: status.success)
                .help("Verified public descriptions out of completed metadata attempts this session.")
            Divider()
            LabeledContent("Verified in index", value: status.count.formatted())
            LabeledContent("Added in 24 hours", value: status.addedToday.formatted())
            LabeledContent("Added in 7 days", value: status.addedWeek.formatted())
            Divider()
            Text("Swarm Availability").font(.headline)
            LabeledContent("Seed estimates", value: "\(status.estimates.formatted()) of \(status.checks.formatted()) checks")
            LabeledContent("Contacts only", value: status.contactsOnly.formatted())
            DhtCheckBudget(rate: Binding(get: { status.checksPerMinute }, set: { updateBudget($0) }))
            .disabled(busy || (!status.canCheck && status.checksPerMinute == 0))
            Text("When indexing is on, Swell can ask DHT nodes about public results with missing or hour-old estimates. Nodes see your address and the requested hashes. Recent searches get priority. Checks pause during downloads.")
                .font(.callout).foregroundStyle(.secondary)
            if !status.canCheck {
                Text("Availability checks require active indexing and DHT scrapes in Settings.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .labeledContentStyle(MetricStyle()).monospacedDigit()
        .frame(width: 350).fixedSize(horizontal: false, vertical: true).padding()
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
                Text("New entries include up to 4 KiB of file paths each. Older or very large torrents can have incomplete file lists. Review a result for the full list.")
                Text("DHT availability is an estimate. Downloadability favors recent counts with more seeds relative to demand.")
                Text("Indexing stays on until paused. Review a result to choose files and a destination before downloading.")
            }
            .frame(width: 310).fixedSize(horizontal: false, vertical: true).padding()
            .neutralInitialFocus()
        }
    }
}

/// Separate commands from refreshes so a delayed result can never undo a
/// user action. A closed panel stops polling. The index lives on the worker.
struct DhtSearchPane: View {
    private enum Order: String, CaseIterable {
        case ranked, availability, downloadability, size, recent, checked, title

        var label: String {
            switch self {
            case .ranked: "Relevance"
            case .availability: "Most Seeds"
            case .downloadability: "Downloadability"
            case .size: "Largest First"
            case .recent: "Newest Indexed"
            case .checked: "Latest Estimate"
            case .title: "Name"
            }
        }
    }
    let store: GUIStore
    @Binding var query: String
    @Binding var includeFiles: Bool
    @Binding var grouped: Bool
    let isVisible: () -> Bool
    let review: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var resultsFocused: Bool
    // Busy changes on every poll. Observe errors and changed snapshots only.
    @StateObject var read = DhtCatalogReader<DhtSearchResponse>()
    @StateObject private var command = ConnectionSession()
    @CatalogState private var attempted: DhtIndexChange?
    @CatalogState private var page = DhtSearchPage()
    @CatalogState private var manualCheck: String?
    @CatalogState private var status = DhtIndexStatus()
    @CatalogState private var order = Order.ranked
    @CatalogState private var clearing = false
    @CatalogState private var activity = false

    private struct RefreshKey: Equatable {
        let search: DhtQuery
        let enabled: Bool
        let visible: Bool
    }

    private var searchKey: DhtQuery {
        DhtQuery(term: term, order: order.rawValue, files: includeFiles)
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hits: [DhtSearchHit] { page.hits }
    private var readIssue: String { read.error }
    private var lastQuery: DhtQuery? { page.query }
    private var current: DhtSearchHit? { page.selected(for: searchKey) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                TorrentQueryField(prompt: includeFiles ? "Name, info hash or file" : "Indexed name or info hash", text: $query,
                                  takesFocus: true, submit: { refresh(force: true) }) {
                    guard lastQuery == searchKey, !hits.isEmpty else { return false }
                    resultsFocused = true
                    return true
                }
                Toggle("Include files", isOn: $includeFiles)
                    .help("Search up to 4 KiB of paths from newly indexed torrents. Older entries may have only titles.")
                DiscoveryGroupingToggle(grouped: $grouped)
                Picker("Sort results by", selection: $order) {
                    ForEach(Order.allCases, id: \.self) { Text($0.label).tag($0) }
                }.labelsHidden().fixedSize()
                .help("Availability and downloadability use DHT estimates from the last hour.")
            }
            indexControls
            if hits.isEmpty || lastQuery != searchKey {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                results
            }
            Divider()
            footer
        }
        .task(id: RefreshKey(search: searchKey, enabled: status.enabled, visible: isVisible())) {
            // Going A → B → A still has to retire B's in-flight read even
            // if A's last page is already on screen.
            guard !Task.isCancelled else { return }
            read.cancel()
            guard isVisible(), term.utf8.count <= 512 else { return }
            if lastQuery != searchKey && (lastQuery != nil || !term.isEmpty) {
                do { try await Task.sleep(for: .milliseconds(210)) } catch { return }
            }
            while !Task.isCancelled && isVisible() && SwellStoreLifetime.active(store) {
                refresh()
                do { try await Task.sleep(for: .seconds(status.enabled ? 3 : 15)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .swellStoreClosing)) { note in
            if note.object as? GUIStore === store {
                read.cancel()
                command.cancel()
            }
        }
        .onDisappear { read.cancel(); command.cancel() }
        .alert("Clear the DHT index?", isPresented: $clearing) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Index", role: .destructive) { change(.clear) }
        } message: {
            Text("This pauses indexing and removes local search results and unread DHT alerts. Your library and downloaded files stay in place.")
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
                    Button("Activity", systemImage: "info.circle") { activity.toggle() }
                        .buttonStyle(.borderless)
                        .help("View DHT discovery, growth and the background check budget")
                        .popover(isPresented: $activity) {
                            DhtIndexActivity(status: status, busy: command.busy, updateBudget: budget)
                                .neutralInitialFocus()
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
        } else if lastQuery != searchKey {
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
            ContentUnavailableView.search
        }
    }

    private var results: some View {
        List(selection: $page.selection) {
            if grouped {
                DiscoveryRows(groups: page.groups) { hit in resultRow(hit) }
            } else {
                ForEach(hits) { hit in resultRow(hit).tag(hit.id) }
            }
        }
        .listStyle(.bordered)
        .focused($resultsFocused)
        .accessibilityLabel("Verified DHT results")
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first {
                Button("Review & Add…") { open(id) }.disabled(command.busy)
                Button("Check Availability") { check(id) }.disabled(!canCheck)
            }
        } primaryAction: { ids in
            if let id = ids.first { open(id) }
        }
        .onKeyPress(.return) {
            if let current { open(current.id) }
            return .handled
        }
    }

    private func resultRow(_ hit: DhtSearchHit) -> some View {
        let working = status.checking == hit.id || (command.busy && manualCheck == hit.id)
        return TorrentSearchRow(icon: hit.files == 1 ? "doc" : "folder", title: hit.name,
                                detail: hit.description, indexed: hit.indexed,
                                availability: working ? "Checking…" : hit.estimate.summary(),
                                matchingFile: hit.matchingFile)
            .help(details(hit))
    }

    private func open(_ id: String) {
        guard isVisible(), SwellStoreLifetime.active(store), !command.busy, lastQuery == searchKey,
              let hit = hits.first(where: { $0.id == id }) else { return }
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
            } else if lastQuery == searchKey {
                Text(hits.count == 100 ? "Showing the first 100" :
                        (hits.count == 1 ? "1 result" : "\(hits.count) results"))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 4)
            if let current, command.error.isEmpty && readIssue.isEmpty {
                Button("Check Availability") { check(current.id) }
                    .disabled(!canCheck)
                    .help(status.canCheck ? "Ask DHT nodes for this public swarm’s estimated seed and peer counts." :
                        "Enable indexing and DHT scrapes to check availability.")
            }
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Review & Add…") { if let current { open(current.id) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(command.busy || current == nil)
        }
    }

    private func details(_ hit: DhtSearchHit) -> String {
        var lines = [hit.name, hit.id, "Indexed " + hit.indexed.formatted(date: .abbreviated, time: .shortened)]
        if !hit.matchingFile.isEmpty { lines.append(hit.matchingFile) }
        if hit.pathsTruncated { lines.append("Only part of this file list is indexed.") }
        lines.append(hit.estimate.explanation)
        return lines.joined(separator: "\n")
    }

    private var canCheck: Bool { status.canCheck && status.checking.isEmpty && !command.busy }

    private func check(_ id: String) {
        guard isVisible(), SwellStoreLifetime.active(store), canCheck, lastQuery == searchKey,
              hits.contains(where: { $0.id == id }) else { return }
        read.cancel()
        attempted = nil
        manualCheck = id
        command.request(store, "index-check", data: ["hash": id]) { fields in
            manualCheck = nil
            status = DhtIndexStatus(fields)
            refresh(force: true)
        }
    }

    private func budget(_ rate: Int) {
        guard isVisible(), SwellStoreLifetime.active(store), !command.busy else { return }
        read.cancel()
        attempted = nil
        manualCheck = nil
        command.request(store, "index-budget", data: ["checksPerMinute": rate]) { fields in
            status = DhtIndexStatus(fields)
            refresh(force: true)
        }
    }

    private func change(_ operation: DhtIndexChange) {
        guard isVisible(), SwellStoreLifetime.active(store), !command.busy else { return }
        read.cancel()
        attempted = operation
        manualCheck = nil
        // Retire pending saved reads immediately. The user can close this
        // sheet before the worker finishes deleting its on-disk catalog.
        if operation == .clear { DiscoverySearches.shared.clearIndexHistory() }
        command.request(store, operation.rawValue) { fields in
            attempted = nil
            status = DhtIndexStatus(fields)
            if operation == .clear { page = DhtSearchPage() }
            refresh(force: true)
        }
    }

    private func refresh(force: Bool = false) {
        guard isVisible(), SwellStoreLifetime.active(store), !command.busy, term.utf8.count <= 512 else { return }
        let needle = searchKey
        if force {
            read.cancel()
            if attempted == nil { command.error = "" }
        }
        guard !read.busy else { return }
        let previous = lastQuery == needle && !force ? page.revision : ""
        read.request(store, data: [
            "query": needle.term, "revision": previous, "includeFiles": needle.files,
            "order": needle.order, "prioritize": true
        ], transform: { DhtSearchResponse($0) }) { response in
            guard isVisible() else { return }
            var updated = page
            guard updated.apply(response, requested: needle, current: searchKey) else { return }
            if response.hits != nil { page = updated }
            let next = response.status
            if !command.error.isEmpty, attempted?.isApplied(to: next) == true {
                attempted = nil
                command.error = ""
            }
            if status != next { status = next }
        }
    }
}
