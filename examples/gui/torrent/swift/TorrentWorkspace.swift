import SwiftUI
private typealias WorkspaceState = SwiftUI.State

enum LibraryPresentation: String, CaseIterable {
    case split = "List and Details", list = "List Only", detail = "Details Only"
}

private enum LibraryDestination: Hashable {
    case status(LibraryFilter)
    case group(LibraryGroup)
    case collection(UUID)
}

/// A source list selects a collection. Filtering a collection by tag *and*
/// status is still available through the toolbar filter menu.
private struct TransferSidebar: View {
    @ObservedObject var controls: TorrentLibraryControls
    let total: Int
    let counts: [String: Int]
    let labels: [String]
    let groups: [LibraryGroup: Int]

    private var selection: Binding<LibraryDestination?> {
        Binding(get: {
            if let id = controls.collectionID { return .collection(id) }
            return controls.group == .all ? .status(controls.filter) : .group(controls.group)
        }, set: { target in
            guard let target else { return }
            if controls.presentation == .detail { controls.presentation = .split }
            switch target {
            case .status(let status):
                controls.collectionID = nil
                controls.group = .all
                controls.filter = status
            case .group(let group):
                controls.collectionID = nil
                controls.filter = .all
                controls.group = group
            case .collection(let id):
                controls.showCollection(id)
            }
        })
    }

    @WorkspaceState private var showMore = false

    private static let main: [LibraryFilter] = [.all, .downloading, .seeding, .queued, .paused]
    private static let secondary: [LibraryFilter] = [.checking, .moving, .selected, .idle]
    private static let attention: [LibraryFilter] = [.waiting, .error]

    private func visible(_ filter: LibraryFilter) -> Bool {
        counts[filter.state, default: 0] > 0 || filter == controls.filter
    }

    private func accent(_ filter: LibraryFilter) -> Color {
        switch filter {
        case .error: .red
        case .seeding, .selected: .green
        case .waiting: .orange
        case .paused, .idle, .queued: .secondary
        default: .accentColor
        }
    }

    private func title(_ filter: LibraryFilter) -> String {
        switch filter {
        case .waiting: "Drive Offline"
        case .selected: "Files Complete"
        case .idle: "No Files Selected"
        default: filter.rawValue
        }
    }

    private func destination(_ filter: LibraryFilter) -> some View {
        Label {
            Text(title(filter)).lineLimit(1).minimumScaleFactor(0.9)
        } icon: {
            if controls.collectionID == nil && controls.group == .all && controls.filter == filter {
                Image(systemName: filter.symbol)
            } else {
                Image(systemName: filter.symbol).foregroundStyle(accent(filter))
            }
        }
        .badge(filter == .all ? total : counts[filter.state, default: 0])
        .tag(LibraryDestination.status(filter))
        .help(filter.rawValue)
    }

    private func group(_ value: LibraryGroup) -> some View {
        Label {
            Text(value.title).lineLimit(1).truncationMode(.middle)
        } icon: {
            if value == .untagged {
                Image(systemName: "circle").font(.caption).foregroundStyle(.secondary)
            } else {
                Circle().fill(LibraryGroup.tagColor(value.title)).frame(width: 11, height: 11)
                    .overlay { Circle().strokeBorder(.white.opacity(controls.group == value ? 0.9 : 0), lineWidth: 1) }
            }
        }
        .badge(groups[value] ?? 0)
        .tag(LibraryDestination.group(value))
        .help(value.title)
    }

