import Combine
import SwiftUI

/// A provider URL can carry credentials, and a folder can be on a private
/// volume. Bookmarks persist neither. Restoring one only fills in the form.
enum DiscoverySource: Hashable, Codable, Sendable {
    case dht, library, folder, provider, feed(UUID)

    var localAlerts: Bool { self == .dht || self == .library }

    var label: String {
        switch self {
        case .dht: "DHT Index"
        case .library: "Library"
        case .folder: "Torrent Folder"
        case .provider: "HTTPS Provider"
        case .feed: "Feed"
        }
    }
}

/// A library query depends on identity and searchable fields, never on a
/// transfer's current rate, progress or peer counters. Keep just the last
/// bridge snapshot, shared across every alert, while somebody is watching.
@MainActor
final class DiscoveryLibraryChanges: ObservableObject {
    @Published private(set) var version: UInt64 = 0
    @Published private(set) var detailVersion: UInt64 = 0
    private var previous: [Torrent] = []
    private weak var store: GUIStore?
    private var updates: AnyCancellable?
    private let includeDetails: Bool
    private var onChange: (() -> Void)?

    init(includeDetails: Bool = false) { self.includeDetails = includeDetails }

    func watch(_ store: GUIStore, onChange: (() -> Void)? = nil) {
        guard self.store !== store, SwellStoreLifetime.active(store) else { return }
        stop()
        self.store = store
        self.onChange = onChange
        previous = store.state.torrents
        updates = store.$state.map(\.torrents).sink { [weak self] in self?.receive($0) }
    }

    func stop() {
        updates = nil
        store = nil
        onChange = nil
        previous = []
    }

    func summary(_ match: TorrentSearch.Match) -> String { match.summary(in: previous) }

    func receive(_ rows: [Torrent]) {
        guard !LibraryIndex.sharesStorage(previous, rows) else { return }
        // Never traverse a full replacement on the main actor. Skipped
        // frames, reorders and bulk edits conservatively schedule a read.
        let changed = LibraryRowTransition.changedOffsets(from: previous, to: rows)
        var redraw = false
        let refresh = changed.map { offsets in
            offsets.count > 1024 || offsets.contains { i in
                let old = previous[i], new = rows[i]
                if includeDetails && (old.state != new.state || old.totalSize != new.totalSize) { redraw = true }
                return old.id != new.id || old.infoHash != new.infoHash || old.addedDate != new.addedDate ||
                    old.name != new.name || old.tags != new.tags || old.trackerHosts != new.trackerHosts
            }
        } ?? true
        previous = rows
        if refresh {
            version &+= 1
            onChange?()
        } else if redraw {
            detailVersion &+= 1
        }
    }
}

/// Alert membership is independent of the display limit and ranking. Do
/// both the scan and the set difference off the main actor. The first
/// snapshot establishes a baseline without notifying about old transfers.
struct DiscoveryLibraryMatches: Sendable {
    let identities: Set<LibraryTransferIdentity>
    let added: Int

    static func find(_ rows: [Torrent], query: String, previous: Set<LibraryTransferIdentity>?) -> Self? {
        let search = TorrentSearch.LibraryQuery(query)
        var current = Set<LibraryTransferIdentity>()
        var added = 0
        for row in rows {
            guard !Task.isCancelled else { return nil }
            guard search.wordRank(row) != nil else { continue }
            let key = LibraryTransferIdentity(row)
            if current.insert(key).inserted, let previous, !previous.contains(key) { added += 1 }
        }
        return Self(identities: current, added: added)
    }
}

struct DiscoveryBookmark: Codable, Equatable, Identifiable {
    let id: UUID
    let query: String
    let source: DiscoverySource
    let includeFiles: Bool
    var notify = false
    var since = 0
    var seen: [String] = []
    var unread = 0

