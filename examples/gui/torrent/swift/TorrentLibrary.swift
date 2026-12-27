import SwiftUI

extension Torrent {
    var transitionPending: Bool { !pendingAction.isEmpty }
    var canRevise: Bool { !changingLocation && !transitionPending }
    var canPause: Bool {
        guard !transitionPending else { return false }
        return state == "downloading" || state == "seeding" || state == "selected" || state == "idle" ||
            state == "checking" || state == "queued" || state == "waiting"
    }
}

enum LibraryFilter: String, CaseIterable {
    case all = "All Torrents", downloading = "Downloading", seeding = "Seeding"
    case queued = "Queued", paused = "Paused", checking = "Checking", moving = "Moving"
    case selected = "Selection Complete", idle = "No Files Selected"
    case waiting = "Waiting for Drive", error = "Errors"

    var state: String {
        switch self {
        case .selected: "selected"
        case .idle: "idle"
        case .waiting: "waiting"
        case .error: "error"
        default: rawValue.lowercased()
        }
    }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .downloading: "arrow.down.circle"
        case .seeding: "arrow.up.circle"
        case .selected: "checkmark.circle"
        case .idle: "minus.circle"
        case .paused: "pause.circle"
        case .checking: "checkmark.shield"
        case .queued: "clock"
        case .moving: "folder.badge.gearshape"
        case .waiting: "externaldrive.badge.exclamationmark"
        case .error: "exclamationmark.triangle"
        }
    }
}

enum LibraryOrder: String, CaseIterable {
    case queue = "Queue Order", added = "Recently Added", name = "Name"
    case progress = "Progress", speed = "Transfer Speed", status = "Status", size = "Size"
    case download = "Download Speed", upload = "Upload Speed", eta = "Time Remaining"
    case peers = "Peers", ratio = "Ratio", tags = "Tags"

    var ascending: Bool {
        switch self {
        case .queue, .name, .status, .eta, .tags: true
        default: false
        }
    }
}

extension Torrent {
    var estimatedSeconds: Double {
        guard !eta.isEmpty, downloadRate > 0 else { return .infinity }
        return max(0, wantedRemaining) / downloadRate
    }
}

/// Keep the order separate from the live transfer values. A status update can
/// reuse the row IDs and offsets while the visible cells read the latest values.
struct LibraryIndex {
    /// Arrays of transfer values use copy-on-write. While we keep the prior
    /// snapshot, a mutation must obtain different backing storage. Compare
    /// only inside the pointer scopes, never across releases of a snapshot.
    static func sharesStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    struct Row: Identifiable {
        let id: Int
        let offset: Int
        let groups: String
    }

    private struct Criteria: Equatable {
        let order: LibraryOrder
        let reversed: Bool
        let term: String
        let filter: LibraryFilter
        let group: LibraryGroup
        let rules: [LibraryRule]
        let locale: String

        func sameMembership(_ previous: Torrent, _ current: Torrent, state: String) -> Bool {
            guard previous.id == current.id, previous.tags == current.tags else { return false }
            if !rules.isEmpty && (previous.name != current.name || previous.downloadDir != current.downloadDir ||
                previous.trackerHosts != current.trackerHosts) { return false }
            if filter != .all {
                if previous.state != state { return current.state != state }
                if current.state != state { return false }
            }
            return term.isEmpty || (previous.name == current.name && previous.infoHash == current.infoHash)
        }

        func sameSortValue(_ previous: Torrent, _ current: Torrent) -> Bool {
            switch order {
            case .queue: return previous.queuePosition == current.queuePosition
            case .added: return true
            case .name: return previous.name == current.name
            case .progress: return previous.sidebarProgress == current.sidebarProgress
            case .download: return previous.downloadRate == current.downloadRate
            case .upload: return previous.uploadRate == current.uploadRate
            case .size: return previous.totalSize == current.totalSize
            case .status: return previous.activityLabel == current.activityLabel
            case .eta: return previous.estimatedSeconds == current.estimatedSeconds
            case .peers: return previous.peerCount == current.peerCount
            case .ratio: return previous.ratio == current.ratio
            case .tags: return true // Group membership was already checked.
            case .speed:
                return previous.downloadRate + previous.uploadRate == current.downloadRate + current.uploadRate
            }
        }
    }