    var body: some View {
        let extra = Self.secondary.filter(visible)
        let problems = Self.attention.filter(visible)
        List(selection: selection) {
            Section("Transfers") {
                ForEach(Self.main, id: \.self) { destination($0) }
                if !extra.isEmpty {
                    if showMore {
                        ForEach(extra, id: \.self) { destination($0) }
                    }
                    Button { showMore.toggle() } label: {
                        Label(showMore ? "Fewer Filters" : "More Filters",
                              systemImage: showMore ? "chevron.up.circle" : "chevron.down.circle")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show or hide additional transfer states")
                }
            }
            if !problems.isEmpty {
                Section("Needs Attention") {
                    ForEach(problems, id: \.self) { destination($0) }
                }
            }
            Section("Smart Collections") {
                ForEach(controls.smartCollections) { item in
                    Label(item.name, systemImage: "folder.badge.gearshape")
                        .lineLimit(1).truncationMode(.middle).help(item.name)
                        .tag(LibraryDestination.collection(item.id))
                        .contextMenu {
                            Button("Edit Smart Collection…") { controls.beginCollectionEditor(item.id) }
                        }
                }
                Button {
                    controls.beginCollectionEditor()
                } label: {
                    Label("New Collection…", systemImage: "plus.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("New Smart Collection")
            }
            Section("Tags") {
                ForEach(labels, id: \.self) { name in group(.tag(name)) }
                if (!labels.isEmpty && groups[.untagged, default: 0] > 0) || controls.group == .untagged {
                    group(.untagged)
                }
                Button { controls.editor = .rules } label: {
                    Label("Group Rules…", systemImage: "slider.horizontal.3")
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Edit Automatic Groups")
            }
        }
        .environment(\.defaultMinListRowHeight, 31)
        .listStyle(.sidebar)
        .onChange(of: controls.filter, initial: true) { _, value in
            if Self.secondary.contains(value) { showMore = true }
        }
        .accessibilityLabel("Transfer collections")
    }
}

enum TransferTab: Int, CaseIterable {
    case overview, files, peers, trackers, pieces

    var title: String {
        switch self {
        case .overview: "Overview"
        case .files: "Files"
        case .peers: "Peers"
        case .trackers: "Trackers"
        case .pieces: "Pieces"
        }
    }

    @MainActor func select(in store: GUIStore) {
        if store.state.detailTab != rawValue { store.send(.setDetailTab(tab: rawValue)) }
    }
}

/// Keep the expensive pane fields together, scoped to the visible tab.
/// A cached pane never subscribes to the store or retains another tab's data.
struct PaneDetails: Equatable {
    var history = "", report = "", map = "", availability = "", requests = "", layout = ""

    init() {}
    init(tab: Int, history: String, report: String, map: String, availability: String, requests: String, layout: String) {
        switch TransferTab(rawValue: tab) ?? .overview {
        case .overview:
            self.history = history
            self.report = report
        case .pieces:
            self.map = map
            self.availability = availability
            self.requests = requests
            self.layout = layout
        default: break
        }
    }
}

/// A hidden pane keeps its last rows and scroll position without subscribing
/// to changes or holding data from other transfers.
struct PaneRows {
    var id = -1
    var torrent: Torrent?
    var files: [TorrentFile] = []
    var peers: [PeerInfo] = []
    var trackers: [TrackerInfo] = []
    var exchange = ""
    var details = PaneDetails()

    func hasSameInputs(as previous: Self) -> Bool {
        id == previous.id && torrent == previous.torrent && exchange == previous.exchange && details == previous.details &&
            LibraryIndex.sharesStorage(files, previous.files) &&
            LibraryIndex.sharesStorage(peers, previous.peers) &&
            LibraryIndex.sharesStorage(trackers, previous.trackers)
    }
}

/// One lazy host per tab. Each host gets a snapshot for a single transfer.
struct TransferPanes: NSViewRepresentable, Equatable {
    let store: GUIStore
    let tab: Int
    let isDark: Bool
    let selectedID: Int
    let torrents: [Torrent]
    let files: [TorrentFile]
    let peers: [PeerInfo]
    let trackers: [TrackerInfo]
    let exchange: String
    var details = PaneDetails()
    var obscured = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store, lhs.obscured == rhs.obscured else { return false }
        if lhs.obscured { return true }
        guard lhs.tab == rhs.tab, lhs.selectedID == rhs.selectedID,
              lhs.isDark == rhs.isDark, lhs.details == rhs.details else { return false }
        switch TransferTab(rawValue: lhs.tab) ?? .overview {
        case .overview: break
        case .files, .pieces:
            guard LibraryIndex.sharesStorage(lhs.files, rhs.files) else { return false }
        case .peers:
            guard LibraryIndex.sharesStorage(lhs.peers, rhs.peers) else { return false }
        case .trackers:
            guard LibraryIndex.sharesStorage(lhs.trackers, rhs.trackers), lhs.exchange == rhs.exchange else { return false }
        }
        if LibraryIndex.sharesStorage(lhs.torrents, rhs.torrents) { return true }
        if let changes = LibraryRowTransition.changedOffsets(from: lhs.torrents, to: rhs.torrents) {
            // A validated indexed patch preserves each transfer's ID.
            return changes.allSatisfy { offset in
                lhs.torrents[offset].id != lhs.selectedID || lhs.torrents[offset] == rhs.torrents[offset]
            }
        }
        return lhs.torrents.first { $0.id == lhs.selectedID } == rhs.torrents.first { $0.id == rhs.selectedID }
    }

    func rows(for tab: TransferTab) -> PaneRows {
        var rows = PaneRows(id: selectedID, torrent: torrents.first { $0.id == selectedID }, details: details)
        switch tab {
        case .files, .pieces: rows.files = files
        case .peers: rows.peers = peers
        case .trackers:
            rows.trackers = trackers
            rows.exchange = exchange
        case .overview: break
        }
        return rows
    }

    struct Pane: View {
        let store: GUIStore
        let tab: TransferTab
        let isDark: Bool
        let rows: PaneRows

        @ViewBuilder var body: some View {
            switch tab {
            case .overview: Component_DetailOverview(store: store, isDark: isDark, rows: rows)
            case .files: Component_DetailFiles(store: store, isDark: isDark, rows: rows)
            case .peers: Component_DetailPeers(store: store, isDark: isDark, rows: rows)
            case .trackers: Component_DetailTrackers(store: store, isDark: isDark, rows: rows)
            case .pieces: Component_DetailPieces(store: store, isDark: isDark, rows: rows)
            }
        }
    }

    final class Container: NSView {
        private struct TableOwner: Equatable {
            let store: ObjectIdentifier
            let transfer: LibraryTransferIdentity?
        }

        private var hosts: [TransferTab: NSHostingView<Pane>] = [:]
        private var active: TransferTab?
        private var selection: Int?
        private var tableOwner: TableOwner?

        func present(_ config: TransferPanes) {
            // A hidden window may be created or change selection via the
            // menu extra. On reveal reconcile once against the last *shown*
            // owner, including transfers that have reused the same numeric ID.
            guard !config.obscured else { return }
            let tab = TransferTab(rawValue: config.tab) ?? .overview
            let rows = config.rows(for: tab)
            let owner = TableOwner(store: ObjectIdentifier(config.store),
                                   transfer: rows.torrent.map(LibraryTransferIdentity.init))
            // Some table children key editors and inspector state by numeric
            // ID. A new transfer with that same ID must get fresh hosts.
            let replaced = selection == config.selectedID && tableOwner != nil && owner != tableOwner
            // Hiding a focused table makes AppKit pick the next key view,
            // often an unrelated toolbar button or search field. Resign
            // before hiding or reusing its host for a different transfer.
            if active != tab || selection != config.selectedID || replaced,
               let active, let outgoing = hosts[active], let window,
               let responder = window.firstResponder as? NSView,
               responder.isDescendant(of: outgoing) {
                window.makeFirstResponder(nil)
            }
            if selection != config.selectedID || replaced {
                for key in TransferTab.allCases where replaced || key != tab {
                    hosts.removeValue(forKey: key)?.removeFromSuperview()
                }
                if replaced && active == tab { active = nil }
                selection = config.selectedID
                tableOwner = nil
            }
            tableOwner = owner
            let pane = Pane(store: config.store, tab: tab, isDark: config.isDark, rows: rows)
            let view: NSHostingView<Pane>
            if let cached = hosts[tab] {
                view = cached
                let previous = cached.rootView
                if previous.store !== config.store || previous.isDark != config.isDark ||
                    !pane.rows.hasSameInputs(as: previous.rows) {
                    cached.rootView = pane
                }
            } else {
                view = NSHostingView(rootView: pane)
                view.sizingOptions = []
                view.autoresizingMask = [.width, .height]
                hosts[tab] = view
            }
            guard active != tab else { return }
            if let active {
                hosts[active]?.isHidden = true
            }
            self.active = tab
            if view.frame != bounds { view.frame = bounds }
            if view.superview == nil { addSubview(view) }
            view.isHidden = false
        }
    }

    func makeNSView(context: Context) -> Container { Container(frame: .zero) }
    func updateNSView(_ view: Container, context: Context) { view.present(self) }
}

struct TransferTabPicker: View {
    let store: GUIStore
    let active: Int
    @EnvironmentObject private var controls: TorrentLibraryControls

    var body: some View {
        if controls.tableLayout {
            tablePicker
        } else {
            Component_TransferTabs(store: store, isDark: scheme == .dark, active: active)
        }
    }
    @Environment(\.colorScheme) private var scheme

    private var tablePicker: some View {
        let expanded = controls.presentation == .detail
        let title = expanded ? "Show Transfer List" : "Expand Details"
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            Picker("Transfer details", selection: Binding(get: { active }, set: { value in
                TransferTab(rawValue: value)?.select(in: store)
            })) {
                ForEach(TransferTab.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 414)
            Spacer(minLength: 0)
            Button {
                controls.presentation = expanded ? .split : .detail
            } label: {
                Label(title, systemImage: expanded
                    ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(title)
        }
        .padding(.leading, 38)
        .padding(.trailing, 16)
        .padding(.vertical, 10)
    }
}

/// Keep static navigation, search and menu identities alive as live bridge
/// snapshots change. Detail panes observe their own fields independently.
struct TorrentLibrary: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let torrents: [Torrent]
    let selectedID: Int
    var sidebarVisible = true
    var settingsOpen = false
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.isDark == rhs.isDark && lhs.selectedID == rhs.selectedID &&
            lhs.sidebarVisible == rhs.sidebarVisible && lhs.settingsOpen == rhs.settingsOpen &&
            LibraryIndex.sharesStorage(lhs.torrents, rhs.torrents)
    }

    var body: some View {
        let _ = (store.fieldChanges.changed_showAddTorrent, store.fieldChanges.changed_showRemoveConfirm)
        let snapshot = TransferSnapshot(store: store, controls: controls, location: location,
                                        torrents: torrents, selectedID: selectedID)
        LibraryNavigation(store: store, isDark: isDark, sidebarVisible: sidebarVisible,
                          summary: LibrarySummary(snapshot.context, total: torrents.count))
            .equatable()
    }
}

/// Keep navigation independent of live row values and of which particular
/// transfer is selected. Actions resolve the current selection on invocation.
struct LibrarySummary: Equatable {
    let total: Int
    let counts: [String: Int]
    let labels: [String]
    let groups: [LibraryGroup: Int]
    let subtitle: String
    let canToggle, settingsOpen, hasSelection, canPresent: Bool
    // The toolbar must refresh at history boundaries even if selection,
    // library counts and the rest of the toolbar are unchanged.
    let directions: Set<HistoryDirection>
    let pauseTitle: String
    let filtered, compactRows, tableLayout: Bool
    // Equal row counts need not mean the same title or toolbar.
    let filter: LibraryFilter
    let group: LibraryGroup
    let smartCollections: SmartCollectionMenuState
    let presentation: LibraryPresentation
    let order: LibraryOrder
    let reversed: Bool

    @MainActor init(_ context: LibraryCommandContext, total: Int) {
        self.total = total
        let controls = context.controls
        counts = controls.index.stateCounts
        labels = controls.index.labels
        groups = controls.index.groupCounts
        canToggle = context.canToggle
        pauseTitle = context.pauseTitle
        settingsOpen = context.settingsOpen
        canPresent = context.canPresent
        directions = controls.directions
        hasSelection = !context.ids.isEmpty
        compactRows = context.compactRows
        tableLayout = context.tableLayout
        filter = controls.filter
        group = controls.group
        smartCollections = context.smartCollections
        presentation = controls.presentation
        order = controls.order
        reversed = controls.reversed
        filtered = context.isFiltered
        let count = context.rows.count
        if controls.presentation == .detail, let primary = context.primary { subtitle = primary.name }
        else if context.ids.count > 1 { subtitle = "\(context.ids.count) of \(count) selected" }
        else if count != total { subtitle = "\(count) of \(total) torrents" }
        else { subtitle = count == 1 ? "1 torrent" : "\(count) torrents" }
    }
}

/// Presenting a search field can leave the table as first responder after
/// a split-view resize. Treat ⌘F as a new focus request each time.
private struct LibraryFind: ViewModifier {
    @ObservedObject var controls: TorrentLibraryControls
    let placement: SearchFieldPlacement
    @FocusState private var focused: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.searchable(text: $controls.query, placement: placement, prompt: "Filter Torrents")
                .searchFocused($focused)
                .onChange(of: controls.searchFocus, initial: true) { _, requested in
                    guard requested else { return }
                    focused = true
                    controls.searchFocus = false
                }
        } else {
            content.searchable(text: $controls.query, isPresented: $controls.searchFocus,
                               placement: placement, prompt: "Filter Torrents")
        }
    }
}

extension GUIStore {
    /// The native toolbar can retain its original binding across split-view
    /// updates. Read live state on every click and observe the field so the
    /// toolbar's Show/Hide label updates too.
    var libraryColumnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(get: {
            let _ = self.fieldChanges.changed_sidebarVisible
            return self.state.sidebarVisible ? .all : .detailOnly
        }, set: { value in
            let visible = value != .detailOnly
            if self.state.sidebarVisible != visible { self.send(.toggleSidebar) }
        })
    }
}

