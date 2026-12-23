import SwiftUI

// Keep the property wrapper available to the command-line Swift toolchain.
typealias LibraryState = SwiftUI.State

enum LibraryEditor: Identifiable {
    case rules
    case tag([Int])
    case limits([Torrent])

    var id: String {
        switch self {
        case .rules: "rules"
        case .tag: "tag"
        case .limits: "limits"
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
    var canResumeFromMenu: Bool { state == "paused" || state == "error" || state == "waiting" }

    var seedingSummary: String {
        var goals: [String] = []
        if seedRatio > 0 { goals.append("Ratio \(seedRatio.formatted())") }
        if seedMinutes > 0 { goals.append("\(seededMinutes.formatted()) of \(seedMinutes.formatted()) min") }
        let target = goals.joined(separator: " or ")
        return seedGoalMet ? "Reached · \(target)" : target
    }

    var limitSummary: String {
        var limits: [String] = []
        if downloadLimit > 0 { limits.append("Download up to \(downloadLimit.formatted()) KiB/s") }
        if uploadLimit > 0 { limits.append("Upload up to \(uploadLimit.formatted()) KiB/s") }
        if seedRatio > 0 || seedMinutes > 0 { limits.append(seedingSummary) }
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
    }

    /// Omit mixed fields so changing one cap preserves the other goals.
    var payload: String? {
        var values: [String: Any] = [:]
        for (key, text, ceiling) in [("downloadLimit", download, 10_000_000),
                                     ("uploadLimit", upload, 10_000_000),
                                     ("seedMinutes", minutes, 5_256_000)] where !text.isEmpty {
            guard let n = Int(text), (0...ceiling).contains(n) else { return nil }
            values[key] = n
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

struct TransferLimitsEditor: View {
    private let title: String
    let apply: (String) -> Void
    @LibraryState private var draft: TransferLimitDraft
    @Environment(\.dismiss) private var dismiss

    init(rows: [Torrent], apply: @escaping (String) -> Void) {
        title = rows.count == 1 ? rows[0].name : "\(rows.count) transfers"
        _draft = LibraryState(initialValue: TransferLimitDraft(rows))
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
            Text("Transfer Limits").font(.headline)
            Text(title).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Divider()
            field("Download", $draft.download, unit: "KiB/s")
            field("Upload", $draft.upload, unit: "KiB/s")
            Divider()
            Text("Pause seeding after either goal").font(.subheadline.weight(.semibold))
            field("Share ratio", $draft.ratio)
            field("Active seeding", $draft.minutes, unit: "minutes")
            Text("Zero turns a limit off. Blank fields stay unchanged. Global speed limits still apply. Resume after reaching a goal to keep sharing.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if draft.payload == nil && ![draft.download, draft.upload, draft.ratio, draft.minutes].allSatisfy(\.isEmpty) {
                Text("Enter whole numbers up to 10,000,000 KiB/s or 5,256,000 minutes, or a ratio from 0 to 10,000.")
                    .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    if let payload = draft.payload { apply(payload); dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.payload == nil)
            }
        }
        .padding(22)
        .frame(width: 420)
    }
}

// SwiftUI can repopulate the children of a tracking Menu after a sibling
// updates, even when Menu.body never reruns. Keep an AppKit menu for the
// duration of one opening. The context menu uses the same command definitions.
struct LibraryActionsMenu: NSViewRepresentable {
    let store: GUIStore
    let ids: Set<Int>
    let controls: TorrentLibraryControls
    let location: TorrentLocationFlow

    final class PullDown: NSPopUpButton {
        var selection: LibraryActionsMenu?

        private final class ActionItem: NSMenuItem {
            var performCommand: (@MainActor () -> Void)?
        }

        @objc private func invoke(_ item: NSMenuItem) {
            (item as? ActionItem)?.performCommand?()
        }

        @objc func prepareMenu(_ notification: Notification? = nil) {
            guard let selection, let menu else { return }
            // The first item is the fixed title of a pull-down button.
            while menu.numberOfItems > 1 { menu.removeItem(at: menu.numberOfItems - 1) }
            let entries = selection.store.state.torrents.filter { selection.ids.contains($0.id) }
            guard !entries.isEmpty else { return }
            let commands = LibraryCommands(store: selection.store, entries: entries,
                                           controls: selection.controls, location: selection.location)
            populate(menu, with: commands.items)
        }

        private func populate(_ menu: NSMenu, with rows: [LibraryCommands.Item]) {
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
                if row.checked { item.state = .on }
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
        button.autoenablesItems = false
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setAccessibilityLabel("Actions")
        NotificationCenter.default.addObserver(button, selector: #selector(PullDown.prepareMenu(_:)),
            name: NSPopUpButton.willPopUpNotification, object: button)
        return button
    }

    func updateNSView(_ button: PullDown, context: Context) {
        // Only the next opening should observe a selection or policy change.
        button.selection = self
    }

    static func dismantleNSView(_ button: PullDown, coordinator: ()) {
        NotificationCenter.default.removeObserver(button, name: NSPopUpButton.willPopUpNotification, object: button)
        button.selection = nil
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
        var checked = false
        var enabled = true
        var children: [Item] = []
        var action: (@MainActor () -> Void)?

        static var divider: Self { Self(title: "") }

        @ViewBuilder private var label: some View {
            if checked { Label(title, systemImage: "checkmark") }
            else if let symbol { Label(title, systemImage: symbol) }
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
            } else if let action {
                Button(action: action) { label }.disabled(!enabled)
            } else {
                Text(title)
            }
        }
    }

    private var ids: [Int] { entries.map(\.id) }

    private var commonTags: Set<String> {
        guard let first = entries.first else { return [] }
        var matches = Set(LibraryGroup.labels(first, rules: []).map { $0.lowercased() })
        for entry in entries.dropFirst() {
            if matches.isEmpty { break }
            matches.formIntersection(LibraryGroup.labels(entry, rules: []).map { $0.lowercased() })
        }
        return matches
    }

    // The menu keeps its original targets. A transfer may have finished,
    // moved or been removed while the user was choosing a command.
    private func current(_ perform: ([Torrent]) -> Void) {
        let targets = Set(ids)
        let rows = store.state.torrents.filter { targets.contains($0.id) }
        guard rows.count == targets.count, !rows.contains(where: \.changingLocation) else { return }
        perform(rows)
    }

    var items: [Item] {
        guard let first = entries.first else { return [] }
        let many = entries.count > 1
        let moving = entries.contains(where: \.changingLocation)
        var rows: [Item] = []
        if entries.contains(where: \.canPause) {
            rows.append(Item(title: many ? "Pause Selected" : "Pause", symbol: "pause.fill") {
                store.send(.library(entries.filter(\.canPause).map(\.id), "pause"))
            })
        }
        if entries.contains(where: \.canResumeFromMenu) {
            rows.append(Item(title: many ? "Resume Selected" : first.state == "paused" ? "Resume" : "Retry",
                             symbol: "play.fill") {
                store.send(.library(entries.filter(\.canResumeFromMenu).map(\.id), "resume"))
            })
        }
        if !rows.isEmpty { rows.append(.divider) }
        var priorities = TransferPriority.allCases.map { priority in
            Item(title: priority.title, checked: entries.allSatisfy { $0.queuePriority == priority.rawValue }) {
                current { _ in
                    controls.order = .queue
                    store.send(.library(ids, "priority", priority.rawValue))
                }
            }
        }
        priorities += [.divider, Item(title: "Drag rows in Queue Order to choose a position.", enabled: false)]
        rows.append(Item(title: "Queue Priority", symbol: "arrow.up.arrow.down", enabled: !moving, children: priorities))
        rows.append(Item(title: "Transfer Limits…", symbol: "gauge.with.dots.needle.67percent", enabled: !moving) {
            current { controls.editor = .limits($0) }
        })
        var tags = [Item(title: "Add Tag…") { current { _ in controls.editor = .tag(ids) } }]
        let labels = controls.index.labels
        if !labels.isEmpty {
            let common = commonTags
            tags.append(.divider)
            for tag in labels {
                let remove = common.contains(tag.lowercased())
                tags.append(Item(title: tag, checked: remove) {
                    current { _ in store.send(.library(ids, remove ? "removeTag" : "addTag", tag)) }
                })
            }
        }
        tags += [.divider, Item(title: "Edit Automatic Groups…") { controls.editor = .rules }]
        rows.append(Item(title: "Tags", symbol: "tag", enabled: !moving, children: tags))
        rows.append(.divider)
        if !many {
            rows.append(Item(title: "Copy Magnet Link", symbol: "link") {
                store.send(.copyMagnetLink(torrentId: first.id))
            })
            rows.append(Item(title: "Show in Finder", symbol: "folder", enabled: !first.downloadDir.isEmpty && !moving) {
                current { _ in store.send(.openInFinder(torrentId: first.id)) }
            })
        }
        let folderTitle = entries.contains { !$0.seedSource.isEmpty } ? "Locate Existing Files…" : "Change Download Folder…"
        rows.append(Item(title: folderTitle, symbol: "folder.badge.gearshape", enabled: !location.busy && !moving) {
            current { location.start($0, in: store) }
        })
        if !many {
            if first.pieceCount > 0 && first.canPause && !["checking", "queued", "waiting"].contains(first.state) {
                rows.append(Item(title: "Verify Data", symbol: "checkmark.shield") {
                    current { _ in store.send(.recheckTorrent(torrentId: first.id)) }
                })
            }
            rows.append(.divider)
            rows.append(Item(title: "Remove…", symbol: "trash", enabled: !moving) {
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
