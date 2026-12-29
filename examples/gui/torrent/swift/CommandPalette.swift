import AppKit
import SwiftUI

extension LibraryCommandContext {
    func openCommandPalette() {
        guard canPresent, !store.state.showSettings else { return }
        controls.paletteSession = .open(CommandPaletteCatalog(current))
    }
}

/// Closing is a separate phase. AppKit still owns the window until the
/// dismissal callback, so another shortcut must not open an overlapping
/// sheet or consume the earlier sheet's pending action.
enum CommandPaletteSession {
    case idle
    case open(CommandPaletteCatalog)
    case closing(UUID, CommandPaletteCatalog.Entry?)

    var id: UUID? {
        switch self {
        case .idle: nil
        case .open(let catalog): catalog.id
        case .closing(let token, _): token
        }
    }

    var catalog: CommandPaletteCatalog? {
        guard case .open(let catalog) = self else { return nil }
        return catalog
    }
}

extension TorrentLibraryControls {
    func dismissPalette(_ token: UUID, choosing entry: CommandPaletteCatalog.Entry? = nil) {
        guard let catalog = commandPalette, catalog.id == token else { return }
        if let entry {
            guard entry.catalogID == token, catalog.entries.indices.contains(entry.id) else { return }
        }
        paletteSession = .closing(token, entry)
    }

    func finishPalette(_ token: UUID) -> CommandPaletteCatalog.Entry? {
        if commandPalette?.id == token {
            // A system dismissal may bypass an explicit Cancel button.
            paletteSession = .idle
            return nil
        }
        guard case .closing(let id, let entry) = paletteSession, id == token else { return nil }
        paletteSession = .idle
        return entry
    }
}

private extension TransferTab {
    var commandSymbol: String {
        switch self {
        case .overview: "info.circle"
        case .files: "doc.on.doc"
        case .peers: "person.2"
        case .trackers: "network"
        case .pieces: "square.grid.3x3"
        }
    }
}

/// A short-lived, local index built once per opening. Entries retain their
/// destinations, never a menu closure pointing at a stale bridge snapshot.
struct CommandPaletteCatalog: Identifiable {
    let id = UUID()
    private(set) var entries: [Entry] = []

    struct Entry: Identifiable {
        let id: Int
        fileprivate let catalogID: UUID
        let title: String
        let category: String
        let symbol: String
        fileprivate let key: String
        fileprivate var literalSearch = false
        fileprivate let run: @MainActor (LibraryCommandContext) -> Bool

        /// Large catalogs are dominated by ASCII names, statuses and hashes.
        /// Search their already folded UTF-8 bytes directly. Keep Swift's
        /// canonical-equivalence behavior for all other names and queries.
        fileprivate func contains(_ word: String, ascii: Bool) -> Bool {
            guard literalSearch && ascii else { return key.contains(word) }
            return key.utf8.withContiguousStorageIfAvailable { text in
                word.utf8.withContiguousStorageIfAvailable { needle in
                    memmem(text.baseAddress, text.count, needle.baseAddress, needle.count) != nil
                } ?? key.contains(word)
            } ?? key.contains(word)
        }

        @MainActor func perform(in context: LibraryCommandContext) -> Bool {
            guard context.canPresent, !context.store.state.showSettings else { return false }
            return run(context.current)
        }
    }

    /// The current menu can differ when a transfer changes state or another
    /// window edits a tag. Follow the same enabled path or decline the action.
    private struct Step {
        let position: Int
        let title: String
        let checked: Int?

        @MainActor static func invoke(_ path: [Step], in rows: [LibraryCommands.Item]) -> Bool {
            var options = rows
            for (depth, step) in path.enumerated() {
                guard options.indices.contains(step.position) else { return false }
                let row = options[step.position]
                guard row.enabled, row.title == step.title, row.selection?.rawValue == step.checked else { return false }
                if depth == path.count - 1, let action = row.action {
                    action()
                    return true
                }
                options = row.children
            }
            return false
        }
    }

    private struct Selection {
        let primary: Int?
        let targets: LibraryTargets

        @MainActor init(_ context: LibraryCommandContext) {
            primary = context.primary?.id
            targets = LibraryTargets(context.selectedCommands.entries)
        }

        @MainActor func matches(_ context: LibraryCommandContext) -> Bool {
            primary == context.primary?.id && targets == LibraryTargets(context.selectedCommands.entries)
        }
    }