    private var criteria: Criteria?
    private var previous: [Torrent] = []
    private var cached: [Row] = []
    private(set) var labels: [String] = []
    private(set) var stateCounts: [String: Int] = [:]
    private(set) var groupCounts: [LibraryGroup: Int] = [:]
    private(set) var canPause = false
    private(set) var canResume = false
    private(set) var torrentIDs: Set<Int> = []

    func ids(for torrents: [Torrent]) -> Set<Int> {
        Self.sharesStorage(previous, torrents) ? torrentIDs : Set(torrents.lazy.map(\.id))
    }

    static func matches(_ torrent: Torrent, tags: [String], term: String) -> Bool {
        term.isEmpty || torrent.name.localizedCaseInsensitiveContains(term) ||
            torrent.infoHash.localizedCaseInsensitiveContains(term) ||
            tags.contains { $0.localizedCaseInsensitiveContains(term) }
    }

    mutating func rows(_ torrents: [Torrent], order: LibraryOrder, query: String, filter: LibraryFilter,
                       group: LibraryGroup = .all, rules: [LibraryRule] = [], reversed: Bool = false) -> [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let locale = order == .name || order == .tags || order == .status || !term.isEmpty || !rules.isEmpty ? Locale.current.identifier : ""
        let key = Criteria(order: order, reversed: reversed, term: term, filter: filter, group: group, rules: rules, locale: locale)
        // Graphs, selections and detail updates also invalidate this view.
        // Identical query inputs and array storage need no row comparisons.
        let sameCriteria = criteria == key
        let sameInput = Self.sharesStorage(previous, torrents)
        if sameCriteria && sameInput { return cached }
        // The global commands apply to the entire library, including filtered
        // rows. Never rescan for these while switching between transfers.
        if !sameInput && (previous.count != torrents.count ||
            torrents.indices.contains(where: { previous[$0].state != torrents[$0].state ||
                                              previous[$0].pendingAction != torrents[$0].pendingAction })) {
            stateCounts.removeAll(keepingCapacity: true)
            canPause = false
            canResume = false
            for item in torrents {
                stateCounts[item.state, default: 0] += 1
                canPause = canPause || item.canPause
                canResume = canResume || (item.state == "paused" && !item.transitionPending)
            }
        }
        let state = filter.state
        // A speed or progress change can reorder matches without changing
        // which rows pass the filter. Reuse those offsets and compare sort
        // values only for visible matches, avoiding thousands of text searches.
        let sameMembers = sameCriteria && previous.count == torrents.count &&
            torrents.indices.allSatisfy { key.sameMembership(previous[$0], torrents[$0], state: state) }
        defer { previous = torrents } // Share the current array's copy-on-write storage.
        if sameMembers {
            if order == .added || cached.allSatisfy({ key.sameSortValue(previous[$0.offset], torrents[$0.offset]) }) {
                return cached
            }
        } else {
            if !sameInput && (previous.count != torrents.count ||
                torrents.indices.contains(where: { previous[$0].id != torrents[$0].id })) {
                torrentIDs = Set(torrents.lazy.map(\.id))
            }
            cached.removeAll(keepingCapacity: true)
            cached.reserveCapacity(torrents.count)
            var allLabels: [String: String] = [:]
            var totals: [String: Int] = [:]
            var untagged = 0
            for rule in rules { allLabels[rule.label.lowercased()] = rule.label }
            // The input is in insertion order. Reverse only the offsets.
            for offset in torrents.indices.reversed() {
                let tags = LibraryGroup.labels(torrents[offset], rules: rules)
                if tags.isEmpty { untagged += 1 }
                for tag in tags {
                    let key = tag.lowercased()
                    allLabels[key] = tag
                    totals[key, default: 0] += 1
                }
                guard group.includes(tags) else { continue }
                if filter != .all && torrents[offset].state != state { continue }
                guard Self.matches(torrents[offset], tags: tags, term: term) else { continue }
                cached.append(Row(id: torrents[offset].id, offset: offset, groups: tags.joined(separator: ", ")))
            }
            groupCounts = [.all: torrents.count, .untagged: untagged]
            for (key, label) in allLabels { groupCounts[.tag(label)] = totals[key] ?? 0 }
            labels = allLabels.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        if order == .added {
            if reversed { cached.reverse() }
        } else {
            cached.sort { first, second in
                let (lhs, rhs) = reversed ? (second, first) : (first, second)
                let a = lhs.offset
                let b = rhs.offset
                switch order {
                case .queue:
                    if torrents[a].queuePosition != torrents[b].queuePosition {
                        return torrents[a].queuePosition < torrents[b].queuePosition
                    }
                    return lhs.id < rhs.id
                case .name:
                    let comparison = torrents[a].name.localizedStandardCompare(torrents[b].name)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                case .download:
                    if torrents[a].downloadRate != torrents[b].downloadRate {
                        return torrents[a].downloadRate > torrents[b].downloadRate
                    }
                case .upload:
                    if torrents[a].uploadRate != torrents[b].uploadRate {
                        return torrents[a].uploadRate > torrents[b].uploadRate
                    }
                case .size:
                    if torrents[a].totalSize != torrents[b].totalSize { return torrents[a].totalSize > torrents[b].totalSize }
                case .status:
                    let comparison = torrents[a].activityLabel.localizedStandardCompare(torrents[b].activityLabel)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                case .eta:
                    let seconds = torrents[a].estimatedSeconds, other = torrents[b].estimatedSeconds
                    if seconds.isFinite != other.isFinite { return first.offset == (seconds.isFinite ? a : b) }
                    if seconds != other { return seconds < other }
                case .peers:
                    if torrents[a].peerCount != torrents[b].peerCount { return torrents[a].peerCount > torrents[b].peerCount }
                case .ratio:
                    if torrents[a].ratio != torrents[b].ratio { return torrents[a].ratio > torrents[b].ratio }
                case .tags:
                    let comparison = lhs.groups.localizedStandardCompare(rhs.groups)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                case .speed:
                    let left = torrents[a].downloadRate + torrents[a].uploadRate
                    let right = torrents[b].downloadRate + torrents[b].uploadRate
                    if left != right { return left > right }
                case .progress:
                    if torrents[a].sidebarProgress != torrents[b].sidebarProgress {
                        return torrents[a].sidebarProgress > torrents[b].sidebarProgress
                    }
                case .added: break
                }
                return lhs.id > rhs.id
            }
        }
        criteria = key
        return cached
    }
}

/// The root window only needs presentation state. Rate, peer and piece
/// publications should not rebuild the window or any of its presentations.
struct TorrentDialogs: ViewModifier {
    let store: GUIStore
    let isDark, adding, removing: Bool
    let removalID: Int

