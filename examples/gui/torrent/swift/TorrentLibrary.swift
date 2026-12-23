import SwiftUI

extension Torrent {
    var canPause: Bool {
        state == "downloading" || state == "seeding" || state == "selected" || state == "idle" ||
            state == "checking" || state == "queued" || state == "waiting"
    }
}

enum LibraryFilter: String, CaseIterable {
    case all = "All Torrents", downloading = "Downloading", seeding = "Seeding"
    case selected = "Selection complete", idle = "No files selected"
    case checking = "Checking", moving = "Moving", paused = "Paused", error = "Error"
    case queued = "Queued", waiting = "Waiting for drive"
}

enum LibraryOrder: String, CaseIterable {
    case queue = "Queue Order"
    case added = "Recently Added", name = "Name", progress = "Progress", speed = "Transfer Speed"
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
            case .speed:
                return previous.downloadRate + previous.uploadRate == current.downloadRate + current.uploadRate
            }
        }
    }

    private var criteria: Criteria?
    private var previous: [Torrent] = []
    private var cached: [Row] = []
    private(set) var labels: [String] = []
    private(set) var canPause = false
    private(set) var canResume = false

    mutating func rows(_ torrents: [Torrent], order: LibraryOrder, query: String, filter: LibraryFilter,
                       group: LibraryGroup = .all, rules: [LibraryRule] = []) -> [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let locale = order == .name || !term.isEmpty || !rules.isEmpty ? Locale.current.identifier : ""
        let key = Criteria(order: order, term: term, filter: filter, group: group, rules: rules, locale: locale)
        // Graphs, selections and detail updates also invalidate this view.
        // Identical query inputs and array storage need no row comparisons.
        let sameCriteria = criteria == key
        let sameInput = Self.sharesStorage(previous, torrents)
        if sameCriteria && sameInput { return cached }
        // The global commands apply to the entire library, including filtered
        // rows. Never rescan for these while switching between transfers.
        if !sameInput {
            canPause = torrents.contains { $0.canPause }
            canResume = torrents.contains { $0.state == "paused" }
        }
        let state = switch filter {
        case .selected: "selected"
        case .idle: "idle"
        case .waiting: "waiting"
        default: filter.rawValue.lowercased()
        }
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
            cached.removeAll(keepingCapacity: true)
            cached.reserveCapacity(torrents.count)
            var allLabels: [String: String] = [:]
            for rule in rules { allLabels[rule.label.lowercased()] = rule.label }
            // The input is in insertion order. Reverse only the offsets.
            for offset in torrents.indices.reversed() {
                let tags = LibraryGroup.labels(torrents[offset], rules: rules)
                for tag in tags { allLabels[tag.lowercased()] = tag }
                guard group.includes(tags) else { continue }
                if filter != .all && torrents[offset].state != state { continue }
                if !term.isEmpty && !torrents[offset].name.localizedCaseInsensitiveContains(term)
                    && !torrents[offset].infoHash.localizedCaseInsensitiveContains(term)
                    && !tags.contains(where: { $0.localizedCaseInsensitiveContains(term) }) { continue }
                cached.append(Row(id: torrents[offset].id, offset: offset, groups: tags.joined(separator: ", ")))
            }
            labels = allLabels.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        if order != .added {
            cached.sort { lhs, rhs in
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
    @Published var query = ""
    @Published var filter = LibraryFilter.all
    @Published var order = LibraryOrder.queue
    @Published var group = LibraryGroup.all
    @Published private(set) var rules: [LibraryRule]
    @Published var editor: LibraryEditor?
    // A changed primary ID already invalidates the sidebar through GUIStore.
    // Reconciliation mirrors that rendered selection without publishing a
    // second update to every control and menu in the library.
    private(set) var selected: Set<Int> = []
    private let defaults: UserDefaults?
    var index = LibraryIndex()
    private var lastSelection: Int?

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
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

// Rate changes, detail switches and piece updates do not change the search
// field or filter menus. Retain the current ordering for Select All Visible.
private struct LibraryFilters: View, Equatable {
    let store: GUIStore
    let rows: [LibraryIndex.Row]
    let total: Int
    let labels: [String]
    let canPause: Bool
    let canResume: Bool
    @EnvironmentObject private var controls: TorrentLibraryControls

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.total == rhs.total &&
            lhs.canPause == rhs.canPause && lhs.canResume == rhs.canResume &&
            lhs.labels == rhs.labels && LibraryIndex.sharesStorage(lhs.rows, rhs.rows)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search name, hash or tag", text: $controls.query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search torrents")
                if !controls.query.isEmpty {
                    Button { controls.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(7)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 12)
            .padding(.top, 12)

            HStack(spacing: 6) {
                Picker("Filter torrents", selection: $controls.filter) {
                    ForEach(LibraryFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 132, alignment: .leading)
                Text(rows.count == total ? "\(rows.count)" : "\(rows.count) of \(total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                LibraryGroupMenu(controls: controls, labels: labels)
                Menu {
                    Picker("Sort by", selection: $controls.order) {
                        ForEach(LibraryOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Divider()
                    Text("Drag to reorder the unfiltered queue.")
                    Button("Select All Visible") {
                        controls.select(Set(rows.map(\.id)), rows: rows, store: store)
                    }.disabled(rows.isEmpty)
                    Divider()
                    Button("Pause All") { store.send(.pauseAll) }
                        .disabled(!canPause)
                    Button("Resume All") { store.send(.resumeAll) }
                        .disabled(!canResume)
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Sort and manage all torrents")
                .accessibilityLabel("Sort and manage all torrents")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            if controls.group != .all {
                HStack {
                    Label(controls.group.title, systemImage: "tag").lineLimit(1)
                    Spacer()
                    Button { controls.group = .all } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear group filter")
                }
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.bottom, 8)
            }
        }
    }
}

// The parent subscribes to the store. A request overlay or tracker change
// can leave the entire native List, its menus and its selection untouched.
struct TorrentLibrary: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let torrents: [Torrent]
    let selectedID: Int
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.isDark == rhs.isDark && lhs.selectedID == rhs.selectedID &&
            LibraryIndex.sharesStorage(lhs.torrents, rhs.torrents)
    }

    private func reorder(_ rows: [LibraryIndex.Row]) -> ((IndexSet, Int) -> Void)? {
        guard controls.order == .queue, rows.count == torrents.count else { return nil }
        return { offsets, target in
            if let action = queueMove(rows, from: offsets, to: target) { store.send(action) }
        }
    }

    @ViewBuilder private func editor(_ editor: LibraryEditor) -> some View {
        switch editor {
        case .rules:
            LibraryRuleEditor(controls: controls)
        case .tag(let ids):
            LibraryTagEditor(count: ids.count) { store.send(.library(ids, "addTag", $0)) }
        case .limits(let rows):
            TransferLimitsEditor(rows: rows) { store.send(.library(rows.map(\.id), "limits", $0)) }
        }
    }

    var body: some View {
        let rows = controls.index.rows(torrents, order: controls.order, query: controls.query,
                                       filter: controls.filter, group: controls.group, rules: controls.rules)
        let selection = LibrarySelection(id: selectedID, rows: rows, total: torrents.count,
                                         selected: controls.selected)
        let ids = selection.visible
        VStack(spacing: 0) {
            LibraryFilters(store: store, rows: rows, total: torrents.count, labels: controls.index.labels,
                           canPause: controls.index.canPause, canResume: controls.index.canResume)
                .equatable()
            if !ids.isEmpty {
                HStack {
                    Text("\(ids.count) selected").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    LibraryActionsMenu(store: store, ids: ids, controls: controls, location: location)
                        .fixedSize()
                }
                .padding(.horizontal, 14).padding(.bottom, 8)
            }
            Divider()
            if rows.isEmpty {
                VStack(spacing: 8) {
                    Text("No matching torrents").foregroundStyle(.secondary)
                    Button("Clear filters", action: controls.clearFilters)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(selection: Binding(get: { ids }, set: { controls.select($0, rows: rows, store: store) })) {
                        ForEach(rows) { row in
                            Component_TorrentRow(store: store, torrent: torrents[row.offset],
                                                 isSelected: ids.contains(row.id), isDark: isDark,
                                                 groupNames: row.groups)
                                .tag(row.id)
                                .moveDisabled(torrents[row.offset].changingLocation)
                                .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                                .listRowSeparator(.hidden)
                        }
                        .onMove(perform: reorder(rows))
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .contextMenu(forSelectionType: Int.self) { targets in
                        if !targets.isEmpty {
                            LibraryCommands(store: store, entries: torrents.filter { targets.contains($0.id) },
                                            controls: controls, location: location)
                        }
                    }
                    .onChange(of: selection, initial: true) { _, target in
                        if target.id >= 0 && !target.hidden { proxy.scrollTo(target.id) }
                    }
                }
            }
        }
        .onChange(of: selection, initial: true) { _, target in
            controls.reconcile(target, store: store)
        }
        .sheet(item: $controls.editor, content: editor)
        .onDisappear { controls.index = LibraryIndex() }
    }
}