    private mutating func add(_ title: String, _ category: String, _ symbol: String, keywords: String = "",
                              run: @escaping @MainActor (LibraryCommandContext) -> Bool) {
        let key = (title + " " + category + " " + keywords).lowercased()
        entries.append(Entry(id: entries.count, catalogID: id, title: title, category: category, symbol: symbol,
                             key: key, run: run))
    }

    @MainActor private mutating func menu(_ rows: [LibraryCommands.Item], parent: String, symbol: String,
                                          selection: Selection?, path: [Step] = []) {
        for (index, row) in rows.enumerated() where row.enabled && !row.title.isEmpty {
            let route = path + [Step(position: index, title: row.title, checked: row.selection?.rawValue)]
            let icon = row.symbol ?? symbol
            if !row.children.isEmpty {
                menu(row.children, parent: parent + " · " + row.title, symbol: icon, selection: selection, path: route)
            } else if row.action != nil {
                var title = row.title
                var category = parent
                if path.last?.title == "Tags", let checked = row.selection {
                    title = (checked == .on ? "Remove Tag “" : "Add Tag “") + title + "”"
                } else if path.last?.title == "Tags", title == "Edit Automatic Groups…" {
                    continue // Also available with no selection.
                } else if selection == nil, row.selection != nil, let split = title.range(of: " · ") {
                    // A plain profile name should rank above its timed variants.
                    category = "Bandwidth · " + title[split.upperBound...]
                    title = String(title[..<split.lowerBound])
                } else if let action = path.last?.title, path.count > 1 {
                    // A duration alone ("For 15 Minutes") is ambiguous. Keep
                    // the action and its scope visible even in narrow rows.
                    let label = action.components(separatedBy: " · ")[0]
                    title = label + " · " + row.title
                    category = selection == nil ? "Library" : "Selected Transfers"
                    if path.dropLast().last?.title == "Temporary Speed Limits" {
                        category += " · Speed Limit"
                    }
                }
                add(title, category, icon, keywords: category == parent ? "" : parent) { live in
                    if let selection {
                        guard selection.matches(live) else { return false }
                        return Step.invoke(route, in: live.selectedCommands.items)
                    }
                    guard !live.settingsOpen else { return false }
                    return Step.invoke(route, in: [SwellProfiles.menu(store: live.store)])
                }
            }
        }
    }