private struct LibraryNavigation: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let sidebarVisible: Bool
    let summary: LibrarySummary
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.isDark == rhs.isDark && lhs.sidebarVisible == rhs.sidebarVisible &&
            lhs.summary == rhs.summary
    }

    @ViewBuilder private func editor(_ editor: LibraryEditor) -> some View {
        switch editor {
        case .rules:
            LibraryRuleEditor(controls: controls).neutralInitialFocus()
        case .tag(let ids):
            LibraryTagEditor(count: ids.count) { controls.applyTag($0, to: ids, store: store) }
        }
    }

    private var collectionName: String {
        var titles: [String] = []
        if let collection = summary.smartCollections.selected { titles.append(collection.name) }
        if controls.group != .all { titles.append(controls.group.title) }
        if controls.filter != .all || titles.isEmpty { titles.append(controls.filter.rawValue) }
        return titles.joined(separator: " · ")
    }

    var body: some View {
        // A fresh split view starts at its ideal width. Bound that first
        // proposal too, or AppKit clips both sides of a half-screen window.
        GeometryReader { area in
            columns(sidebarLimit: min(420, max(248, area.size.width - 462)))
        }
        // A menu action can request a sheet without changing the layout.
        // Keep presentation outside the size-dependent column builder.
        .modifier(TorrentSearchPresentation(store: store, isPresented: $controls.showSearch))
        .modifier(CommandPalettePresentation(store: store, controls: controls, location: location))
        .sheet(item: $controls.editor, content: editor)
        .sheet(item: $controls.collectionEditor) { item in
            SmartCollectionEditor(controls: controls, item: item)
        }
    }

    private func columns(sidebarLimit: CGFloat) -> some View {
        let context = TransferSnapshot(store: store, controls: controls, location: location).context
        let ideal = min(sidebarLimit, 328)
        return NavigationSplitView(columnVisibility: store.libraryColumnVisibility) {
            if controls.tableLayout {
                TransferSidebar(controls: controls, total: summary.total, counts: summary.counts,
                                labels: summary.labels, groups: summary.groups)
                    .navigationSplitViewColumnWidth(min: 210, ideal: 218, max: 290)
            } else {
                Component_TorrentSidebar(store: store, isDark: isDark)
                    .frame(minWidth: 248, idealWidth: ideal, maxWidth: sidebarLimit)
                    .modifier(LibraryFind(controls: controls, placement: .sidebar))
                    .navigationSplitViewColumnWidth(min: 248, ideal: ideal, max: sidebarLimit)
            }
        } detail: {
            let workspace = VStack(spacing: 0) {
                Component_LiveWorkspace(store: store, isDark: isDark)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                Component_StatusBar(store: store, isDark: isDark)
            }
            .frame(minWidth: controls.tableLayout ? 480 : 460, maxWidth: .infinity,
                   minHeight: 0, maxHeight: .infinity)
            .background(.background)
            .navigationTitle(controls.tableLayout ? collectionName : "Swell")
            .navigationSubtitle(summary.subtitle)
            .toolbar { TransferToolbar(context: context) }
            if controls.tableLayout {
                workspace.modifier(LibraryFind(controls: controls, placement: .toolbar))
            } else {
                workspace
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: summary.labels, initial: true) { _, available in
            let group = controls.group.available(in: available)
            if group != controls.group { controls.group = group }
        }
        .onDisappear { controls.index = LibraryIndex() }
    }
}