    init?(_ term: String, source: DiscoverySource, includeFiles: Bool = false) {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.utf8.count <= 512,
              term.rangeOfCharacter(from: .controlCharacters) == nil,
              !["://", "magnet:?", "passkey=", "apikey=", "token=", "password="].contains(where: {
                  term.localizedCaseInsensitiveContains($0)
              }) else { return nil }
        if source == .dht, term.split(whereSeparator: \.isWhitespace).count > 8 { return nil }
        id = UUID()
        query = term
        self.source = source
        self.includeFiles = source == .dht && includeFiles
    }

    func sameSearch(_ other: Self) -> Bool {
        source == other.source && includeFiles == other.includeFiles &&
            query.caseInsensitiveCompare(other.query) == .orderedSame
    }

    mutating func setNotifications(_ enabled: Bool, now: Date) {
        notify = source.localAlerts && enabled
        // Do not notify about pre-existing matches when first enabled.
        since = notify && source == .dht ? Int(now.timeIntervalSince1970) + 1 : 0
        seen = []
        unread = 0
    }

    /// Keep a cursor at the newest second. Store only a digest for each
    /// match in that second, never its magnet, info hash, title or path.
    mutating func receive(_ results: [DhtSearchHit]) -> Int {
        guard notify, source == .dht, since > 0 else { return 0 }
        func token(_ row: DhtSearchHit) -> String { SourceScan.key(Data(row.id.utf8)) }
        var unique = Set<String>()
        let fresh = results.filter {
            guard let time = Int(exactly: $0.indexed.timeIntervalSince1970),
                  unique.insert($0.id).inserted else { return false }
            return time > since || (time == since && !seen.contains(token($0)))
        }
        guard let newest = fresh.map(\.indexed).max() else { return 0 }
        let next = Int(newest.timeIntervalSince1970)
        if next > since { seen = [] }
        since = next
        seen += fresh.lazy.filter { $0.indexed == newest }.map(token)
        seen = Array(seen.suffix(100))
        unread = min(999, unread + fresh.count)
        return fresh.count
    }
}

/// Compute the cursor and digests away from the UI. Never replace the
/// current unread count with an older one if the user just marked it read.
struct DiscoveryIndexMatches: Sendable {
    let since: Int
    let seen: [String]
    let added: Int
    let revision: String

    init(_ rows: [DhtSearchHit], search: DiscoveryBookmark, revision: String = "") {
        var next = search
        added = next.receive(rows)
        since = next.since
        seen = next.seen
        self.revision = next.since == search.since ? revision : ""
    }
}

/// One local query per interval across all saved searches. A check cannot
/// enable indexing, prioritize a DHT lookup, scan a folder or fetch a feed.
@MainActor
final class DiscoverySearches: ObservableObject {
    struct Probe {
        let search: DiscoveryBookmark
        let epoch: UUID
        let version: UInt64
        let revision: String
    }

    static let shared = DiscoverySearches()
    static let limit = 24
    static let key = "SwellSavedSearches"
    @Published private(set) var saved: [DiscoveryBookmark] = []
    @Published private(set) var requested = false
    private let library = DiscoveryLibraryChanges()
    private var libraryIDs: [UUID: Set<LibraryTransferIdentity>] = [:]
    private var checked: [UUID: UInt64] = [:]
    private var revisions: [UUID: String] = [:]
    private var libraryJob: Task<DiscoveryLibraryMatches?, Never>?
    private var cursor = 0
    private var epoch = UUID()
    private let preferences: UserDefaults
    private let sendAlert: (Int) -> Void
    private weak var store: GUIStore?
    private let session = DhtCatalogReader<DiscoveryIndexMatches>()
    private var timer: Task<Void, Never>?

