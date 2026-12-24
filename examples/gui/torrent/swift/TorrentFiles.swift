import AppKit
import SwiftUI

private typealias FileState = SwiftUI.State

/// A path is immutable for a given torrent and metainfo index. Cache just
/// the matching offsets so changes to live progress cannot make rows stale.
@MainActor
final class FileSearchIndex: ObservableObject {
    @Published var query = ""
    fileprivate weak var table: NSTableView?
    fileprivate var order: [NSSortDescriptor] = []
    fileprivate var selected: Int?

    @discardableResult
    func focusFirst() -> Bool {
        guard let table, table.numberOfRows > 0, let window = table.window else { return false }
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.scrollRowToVisible(0)
        return window.makeFirstResponder(table)
    }

    private var term = ""
    private var total = 0
    private var offsets: [Int] = []

    func rows(_ files: [TorrentFile]) -> [TorrentFile] {
        let next = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return files }
        if next != term || files.count != total {
            term = next
            total = files.count
            offsets = files.indices.filter { files[$0].path.localizedCaseInsensitiveContains(next) }
        }
        return offsets.map { files[$0] }
    }
}

/// Bulk actions always apply to the entire torrent, including filtered-out files.
struct FilePrioritySummary {
    let selectedCount: Int
    let commonPriority: String?

    init(_ files: [TorrentFile]) {
        var selected = 0
        var common = files.first?.priority
        for file in files {
            if file.priority != "skip" { selected += 1 }
            if let value = common, value != file.priority { common = nil }
        }
        selectedCount = selected
        commonPriority = common
    }
}

struct FilePriorityPicker: View {
    let priority: String?
    let apply: (String) -> Void

    private static let choices = [
        (value: "normal", title: "Set All to Normal"),
        (value: "high", title: "Set All to High"),
        (value: "sequential", title: "Download All Sequentially"),
        (value: "stream", title: "Stream in File Order"),
        (value: "skip", title: "Skip All Files")
    ]

    var body: some View {
        if let priority {
            Picker("Priority", selection: Binding(get: { priority }, set: { apply($0) })) {
                ForEach(Self.choices, id: \.value) { item in
                    Text(item.title).tag(item.value)
                }
            }
            .pickerStyle(.inline)
        } else {
            // A disabled, nil-tagged picker row can still appear clickable
            // in a native menu. Mixed is a description, never an action.
            Section("Mixed Priorities") {
                ForEach(Self.choices, id: \.value) { item in
                    Button(item.title) { apply(item.value) }
                }
            }
        }
    }
}