/// Publishing the focused value also invalidates its observer. Keep that
/// second pass local to the menu, outside the selection and table projection.
private struct WorkspaceMenuPublication: ViewModifier {
    let context: LibraryCommandContext
    @StateObject private var menu = LibraryMenuSource()

    func body(content: Content) -> some View {
        content.focusedSceneValue(\.torrentLibrary, menu.value)
            .onChange(of: context, initial: true) { _, context in menu.update(context) }
    }
}

/// Observe row values here, below the toolbar. Changing the command target
/// updates the main menu even when the visible toolbar is identical.
struct LiveTransferWorkspace: View {
    let store: GUIStore
    let isDark: Bool
    let torrents: [Torrent]
    let selectedID: Int
    let settingsOpen: Bool
    // Declarative inputs subscribe the generated host to independent menu
    // changes even while every torrent is paused and the rows stay identical.
    let bandwidthState, undoTitle: String
    let undoRevision: Int
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow

    @ViewBuilder private func workspace(_ context: LibraryCommandContext) -> some View {
        let visible = !context.ids.isEmpty
        if !controls.tableLayout && !torrents.isEmpty {
            if visible {
                Component_TorrentDetail(store: store, isDark: isDark)
            } else {
                EmptyTransferDetail(store: store, noMatches: context.rows.isEmpty,
                                    sidebarVisible: store.state.sidebarVisible)
            }
        } else if torrents.isEmpty {
            ContentUnavailableView {
                Label {
                    Text("Add Your First Torrent")
                } icon: {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 86, height: 86)
                }
            } description: {
                Text("Drop a torrent file here or paste a magnet link to get started.")
            } actions: {
                Button("Add Torrent…", action: context.add).buttonStyle(.borderedProminent)
                    .disabled(settingsOpen)
                Button("Search Torrents…", action: context.search).disabled(settingsOpen)
            }
        } else if context.rows.isEmpty {
            ContentUnavailableView {
                Label("No Matching Torrents", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("Clear Filters", action: controls.clearFilters)
            }
        } else {
            VSplitView {
                if controls.presentation != .detail || !visible {
                    TransferTable(library: context, torrents: torrents, isDark: isDark, obscured: store.libraryWindow.covered)
                        .frame(maxWidth: .infinity, minHeight: 128, idealHeight: 348, maxHeight: .infinity)
                }
                if controls.presentation != .list && visible {
                    Component_TorrentDetail(store: store, isDark: isDark)
                        .frame(maxWidth: .infinity, minHeight: 245, idealHeight: 306, maxHeight: .infinity)
                }
            }
        }
    }

