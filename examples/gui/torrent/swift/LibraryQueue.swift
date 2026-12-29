import SwiftUI
import Combine

// Keep the property wrapper available to the command-line Swift toolchain.
typealias LibraryState = SwiftUI.State

enum LibraryEditor: Identifiable {
    case rules
    case tag([Int])

    var id: String {
        switch self {
        case .rules: "rules"
        case .tag: "tag"
        }
    }
}

enum TransferPriority: String, CaseIterable {
    case first, normal, background

    var title: String {
        switch self {
        case .first: "Finish First"
        case .normal: "Normal"
        case .background: "Background"
        }
    }
}

extension Torrent {
    var canResumeFromMenu: Bool { !transitionPending && (state == "paused" || state == "error" || state == "waiting") }
    var canVerifyData: Bool {
        canPause && !openingSource && pieceCount > 0 && !["checking", "queued", "waiting"].contains(state)
    }

    var seedingSummary: String {
        var goals: [String] = []
        if seedRatio > 0 { goals.append("Ratio \(seedRatio.formatted())") }
        if seedMinutes > 0 { goals.append("\(seededMinutes.formatted()) of \(seedMinutes.formatted()) min") }
        var target = goals.joined(separator: " or ")
        if seedHealthyCopies > 0 {
            if !target.isEmpty { target = (goals.count > 1 ? "(\(target))" : target) + " and " }
            target += "\(seedHealthyCopies) other full \(seedHealthyCopies == 1 ? "copy" : "copies")"
        }
        if seedProtected { return "Protected · \(target)" }
        return seedGoalMet ? "Reached · \(target)" : target
    }

    var limitSummary: String {
        var limits: [String] = []
        if downloadLimit > 0 { limits.append("Download up to \(downloadLimit.formatted()) KiB/s") }
        if uploadLimit > 0 { limits.append("Upload up to \(uploadLimit.formatted()) KiB/s") }
        if let temporary = temporaryLimitSummary { limits.append(temporary) }
        if seedRatio > 0 || seedMinutes > 0 || seedHealthyCopies > 0 { limits.append(seedingSummary) }
        return limits.joined(separator: "\n")
    }
}

extension GUIAction {
    static func library(_ ids: [Int], _ operation: String, _ value: String = "") -> GUIAction {
        .libraryCommand(ids: ids.map(String.init).joined(separator: ","), operation: operation, value: value)
    }
}

/// Convert the native pre-removal insertion offset into stable transfer IDs.
/// The backend can receive other library events between mouse-down and drop.
func queueMove(_ rows: [LibraryIndex.Row], from indices: IndexSet, to target: Int) -> GUIAction? {
    guard let first = indices.first, let last = indices.last, rows.indices.contains(first),
          rows.indices.contains(last), (0...rows.count).contains(target) else { return nil }
    if last - first + 1 == indices.count && (first...last + 1).contains(target) { return nil }
    let before = (target..<rows.count).first { !indices.contains($0) }
    return .library(indices.map { rows[$0].id }, "before", String(before.map { rows[$0].id } ?? -1))
}

struct TransferLimitDraft {
    var download: String
    var upload: String
    var ratio: String
    var minutes: String
    var healthyCopies: String
    var lastSeed: String

    init(_ rows: [Torrent]) {
        func shared<T: Equatable>(_ key: KeyPath<Torrent, T>) -> String {
            guard let first = rows.first, rows.allSatisfy({ $0[keyPath: key] == first[keyPath: key] })
            else { return "" }
            return String(describing: first[keyPath: key])
        }
        download = shared(\.downloadLimit)
        upload = shared(\.uploadLimit)
        ratio = shared(\.seedRatio)
        minutes = shared(\.seedMinutes)
        healthyCopies = shared(\.seedHealthyCopies)
        lastSeed = shared(\.protectLastSeed)
    }

    // The library stays usable while a panel is open. Do not write old
    // limits back over a change made elsewhere in the meantime.
    func edits(since original: Self) -> String? {
        var changed = self
        if download == original.download { changed.download = "" }
        if upload == original.upload { changed.upload = "" }
        if ratio == original.ratio { changed.ratio = "" }
        if minutes == original.minutes { changed.minutes = "" }
        if healthyCopies == original.healthyCopies { changed.healthyCopies = "" }
        if lastSeed == original.lastSeed { changed.lastSeed = "" }
        return changed.payload
    }

