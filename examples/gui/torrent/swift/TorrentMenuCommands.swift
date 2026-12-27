import SwiftUI
import AppKit

private struct LibraryCommandsKey: FocusedValueKey {
    typealias Value = LibraryCommandContext
}

extension FocusedValues {
    var torrentLibrary: LibraryCommandContext? {
        get { self[LibraryCommandsKey.self] }
        set { self[LibraryCommandsKey.self] = newValue }
    }
}

/// Keep the targets and descendants of an open macOS menu stable. Transfer
/// rows and their counters continue to update. Only the focused command
/// context waits for the last tracking menu to close.
@MainActor final class LibraryMenuSource: NSObject, ObservableObject {
    @Published private(set) var value: LibraryCommandContext?
    private var pending: LibraryCommandContext?
    private var tracking = Set<ObjectIdentifier>()

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(closed(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    func update(_ next: LibraryCommandContext) {
        if !tracking.isEmpty {
            pending = next
            return
        }
        pending = nil
        if value != next { value = next }
    }

    @objc private func opened(_ note: Notification) {
        if let menu = note.object as? NSMenu { tracking.insert(ObjectIdentifier(menu)) }
    }

    @objc private func closed(_ note: Notification) {
        guard let menu = note.object as? NSMenu, tracking.remove(ObjectIdentifier(menu)) != nil,
              tracking.isEmpty, pending != nil else { return }
        // AppKit still needs the old item to invoke the chosen action.
        DispatchQueue.main.async { [weak self] in
            if let self, self.tracking.isEmpty, let next = self.pending { self.update(next) }
        }
    }
}

/// Read filter membership, primary selection and menu permissions from one
/// consistent snapshot. LibraryIndex reuses the visible rows across readers.
@MainActor struct TransferSnapshot {
    let selection: LibrarySelection
    let context: LibraryCommandContext

    init(store: GUIStore, controls: TorrentLibraryControls, location: TorrentLocationFlow) {
        self.init(store: store, controls: controls, location: location, torrents: store.state.torrents,
                  selectedID: store.state.selectedTorrentId)
    }

    init(store: GUIStore, controls: TorrentLibraryControls, location: TorrentLocationFlow,
         torrents: [Torrent], selectedID: Int) {
        let rows = controls.visibleRows(torrents)
        selection = LibrarySelection(id: selectedID, rows: rows, total: torrents.count,
                                     selected: controls.selected, libraryIDs: controls.index.torrentIDs,
                                     matchingIDs: controls.index.matchingIDs)
        context = LibraryCommandContext(store: store, controls: controls, location: location,
                                        rows: rows, ids: selection.visible, torrents: torrents)
    }
}

/// A menu observes membership and capabilities, not the live counters. A new
/// block, chart sample or peer must not rebuild an open submenu.
@MainActor struct LibraryCommandContext: Equatable {
    let store: GUIStore
    let controls: TorrentLibraryControls
    let location: TorrentLocationFlow
    let rows: [LibraryIndex.Row]
    let ids: Set<Int>
    let primary: Torrent?
    let canPauseAll: Bool
    let canResumeAll: Bool
    let canPause: Bool
    let canResume: Bool
    let canRemove: Bool
    let settingsOpen: Bool
    let sidebarVisible: Bool
    let activeTab: TransferTab?
    private let directions: Set<HistoryDirection>
    fileprivate let filter: LibraryFilter
    fileprivate let group: LibraryGroup
    let smartCollections: SmartCollectionMenuState
    fileprivate let order: LibraryOrder
    fileprivate let reversed: Bool
    private let presentation: LibraryPresentation
    private let hasQuery: Bool
    let tableLayout: Bool
    let compactRows: Bool
    fileprivate let labels: [String]
    fileprivate let counts: [String: Int]
    private let groups: [LibraryGroup: Int]
    private let presentationAvailable: Bool
    private let targets: [Target]
    private let bandwidthState: String
    fileprivate let undoTitle: String
    fileprivate let undoRevision: Int

    fileprivate struct Target: Equatable {
        let identity: LibraryTransferIdentity
        let state, pendingAction, tags, priority, name: String
        let source, checking, hasFolder: Bool
        let temporaryPauseUntil, temporaryLimitUntil, temporaryDownload, temporaryUpload: Int
        init(_ item: Torrent) {
            identity = LibraryTransferIdentity(item)
            state = item.state
            pendingAction = item.pendingAction
            tags = item.tags
            priority = item.queuePriority
            name = item.name
            source = !item.seedSource.isEmpty
            checking = item.canVerifyData
            hasFolder = !item.downloadDir.isEmpty
            temporaryPauseUntil = item.timers.pauseUntil
            temporaryLimitUntil = item.timers.limitUntil
            temporaryDownload = item.timers.download
            temporaryUpload = item.timers.upload
        }
    }

    /// Keep only command-relevant values, in library order. Rapid updates
    /// to counters can then reuse one batch across all three view readers.
    struct Batch {
        fileprivate let ids: Set<Int>
        fileprivate let targets: [Target]
        fileprivate let canPause, canResume: Bool

        fileprivate init(_ ids: Set<Int>, in rows: [Torrent]) {
            self.ids = ids
            var targets = [Target]()
            targets.reserveCapacity(ids.count)
            var pause = false, resume = false
            for offset in rows.indices where ids.contains(rows[offset].id) {
                let item = rows[offset]
                targets.append(Target(item))
                pause = pause || item.canPause
                resume = resume || item.canResumeFromMenu
            }
            self.targets = targets
            canPause = pause
            canResume = resume
        }

        func accepts(_ changed: [Int]?, from before: [Torrent], to after: [Torrent]) -> Bool {
            guard let changed else { return false }
            return changed.allSatisfy {
                !ids.contains(after[$0].id) || Target(before[$0]) == Target(after[$0])
            }
        }
    }

    init(store: GUIStore, controls: TorrentLibraryControls, location: TorrentLocationFlow,
         rows: [LibraryIndex.Row], ids: Set<Int>, torrents: [Torrent]) {
        self.store = store
        self.controls = controls
        self.location = location
        self.rows = rows
        self.ids = ids
        settingsOpen = store.state.showSettings
        bandwidthState = store.state.bandwidthState
        undoTitle = store.state.undoTitle
        undoRevision = store.state.undoRevision
        directions = controls.directions
        sidebarVisible = store.state.sidebarVisible
        activeTab = ids.isEmpty || (controls.tableLayout && controls.presentation == .list)
            ? nil : TransferTab(rawValue: store.state.detailTab)
        filter = controls.filter
        group = controls.group
        smartCollections = SmartCollectionMenuState(controls)
        order = controls.order
        reversed = controls.reversed
        presentation = controls.presentation
        tableLayout = controls.tableLayout
        compactRows = controls.compactRows
        hasQuery = !controls.query.isEmpty
        labels = controls.index.labels
        counts = controls.index.stateCounts
        groups = controls.index.groupCounts
        presentationAvailable = Self.canPresent(store, controls, location)
        canPauseAll = controls.index.canPause
        canResumeAll = controls.index.canResume
        primary = ids.isEmpty ? nil : controls.index.torrent(store.state.selectedTorrentId, in: torrents)
        if ids.count > 64 {
            let current = controls.index.represents(torrents)
            let batch: Batch
            if current, let prior = controls.index.menuBatch, prior.ids == ids {
                batch = prior
            } else {
                batch = Batch(ids, in: torrents)
                if current { controls.index.menuBatch = batch }
            }
            targets = batch.targets
            canPause = batch.canPause
            canResume = batch.canResume
            canRemove = false
            return
        }
        controls.index.menuBatch = nil
        let items: [Torrent]
        if ids.isEmpty { items = [] }
        else if ids.count == 1, let primary, ids.contains(primary.id) { items = [primary] }
        else { items = controls.index.entries(ids, in: torrents) }
        targets = items.map(Target.init)
        canPause = items.contains(where: \.canPause)
        canResume = items.contains(where: \.canResumeFromMenu)
        canRemove = items.count == 1 && items[0].canRevise
    }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.store === b.store && a.controls === b.controls && a.location === b.location &&
        a.bandwidthState == b.bandwidthState && a.undoTitle == b.undoTitle && a.undoRevision == b.undoRevision &&
        a.sidebarVisible == b.sidebarVisible && a.activeTab == b.activeTab && a.directions == b.directions &&
        a.settingsOpen == b.settingsOpen && a.filter == b.filter && a.group == b.group && a.order == b.order && a.reversed == b.reversed &&
        a.tableLayout == b.tableLayout && a.presentation == b.presentation && a.compactRows == b.compactRows && a.hasQuery == b.hasQuery && a.labels == b.labels &&
        a.targets == b.targets && a.rows.count == b.rows.count && a.canPauseAll == b.canPauseAll &&
        a.canResumeAll == b.canResumeAll && a.primary?.id == b.primary?.id &&
        a.counts == b.counts && a.groups == b.groups && a.smartCollections == b.smartCollections &&
        a.presentationAvailable == b.presentationAvailable &&
        a.canPause == b.canPause && a.canResume == b.canResume && a.canRemove == b.canRemove
    }

    var current: Self {
        TransferSnapshot(store: store, controls: controls, location: location).context
    }

    var isFiltered: Bool { filter != .all || group != .all || hasQuery || smartCollections.selectedID != nil }
    var showingDetails: Bool { presentation != .list && !ids.isEmpty }
    var detailsTitle: String { showingDetails ? "Hide Details" : "Show Details" }
    var prefersResume: Bool { canResume && (!canPause || (ids.count == 1 && primary?.state == "waiting")) }
    var canToggle: Bool { canPause || canResume }
    var pauseTitle: String {
        if prefersResume {
            if ids.count > 1 { return "Resume Selected" }
            return primary?.state == "paused" ? "Resume" : "Retry"
        }
        return ids.count > 1 ? "Pause Selected" : "Pause"
    }

    var canReorder: Bool { order == .queue && !reversed && !isFiltered }
    static func canPresent(_ store: GUIStore, _ controls: TorrentLibraryControls, _ location: TorrentLocationFlow) -> Bool {
        SwellStoreLifetime.active(store) && !store.state.showAddTorrent && !store.state.showRemoveConfirm && !controls.showSearch &&
        controls.editor == nil && controls.collectionEditor == nil && !controls.showCommandPalette && !location.busy
    }

    var canPresent: Bool { Self.canPresent(store, controls, location) }

    func canNavigate(_ direction: HistoryDirection) -> Bool {
        canPresent && directions.contains(direction)
    }

    func navigate(_ direction: HistoryDirection) {
        guard canPresent else { return }
        controls.navigate(direction, store: store)
    }

    func show(_ tab: TransferTab) {
        guard !ids.isEmpty, canPresent, let primary, primary.id == store.state.selectedTorrentId,
              current.ids.contains(primary.id),
              selectedCommands.entries.contains(where: LibraryTransferIdentity(primary).matches) else { return }
        if controls.presentation == .list { controls.presentation = .split }
        tab.select(in: store)
    }

    // Add, Open and Search share the committed destination with the
    // Settings editor. Never start a review against an uncommitted draft.
    func add() {
        guard canPresent, !store.state.showSettings else { return }
        store.send(.showAddTorrent)
    }

    func search() {
        guard canPresent, !store.state.showSettings else { return }
        controls.showSearch = true
    }

    func toggleDetails() {
        guard canPresent else { return }
        let live = current
        guard !live.ids.isEmpty else { return }
        controls.presentation = live.showingDetails ? .list : .split
    }

    func togglePause() {
        guard canPresent else { return }
        let resume = prefersResume
        let valid = selectedCommands.entries.filter { resume ? $0.canResumeFromMenu : $0.canPause }
        guard !valid.isEmpty else { return }
        store.send(.library(valid.map(\.id), resume ? "resume" : "pause"))
    }

    func remove() {
        guard canRemove, canPresent, let item = selectedCommands.entries.first, item.canRevise else { return }
        let id = item.id
        store.send(.showRemoveConfirm(torrentId: id))
    }

    func selectAll() {
        guard canPresent else { return }
        // Re-evaluate the current filter. An equally sized set of matches can
        // change without invalidating the menu (for example during a search).
        let visible = controls.visibleRows(store.state.torrents)
        controls.select(Set(visible.map(\.id)), rows: visible, store: store)
    }

    var selectedCommands: LibraryCommands {
        let expected = Set(targets.map(\.identity))
        let current = controls.index.entries(ids, in: store.state.torrents)
        let matches = current.count == ids.count && expected.count == ids.count &&
            Set(current.map(LibraryTransferIdentity.init)) == expected
        return LibraryCommands(store: store, entries: matches ? current : [], controls: controls, location: location)
    }
}

// A Menu can keep a child with the same controls reference even as its
// parent updates. Give each picker its selected value as a view input.
// The menu bar gets these values from its pinned tracking snapshot.
struct LibraryStatusPicker: View {
    let controls: TorrentLibraryControls
    let selected: LibraryFilter
    let total: Int
    let counts: [String: Int]