    var body: some View {
        // Sheet dismissal must re-enable commands even on a paused library
        // where neither the current selection nor the rows have changed.
        let _ = (store.fieldChanges.changed_showAddTorrent, store.fieldChanges.changed_showRemoveConfirm)
        let _ = (store.fieldChanges.changed_detailTab, store.fieldChanges.changed_sidebarVisible)
        let snapshot = TransferSnapshot(store: store, controls: controls, location: location,
                                        torrents: torrents, selectedID: selectedID)
        let visit = TransferVisit(store: store, controls: controls, primary: snapshot.context.primary)
        let deadline = store.libraryWindow.covered ? nil : controls.index.nextCollectionChange
        workspace(snapshot.context)
            .task(id: deadline) {
                guard let change = deadline else { return }
                // Sheet, table and sidebar readers share the same index. Only
                // invalidate it at a boundary, even with no transfers running.
                while !Task.isCancelled {
                    let remaining = change - Date.now.timeIntervalSince1970
                    if remaining <= 0 {
                        // A menu query may have already advanced the shared
                        // index without redrawing this mounted workspace.
                        controls.objectWillChange.send()
                        return
                    }
                    do { try await Task.sleep(for: .seconds(min(remaining, 60))) } catch { return }
                }
            }
            .modifier(WorkspaceMenuPublication(context: snapshot.context))
            .onChange(of: snapshot.selection, initial: true) { _, target in
                controls.reconcile(target, store: store)
            }
            .onChange(of: controls.index.torrentIDs) { _, _ in controls.pruneVisits(store: store) }
            .onChange(of: visit, initial: true) { _, next in
                if !snapshot.selection.hidden { controls.recordVisit(next, store: store) }
            }
    }
}