    init(preferences: UserDefaults = .standard, sendAlert: @escaping (Int) -> Void = { count in
        TorrentDesktop.shared.notify(title: "New saved search results",
            body: count == 1 ? "One new match in Swell." : "\(count.formatted()) new matches in Swell.",
            savedSearches: true)
    }) {
        self.preferences = preferences
        self.sendAlert = sendAlert
        guard let data = preferences.data(forKey: Self.key), data.count <= 256 * 1024,
              let rows = try? JSONDecoder().decode([DiscoveryBookmark].self, from: data) else { return }
        var unique = Set<UUID>()
        for row in rows.prefix(Self.limit) where unique.insert(row.id).inserted {
            guard DiscoveryBookmark(row.query, source: row.source, includeFiles: row.includeFiles) != nil,
                  row.seen.count <= 100, row.seen.allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }),
                  row.since >= 0, (0...999).contains(row.unread), !row.notify || row.source.localAlerts else { continue }
            saved.append(row)
        }
    }

    func showSaved() { requested = true }
    func didShow() { requested = false }

    func start(_ store: GUIStore) {
        guard SwellStoreLifetime.active(store) else { return }
        if self.store !== store {
            invalidate()
            self.store = store
            libraryIDs.removeAll()
            checked.removeAll()
            revisions.removeAll()
        }
        schedule()
    }

    func stop(_ store: GUIStore) {
        guard self.store === store else { return }
        invalidate()
        self.store = nil
        timer?.cancel()
        timer = nil
        requested = false
        library.stop()
        libraryIDs.removeAll()
        checked.removeAll()
        revisions.removeAll()
    }

    func add(_ row: DiscoveryBookmark) {
        guard saved.count < Self.limit, !saved.contains(where: { $0.sameSearch(row) }) else { return }
        saved.insert(row, at: 0)
        persist()
    }

    func remove(_ id: UUID) {
        invalidate()
        saved.removeAll { $0.id == id }
        libraryIDs.removeValue(forKey: id)
        checked.removeValue(forKey: id)
        revisions.removeValue(forKey: id)
        persist()
    }

    func setNotifications(_ enabled: Bool, for id: UUID, now: Date = Date()) {
        guard let i = saved.firstIndex(where: { $0.id == id }) else { return }
        invalidate()
        saved[i].setNotifications(enabled, now: now)
        libraryIDs.removeValue(forKey: id)
        checked.removeValue(forKey: id)
        revisions.removeValue(forKey: id)
        persist()
    }

    func markRead(_ id: UUID) {
        guard let i = saved.firstIndex(where: { $0.id == id }), saved[i].unread > 0 else { return }
        saved[i].unread = 0
        persist()
    }

    func clearIndexHistory(now: Date = Date()) {
        invalidate()
        revisions.removeAll()
        for i in saved.indices where saved[i].source == .dht && saved[i].notify {
            saved[i].setNotifications(true, now: now)
        }
        persist()
    }

    private func invalidate() {
        // A disabled and then re-enabled search can have the same ID and
        // cursor as an old request. Retire DHT and detached library reads.
        epoch = UUID()
        session.cancel()
        libraryJob?.cancel()
        libraryJob = nil
    }

    private func persist() {
        if saved.isEmpty { preferences.removeObject(forKey: Self.key) }
        else if let data = try? JSONEncoder().encode(saved) { preferences.set(data, forKey: Self.key) }
        schedule()
    }

    private func schedule() {
        if let store, saved.contains(where: { $0.notify && $0.source == .library }) {
            library.watch(store) { [weak self] in self?.libraryJob?.cancel() }
        } else {
            library.stop()
        }
        guard store != nil, saved.contains(where: \.notify) else {
            timer?.cancel()
            timer = nil
            session.cancel()
            return
        }
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.store != nil else { self?.timer = nil; return }
                await self?.checkNext()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func nextProbe(onlyPending: Bool = false) -> Probe? {
        let active = saved.filter {
            $0.notify && $0.source.localAlerts &&
                (!onlyPending || $0.source != .library || checked[$0.id] != library.version)
        }
        guard !active.isEmpty else { return nil }
        cursor %= active.count
        let search = active[cursor]
        cursor += 1
        invalidate()
        return Probe(search: search, epoch: epoch, version: library.version, revision: revisions[search.id] ?? "")
    }

    private func activeIndex(_ probe: Probe, source: DiscoverySource) -> Int? {
        guard probe.epoch == epoch, probe.search.source == source else { return nil }
        epoch = UUID()
        return saved.firstIndex { $0.id == probe.search.id && $0.notify && $0.source == source }
    }

    func needsLibraryScan(_ probe: Probe) -> Bool {
        probe.search.source == .library && probe.epoch == epoch && library.version == probe.version &&
            checked[probe.search.id] != probe.version
    }

    func recordLibrary(_ matches: DiscoveryLibraryMatches, for probe: Probe) {
        guard let index = activeIndex(probe, source: .library), library.version == probe.version else { return }
        checked[probe.search.id] = probe.version
        libraryIDs[probe.search.id] = matches.identities
        guard matches.added > 0 else { return }
        saved[index].unread = min(999, saved[index].unread + matches.added)
        report(matches.added)
    }

    func recordIndex(_ matches: DiscoveryIndexMatches, for probe: Probe) {
        guard let index = activeIndex(probe, source: .dht) else { return }
        revisions[probe.search.id] = matches.revision
        guard matches.added > 0 else { return }
        var next = saved[index]
        next.since = matches.since
        next.seen = matches.seen
        next.unread = min(999, next.unread + matches.added)
        saved[index] = next
        report(matches.added)
    }

    private func checkNext() async {
        // Wait for the session snapshot. Otherwise an empty launch state
        // would make all previously saved transfers look like new matches.
        guard let store, SwellStoreLifetime.active(store), store.state.pollActive,
              !session.busy, let probe = nextProbe(onlyPending: true) else { return }
        let search = probe.search
        if search.source == .library {
            guard needsLibraryScan(probe) else { return }
            let rows = store.state.torrents
            let previous = libraryIDs[search.id]
            let job = Task.detached(priority: .utility) {
                DiscoveryLibraryMatches.find(rows, query: search.query, previous: previous)
            }
            libraryJob = job
            let current = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard probe.epoch == epoch else { return }
            libraryJob = nil
            guard let current, !Task.isCancelled, SwellStoreLifetime.active(store),
                  store.state.pollActive, self.store === store else { return }
            recordLibrary(current, for: probe)
        } else if search.source == .dht, search.since > 0 {
            session.request(store, data: [
                "query": search.query, "includeFiles": search.includeFiles,
                "since": search.since, "revision": probe.revision
            ], transform: { reply in
                let rows = reply["results"] as? [[String: Any]] ?? []
                return DiscoveryIndexMatches(rows.compactMap(DhtSearchHit.init), search: search,
                                             revision: reply["revision"] as? String ?? "")
            }) { [weak self, weak store] matches in
                guard let self, let store, self.store === store, SwellStoreLifetime.active(store),
                      store.state.pollActive else { return }
                self.recordIndex(matches, for: probe)
            }
        }
    }

    private func report(_ count: Int) {
        persist()
        sendAlert(count)
    }
}