    /// Omit mixed fields so changing one cap preserves the other goals.
    var payload: String? {
        var values: [String: Any] = [:]
        for (key, text, ceiling) in [("downloadLimit", download, 10_000_000),
                                     ("uploadLimit", upload, 10_000_000),
                                     ("seedMinutes", minutes, 5_256_000),
                                     ("seedHealthyCopies", healthyCopies, 16)] where !text.isEmpty {
            guard let n = Int(text), (0...ceiling).contains(n) else { return nil }
            values[key] = n
        }
        if !lastSeed.isEmpty {
            guard let enabled = Bool(lastSeed) else { return nil }
            values["protectLastSeed"] = enabled
        }
        if !ratio.isEmpty {
            guard let n = Double(ratio.replacingOccurrences(of: ",", with: ".")), n.isFinite,
                  (0...10_000).contains(n) else { return nil }
            values["seedRatio"] = n
        }
        guard !values.isEmpty, let data = try? JSONSerialization.data(withJSONObject: values) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// One small, modeless utility panel per target set. AppKit's modal sheet
/// transition blocks the parent window on every open and close. A panel
/// lets the user adjust limits while watching the transfer rates.
@MainActor final class TransferLimitsPanel: NSObject, NSWindowDelegate {
    let panel: NSPanel
    private let store: GUIStore
    private let ids: [Int]
    private let targets: Set<Int>
    private let reviewed: LibraryTargets
    private weak var controls: TorrentLibraryControls?

    static func editor(_ rows: [Torrent], store: GUIStore, controls: TorrentLibraryControls,
                       parent: NSWindow?) -> TransferLimitsPanel {
        let targets = Set(rows.map(\.id))
        if let existing = controls.limitPanels[targets] {
            if existing.store === store && existing.reviewed == LibraryTargets(rows) { return existing }
            existing.panel.close()
        }
        let editor = TransferLimitsPanel(rows, store: store, controls: controls, parent: parent)
        controls.limitPanels[targets] = editor
        return editor
    }

    private init(_ rows: [Torrent], store: GUIStore, controls: TorrentLibraryControls, parent: NSWindow?) {
        self.store = store
        ids = rows.map(\.id)
        targets = Set(ids)
        reviewed = LibraryTargets(rows)
        self.controls = controls
        panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow],
                        backing: .buffered, defer: false)
        super.init()
        panel.title = "Transfer Limits"
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.animationBehavior = .none
        panel.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(parentClosed(_:)),
                                               name: .swellStoreClosing, object: store)
        let availability = store.$state.map(\.torrents)
            .scan((rows: [Torrent](), available: false)) { [reviewed] prior, rows in
                let available = reviewed.sameAvailability(from: prior.rows, to: rows)
                    ? prior.available : reviewed.resolve(in: rows)?.allSatisfy(\.canRevise) == true
                return (rows, available)
            }
            .map(\.available)
            .removeDuplicates().eraseToAnyPublisher()
        let editor = TransferLimitsEditor(rows: rows, availability: availability,
                                          cancel: { [weak self] in self?.panel.close() }) {
            [weak self] payload in self?.apply(payload) ?? false
        }
        let host = NSHostingController(rootView: editor.neutralInitialFocus())
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)
        if let parent {
            let frame = parent.frame
            let offset = CGFloat(controls.limitPanels.count % 8) * 22
            let origin = NSPoint(x: frame.midX - panel.frame.width / 2 + offset,
                                 y: frame.midY - panel.frame.height / 2 - offset)
            panel.setFrame(panel.constrainFrameRect(NSRect(origin: origin, size: panel.frame.size),
                                                    to: parent.screen), display: false)
            NotificationCenter.default.addObserver(self, selector: #selector(parentClosed(_:)),
                                                   name: NSWindow.willCloseNotification, object: parent)
        } else {
            panel.center()
        }
    }

    func apply(_ payload: String) -> Bool {
        guard SwellStoreLifetime.active(store), controls?.limitPanels[targets] === self, !ids.isEmpty else { return false }
        guard let current = reviewed.resolve(in: store.state.torrents), current.allSatisfy(\.canRevise) else { return false }
        // End the edit before making a synchronous bridge call. A
        // selection change cannot retarget this command.
        panel.close()
        store.send(.library(ids, "limits", payload))
        return true
    }

    @objc private func parentClosed(_ notification: Notification) { panel.close() }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        panel.contentViewController = nil
        if controls?.limitPanels[targets] === self { controls?.limitPanels.removeValue(forKey: targets) }
    }
}