private struct TransferToolbar: ToolbarContent {
    let context: LibraryCommandContext

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { context.navigate(.back) } label: {
                Label("Back", systemImage: "chevron.backward")
            }
            .disabled(!context.canNavigate(.back))
            .help("Back (⌘[)")
            Button { context.navigate(.forward) } label: {
                Label("Forward", systemImage: "chevron.forward")
            }
            .disabled(!context.canNavigate(.forward))
            .help("Forward (⌘])")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: context.add) {
                Label("Add Torrent…", systemImage: "plus")
            }
            .disabled(context.settingsOpen || !context.canPresent)
            .help(context.settingsOpen ? "Finish editing Settings before adding a torrent." : "Add Torrent (⌘N)")
            Button(action: context.search) {
                Label("Search Torrents…", systemImage: "globe")
            }
            .disabled(context.settingsOpen || !context.canPresent)
            .help(context.settingsOpen ? "Finish editing Settings before reviewing a new torrent." : "Search Torrents (⇧⌘F)")
        }
        if #available(macOS 26, *) { ToolbarSpacer(.flexible, placement: .primaryAction) }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: { context.current.togglePause() }) {
                Label(context.pauseTitle, systemImage: context.prefersResume ? "play.fill" : "pause.fill")
            }
            .disabled(!context.canToggle)
            .help(context.pauseTitle)
            LibraryActionsMenu(context: context)
                .fixedSize()
                .disabled(context.ids.isEmpty || !context.canPresent)
                .help("Actions for Selected Torrents")
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        if context.tableLayout {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    LibraryFilterCommands(context: context)
                } label: {
                    Label("Filter and Sort", systemImage: context.isFiltered
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .help("Filter and Sort")
                Button(action: { context.current.toggleDetails() }) {
                    Label(context.detailsTitle, systemImage: context.showingDetails
                          ? "rectangle.bottomthird.inset.filled" : "rectangle.split.1x2")
                }
                .disabled(context.ids.isEmpty)
                .help(context.detailsTitle)
            }
            if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                ForEach(SettingsPane.Section.allCases, id: \.self) { section in
                    if section != .app { Divider() }
                    ForEach(SettingsPane.allCases.filter { $0.section == section }, id: \.self) { pane in
                        Button { TorrentSettingsWindow.open(context.store, pane: pane) } label: {
                            Label(pane.title + "…", systemImage: pane.symbol)
                        }
                        .help(pane.help)
                    }
                }
            } label: {
                Label("Settings…", systemImage: "gearshape")
            } primaryAction: {
                TorrentSettingsWindow.open(context.store)
            }
            .disabled(!context.canPresent && !context.settingsOpen)
            .help("Settings (⌘,) or choose a settings pane")
        }
    }
}