struct DiscoverySavedPanel: View {
    @ObservedObject var searches: DiscoverySearches
    @ObservedObject private var desktop = TorrentDesktop.shared
    let current: DiscoveryBookmark?
    let feeds: [TorrentSource]
    let open: (DiscoveryBookmark) -> Void
    private let rowHeight: CGFloat = 48

    private var canAdd: Bool {
        guard let current, searches.saved.count < DiscoverySearches.limit else { return false }
        return !searches.saved.contains { $0.sameSearch(current) }
    }

    private func source(_ row: DiscoveryBookmark) -> String {
        if case .feed(let id) = row.source { return feeds.first { $0.id == id }?.title ?? "Feed removed" }
        return row.source.label + (row.includeFiles ? " · Includes files" : "")
    }

    private func available(_ row: DiscoveryBookmark) -> Bool {
        if case .feed(let id) = row.source { return feeds.contains { $0.id == id } }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Saved Searches").font(.headline)
                Spacer()
                Button("Save Current Search") {
                    if let current { searches.add(current) }
                }.disabled(!canAdd)
            }
            if searches.saved.isEmpty {
                Text(current == nil ? "Enter a search term to save it on this Mac." :
                        "Save this search to find it here later.")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(searches.saved) { row in
                            let origin = source(row)
                            HStack {
                                Button {
                                    searches.markRead(row.id)
                                    open(row)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: row.query)
                                        Text(verbatim: origin).font(.caption).foregroundStyle(.secondary)
                                    }
                                    .lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).disabled(!available(row))
                                .help(row.query + "\n" + origin)
                                if row.unread > 0 {
                                    Text("\(row.unread) new").foregroundStyle(Color.accentColor).font(.caption).fixedSize()
                                }
                                if row.source.localAlerts {
                                    Button {
                                        searches.setNotifications(!row.notify, for: row.id)
                                    } label: {
                                        Image(systemName: row.notify ? "bell.fill" : "bell")
                                    }.help(row.notify ? "Stop alerts" : "Alert me about new local matches")
                                    .accessibilityLabel(row.notify ? "Stop alerts for \(row.query)" : "Alert me about \(row.query)")
                                }
                                Button { searches.remove(row.id) } label: { Image(systemName: "xmark.circle") }
                                    .help("Remove saved search").accessibilityLabel("Remove \(row.query)")
                            }
                            .buttonStyle(.borderless)
                            .frame(minHeight: rowHeight)
                            .overlay(alignment: .top) { Divider() }
                        }
                    }
                }.frame(height: CGFloat(min(5, searches.saved.count)) * rowHeight)
            }
            if searches.saved.contains(where: \.notify), !desktop.notificationsEnabled {
                Button("Enable Swell Notifications…") { desktop.setNotificationsEnabled(true) }
                    .disabled(desktop.requesting)
                if !desktop.problem.isEmpty { TorrentDiscoveryIssue(message: desktop.problem) }
            }
            if searches.saved.count == DiscoverySearches.limit {
                Text("Remove a search to save another.").font(.callout)
            }
            Text("Alerts check the local index and library while Swell runs. Submit folder and provider searches manually. Saved searches omit folder paths and provider URLs.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding().frame(width: 380)
    }
}

