import SwiftUI
private typealias WorkspaceState = SwiftUI.State

enum LibraryPresentation: String, CaseIterable {
    case split = "List and Details", list = "List Only", detail = "Details Only"
}

private enum LibraryDestination: Hashable {
    case status(LibraryFilter)
    case group(LibraryGroup)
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
            controls.group == .all ? .status(controls.filter) : .group(controls.group)
        }, set: { target in
            guard let target else { return }
            if controls.presentation == .detail { controls.presentation = .split }
            switch target {
            case .status(let status):
                controls.group = .all
                controls.filter = status
            case .group(let group):
                controls.filter = .all
                controls.group = group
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
            if controls.group == .all && controls.filter == filter {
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

/// A hidden table keeps its last rows and its scroll position, without
/// subscribing to live changes or keeping other transfers' data alive.
struct PaneRows {
    var id = -1
    var torrent: Torrent?
    var files: [TorrentFile] = []
    var peers: [PeerInfo] = []
    var trackers: [TrackerInfo] = []
    var exchange = ""
}

/// One lazy host per tab. AppKit can keep native table cells attached
/// between visits. Overview and Pieces observe live state directly, so
/// detach those hosts when inactive, including their asynchronous tasks.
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

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store, lhs.tab == rhs.tab, lhs.selectedID == rhs.selectedID,
              lhs.isDark == rhs.isDark else { return false }
        // Overview and Pieces observe their own fields. Only push a new
        // root into a table host when the visible table or its owner changed.
        switch TransferTab(rawValue: lhs.tab) ?? .overview {
        case .overview, .pieces: return true
        case .files:
            guard LibraryIndex.sharesStorage(lhs.files, rhs.files) else { return false }
        case .peers:
            guard LibraryIndex.sharesStorage(lhs.peers, rhs.peers) else { return false }
        case .trackers:
            guard LibraryIndex.sharesStorage(lhs.trackers, rhs.trackers), lhs.exchange == rhs.exchange else { return false }
        }
        return LibraryIndex.sharesStorage(lhs.torrents, rhs.torrents) ||
            lhs.torrents.first { $0.id == lhs.selectedID } == rhs.torrents.first { $0.id == rhs.selectedID }
    }

    func rows(for tab: TransferTab) -> PaneRows {
        var rows = PaneRows(id: selectedID, torrent: torrents.first { $0.id == selectedID })
        switch tab {
        case .files: rows.files = files
        case .peers: rows.peers = peers
        case .trackers:
            rows.trackers = trackers
            rows.exchange = exchange
        case .overview, .pieces: break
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
            case .overview: Component_DetailOverview(store: store, isDark: isDark)
            case .files: Component_DetailFiles(store: store, isDark: isDark, rows: rows)
            case .peers: Component_DetailPeers(store: store, isDark: isDark, rows: rows)
            case .trackers: Component_DetailTrackers(store: store, isDark: isDark, rows: rows)
            case .pieces: Component_DetailPieces(store: store, isDark: isDark)
            }
        }
    }

    final class Container: NSView {
        private var hosts: [TransferTab: NSHostingView<Pane>] = [:]
        private var active: TransferTab?
        private var selection: Int?

        func present(_ config: TransferPanes) {
            let tab = TransferTab(rawValue: config.tab) ?? .overview
            // Hiding a focused table makes AppKit pick the next key view,
            // often an unrelated toolbar button or search field. Resign
            // before hiding or reusing its host for a different transfer.
            if active != tab || selection != config.selectedID,
               let active, let outgoing = hosts[active], let window,
               let responder = window.firstResponder as? NSView,
               responder.isDescendant(of: outgoing) {
                window.makeFirstResponder(nil)
            }
            if selection != config.selectedID {
                for key in [TransferTab.files, .peers, .trackers] where key != tab {
                    hosts.removeValue(forKey: key)?.removeFromSuperview()
                }
                selection = config.selectedID
            }
            let pane = Pane(store: config.store, tab: tab, isDark: config.isDark, rows: config.rows(for: tab))
            let view: NSHostingView<Pane>
            if let cached = hosts[tab] {
                view = cached
                if tab == .files || tab == .peers || tab == .trackers ||
                    cached.rootView.store !== config.store || cached.rootView.isDark != config.isDark {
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
                if active == .pieces || active == .overview {
                    hosts[active]?.removeFromSuperview()
                } else {
                    hosts[active]?.isHidden = true
                }
            }
            self.active = tab
            view.frame = bounds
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
            LibraryRuleEditor(controls: controls)
        case .tag(let ids):
            LibraryTagEditor(count: ids.count) { store.send(.library(ids, "addTag", $0)) }
        }
    }

    private var collectionName: String {
        if controls.group == .all { return controls.filter.rawValue }
        if controls.filter == .all { return controls.group.title }
        return controls.group.title + " · " + controls.filter.rawValue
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
        .sheet(item: $controls.editor, content: editor)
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

/// Observe row values here, below the toolbar. Changing the command target
/// updates the main menu even when the visible toolbar is identical.
struct LiveTransferWorkspace: View {
    let store: GUIStore
    let isDark: Bool
    let torrents: [Torrent]
    let selectedID: Int
    let settingsOpen: Bool
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow
    @StateObject private var menu = LibraryMenuSource()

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
                    TransferTable(library: context, torrents: torrents, isDark: isDark)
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
        let visit = TransferVisit(store: store, controls: controls)
        workspace(snapshot.context)
            .focusedSceneValue(\.torrentLibrary, menu.value)
            .onChange(of: snapshot.context, initial: true) { _, context in menu.update(context) }
            .onChange(of: snapshot.selection, initial: true) { _, target in
                controls.reconcile(target, store: store)
                if target.visible.isEmpty && controls.presentation == .detail { controls.presentation = .split }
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
                ForEach(SettingsPane.allCases, id: \.self) { pane in
                    Button { TorrentSettingsWindow.open(context.store, pane: pane) } label: {
                        Label(pane.title + "…", systemImage: pane.symbol)
                    }
                    .help(pane.help)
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

/// A short status and a popover share one snapshot. Do not expose a public
/// address in the status bar or invalidate the window for every protocol flag.
struct TransferNetworkButton: View {
    let store: GUIStore
    let isDark: Bool
    @WorkspaceState private var showing = false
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

    var details: some View {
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
        .onReceive(store.$state.map(Snapshot.init).removeDuplicates()) { value in
            if value != snapshot { snapshot = value }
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
                } label: {
                    HStack(spacing: 5) {
                        Text(controls.filter.rawValue).font(.headline)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                }
                .fixedSize()
                .accessibilityLabel("Filter by status")
                .help("Filter by status")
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
    let torrents: [Torrent]
    let selectedID: Int
    let isDark: Bool
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow

    var body: some View {
        // Let the table relinquish keyboard focus before the sidebar hides.
        let _ = store.fieldChanges.changed_sidebarVisible
        let context = TransferSnapshot(store: store, controls: controls, location: location,
                                       torrents: torrents, selectedID: selectedID).context
        VStack(spacing: 0) {
            SidebarFilters(controls: controls, summary: LibrarySummary(context, total: torrents.count))
            TransferTable(library: context, torrents: torrents, isDark: isDark, sidebar: true)
        }
    }
}