/// Resolve the transfer, gateway address and diagnostics only while the
/// popover is open. The status button alone never needs the selected row.
private struct TransferNetworkDetails: View {
    let store: GUIStore
    let isDark: Bool
    @WorkspaceState private var snapshot: Snapshot

    private struct Snapshot: Equatable {
        let nodes: Int
        let mapping: PortMappingStatus
        let label, explanation, address: String
        let title, protocols, discovery: String

        init(_ state: GUIState) {
            nodes = state.statusDhtNodes
            mapping = state.mappingStatus
            label = state.mappingHeading
            explanation = state.mappingDetails
            address = gatewayDetected(state.natProtocol) ? state.natExternalIp : ""
            if let row = state.torrents.first(where: { $0.id == state.selectedTorrentId }), row.showsProtocolFlags {
                title = row.name
                var features: [String] = []
                if row.protocolDhtEnabled { features.append("DHT") }
                if row.protocolPexEnabled { features.append("Peer exchange") }
                if row.protocolUtpEnabled { features.append("uTP") }
                if row.protocolWebTorrentEnabled { features.append("WebTorrent") }
                if row.protocolHolepunchEnabled { features.append("Hole punching") }
                protocols = features.joined(separator: " · ")
                discovery = row.showsLsdFlag ? row.lsdDetails : ""
            } else {
                title = ""
                protocols = ""
                discovery = ""
            }
        }
    }

    init(store: GUIStore, isDark: Bool) {
        self.store = store
        self.isDark = isDark
        _snapshot = WorkspaceState(initialValue: Snapshot(store.state))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Network").font(.headline)
            LabeledContent("DHT nodes", value: snapshot.nodes.formatted())
            Text("The routing table is shared by all torrents. See Peers → History for individual connections.")
                .foregroundStyle(.secondary)
                .font(.callout)
            Divider()
            Label(snapshot.label, systemImage: snapshot.mapping.symbol)
                .foregroundStyle(snapshot.mapping.color(isDark))
            if !snapshot.explanation.isEmpty {
                Text(snapshot.explanation).textSelection(.enabled).font(.callout)
            }
            if !snapshot.address.isEmpty {
                LabeledContent("External address", value: snapshot.address).textSelection(.enabled)
            }
            if !snapshot.title.isEmpty {
                Divider()
                Text(snapshot.title).font(.headline).lineLimit(2).truncationMode(.middle)
                if !snapshot.protocols.isEmpty { Text(snapshot.protocols) }
                if !snapshot.discovery.isEmpty {
                    Text("Local discovery").font(.callout.weight(.medium))
                    Text(snapshot.discovery).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .font(.body)
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(18)
        .frame(width: 350)
        .onReceive(store.$state.map(Snapshot.init).removeDuplicates()) { value in
            if value != snapshot { snapshot = value }
        }
    }
}

struct TransferNetworkButton: View {
    let store: GUIStore
    let isDark: Bool
    @WorkspaceState private var showing = false
    @WorkspaceState private var snapshot: Summary

    struct Summary: Equatable {
        let nodes: Int
        let mapping: PortMappingStatus
        let label: String

        init(_ state: GUIState) {
            nodes = state.statusDhtNodes
            mapping = state.mappingStatus
            label = state.mappingHeading
        }
    }

    init(store: GUIStore, isDark: Bool) {
        self.store = store
        self.isDark = isDark
        _snapshot = WorkspaceState(initialValue: Summary(store.state))
    }

    // SwiftUI can use the content builder from before the first click. Let
    // the presentation binding alone decide whether the popover is visible.
    var details: some View {
        TransferNetworkDetails(store: store, isDark: isDark).neutralInitialFocus()
    }

    var body: some View {
        let warning = [.cleanupWarning, .partial, .unavailable, .inactive].contains(snapshot.mapping)
        Button { showing.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    Image(systemName: warning ? "exclamationmark.triangle" : "network")
                        .foregroundStyle(warning ? Color.orange : Color.secondary)
                    Text("DHT \(snapshot.nodes.formatted())").monospacedDigit()
                }
                .fixedSize()
                Image(systemName: warning ? "exclamationmark.triangle" : "network")
                    .foregroundStyle(warning ? Color.orange : Color.secondary)
            }
        }
        .buttonStyle(.plain)
        .help("Show network status and port mappings")
        .accessibilityLabel("Network status")
        .accessibilityValue("\(snapshot.nodes) DHT nodes, \(snapshot.label)")
        .popover(isPresented: $showing) { details }
        .onChange(of: store.libraryWindow.covered) { _, covered in
            if !covered { snapshot = Summary(store.state) }
        }
        .onReceive(store.$state.map { [weak store] state in
            store?.libraryWindow.covered == false ? Summary(state) : nil
        }.removeDuplicates()) { value in
            if let value, value != snapshot { snapshot = value }
        }
    }
}