    @MainActor init(_ context: LibraryCommandContext) {
        if !context.settingsOpen {
            add("Add Torrent…", "Library", "plus", keywords: "open magnet") { live in
                guard !live.settingsOpen else { return false }
                live.add()
                return true
            }
            add("Search Torrents…", "Library", "globe", keywords: "discover saved searches") { live in
                guard !live.settingsOpen else { return false }
                live.search()
                return true
            }
        }
        add("Activity", "Window", "chart.xyaxis.line", keywords: "history performance") { live in
            ActivityWindow.show(live.store)
            return true
        }
        if !context.ids.isEmpty {
            let selection = Selection(context)
            for tab in TransferTab.allCases {
                add(tab.title, "Transfer Details", tab.commandSymbol) { live in
                    guard selection.matches(live) else { return false }
                    live.show(tab)
                    return true
                }
            }
            let count = context.ids.count
            menu(context.selectedCommands.items, parent: count == 1 ? "Selected Transfer" : "\(count) Selected Transfers",
                 symbol: "checkmark.circle", selection: selection)
        }
        if context.canPauseAll {
            add("Pause All", "Library", "pause.fill") { live in
                guard live.canPauseAll else { return false }
                live.store.send(.pauseAll)
                return true
            }
        }
        if context.canResumeAll {
            add("Resume All", "Library", "play.fill") { live in
                guard live.canResumeAll else { return false }
                live.store.send(.resumeAll)
                return true
            }
        }
        if !context.settingsOpen {
            menu([SwellProfiles.menu(store: context.store)], parent: "Library", symbol: "speedometer", selection: nil)
            let revision = context.store.state.undoRevision
            let title = context.store.state.undoTitle
            if revision > 0 && !title.isEmpty {
                add("Undo \(title)", "Library", "arrow.uturn.backward") { live in
                    guard live.store.state.undoRevision == revision, live.store.state.undoTitle == title else { return false }
                    live.store.send(.library([], "undo", String(revision)))
                    return true
                }
            }
            add("Manage Drives…", "Library", "externaldrive", keywords: "eject relink capacity check integrity") { live in
                guard !live.settingsOpen else { return false }
                NotificationCenter.default.post(name: .torrentManageDrives, object: live.store)
                return true
            }
            add("Back Up Library…", "Library", "square.and.arrow.up", keywords: "export backup") { live in
                guard !live.settingsOpen else { return false }
                LibraryBackup.export(store: live.store)
                return true
            }
            add("Restore Library…", "Library", "square.and.arrow.down", keywords: "import backup") { live in
                guard !live.settingsOpen else { return false }
                LibraryBackup.restore(store: live.store)
                return true
            }
        }
        for pane in SettingsPane.allCases {
            add(pane.title, "Settings", pane.symbol, keywords: pane.keywords) { live in
                TorrentSettingsWindow.open(live.store, pane: pane)
                return true
            }
        }
        add("Swell Help", "Window", "questionmark.circle") { _ in
            TorrentHelpWindow.show()
            return true
        }
        add("Filter Torrents", "Library", "magnifyingglass") { live in
            if !live.sidebarVisible && !live.tableLayout { live.store.send(.toggleSidebar) }
            live.controls.searchFocus = true
            return true
        }
        for direction in [HistoryDirection.back, .forward] where context.canNavigate(direction) {
            let back = direction == .back
            add(back ? "Back" : "Forward", "History", back ? "chevron.backward" : "chevron.forward") { live in
                guard live.canNavigate(direction) else { return false }
                live.navigate(direction)
                return true
            }
        }
        for table in [false, true] {
            add(table ? "Transfer Table" : "Torrent Sidebar", "Layout", table ? "tablecells" : "sidebar.left") { live in
                live.controls.tableLayout = table
                if !live.sidebarVisible { live.store.send(.toggleSidebar) }
                return true
            }
        }
        add("New Smart Collection…", "Library", "folder.badge.plus") { live in
            live.controls.beginCollectionEditor()
        }
        if let id = context.smartCollections.selectedID {
            add("Edit Smart Collection…", "Library", "pencil", keywords: "rename delete") { live in
                live.controls.beginCollectionEditor(id)
            }
        }
        add("Edit Automatic Groups…", "Library", "tag") { live in
            live.controls.editor = .rules
            return true
        }
        if context.isFiltered {
            add("Clear Filters", "Library", "line.3.horizontal.decrease.circle") { live in
                live.controls.clearFilters()
                return true
            }
        }
        for item in context.smartCollections.items {
            let id = item.id
            add(item.name, "Smart Collection", "folder.badge.gearshape") { live in
                guard live.controls.smartCollections.contains(where: { $0.id == id }) else { return false }
                live.controls.query = ""
                live.controls.showCollection(id)
                return true
            }
        }
        for filter in LibraryFilter.allCases {
            add(filter.rawValue, "Status", filter.symbol) { live in
                live.controls.clearFilters()
                live.controls.filter = filter
                if live.controls.presentation == .detail { live.controls.presentation = .split }
                return true
            }
        }
        appendTorrents(context.store.state.torrents)
    }

    private mutating func appendTorrents(_ torrents: [Torrent]) {
        func ascii(_ text: String) -> Bool {
            text.utf8.withContiguousStorageIfAvailable { $0.allSatisfy { $0 < 128 } } ?? false
        }
        entries.reserveCapacity(entries.count + torrents.count)
        for row in torrents {
            let target = LibraryTransferIdentity(row)
            let title = row.name.isEmpty ? "Torrent \(row.id)" : row.name
            let activity = row.activityLabel
            // Fold fields separately so the middle dot in the presentation
            // label does not force Unicode processing on every ASCII name.
            var key = title.lowercased()
            key.reserveCapacity(title.utf8.count + 13 + activity.utf8.count + row.infoHash.utf8.count)
            key += " torrent · "
            key += activity.lowercased()
            key += " "
            key += row.infoHash.lowercased()
            let literal = ascii(title) && ascii(activity) && ascii(row.infoHash)
            entries.append(Entry(id: entries.count, catalogID: id, title: title, category: "Torrent · \(activity)",
                                 symbol: "arrow.down.doc", key: key, literalSearch: literal) { live in
                guard let current = live.controls.index.torrent(target.id, in: live.store.state.torrents),
                      target.matches(current) else { return false }
                live.controls.revealTransfer(target.id, store: live.store)
                return true
            })
        }
    }