/// Equal names are hints only. Every distinct hash or feed identity keeps
/// its own review action and size. Group order follows the best-ranked row.
struct DiscoveryGroup<Row: Sendable>: Identifiable, Sendable {
    let id: String
    let firstTitle: String
    let firstSize: Int64?
    var rows: [Row]
    var duplicates: Bool

    static func grouped(_ rows: [Row], enabled: Bool = true, title: (Row) -> String,
                        size: (Row) -> Int64?) -> [Self] {
        if !enabled {
            return rows.enumerated().map {
                Self(id: String($0.offset), firstTitle: "", firstSize: nil, rows: [$0.element], duplicates: false)
            }
        }
        let variants: Set<String> = ["iso", "zip", "rar", "tar", "gz", "xz", "zst", "torrent",
            "mkv", "mp4", "webm", "flac", "mp3", "x86", "64", "amd64", "arm64", "aarch64",
            "x64", "32bit", "64bit", "1080p", "720p", "2160p", "4k", "x264", "x265"]
        var result = [Self]()
        var offsets = [String: Int]()
        for row in rows {
            if Task.isCancelled { return [] }
            var words = title(row).lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            let normalized = words.joined(separator: " ")
            while words.count > 1, let last = words.last, variants.contains(last) { words.removeLast() }
            let stem = words.joined(separator: " ")
            let key = normalized.isEmpty ? title(row) : (stem.count >= 4 ? stem : normalized)
            let bytes = size(row)
            if let i = offsets[key] {
                result[i].rows.append(row)
                if normalized != result[i].firstTitle || bytes == nil || result[i].firstSize != bytes {
                    result[i].duplicates = false
                }
            } else {
                offsets[key] = result.count
                result.append(Self(id: key, firstTitle: normalized, firstSize: bytes, rows: [row],
                                   duplicates: bytes != nil && !normalized.isEmpty))
            }
        }
        return result
    }
}