/// Only counts, tags and filter choices affect the header. Rate changes
/// redraw the visible AppKit rows without rebuilding a tracking menu.
private struct SidebarFilters: View {
    @ObservedObject var controls: TorrentLibraryControls
    let summary: LibrarySummary

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                Menu {
                    LibraryStatusPicker(controls: controls, selected: summary.filter, total: summary.total,
                                        counts: summary.counts)
                        .pickerStyle(.inline)
                    Divider()
                    SmartCollectionMenu(controls: controls, state: summary.smartCollections)
                } label: {
                    HStack(spacing: 5) {
                        Text(controls.filter.rawValue).font(.headline)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                }
                .fixedSize()
                .accessibilityLabel("Filter by status or smart collection")
                .help("Filter by status or smart collection")
                Spacer(minLength: 0)
                Menu {
                    LibraryGroupPicker(controls: controls, selected: summary.group, labels: summary.labels)
                        .pickerStyle(.inline)
                    Divider()
                    Button("Edit Automatic Groups…") { controls.editor = .rules }
                } label: { Label("Tags", systemImage: controls.group == .all ? "tag" : "tag.fill") }
                .labelStyle(.iconOnly).fixedSize().help("Filter by tag")
                Menu {
                    LibrarySortCommands(controls: controls, order: summary.order, reversed: summary.reversed,
                                        compactRows: summary.compactRows)
                        .pickerStyle(.inline)
                } label: { Label("Sort By", systemImage: "arrow.up.arrow.down") }
                .labelStyle(.iconOnly).fixedSize().help("Sort by " + controls.order.rawValue)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            if let item = summary.smartCollections.selected {
                HStack(spacing: 6) {
                    Button { controls.beginCollectionEditor(item.id) } label: {
                        Label(item.name, systemImage: "folder.badge.gearshape").lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.plain).help("Edit “\(item.name)”")
                    Spacer(minLength: 4)
                    Button { controls.collectionID = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("Clear Collection Filter").accessibilityLabel("Clear Collection Filter")
                }.font(.callout)
            }
            if controls.group != .all {
                HStack(spacing: 6) {
                    Label(controls.group.title, systemImage: "tag").lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button { controls.group = .all } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("Clear Tag Filter").accessibilityLabel("Clear Tag Filter")
                }.font(.callout)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

struct EmptyTransferDetail: View {
    let store: GUIStore
    let noMatches: Bool
    let sidebarVisible: Bool
    @EnvironmentObject private var controls: TorrentLibraryControls
    var body: some View {
        ContentUnavailableView {
            Label(noMatches ? "No Matching Torrents" : "Select a Torrent",
                  systemImage: noMatches ? "line.3.horizontal.decrease.circle" : "sidebar.left")
        } actions: {
            if noMatches { Button("Clear Filters", action: controls.clearFilters) }
            if !sidebarVisible { Button("Show Sidebar") { store.send(.toggleSidebar) } }
        }
    }
}

struct SidebarTransfers: View {
    let store: GUIStore
    let selectedID: Int
    let isDark: Bool
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow

    var body: some View {
        // Let the table relinquish keyboard focus before the sidebar hides.
        let _ = store.fieldChanges.changed_sidebarVisible
        let _ = !store.libraryWindow.covered && store.fieldChanges.changed_torrents
        let torrents = store.state.torrents
        let context = TransferSnapshot(store: store, controls: controls, location: location,
                                       torrents: torrents, selectedID: selectedID).context
        VStack(spacing: 0) {
            SidebarFilters(controls: controls, summary: LibrarySummary(context, total: torrents.count))
            TransferTable(library: context, torrents: torrents, isDark: isDark, sidebar: true, obscured: store.libraryWindow.covered)
        }
    }
}