struct TorrentFiles: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let files: [TorrentFile]
    let transferID: Int
    let torrent: Torrent?
    @StateObject private var search = FileSearchIndex()
    @FileState private var preview: VerifiedMedia?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // Include every input to the priority controls and media eligibility.
        // Playback itself subscribes to live updates while the sheet is open.
        lhs.store === rhs.store && lhs.isDark == rhs.isDark && lhs.transferID == rhs.transferID &&
            lhs.torrent?.state == rhs.torrent?.state && lhs.torrent?.seedSource == rhs.torrent?.seedSource &&
            lhs.torrent?.pendingAction == rhs.torrent?.pendingAction &&
            lhs.torrent?.hasMetadata == rhs.torrent?.hasMetadata &&
            lhs.torrent?.openingSource == rhs.torrent?.openingSource &&
            LibraryIndex.sharesStorage(lhs.files, rhs.files)
    }

    private var readOnly: Bool { !(torrent?.seedSource ?? "").isEmpty }
    private var canEdit: Bool {
        guard store.state.selectedTorrentId == transferID,
              let owner = store.state.torrents.first(where: { $0.id == transferID }) else { return false }
        return owner.canRevise && owner.seedSource.isEmpty
    }

    private func changeAll(_ priority: String) {
        guard canEdit else { return }
        store.send(.setAllFilePriorities(priority: priority))
    }

    private func change(_ file: TorrentFile, to priority: String) {
        guard canEdit, store.state.files.contains(where: {
            $0.index == file.index && $0.size == file.size && $0.path == file.path
        }) else { return }
        if priority == "only" { store.send(.downloadOnlyFile(index: file.index)) }
        else { store.send(.setFilePriority(index: file.index, priority: priority)) }
    }

    private func play(_ file: TorrentFile) {
        guard let media = VerifiedMedia(id: transferID, file: file) else { return }
        var index = -1
        if media.unavailableReason(in: store.state, row: &index) == nil { preview = media }
    }

    var body: some View {
        let editable = torrent?.canRevise == true
        let rows = search.rows(files)
        let summary = FilePrioritySummary(files)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if files.count > 1 {
                    TorrentQueryField(prompt: "Filter Files", text: $search.query,
                                      submit: { search.focusFirst() }, focusResults: search.focusFirst,
                                      takesFocus: false)
                    .frame(minWidth: 100, maxWidth: 310)
                }
                Spacer(minLength: 0)
                Text(readOnly ? "\(files.count) \(files.count == 1 ? "file" : "files") · Read-only"
                     : "\(summary.selectedCount) of \(files.count) selected")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                if !readOnly && files.count > 1 {
                    Menu("All Files") {
                        FilePriorityPicker(priority: summary.commonPriority, apply: changeAll)
                    }
                    .fixedSize().controlSize(.small).disabled(!editable)
                    .help("Change all files, including those outside the search results")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            if rows.isEmpty {
                ContentUnavailableView.search(text: search.query)
            } else {
                TorrentFileTable(transferID: transferID, torrent: torrent, files: rows,
                                 multiple: files.count > 1, search: search, play: play, change: change)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(item: $preview) { media in
            TorrentPlaybackSheet(store: store, media: media)
        }
    }
}

extension TorrentFile: Identifiable {
    var id: Int { index }
}

/// A file's index belongs to the metainfo. Sorting, filtering and menu
/// tracking must never turn a display row into a different download target.
struct TorrentFileTable: NSViewRepresentable {
    let transferID: Int
    let torrent: Torrent?
    let files: [TorrentFile]
    let multiple: Bool
    let search: FileSearchIndex
    let play: (TorrentFile) -> Void
    let change: (TorrentFile, String) -> Void

    private var readOnly: Bool { !(torrent?.seedSource ?? "").isEmpty }
    private var editable: Bool { !readOnly && torrent?.canRevise == true }

    enum Column: String, CaseIterable {
        case file = "File", size = "Size", progress = "Progress", priority = "Priority"
        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }

        var widths: (CGFloat, CGFloat, CGFloat) {
            switch self {
            case .file: (128, 232, .greatestFiniteMagnitude)
            case .size: (76, 90, 120)
            case .progress: (104, 128, 200)
            case .priority: (100, 110, 150)
            }
        }

        func equal(_ a: TorrentFile, _ b: TorrentFile) -> Bool {
            switch self {
            case .file: a.path == b.path
            case .size: a.size == b.size
            case .progress: a.progress == b.progress
            case .priority: a.priority == b.priority
            }
        }

        func less(_ a: TorrentFile, _ b: TorrentFile) -> Bool {
            switch self {
            case .file: a.path.localizedStandardCompare(b.path) == .orderedAscending
            case .size: a.size < b.size
            case .progress: a.progress < b.progress
            case .priority: a.priority < b.priority
            }
        }
    }

    final class Table: NSTableView {
        weak var owner: Coordinator?
        private(set) var compact = false
        private var previousWidth: CGFloat = -1
        private var adjusting = false

        override func menu(for event: NSEvent) -> NSMenu? {
            owner?.menu(row: row(at: convert(event.locationInWindow, from: nil)))
        }

        override func keyDown(with event: NSEvent) {
            if (event.keyCode == 36 || event.keyCode == 76), let owner, let file = owner.file(at: selectedRow) {
                if !event.modifierFlags.contains(.option), VerifiedMedia.canPlay(owner.snapshot.torrent, file) {
                    owner.snapshot.play(file)
                    return
                }
                if let menu = owner.menu(row: selectedRow) {
                    let rect = rect(ofRow: selectedRow)
                    menu.popUp(positioning: nil, at: NSPoint(x: rect.midX, y: rect.maxY), in: self)
                    return
                }
            }
            super.keyDown(with: event)
        }

        override func layout() {
            super.layout()
            guard !adjusting, let width = enclosingScrollView?.contentSize.width,
                  width > 0, abs(width - previousWidth) > 0.5 else { return }
            adjusting = true
            defer { adjusting = false }
            previousWidth = width
            if compact != (width < 630) {
                compact = width < 630
                rowHeight = compact ? 40 : 32
                tableColumn(withIdentifier: Column.size.identifier)?.isHidden = compact
                owner?.refresh(self, previous: [])
            }
            expand(Column.file.identifier, toFit: width)
        }
    }

    class DrawnCell: NSTableCellView {
        private static let styles: [NSMutableParagraphStyle] = [NSTextAlignment.left, .right].map { alignment in
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            style.alignment = alignment
            return style
        }
        var selected: Bool { backgroundStyle == .emphasized }
        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { if backgroundStyle != oldValue { needsDisplay = true } }
        }

        func drawText(_ title: String, in rect: NSRect, size: CGFloat, numeric: Bool = false,
                      muted: Bool = false, right: Bool = false) {
            let font: NSFont = numeric ? .monospacedDigitSystemFont(ofSize: size, weight: .regular) :
                .systemFont(ofSize: size)
            let color: NSColor = selected ? .alternateSelectedControlTextColor : muted ? .secondaryLabelColor : .labelColor
            (title as NSString).draw(in: rect, withAttributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: Self.styles[right ? 1 : 0]
            ])
        }
    }

    final class NameCell: DrawnCell {
        private var name = "", size = ""
        private var artwork: NSImage?
        private var button: Action?
        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { if backgroundStyle != oldValue { button?.needsDisplay = true } }
        }

        override func draw(_ dirtyRect: NSRect) {
            let mid = floor(bounds.midY)
            let space = max(0, bounds.width - 28 - (button?.isHidden == false ? 28 : 0))
            let up: CGFloat = isFlipped ? -1 : 1
            if let artwork {
                let scale = 22 / max(1, artwork.size.width, artwork.size.height)
                let w = (artwork.size.width * scale).rounded(), h = (artwork.size.height * scale).rounded()
                let rect = NSRect(x: floor(11 - w / 2), y: floor(mid - h / 2), width: w, height: h)
                artwork.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            drawText(name, in: NSRect(x: 28, y: mid - 9 + (size.isEmpty ? 0 : up * 7), width: space, height: 18), size: 13)
            if !size.isEmpty {
                drawText(size, in: NSRect(x: 28, y: mid - 7 - up * 8, width: space, height: 14),
                         size: 11, numeric: true, muted: true)
            }
        }

        override func layout() {
            super.layout()
            button?.frame = NSRect(x: bounds.width - 26, y: floor(bounds.midY) - 12, width: 24, height: 24)
        }

        func show(_ file: TorrentFile, compact: Bool, owner: Coordinator) {
            name = file.path
            size = compact ? formatBytes(file.size) : ""
            toolTip = name
            artwork = TransferArtwork(name: file.path).image
            let media = VerifiedMedia.supported(file)
            setAccessibilityElement(true)
            setAccessibilityRole(media ? .group : .staticText)
            setAccessibilityLabel(size.isEmpty ? name : "\(name), \(size)")
            needsDisplay = true
            guard media else { button?.isHidden = true; return }
            if button == nil {
                let b = Action(priority: false)
                addSubview(b)
                button = b
                needsLayout = true
            }
            button?.isHidden = false
            button?.show(file, owner: owner)
        }
    }

    final class ValueCell: DrawnCell {
        private var label = ""
        private var fraction: Double?

        override func draw(_ dirtyRect: NSRect) {
            let mid = floor(bounds.midY)
            if let fraction {
                var rect = NSRect(x: 0, y: mid - 3, width: max(0, bounds.width - 56), height: 6)
                let track = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
                (selected ? NSColor.white.withAlphaComponent(0.25) : .quaternaryLabelColor).setFill()
                track.fill()
                NSGraphicsContext.saveGraphicsState()
                track.addClip()
                (selected ? NSColor.white : .controlAccentColor).setFill()
                rect.size.width = (rect.width * fraction).rounded()
                rect.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            drawText(label, in: NSRect(x: 0, y: mid - 8, width: bounds.width, height: 16),
                     size: 12, numeric: true, muted: fraction == nil, right: true)
        }

        func show(_ file: TorrentFile, active: Bool) {
            fraction = nil
            if identifier == Column.size.identifier { label = formatBytes(file.size) }
            else if file.priority == "skip" { label = "Skipped" }
            else if !file.progress.isFinite || file.progress < 0 { label = active ? "Updating…" : "Unverified" }
            else {
                fraction = min(1, file.progress)
                label = formatPercent(file.progress)
            }
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(fraction == nil ? label : label + " complete")
            needsDisplay = true
        }
    }


    /// One lightweight control for a file action. The table owns the native
    /// menu only while it is open, including its original file identity.
    final class Action: NSControl {
        private static let play = NSImage(systemSymbolName: "play.circle", accessibilityDescription: nil)
        private static let arrow = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        private static let symbols: [NSImage?] = [false, true].flatMap { selected in
            [false, true].map { priority in
                let color: NSColor = selected ? .alternateSelectedControlTextColor :
                    priority ? .labelColor : .controlAccentColor
                let config = NSImage.SymbolConfiguration(pointSize: priority ? 8 : 17,
                    weight: priority ? .semibold : .regular)
                    .applying(.init(paletteColors: [color])).applying(.preferringMonochrome())
                return (priority ? arrow : play)?.withSymbolConfiguration(config)
            }
        }
        private weak var owner: Coordinator?
        private var file: TorrentFile?
        private var pressed: Int?
        private let priority: Bool
        private var selected: Bool { (superview as? NSTableCellView)?.backgroundStyle == .emphasized }

        init(priority: Bool) {
            self.priority = priority
            super.init(frame: .zero)
            setAccessibilityElement(true)
            setAccessibilityRole(priority ? .popUpButton : .button)
            focusRingType = .exterior
        }

        required init?(coder: NSCoder) { nil }

        func show(_ file: TorrentFile, owner: Coordinator) {
            self.file = file
            self.owner = owner
            if priority {
                isEnabled = owner.snapshot.editable
                setAccessibilityLabel("Priority for \(file.path)")
                setAccessibilityValue(file.priority.capitalized)
                toolTip = "Stream prioritizes upcoming pieces by deadline. Sequential requests pieces in file order."
            } else {
                let issue = VerifiedMedia.unavailableReason(owner.snapshot.torrent, file)
                let action = file.progress >= 1 ? "Play" : "Stream"
                isEnabled = issue == nil
                setAccessibilityLabel("\(action) \(file.path)")
                toolTip = issue ?? (action == "Play" ? "Play verified media" :
                    "Stream while downloading. Only verified pieces are played.")
            }
            setAccessibilityHelp(toolTip)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let selected = selected
            let color: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
            if priority {
                color.withAlphaComponent(selected ? 0.18 : 0.07).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
                if let title = file?.priority.capitalized {
                    (title as NSString).draw(at: NSPoint(x: 8, y: floor(bounds.midY) - 7),
                        withAttributes: [.font: NSFont.systemFont(ofSize: 11),
                                         .foregroundColor: isEnabled ? color : .disabledControlTextColor])
                }
            }
            if let icon = Self.symbols[(selected ? 2 : 0) + (priority ? 1 : 0)] {
                let size = icon.size
                let rect = NSRect(x: priority ? bounds.width - size.width - 6 : floor((bounds.width - size.width)/2),
                                  y: floor((bounds.height - size.height)/2), width: size.width, height: size.height)
                icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.35,
                          respectFlipped: true, hints: nil)
            }
        }

        override var acceptsFirstResponder: Bool { isEnabled }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: priority ? 6 : 12, yRadius: priority ? 6 : 12).fill()
        }
        override func mouseDown(with event: NSEvent) {
            if priority { performClick(nil) }
            else { pressed = isEnabled ? file?.index : nil }
        }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = nil }
            guard let pressed, pressed == file?.index,
                  bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            performClick(nil)
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49 ||
                priority && event.keyCode == 125 { performClick(nil) }
            else { super.keyDown(with: event) }
        }
        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, file != nil, owner != nil else { return false }
            performClick(nil)
            return true
        }
        override func accessibilityPerformShowMenu() -> Bool { priority && accessibilityPerformPress() }

        override func performClick(_ sender: Any?) {
            guard isEnabled, let file, let owner else { return }
            if priority {
                let menu = NSMenu()
                owner.populate(menu, file: file)
                menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY : bounds.minY), in: self)
            } else {
                owner.snapshot.play(file)
            }
        }
    }

    final class PriorityCell: NSTableCellView {
        let button = Action(priority: true)
        override init(frame: NSRect) {
            super.init(frame: frame)
            addSubview(button)
        }
        required init?(coder: NSCoder) { nil }
        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { if backgroundStyle != oldValue { button.needsDisplay = true } }
        }
        override func layout() {
            super.layout()
            button.frame = NSRect(x: 0, y: floor(bounds.midY) - 10, width: bounds.width, height: 20)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        fileprivate var snapshot: TorrentFileTable
        private var order: [Int] = []
        private var updating = false

        init(_ value: TorrentFileTable) { snapshot = value }

        func file(at row: Int) -> TorrentFile? {
            guard snapshot.files.indices.contains(row) else { return nil }
            return snapshot.files[order.isEmpty ? row : order[row]]
        }

        // Reuse the permutation for progress ticks under a file, size or
        // priority sort. A row always reads the latest snapshot in place.
        private func sort(_ table: Table, previous: [TorrentFile], force: Bool) {
            guard !table.sortDescriptors.isEmpty else { order = []; return }
            let keys = table.sortDescriptors.compactMap { sort -> (Column, Bool)? in
                guard let key = sort.key, let field = Column(rawValue: key) else { return nil }
                return (field, sort.ascending)
            }
            let files = snapshot.files
            if !force && previous.count == files.count && order.count == files.count {
                let changed = files.indices.contains { i in
                    previous[i].index != files[i].index || keys.contains { !$0.0.equal(previous[i], files[i]) }
                }
                if !changed { return }
            }
            order = files.indices.sorted { i, j in
                let a = files[i], b = files[j]
                for (field, ascending) in keys where !field.equal(a, b) {
                    return ascending ? field.less(a, b) : field.less(b, a)
                }
                return false
            }
        }

        func make() -> NSScrollView {
            let table = Table()
            table.owner = self
            snapshot.search.table = table
            table.configureList("Torrent files", height: 32)
            table.style = .inset
            table.usesAlternatingRowBackgroundColors = false
            for field in Column.allCases {
                let column = NSTableColumn(identifier: field.identifier)
                column.title = field.rawValue
                (column.minWidth, column.width, column.maxWidth) = field.widths
                column.resizingMask = field == .file ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
                if field == .size || field == .progress { column.headerCell.alignment = .right }
                column.isHidden = field == .priority && snapshot.readOnly
                column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: true)
                table.addTableColumn(column)
            }
            table.sortDescriptors = snapshot.search.order
            table.delegate = self
            table.dataSource = self
            let scroll = table.insideScrollingList()
            update(snapshot, table: table, resort: true)
            return scroll
        }

        func numberOfRows(in tableView: NSTableView) -> Int { snapshot.files.count }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? Table else { return }
            snapshot.search.selected = file(at: table.selectedRow)?.index
        }

        func tableView(_ table: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
            file(at: row)?.path
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let table = tableView as? Table else { return }
            snapshot.search.order = table.sortDescriptors
            update(snapshot, table: table, resort: true)
        }

        func update(_ next: TorrentFileTable, table: Table, resort: Bool = false) {
            let old = snapshot
            snapshot = next
            let changed = old.torrent?.state != next.torrent?.state || old.readOnly != next.readOnly ||
                old.torrent?.pendingAction != next.torrent?.pendingAction ||
                old.torrent?.openingSource != next.torrent?.openingSource || old.torrent?.hasMetadata != next.torrent?.hasMetadata
            guard changed || resort || !LibraryIndex.sharesStorage(old.files, next.files) else { return }
            updating = true
            defer { updating = false }
            let priorOrder = order
            sort(table, previous: old.files, force: resort)
            if old.readOnly != next.readOnly {
                table.tableColumn(withIdentifier: Column.priority.identifier)?.isHidden = next.readOnly
            }
            if old.files.count != next.files.count { table.noteNumberOfRowsChanged() }
            refresh(table, previous: changed ? [] : old.files, priorOrder: priorOrder)
            let selected = next.search.selected.flatMap { id in
                next.files.indices.first { file(at: $0)?.index == id }
            }
            if table.selectedRow != (selected ?? -1) {
                table.selectRowIndexes(selected.map(IndexSet.init(integer:)) ?? [], byExtendingSelection: false)
            }
            if resort, let selected { table.scrollRowToVisible(selected) }
        }

        func refresh(_ table: Table, previous: [TorrentFile], priorOrder: [Int] = []) {
            table.enumerateAvailableRowViews { row, index in
                guard let file = file(at: index) else { return }
                let offset = priorOrder.indices.contains(index) ? priorOrder[index] : index
                let old = previous.indices.contains(offset) ? previous[offset] : nil
                let same = old?.index == file.index && old?.path == file.path && old?.size == file.size
                if same && old?.progress == file.progress && old?.priority == file.priority { return }
                for (i, column) in table.tableColumns.enumerated() where !column.isHidden {
                    guard let view = row.view(atColumn: i) as? NSView else { continue }
                    if same {
                        if column.identifier == Column.size.identifier { continue }
                        if old?.priority == file.priority {
                            if view is PriorityCell { continue }
                            if view is NameCell && ((old?.progress ?? 0) >= 1) == (file.progress >= 1) { continue }
                        }
                    }
                    configure(view, file: file, compact: table.compact)
                }
            }
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let table = tableView as? Table, let column, let file = file(at: row),
                  let kind = Column(rawValue: column.identifier.rawValue) else { return nil }
            let view = table.makeView(withIdentifier: column.identifier, owner: self) ?? {
                switch kind {
                case .file: return NameCell()
                case .priority: return PriorityCell()
                case .size, .progress: return ValueCell()
                }
            }()
            view.identifier = column.identifier
            configure(view, file: file, compact: table.compact)
            return view
        }

        private func configure(_ view: NSView, file: TorrentFile, compact: Bool) {
            if let cell = view as? NameCell { cell.show(file, compact: compact, owner: self) }
            if let cell = view as? PriorityCell { cell.button.show(file, owner: self) }
            if let cell = view as? ValueCell {
                let active = ["downloading", "checking", "seeding", "selected", "idle"].contains(snapshot.torrent?.state ?? "")
                cell.show(file, active: active)
            }
        }

        private struct Choice {
            let transfer: Int
            let file: TorrentFile
            let action: String
        }

        @objc private func choose(_ sender: NSMenuItem) {
            guard let value = sender.representedObject as? Choice, value.transfer == snapshot.transferID,
                  snapshot.editable else { return }
            snapshot.change(value.file, value.action)
        }

        func populate(_ menu: NSMenu, file: TorrentFile) {
            guard snapshot.editable else { return }
            menu.autoenablesItems = false
            func add(_ value: String, _ title: String) {
                let item = menu.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.state = file.priority == value ? .on : .off
                item.representedObject = Choice(transfer: snapshot.transferID, file: file, action: value)
            }
            for priority in ["stream", "sequential", "high", "normal", "skip"] {
                add(priority, priority.capitalized)
            }
            if snapshot.multiple {
                menu.addItem(.separator())
                add("only", "Download Only This File")
            }
        }

        func menu(row: Int) -> NSMenu? {
            guard snapshot.editable, let file = file(at: row) else { return nil }
            let menu = NSMenu()
            populate(menu, file: file)
            return menu
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.make() }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let table = scroll.documentView as? Table { context.coordinator.update(self, table: table) }
    }
}