    var body: some View {
        Picker("Status", selection: Binding(get: { selected }, set: { controls.filter = $0 })) {
            ForEach(LibraryFilter.allCases, id: \.self) { filter in
                let count = filter == .all ? total : counts[filter.state, default: 0]
                Label("\(filter.rawValue) (\(count))", systemImage: filter.symbol).tag(filter)
            }
        }
    }
}

struct LibrarySortCommands: View {
    let controls: TorrentLibraryControls
    let order: LibraryOrder
    let reversed: Bool
    let compactRows: Bool

    var body: some View {
        Picker("Sort By", selection: Binding(get: { order }, set: {
            if $0 != controls.order { controls.sort(by: $0) }
        })) {
            ForEach(LibraryOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        Toggle("Reverse Order", isOn: Binding(get: { reversed }, set: { controls.reversed = $0 }))
        Divider()
        Toggle("Compact Rows", isOn: Binding(get: { compactRows }, set: { controls.compactRows = $0 }))
    }
}

struct LibraryFilterCommands: View {
    let context: LibraryCommandContext

    var body: some View {
        let c = context.controls
        LibraryStatusPicker(controls: c, selected: context.filter, total: context.counts.values.reduce(0, +),
                            counts: context.counts)
        LibraryGroupPicker(controls: c, selected: context.group, labels: context.labels)
        SmartCollectionMenu(controls: c, state: context.smartCollections)
        Button("Clear Filters", action: c.clearFilters).disabled(!context.isFiltered)
        Divider()
        LibrarySortCommands(controls: c, order: context.order, reversed: context.reversed,
                            compactRows: context.compactRows)
        Divider()
        Button("Edit Automatic Groups…") { c.editor = .rules }
        Button("Select All Visible", action: context.selectAll).disabled(context.rows.isEmpty)
    }
}

struct TorrentMenuCommands: Commands {
    let store: GUIStore
    @FocusedValue(\.torrentLibrary) private var library

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            SwellUpdateButton()
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { TorrentSettingsWindow.open(store) }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(library?.canPresent == false && library?.settingsOpen != true)
        }
        CommandGroup(replacing: .newItem) {
            Button("Add Torrent…") { library?.add() }
                .keyboardShortcut("n")
                .disabled(library?.canPresent != true || library?.settingsOpen == true)
            Button("Search Torrents…") { library?.search() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(library?.canPresent != true || library?.settingsOpen == true)
            Divider()
            Button("Back Up Library…") { LibraryBackup.export(store: store) }
                .disabled(library?.canPresent != true || library?.settingsOpen == true)
            Button("Restore Library…") { LibraryBackup.restore(store: store) }
                .disabled(library?.canPresent != true || library?.settingsOpen == true)
        }
        CommandGroup(replacing: .help) {
            Button("Swell Help", action: TorrentHelpWindow.show)
                .keyboardShortcut("?", modifiers: .command)
        }
        CommandGroup(after: .sidebar) {
            Button("Command Palette…") { library?.openCommandPalette() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(library?.canPresent != true || library?.settingsOpen == true)
            Button("Activity…") { ActivityWindow.show(store) }
                .disabled(library?.canPresent != true)
            Divider()
            Button("Back") { library?.navigate(.back) }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(library?.canNavigate(.back) != true)
            Button("Forward") { library?.navigate(.forward) }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(library?.canNavigate(.forward) != true)
            Divider()
            Button(library?.sidebarVisible == false ? "Show Sidebar" : "Hide Sidebar") {
                store.send(.toggleSidebar)
            }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(library?.canPresent != true)
            Button("Filter Torrents") {
                if TorrentSettingsWindow.focusSearch() { return }
                if !store.state.sidebarVisible && library?.tableLayout == false { store.send(.toggleSidebar) }
                library?.controls.searchFocus = true
            }
                .keyboardShortcut("f")
                .disabled(library?.canPresent != true)
            if let library {
                Menu("Layout") {
                    Picker("Layout", selection: Binding(get: { library.tableLayout }, set: {
                        library.controls.tableLayout = $0
                        if !store.state.sidebarVisible { store.send(.toggleSidebar) }
                    })) {
                        Text("Torrent Sidebar").tag(false)
                        Text("Transfer Table").tag(true)
                    }
                    .pickerStyle(.inline)
                }
                .disabled(!library.canPresent)
                Menu("Filter and Sort") { LibraryFilterCommands(context: library) }
                    .disabled(!library.canPresent)
                if library.tableLayout {
                    Divider()
                    Button(library.detailsTitle, action: library.toggleDetails)
                        .keyboardShortcut("i")
                        .disabled(library.ids.isEmpty || !library.canPresent)
                    Button(library.controls.presentation == .detail ? "Show Transfer List" : "Expand Details") {
                        library.controls.presentation = library.controls.presentation == .detail ? .split : .detail
                    }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(library.ids.isEmpty || !library.canPresent)
                }
                Divider()
                ForEach(TransferTab.allCases, id: \.self) { tab in
                    Toggle(tab.title, isOn: Binding(get: { library.activeTab == tab },
                                                    set: { _ in library.show(tab) }))
                    .keyboardShortcut(KeyEquivalent(Character(String(tab.rawValue + 1))))
                    .disabled(library.ids.isEmpty || !library.canPresent)
                }
            }
        }
        CommandMenu("Transfer") {
            if let library, !library.ids.isEmpty {
                library.selectedCommands.disabled(!library.canPresent)
            } else {
                Button("Pause") {}.disabled(true)
                Button("Resume") {}.disabled(true)
            }
            Divider()
            Button("Pause All") { store.send(.pauseAll) }
                .disabled(library?.canPauseAll != true || library?.canPresent != true)
            Button("Resume All") { store.send(.resumeAll) }
                .disabled(library?.canResumeAll != true || library?.canPresent != true)
            SwellProfiles.menu(store: store)
                .disabled(library?.canPresent != true || library?.settingsOpen == true)
            if let library, library.undoRevision > 0 {
                Divider()
                Button("Undo \(library.undoTitle)") {
                    guard library.canPresent, store.state.undoRevision == library.undoRevision else { return }
                    store.send(.library([], "undo", String(library.undoRevision)))
                }
                .disabled(!library.canPresent || library.settingsOpen)
            }
        }
    }
}