    func body(content: Content) -> some View {
        let add = Binding(get: { adding }, set: { store.state.showAddTorrent = $0 })
        let remove = Binding(get: { removing }, set: { store.state.showRemoveConfirm = $0 })
        content
            .sheet(isPresented: add) { Component_AddTorrentSheet(store: store, isDark: isDark) }
            .alert(removalPrompt(store.state.torrents, removalID, removing), isPresented: remove) {
                Button("Cancel", role: .cancel) { store.send(.hideRemoveConfirm) }
                Button("Remove", role: .destructive) { store.send(.confirmRemove) }
            }
    }
}

/// Keep search and sort controls alive when the sidebar is hidden.
struct TorrentLibraryScope: ViewModifier {
    @StateObject private var controls = TorrentLibraryControls(defaults: .standard)

    func body(content: Content) -> some View {
        content.environmentObject(controls)
    }
}

struct LibrarySelection: Equatable {
    let id: Int
    let hidden: Bool
    let visible: Set<Int>
    let replacement: Int

    init(id: Int, rows: [LibraryIndex.Row], total: Int, selected: Set<Int> = []) {
        self.id = id
        if selected.count > 1 && selected.contains(id) {
            let remaining = rows.lazy.map(\.id).filter { selected.contains($0) }
            visible = Set(remaining)
            hidden = !visible.contains(id)
            replacement = hidden ? remaining.first ?? -1 : id
        } else {
            hidden = id >= 0 && rows.count < total && !rows.contains { $0.id == id }
            visible = hidden || id < 0 ? [] : [id]
            replacement = hidden ? -1 : id
        }
    }
}

@MainActor
final class TorrentLibraryControls: ObservableObject {
    var history = TransferHistory() {
        didSet {
            let next = history.directions
            if directions != next { directions = next }
        }
    }
    @Published private(set) var directions: Set<HistoryDirection> = []
    @Published var query = ""
    @Published var filter = LibraryFilter.all
    @Published var order: LibraryOrder { didSet { saveOrder() } }
    @Published var reversed: Bool { didSet { saveOrder() } }
    @Published var showSearch = false
    @Published var presentation = LibraryPresentation.split
    @Published var searchFocus = false
    @Published var tableLayout: Bool {
        didSet {
            defaults?.set(tableLayout, forKey: "library.tableLayout")
            presentation = .split
        }
    }
    @Published var compactRows: Bool {
        didSet { defaults?.set(compactRows, forKey: "library.compactRows") }
    }