struct TransferLimitsEditor: View {
    private let title: String
    private let original: TransferLimitDraft
    let availability: AnyPublisher<Bool, Never>
    let cancel: () -> Void
    let apply: (String) -> Bool
    @LibraryState private var draft: TransferLimitDraft
    @LibraryState private var targetUnavailable = false

    init(rows: [Torrent], availability: AnyPublisher<Bool, Never>,
         cancel: @escaping () -> Void, apply: @escaping (String) -> Bool) {
        title = rows.count == 1 ? rows[0].name : "\(rows.count) transfers"
        self.availability = availability
        original = TransferLimitDraft(rows)
        _draft = LibraryState(initialValue: original)
        self.cancel = cancel
        self.apply = apply
    }

    private func field(_ label: String, _ value: Binding<String>, unit: String = "") -> some View {
        HStack(spacing: 10) {
            Text(label).accessibilityHidden(true)
            Spacer(minLength: 4)
            TextField("Unchanged", text: value)
                .multilineTextAlignment(.trailing).frame(width: 112)
                .accessibilityLabel(unit.isEmpty ? label : "\(label) in \(unit)")
            Text(unit).frame(width: 66, alignment: .leading)
                .foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).lineLimit(1).truncationMode(.middle).help(title)
            Divider()
            field("Download", $draft.download, unit: "KiB/s")
            field("Upload", $draft.upload, unit: "KiB/s")
            Divider()
            Text("Pause seeding after either goal").font(.subheadline.weight(.semibold))
            field("Share ratio", $draft.ratio)
            field("Active seeding", $draft.minutes, unit: "minutes")
            Divider()
            Text("Swarm health").font(.subheadline.weight(.semibold))
            field("Seed until healthy", $draft.healthyCopies, unit: "copies")
            HStack(spacing: 10) {
                Text("Protect the last seed").accessibilityHidden(true)
                Spacer(minLength: 4)
                Picker("Protect the last seed", selection: $draft.lastSeed) {
                    if original.lastSeed.isEmpty { Text("Unchanged").tag("") }
                    Text("On").tag("true")
                    Text("Off").tag("false")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: original.lastSeed.isEmpty ? 188 : 112, alignment: .leading)
                .frame(width: 188, alignment: .leading)
            }
            Text("Swell must see at least this many other full copies for 30 seconds before pausing. You can use this goal alone. Last-seed protection keeps sharing when Swell sees no other full copies.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Zero turns a limit off. Blank fields stay unchanged. Global limits still apply. Resume after a goal to keep sharing.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if draft.payload == nil && ![draft.download, draft.upload, draft.ratio, draft.minutes, draft.healthyCopies].allSatisfy(\.isEmpty) {
                Text("Use up to 10,000,000 KiB/s, 5,256,000 minutes, 16 copies or a ratio from 0 to 10,000.")
                    .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if targetUnavailable {
                Text("A transfer is busy or was removed. No limits were changed.")
                    .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Apply") {
                    guard let payload = draft.edits(since: original) else { cancel(); return }
                    if !apply(payload) { targetUnavailable = true }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(targetUnavailable || draft.payload == nil)
            }
        }
        .padding(22)
        .frame(width: 420)
        .onReceive(availability) { targetUnavailable = !$0 }
    }
}

// SwiftUI can repopulate the children of a tracking Menu after a sibling
// updates, even when Menu.body never reruns. Keep an AppKit menu for the
// duration of one opening. The context menu uses the same command definitions.
struct LibraryActionsMenu: NSViewRepresentable {
    var labeled: Bool = false
    let context: LibraryCommandContext

    final class PullDown: NSPopUpButton {
        var source: LibraryCommandContext?

        private final class ActionItem: NSMenuItem {
            var performCommand: (@MainActor () -> Void)?
        }

        @objc private func invoke(_ item: NSMenuItem) {
            (item as? ActionItem)?.performCommand?()
        }