extension DiscoveryGroup: Equatable where Row: Equatable {}

struct DiscoveryGroupingToggle: View {
    @Binding var grouped: Bool

    var body: some View {
        Toggle("Group related results", systemImage: "square.stack.3d.up", isOn: $grouped)
            .toggleStyle(.button).labelStyle(.iconOnly)
            .help("Group related titles under the best-ranked match. Turn off to keep strict sort order.")
    }
}

struct DiscoveryRows<Row: Identifiable & Sendable, Content: View>: View {
    let groups: [DiscoveryGroup<Row>]
    @ViewBuilder let content: (Row) -> Content

    var body: some View {
        ForEach(groups) { group in
            if group.rows.count > 1 {
                Section {
                    ForEach(group.rows) { row in content(row).tag(row.id) }
                } header: {
                    Text(group.duplicates ? "Possible duplicates · \(group.rows.count)" :
                                            "Related results · \(group.rows.count)")
                        .help("Grouped by similar titles. Review each torrent separately.")
                }
            } else if let single = group.rows.first {
                content(single).tag(single.id)
            }
        }
    }
}

struct DiscoveryEstimate: Equatable {
    let checked: Date?
    let measured: Date?
    let seeders: Int?
    let downloaders: Int?
    let replies: Int
    let contacts: Int

    init(_ raw: [String: Any]) {
        func timestamp(_ field: String) -> Date? {
            guard let seconds = (raw[field] as? NSNumber)?.doubleValue, seconds > 0 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
        checked = timestamp("checked")
        measured = timestamp("measured")
        replies = max(0, raw["replies"] as? Int ?? 0)
        contacts = max(0, raw["observed"] as? Int ?? 0)
        seeders = replies > 0 ? raw["seeds"] as? Int : nil
        downloaders = replies > 0 ? raw["peers"] as? Int : nil
    }

    var missed: Bool {
        guard let checked else { return false }
        guard let measured else { return true }
        return checked > measured
    }

    func stale(_ now: Date) -> Bool {
        guard let measured else { return false }
        return now.timeIntervalSince(measured) > 3600 || measured > now
    }

    func summary(now: Date = Date()) -> String {
        guard measured != nil else { return checked == nil ? "Unchecked" : "No reply" }
        let prefix = stale(now) ? "Stale · " : missed ? "Previous · " : ""
        if let seeders, let downloaders {
            let seeds = seeders == 1 ? "1 seed" : "\(seeders.formatted()) seeds"
            let peers = downloaders == 1 ? "1 peer" : "\(downloaders.formatted()) peers"
            return prefix + "≈ " + seeds + " · " + peers
        }
        if contacts > 0 { return prefix + (contacts == 1 ? "1 contact" : "\(contacts.formatted()) contacts") }
        return "Unknown"
    }

    var explanation: String {
        guard let measured else {
            return checked == nil ? "Choose Check Availability to request a DHT estimate." :
                "No usable DHT replies. The swarm size is unknown."
        }
        let source = replies > 0
            ? "Estimated from \(replies.formatted()) DHT replies. A seed count of zero can miss active seeds."
            : "Only peer addresses were returned. The seed count is unknown."
        let date = measured.formatted(date: .abbreviated, time: .shortened)
        return source + " Measured \(date)." + (missed ? " The latest check received no usable reply." : "")
    }
}