    private func saveOrder() {
        defaults?.set(["order": order.rawValue, "reversed": reversed], forKey: "library.sort")
    }

    func sort(by order: LibraryOrder, reversed: Bool = false) {
        if self.order != order { self.order = order }
        if self.reversed != reversed { self.reversed = reversed }
    }
    @Published var group = LibraryGroup.all
    @Published private(set) var rules: [LibraryRule]
    @Published var editor: LibraryEditor?
    // Modeless panels own their own drafts. Opening or closing one does
    // not require a redraw of the sidebar and every command.
    var limitPanels: [Set<Int>: TransferLimitsPanel] = [:]
    // A changed primary ID already invalidates the sidebar through GUIStore.
    // Reconciliation mirrors that rendered selection without publishing a
    // second update to every control and menu in the library.
    private(set) var selected: Set<Int> = []
    private let defaults: UserDefaults?
    var index = LibraryIndex()
    private var lastSelection: Int?

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        let saved = defaults?.dictionary(forKey: "library.sort")
        let savedOrder = (saved?["order"] as? String).flatMap(LibraryOrder.init(rawValue:))
        order = savedOrder ?? .queue
        reversed = savedOrder != nil && saved?["reversed"] as? Bool == true
        tableLayout = defaults?.bool(forKey: "library.tableLayout") ?? false
        compactRows = defaults?.bool(forKey: "library.compactRows") ?? false
        rules = LibraryRule.load(defaults)
    }

    func setRules(_ newRules: [LibraryRule]) {
        rules = newRules
        defaults?.set(try? JSONEncoder().encode(newRules), forKey: LibraryRule.storageKey)
    }

    /// The detail view has one owner. A native range selection can have many.
    func select(_ ids: Set<Int>, rows: [LibraryIndex.Row], store: GUIStore) {
        guard ids != selected else { return }
        let added = ids.subtracting(selected)
        let primary = store.state.selectedTorrentId
        // Batch membership can change without switching the detail view.
        if selected.count > 1 || ids.count > 1 { objectWillChange.send() }
        selected = ids
        if added.isEmpty && ids.contains(primary) { return }
        let options = added.isEmpty ? ids : added
        store.selectLibraryRow(rows.first(where: { options.contains($0.id) })?.id ?? -1)
    }

    func clearFilters() {
        query = ""
        filter = .all
        group = .all
    }

    func restorePrimary(_ id: Int, tab: TransferTab, store: GUIStore) {
        if selected.count > 1 { objectWillChange.send() }
        selected = id < 0 ? [] : [id]
        lastSelection = id
        let nextTab = id < 0 ? 0 : tab.rawValue
        if id != store.state.selectedTorrentId || nextTab != store.state.detailTab {
            store.send(.navigateTransfer(torrentId: id, tab: nextTab))
        }
    }

    func reconcile(_ selection: LibrarySelection, store: GUIStore) {
        guard selection.id == store.state.selectedTorrentId else { return }
        defer { lastSelection = store.state.selectedTorrentId }
        if selection.hidden && selection.id != lastSelection && !selected.contains(selection.id) {
            // Add and drop select their result even if the old filter excludes it.
            selected = [selection.id]
            clearFilters()
            return
        }
        if selected != selection.visible { selected = selection.visible }
        if selection.hidden {
            // A status or filter change can hide only the detail owner. Keep
            // the rest of the batch and show the next visible selected row.
            history.willHide(TransferVisit(store: store, controls: self))
            store.selectLibraryRow(selection.replacement)
        }
    }
}

extension GUIStore {
    func selectLibraryRow(_ id: Int) {
        guard id != state.selectedTorrentId else { return }
        if id < 0 { state.detailTab = 0 }
        send(.selectTorrent(torrentId: id))
    }
}

func removalPrompt(_ torrents: [Torrent], _ id: Int, _ presented: Bool) -> String {
    guard presented, let target = torrents.first(where: { $0.id == id }), !target.name.isEmpty else {
        return "Remove from the library and keep downloaded files?"
    }
    return "Remove “\(target.name)” from the library and keep downloaded files?"
}