        @objc func prepareMenu(_ notification: Notification? = nil) {
            guard let source, let menu else { return }
            // The first item is the fixed title. Resolve the visible selection
            // now and keep the resulting targets until the menu closes.
            while menu.numberOfItems > 1 { menu.removeItem(at: menu.numberOfItems - 1) }
            let target = source.current
            guard target.canPresent, !target.ids.isEmpty else { return }
            populate(menu, with: target.selectedCommands.items)
        }

        func populate(_ menu: NSMenu, with rows: [LibraryCommands.Item]) {
            menu.autoenablesItems = false
            for row in rows {
                if row.title.isEmpty {
                    menu.addItem(.separator())
                    continue
                }
                let item = ActionItem(title: row.title, action: nil, keyEquivalent: "")
                if let symbol = row.symbol {
                    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                }
                item.isEnabled = row.enabled
                item.state = row.selection ?? .off
                if !row.children.isEmpty {
                    let submenu = NSMenu(title: row.title)
                    populate(submenu, with: row.children)
                    item.submenu = submenu
                } else if let action = row.action {
                    item.performCommand = action
                    item.target = self
                    item.action = #selector(invoke(_:))
                }
                menu.addItem(item)
            }
        }
    }

    func makeNSView(context: Context) -> PullDown {
        let button = PullDown(frame: .zero, pullsDown: true)
        button.addItem(withTitle: "Actions")
        if !labeled, let more = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Actions") {
            button.item(at: 0)?.image = more
            button.imagePosition = .imageOnly
            (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        }
        button.autoenablesItems = false
        button.controlSize = .regular
        button.font = .systemFont(ofSize: NSFont.systemFontSize)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setAccessibilityLabel("Actions")
        NotificationCenter.default.addObserver(button, selector: #selector(PullDown.prepareMenu(_:)),
            name: NSPopUpButton.willPopUpNotification, object: button)
        return button
    }

    func updateNSView(_ button: PullDown, context: Context) {
        // Only the next opening should observe a selection or policy change.
        button.source = self.context
    }

    static func dismantleNSView(_ button: PullDown, coordinator: ()) {
        NotificationCenter.default.removeObserver(button, name: NSPopUpButton.willPopUpNotification, object: button)
        button.source = nil
    }
}

struct LibraryCommands: View {
    let store: GUIStore
    let entries: [Torrent]
    let controls: TorrentLibraryControls
    let location: TorrentLocationFlow

    struct Item: View {
        let title: String
        var symbol: String?
        var selection: NSControl.StateValue?
        var shortcut: KeyboardShortcut?
        var enabled = true
        var children: [Item] = []
        var action: (@MainActor () -> Void)?

        static var divider: Self { Self(title: "") }

        @ViewBuilder private var label: some View {
            if let symbol { Label(title, systemImage: symbol) }
            else { Text(title) }
        }

        var body: some View {
            if title.isEmpty {
                Divider()
            } else if !children.isEmpty {
                Menu {
                    ForEach(children.indices, id: \.self) { children[$0] }
                } label: { label }
                .disabled(!enabled)
            } else if let selection, let action {
                // Menu bar commands can suppress label images. A Toggle
                // exposes the native state to AppKit and VoiceOver. For
                // partial membership only one binding sends the batch.
                let choice = Binding(get: { selection == .on }, set: { _ in action() })
                let sources = selection == .mixed ? [choice, .constant(true)] : [choice]
                Toggle(title, sources: sources, isOn: \.self)
                    .disabled(!enabled)
            } else if let action {
                Button(action: action) { label }
                    .keyboardShortcut(shortcut)
                    .disabled(!enabled)
            } else {
                Text(title)
            }
        }
    }

    private var ids: [Int] { entries.map(\.id) }

    private var tagCounts: [String: Int] {
        var counts: [String: Int] = [:]
        for entry in entries {
            for tag in LibraryGroup.labels(entry, rules: []) {
                counts[tag.lowercased(), default: 0] += 1
            }
        }
        return counts
    }

    // The menu keeps its original targets. A transfer may have finished,
    // moved or been removed while the user was choosing a command.
    private func current(requireEditable: Bool = true, _ perform: ([Torrent]) -> Void) {
        guard LibraryCommandContext.canPresent(store, controls, location) else { return }
        guard let rows = LibraryTargets(entries).resolve(in: store.state.torrents),
              !requireEditable || rows.allSatisfy(\.canRevise) else { return }
        perform(rows)
    }