    func matching(_ text: String) -> [Entry] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !term.isEmpty else { return entries }
        let words = term.split(whereSeparator: \.isWhitespace).map(String.init)
        let ascii = term.utf8.allSatisfy { $0 < 128 }
        var exact: [Entry] = [], prefixes: [Entry] = [], other: [Entry] = []
        for entry in entries where words.allSatisfy({ entry.contains($0, ascii: ascii) }) {
            if entry.title.lowercased() == term { exact.append(entry) }
            else if entry.key.hasPrefix(term) { prefixes.append(entry) }
            else { other.append(entry) }
        }
        return exact + prefixes + other
    }
}

/// Dismiss before running a command, since Add, Remove and several tools
/// require an unattached library window to present their own review.
struct CommandPalettePresentation: ViewModifier {
    let store: GUIStore
    @ObservedObject var controls: TorrentLibraryControls
    let location: TorrentLocationFlow
    @SwiftUI.State private var unavailable = false

    func body(content: Content) -> some View {
        let token = controls.paletteSession.id
        let presentation = Binding(get: { controls.commandPalette }, set: { value in
            if value == nil, let token { controls.dismissPalette(token) }
        })
        content.sheet(item: presentation, onDismiss: { runSelection(token) }) { catalog in
            CommandPalette(catalog: catalog) { controls.dismissPalette(catalog.id, choosing: $0) }
        }
        .alert("This command is no longer available.", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: { Text("The library changed. Open the command palette to see the current choices.") }
    }

    private func runSelection(_ token: UUID?) {
        guard let token = token ?? controls.paletteSession.id, let entry = controls.finishPalette(token) else { return }
        let context = TransferSnapshot(store: store, controls: controls, location: location).context
        if context.canPresent && !context.settingsOpen { unavailable = !entry.perform(in: context) }
    }
}

struct CommandPalette: View {
    let catalog: CommandPaletteCatalog
    let choose: (CommandPaletteCatalog.Entry?) -> Void
    @SwiftUI.State private var query = ""
    @SwiftUI.State private var results: [CommandPaletteCatalog.Entry]
    @SwiftUI.State private var cursor = 0

    init(catalog: CommandPaletteCatalog, choose: @escaping (CommandPaletteCatalog.Entry?) -> Void) {
        self.catalog = catalog
        self.choose = choose
        _results = SwiftUI.State(initialValue: catalog.entries)
    }

    private var selected: CommandPaletteCatalog.Entry? {
        results.indices.contains(cursor) ? results[cursor] : nil
    }

    private func move(_ step: Int) -> Bool {
        guard !results.isEmpty else { return true }
        cursor = min(max(cursor + step, 0), results.count - 1)
        return true
    }

    private func submit() {
        if let selected { choose(selected) }
    }

    private func cancel() -> Bool {
        choose(nil)
        return true
    }

    private var field: some View {
        let text = Binding(get: { query }, set: { value in
            query = value
            results = catalog.matching(value)
            cursor = 0
        })
        return TorrentQueryField(prompt: "Find a torrent, command or setting", text: text,
                                 takesFocus: true, submit: submit, focusResults: { move(1) },
                                 moveUp: { move(-1) }, cancelQuery: cancel)
            .frame(height: 26).padding(14)
    }

    private func row(_ entry: CommandPaletteCatalog.Entry) -> some View {
        let highlighted = selected?.id == entry.id
        return Button { choose(entry) } label: {
            HStack(spacing: 10) {
                Image(systemName: entry.symbol).frame(width: 20).accessibilityHidden(true)
                Text(entry.title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Spacer(minLength: 4)
                Text(entry.category).font(.callout).lineLimit(1).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).frame(height: 34)
            .background(highlighted ? Color.accentColor.opacity(0.19) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(highlighted ? [.isSelected] : [])
    }

    var body: some View {
        VStack(spacing: 0) {
            field
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results) { entry in row(entry) }
                    }
                    .padding(8)
                }
                .overlay {
                    if results.isEmpty {
                        ContentUnavailableView("No Matches", systemImage: "magnifyingglass")
                    }
                }
                .onChange(of: selected?.id) { _, value in
                    if let value { reader.scrollTo(value) }
                }
            }
            Divider()
            HStack {
                Text("↑ ↓ Select").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { choose(nil) }.keyboardShortcut(.cancelAction)
                Button("Run", action: submit).disabled(selected == nil).keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 550, height: 448)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityLabel("Command Palette")
    }
}