    private func toggle(_ operation: String, eligible: KeyPath<Torrent, Bool>) {
        let requested = Set(entries.filter { $0[keyPath: eligible] }.map(\.id))
        current(requireEditable: false) { rows in
            let valid = rows.filter { requested.contains($0.id) && $0[keyPath: eligible] }
            if !valid.isEmpty { store.send(.library(valid.map(\.id), operation)) }
        }
    }

    var items: [Item] {
        guard let first = entries.first else { return [] }
        let many = entries.count > 1
        let busy = !entries.allSatisfy(\.canRevise)
        var rows: [Item] = []
        if entries.contains(where: \.canPause) {
            rows.append(Item(title: many ? "Pause Selected" : "Pause", symbol: "pause.fill") {
                toggle("pause", eligible: \.canPause)
            })
        }
        if entries.contains(where: \.canResumeFromMenu) {
            rows.append(Item(title: many ? "Resume Selected" : first.state == "paused" ? "Resume" : "Retry",
                             symbol: "play.fill") {
                toggle("resume", eligible: \.canResumeFromMenu)
            })
        }
        if !rows.isEmpty { rows.append(.divider) }
        var priorities = TransferPriority.allCases.map { priority in
            let matches = entries.lazy.filter { (TransferPriority(rawValue: $0.queuePriority) ?? .normal) == priority }.count
            return Item(title: priority.title, selection: matches == entries.count ? .on : matches > 0 ? .mixed : .off) {
                current { _ in
                    store.send(.library(ids, "priority", priority.rawValue))
                }
            }
        }
        priorities += [.divider, Item(title: "Drag rows in Queue Order to choose a position.", enabled: false)]
        rows.append(Item(title: "Queue Priority", symbol: "arrow.up.arrow.down", enabled: !busy, children: priorities))
        rows.append(Item(title: "Transfer Limits…", symbol: "gauge.with.dots.needle.67percent", enabled: !busy) {
            current {
                let editor = TransferLimitsPanel.editor($0, store: store, controls: controls,
                                                        parent: location.anchor?.window)
                editor.panel.makeKeyAndOrderFront(nil)
            }
        })
        rows.append(SwellProfiles.selection(entries, store: store))
        var tags = [Item(title: "Add Tag…") { current { controls.editTags($0) } }]
        let labels = controls.index.labels
        if !labels.isEmpty {
            let counts = tagCounts
            tags.append(.divider)
            for tag in labels {
                let count = counts[tag.lowercased(), default: 0]
                let remove = count == entries.count
                tags.append(Item(title: tag, selection: remove ? .on : count > 0 ? .mixed : .off) {
                    current { _ in store.send(.library(ids, remove ? "removeTag" : "addTag", tag)) }
                })
            }
        }
        tags += [.divider, Item(title: "Edit Automatic Groups…") { current { _ in controls.editor = .rules } }]
        rows.append(Item(title: "Tags", symbol: "tag", enabled: !busy, children: tags))
        rows.append(.divider)
        if !many {
            rows.append(Item(title: "Copy Magnet Link", symbol: "link") {
                current(requireEditable: false) { _ in
                    store.send(.copyMagnetLink(torrentId: first.id))
                }
            })
            rows.append(Item(title: "Show in Finder", symbol: "folder", enabled: !first.downloadDir.isEmpty && !busy) {
                current { _ in store.send(.openInFinder(torrentId: first.id)) }
            })
        }
        let folderTitle = entries.contains { !$0.seedSource.isEmpty } ? "Locate Existing Files…" : "Change Download Folder…"
        rows.append(Item(title: folderTitle, symbol: "folder.badge.gearshape", enabled: !location.busy && !busy) {
            current { location.start($0, in: store) }
        })
        if !many {
            if first.canVerifyData {
                rows.append(Item(title: "Verify Data", symbol: "checkmark.shield") {
                    current { rows in
                        if rows.first?.canVerifyData == true { store.send(.recheckTorrent(torrentId: first.id)) }
                    }
                })
            }
            rows.append(.divider)
            rows.append(Item(title: "Remove…", symbol: "trash",
                             shortcut: KeyboardShortcut(.delete, modifiers: .command), enabled: !busy) {
                current { _ in store.send(.showRemoveConfirm(torrentId: first.id)) }
            })
        }
        return rows
    }

    var body: some View {
        let rows = items
        ForEach(rows.indices, id: \.self) { rows[$0] }
    }
}
