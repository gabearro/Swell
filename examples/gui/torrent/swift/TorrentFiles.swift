import AppKit
import SwiftUI
import QuickLook
import Combine

private typealias FileState = SwiftUI.State

/// Keep the engine's immutable snapshot and a permutation of matching
/// positions. A per-file progress update never copies the matching rows.
struct FileRows: RandomAccessCollection {
    let source: [TorrentFile]
    let offsets: [Int]?

    init(_ files: [TorrentFile], offsets: [Int]? = nil) {
        source = files
        self.offsets = offsets
    }

    var startIndex: Int { 0 }
    var endIndex: Int { offsets?.count ?? source.count }
    subscript(position: Int) -> TorrentFile { source[offsets?[position] ?? position] }

    func samePositions(as other: Self) -> Bool {
        guard source.count == other.source.count else { return false }
        switch (offsets, other.offsets) {
        case (nil, nil): return true
        case let (a?, b?): return LibraryIndex.sharesStorage(a, b)
        default: return false
        }
    }

    func sameRows(as other: Self) -> Bool {
        LibraryIndex.sharesStorage(source, other.source) && samePositions(as: other)
    }

    func position(of index: Int) -> Int? {
        // The bridge's full layout is in metainfo order. Also support
        // standalone tables whose input is already a subset.
        guard source.indices.contains(index), source[index].index == index else {
            return firstIndex { $0.index == index }
        }
        guard let offsets else { return index }
        var lower = 0, upper = offsets.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if offsets[middle] < index { lower = middle + 1 }
            else { upper = middle }
        }
        return lower < offsets.count && offsets[lower] == index ? lower : nil
    }
}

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

    struct Query: Hashable {
        let text: String
        let count: Int
        let locale = Locale.current.identifier

        var useWorker: Bool { count > 2048 && !text.isEmpty }
    }

    private var cached: Query?
    private var offsets = [Int]()
    private var priorityFiles = [TorrentFile]()
    private var priorities = FilePrioritySummary([])

    func key(for files: [TorrentFile]) -> Query {
        Query(text: query.trimmingCharacters(in: .whitespacesAndNewlines), count: files.count)
    }

    func summary(_ files: [TorrentFile]) -> FilePrioritySummary {
        // Quick Look events, text edits and theme changes can all redraw
        // the header without any change to the actual priority snapshot.
        if !LibraryIndex.sharesStorage(priorityFiles, files) {
            priorities = FilePrioritySummary(files)
            priorityFiles = files
        }
        return priorities
    }

    func rows(_ files: [TorrentFile]) -> FileRows {
        let next = key(for: files)
        guard !next.text.isEmpty else { return FileRows(files) }
        if cached != next {
            offsets = files.indices.filter { files[$0].path.localizedCaseInsensitiveContains(next.text) }
            cached = next
        }
        return FileRows(files, offsets: offsets)
    }

    func visibleRows(_ files: [TorrentFile], for key: Query) -> FileRows? {
        if key.useWorker {
            return cached == key ? FileRows(files, offsets: offsets) : nil
        }
        return rows(files)
    }

    /// The task identity is the layout and query, never progress or rate.
    /// Cancel superseded work without publishing a previous term's rows.
    func prepare(_ files: [TorrentFile], for key: Query) async {
        guard key.useWorker, cached != key, self.key(for: files) == key, !Task.isCancelled else { return }
        let worker = Task.detached(priority: .userInitiated) { () -> [Int]? in
            var matches = [Int]()
            for index in files.indices {
                if index & 255 == 0 && Task.isCancelled { return nil }
                if files[index].path.localizedCaseInsensitiveContains(key.text) { matches.append(index) }
            }
            return matches
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, let result, self.key(for: files) == key else { return }
        objectWillChange.send()
        cached = key
        offsets = result
    }
}

/// Bulk actions always apply to the entire torrent, including filtered-out files.
struct FilePrioritySummary {
    let selectedCount: Int
    let commonPriority: String?

    init(_ files: some Collection<TorrentFile>) {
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

extension PaneRows {
    // Restore can reuse a numeric ID. Reset the Files search, sort and
    // pending presentation with their original file list in that case.
    var fileOwner: LibraryTransferIdentity? { torrent.map(LibraryTransferIdentity.init) }
}

struct TorrentFiles: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let files: [TorrentFile]
    let transferID: Int
    let torrent: Torrent?
    @StateObject private var search = FileSearchIndex()
    @StateObject private var mediaPresenter = TorrentMediaPresenter()
    @StateObject private var quickLook = SwellQuickLook()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // Include every input to the priority controls and media eligibility.
        // Playback itself subscribes to live updates while the sheet is open.
        lhs.store === rhs.store && lhs.isDark == rhs.isDark && lhs.transferID == rhs.transferID &&
            lhs.torrent?.infoHash == rhs.torrent?.infoHash && lhs.torrent?.addedDate == rhs.torrent?.addedDate &&
            lhs.torrent?.state == rhs.torrent?.state && lhs.torrent?.seedSource == rhs.torrent?.seedSource &&
            lhs.torrent?.pendingAction == rhs.torrent?.pendingAction &&
            lhs.torrent?.hasMetadata == rhs.torrent?.hasMetadata &&
            lhs.torrent?.openingSource == rhs.torrent?.openingSource &&
            LibraryIndex.sharesStorage(lhs.files, rhs.files)
    }

    private var readOnly: Bool { !(torrent?.seedSource ?? "").isEmpty }
    private var currentOwner: Torrent? {
        guard SwellStoreLifetime.active(store), store.state.selectedTorrentId == transferID,
              store.state.detailTab == TransferTab.files.rawValue, let torrent,
              let owner = store.state.torrents.first(where: { $0.id == transferID }),
              LibraryTransferIdentity(torrent).matches(owner) else { return nil }
        return owner
    }

    private var canEdit: Bool {
        guard let owner = currentOwner else { return false }
        return owner.canRevise && owner.seedSource.isEmpty
    }

    private func changeAll(_ priority: String) {
        guard canEdit else { return }
        store.send(.setAllFilePriorities(priority: priority))
    }

    private func change(_ file: TorrentFile, to priority: String) {
        guard canEdit, store.state.files.indices.contains(file.index) else { return }
        let current = store.state.files[file.index]
        guard current.index == file.index, current.size == file.size, current.path == file.path else { return }
        if priority == "only" { store.send(.downloadOnlyFile(index: file.index)) }
        else { store.send(.setFilePriority(index: file.index, priority: priority)) }
    }

    private func play(_ file: TorrentFile) {
        guard currentOwner != nil, let media = VerifiedMedia(id: transferID, file: file) else { return }
        var index = -1
        if media.unavailableReason(in: store.state, row: &index) == nil {
            quickLook.cancel()
            mediaPresenter.play(media, in: store)
        }
    }

    var body: some View {
        let editable = torrent?.canRevise == true
        let key = search.key(for: files)
        let rows = search.visibleRows(files, for: key)
        let summary = readOnly ? nil : search.summary(files)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if files.count > 1 {
                    TorrentQueryField(prompt: "Filter Files", text: $search.query,
                                      takesFocus: false, submit: { search.focusFirst() }, focusResults: search.focusFirst)
                    .frame(minWidth: 100, maxWidth: 310)
                }
                if quickLook.busy {
                    ProgressView().controlSize(.small)
                    Button("Cancel Preview") { quickLook.cancel() }.controlSize(.small)
                } else if let rows, rows.count != files.count {
                    Text(rows.count == 1 ? "1 match" : "\(rows.count) matches")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if !quickLook.busy {
                    if let summary {
                        Text("\(summary.selectedCount) of \(files.count) selected")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    } else {
                        Text("\(files.count) \(files.count == 1 ? "file" : "files") · Read-only")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    }
                }
                if let summary, files.count > 1 {
                    Menu("All Files") {
                        FilePriorityPicker(priority: summary.commonPriority, apply: changeAll)
                    }
                    .fixedSize().controlSize(.small).disabled(!editable)
                    .help("Change all files, including those outside the search results")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            if let rows, !rows.isEmpty {
                TorrentFileTable(transferID: transferID, torrent: torrent, files: rows,
                                 multiple: files.count > 1, search: search, play: play, change: change,
                                 quickLook: { file in
                                     guard let torrent else { return }
                                     quickLook.toggle(file, id: transferID, store: store,
                                                      expected: LibraryTransferIdentity(torrent))
                                 })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows == nil {
                ProgressView("Filtering files…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView.search(text: search.query)
            }
        }
        .task(id: key) { await search.prepare(files, for: key) }
        .quickLookPreview($quickLook.url)
        .onDisappear { quickLook.cancel(); mediaPresenter.close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            quickLook.cancel()
            mediaPresenter.close()
        }
        .alert(item: $quickLook.issue) { issue in
            Alert(title: Text("Quick Look Unavailable"), message: Text(issue.message))
        }
        .sheet(item: $mediaPresenter.preview) { request in
            TorrentPlaybackSheet(request).neutralInitialFocus()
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
    let files: FileRows
    let multiple: Bool
    let search: FileSearchIndex
    let play: (TorrentFile) -> Void
    let change: (TorrentFile, String) -> Void
    var quickLook: ((TorrentFile) -> Void)? = nil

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
            if event.keyCode == 49, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               let owner, let file = owner.file(at: selectedRow), let quickLook = owner.snapshot.quickLook {
                if !event.isARepeat { quickLook(file) }
                return
            }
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
                owner?.refresh(self, previous: nil)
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
        private var pressed: (LibraryTransferIdentity, Int)?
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
                toolTip = issue ?? (action == "Play" ? "Play this file" :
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
            else if isEnabled, let item = owner?.snapshot.torrent, let file {
                pressed = (LibraryTransferIdentity(item), file.index)
            } else { pressed = nil }
        }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = nil }
            guard let pressed, let item = owner?.snapshot.torrent, pressed.0.matches(item),
                  pressed.1 == file?.index,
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
        private func sort(_ table: Table, previous: FileRows, force: Bool) {
            guard !table.sortDescriptors.isEmpty else { order = []; return }
            let keys = table.sortDescriptors.compactMap { sort -> (Column, Bool)? in
                guard let key = sort.key, let field = Column(rawValue: key) else { return nil }
                return (field, sort.ascending)
            }
            let files = snapshot.files
            func before(_ i: Int, _ j: Int) -> Bool {
                let a = files[i], b = files[j]
                for (field, ascending) in keys where !field.equal(a, b) {
                    if field.less(a, b) { return ascending }
                    if field.less(b, a) { return !ascending }
                }
                // Restore metainfo order on a tie, including when a
                // single updated file joins an existing group.
                return i < j
            }
            if !force && previous.samePositions(as: files) && order.count == files.count {
                let dynamic = keys.filter { $0.0 == .progress || $0.0 == .priority }
                guard !dynamic.isEmpty else { return }
                var changed = [Int]()
                for i in files.indices {
                    if dynamic.contains(where: { !$0.0.equal(previous[i], files[i]) }) {
                        changed.append(i)
                        if changed.count > 8 { break }
                    }
                }
                guard !changed.isEmpty else { return }
                // Remove the entire changed set before binary insertion so
                // comparisons always see a sorted prefix and suffix. Bound
                // array shifts for bulk edits by falling back to a full sort.
                if changed.count <= 8 {
                    if changed.count == 1 {
                        order.removeAll { $0 == changed[0] }
                    } else {
                        let moved = Set(changed)
                        order.removeAll { moved.contains($0) }
                    }
                    for index in changed {
                        var low = 0, high = order.count
                        while low < high {
                            let middle = (low + high) / 2
                            if before(order[middle], index) { low = middle + 1 }
                            else { high = middle }
                        }
                        order.insert(index, at: low)
                    }
                    return
                }
            }
            order = files.indices.sorted(by: before)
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
            let changed = old.transferID != next.transferID || old.torrent?.infoHash != next.torrent?.infoHash ||
                old.torrent?.addedDate != next.torrent?.addedDate ||
                old.torrent?.state != next.torrent?.state || old.readOnly != next.readOnly ||
                old.torrent?.pendingAction != next.torrent?.pendingAction ||
                old.torrent?.openingSource != next.torrent?.openingSource || old.torrent?.hasMetadata != next.torrent?.hasMetadata
            guard changed || resort || !old.files.sameRows(as: next.files) else { return }
            updating = true
            defer { updating = false }
            let priorOrder = order
            sort(table, previous: old.files, force: resort || old.torrent?.infoHash != next.torrent?.infoHash ||
                 old.torrent?.addedDate != next.torrent?.addedDate || old.transferID != next.transferID)
            if old.readOnly != next.readOnly {
                table.tableColumn(withIdentifier: Column.priority.identifier)?.isHidden = next.readOnly
            }
            if old.files.count != next.files.count { table.noteNumberOfRowsChanged() }
            refresh(table, previous: changed ? nil : old.files, priorOrder: priorOrder)
            let selected = next.search.selected.flatMap { id -> Int? in
                if file(at: table.selectedRow)?.index == id { return table.selectedRow }
                guard let offset = next.files.position(of: id) else { return nil }
                return order.isEmpty ? offset : order.firstIndex(of: offset)
            }
            if table.selectedRow != (selected ?? -1) {
                table.selectRowIndexes(selected.map(IndexSet.init(integer:)) ?? [], byExtendingSelection: false)
            }
            if resort, let selected { table.scrollRowToVisible(selected) }
        }

        func refresh(_ table: Table, previous: FileRows?, priorOrder: [Int] = []) {
            table.enumerateAvailableRowViews { row, index in
                guard let file = file(at: index) else { return }
                let offset = priorOrder.indices.contains(index) ? priorOrder[index] : index
                let old = previous.flatMap { $0.indices.contains(offset) ? $0[offset] : nil }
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
            let owner: LibraryTransferIdentity
            let file: TorrentFile
            let action: String
        }

        // A live sort may move a row while AppKit is tracking the menu.
        // Look up its current progress by metainfo index. A filtered-out
        // file or replacement library entry must not inherit the click.
        private func resolve(_ sender: NSMenuItem) -> (TorrentFile, String)? {
            guard let choice = sender.representedObject as? Choice, let row = snapshot.torrent,
                  choice.owner.id == snapshot.transferID, choice.owner.matches(row),
                  let position = snapshot.files.position(of: choice.file.index) else { return nil }
            let file = snapshot.files[position]
            guard file.path == choice.file.path, file.size == choice.file.size else { return nil }
            return (file, choice.action)
        }

        @objc private func choose(_ sender: NSMenuItem) {
            guard snapshot.editable, let (file, action) = resolve(sender) else { return }
            snapshot.change(file, action)
        }

        func populate(_ menu: NSMenu, file: TorrentFile) {
            guard snapshot.editable, let row = snapshot.torrent else { return }
            menu.autoenablesItems = false
            func add(_ value: String, _ title: String) {
                let item = menu.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.state = file.priority == value ? .on : .off
                item.representedObject = Choice(owner: LibraryTransferIdentity(row), file: file, action: value)
            }
            for priority in ["stream", "sequential", "high", "normal", "skip"] {
                add(priority, priority.capitalized)
            }
            if snapshot.multiple {
                menu.addItem(.separator())
                add("only", "Download Only This File")
            }
        }

        @objc private func previewFile(_ sender: NSMenuItem) {
            guard let (file, _) = resolve(sender), SwellQuickLookFile(snapshot.torrent, file) != nil else { return }
            snapshot.quickLook?(file)
        }

        func menu(row: Int) -> NSMenu? {
            guard let file = file(at: row), let torrent = snapshot.torrent,
                  snapshot.editable || snapshot.quickLook != nil else { return nil }
            let menu = NSMenu()
            if snapshot.quickLook != nil {
                menu.autoenablesItems = false
                let item = menu.addItem(withTitle: "Quick Look", action: #selector(previewFile(_:)), keyEquivalent: " ")
                item.keyEquivalentModifierMask = []
                item.target = self
                item.isEnabled = SwellQuickLookFile(snapshot.torrent, file) != nil
                item.representedObject = Choice(owner: LibraryTransferIdentity(torrent), file: file, action: "preview")
                if snapshot.editable { menu.addItem(.separator()) }
            }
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

extension TorrentFileTable {
    init(transferID: Int, torrent: Torrent?, files: [TorrentFile], multiple: Bool, search: FileSearchIndex,
         play: @escaping (TorrentFile) -> Void, change: @escaping (TorrentFile, String) -> Void,
         quickLook: ((TorrentFile) -> Void)? = nil) {
        self.init(transferID: transferID, torrent: torrent, files: FileRows(files), multiple: multiple,
                  search: search, play: play, change: change, quickLook: quickLook)
    }
}

/// Complete files can go directly to Quick Look. For unfinished files the
/// system must never receive the path to a preallocated or sparse payload.
struct SwellQuickLookFile: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case complete(URL, URL)
        case excerpt(ext: String, minimum: Int, maximum: Int)
    }
    let id, index, size: Int
    let path, folder, drive, name, seedSource: String
    let identity: LibraryTransferIdentity
    let source: Source

    private static func available(_ row: Torrent) -> Bool {
        guard row.hasMetadata, row.canRevise, !row.openingSource else { return false }
        switch row.state {
        case "downloading", "seeding", "selected", "paused", "queued", "idle": return true
        default: return false
        }
    }

    init?(_ row: Torrent?, _ file: TorrentFile) {
        guard let row, Self.available(row),
              file.index >= 0, file.priority != "skip", let size = Int(exactly: file.size), size > 0,
              !file.path.contains("\0"), !file.path.contains("\\"),
              file.path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let root = SwellFinder.root(row) else { return nil }
        self.size = size
        id = row.id
        index = file.index
        path = file.path
        identity = LibraryTransferIdentity(row)
        folder = row.downloadDir
        name = row.name
        seedSource = row.seedSource
        drive = row.driveId
        if file.progress == 1 {
            let single = row.seedSource == "file"
            if single && (index != 0 || path != row.name) { return nil }
            let url = single ? root : root.appendingPathComponent(path, isDirectory: false)
            source = .complete(root.deletingLastPathComponent(), url)
        } else {
            guard row.state == "downloading", file.progress > 0, file.progress < 1 else { return nil }
            let ext = (path as NSString).pathExtension.lowercased()
            switch ext {
            case "txt", "log", "md", "csv", "tsv", "srt", "vtt", "json":
                source = .excerpt(ext: "txt", minimum: 4096, maximum: 256 * 1024)
            case "mp3", "aac", "wav", "flac", "m4a", "m4v", "mp4", "mov":
                source = .excerpt(ext: ext, minimum: 65_536, maximum: 1_048_576)
            default: return nil
            }
        }
    }

    func current(in state: GUIState) -> Bool {
        var hint = -1
        return current(in: state, hint: &hint)
    }

    // A long-running preview sees every store publication. Reuse the row
    // offset and avoid resolving URLs or doing filesystem work on each tick.
    func current(in state: GUIState, hint: inout Int) -> Bool {
        guard state.selectedTorrentId == id, state.detailTab == TransferTab.files.rawValue,
              state.files.indices.contains(index) else { return false }
        if !state.torrents.indices.contains(hint) || state.torrents[hint].id != id {
            guard let found = state.torrents.firstIndex(where: { $0.id == id }) else { return false }
            hint = found
        }
        let row = state.torrents[hint]
        let file = state.files[index]
        guard Self.available(row), identity.matches(row), row.name == name, row.seedSource == seedSource,
              row.downloadDir == folder, row.driveId == drive, file.index == index,
              file.path == path, file.size == Double(size), file.priority != "skip" else { return false }
        switch source {
        case .complete: return file.progress == 1
        case .excerpt: return row.state == "downloading" && file.progress > 0 && file.progress < 1
        }
    }

    /// Check the selected file against the original layout on a worker.
    /// Resolve the user-chosen parent separately so macOS /var aliases work,
    /// but deny substitutions of any descendant, including the torrent root.
    func completeURL() throws -> URL {
        let missing = SwellActionError("Check that the file is on the expected drive, then verify the transfer.")
        guard case let .complete(parent, url) = source else { throw missing }
        let expected = parent.resolvingSymlinksInPath().appendingPathComponent(
            String(url.path.dropFirst(parent.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")),
            isDirectory: false)
        let actual = url.resolvingSymlinksInPath()
        guard actual.path == expected.path,
              let values = try? actual.resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey,
                                                               .fileSizeKey, .volumeUUIDStringKey]),
              values.isRegularFile == true, values.isAliasFile != true, values.fileSize == size,
              drive.isEmpty || values.volumeUUIDString?.lowercased() == drive.lowercased() else { throw missing }
        return actual
    }
}

/// Assemble one bounded, gap-free sample through the verified range reader.
/// The first missing piece ends the excerpt. A percentage alone never proves
/// that the file header is available.
struct SwellQuickLookSample {
    let ext: String
    let minimum, maximum: Int
    private(set) var bytes = Data()

    init?(_ file: SwellQuickLookFile) {
        guard case let .excerpt(ext, minimum, maximum) = file.source, file.size >= minimum else { return nil }
        self.ext = ext
        self.minimum = minimum
        self.maximum = min(maximum, file.size)
    }

    var nextLength: Int { min(bytes.isEmpty ? minimum : 65_536, maximum - bytes.count) }

    mutating func append(_ chunk: Data) throws {
        guard !chunk.isEmpty, chunk.count == nextLength else {
            throw SwellActionError("The transfer returned an incomplete preview range.")
        }
        bytes.append(chunk)
    }

    func write(to parent: URL) throws -> URL {
        guard bytes.count >= minimum else {
            throw SwellActionError("The start of this file is still downloading. Try again after those pieces are verified.")
        }
        let folder = parent.appendingPathComponent("Swell-QuickLook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let url = folder.appendingPathComponent("Verified excerpt.\(ext)", isDirectory: false)
            try bytes.write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

@MainActor
final class SwellQuickLook: ObservableObject {
    private struct Probe: Encodable {
        let id, file, token, offset, length: Int
        let verifiedOnly = true
    }
    private struct Response: Decodable {
        let token: Int
        let data: String?
        let waiting: Bool?
        let error: String?
    }
    // Disjoint from the media player's monotonically increasing tokens.
    private static var serial = 1 << 48
    private var token = 0
    private var sample: SwellQuickLookSample?
    private var target: SwellQuickLookFile?
    private let send: (GUIStore, String) -> Void
    private weak var store: GUIStore?
    private var request: AnyCancellable?
    private var replies: AnyCancellable?
    private var lifecycle: AnyCancellable?
    private var shutdown: AnyCancellable?
    private var generation = 0
    private var rowHint = -1
    private var pending: Task<Void, Never>?
    private var temporary: URL?
    @Published var url: URL? { didSet { if url == nil { retire() } } }
    @Published var issue: SwellActionError?
    @Published private(set) var busy = false

    init(send: @escaping (GUIStore, String) -> Void = { $0.send(.readPreview(request: $1)) }) {
        self.send = send
    }

    func toggle(_ file: TorrentFile, id: Int, store: GUIStore, expected: LibraryTransferIdentity? = nil) {
        if busy || url != nil { cancel(); return }
        guard SwellStoreLifetime.active(store),
              let index = store.state.torrents.firstIndex(where: { $0.id == id }),
              expected?.matches(store.state.torrents[index]) != false else { return }
        rowHint = index
        guard let value = SwellQuickLookFile(store.state.torrents[index], file),
              value.current(in: store.state, hint: &rowHint) else {
            issue = SwellActionError("Choose a completed file or a downloading text or media file with a verified beginning.")
            return
        }
        self.store = store
        target = value
        generation &+= 1
        let cycle = generation
        busy = true
        shutdown = NotificationCenter.default.publisher(for: .swellStoreClosing)
            .sink { [weak self, weak store] note in
                guard let store, note.object as? GUIStore === store else { return }
                self?.cancel()
            }
        lifecycle = store.$state.map { [weak self] state in
            guard let self else { return false }
            return value.current(in: state, hint: &rowHint)
        }.removeDuplicates().sink { [weak self] valid in
            if !valid {
                DispatchQueue.main.async {
                    if self?.generation == cycle { self?.cancel() }
                }
            }
        }
        if case .complete = value.source {
            pending = Task { [weak self] in
                do {
                    let result = try await Task.detached(priority: .userInitiated) { try value.completeURL() }.value
                    if !Task.isCancelled { self?.present(result, file: value) }
                } catch {
                    if !Task.isCancelled { self?.fail(error.localizedDescription) }
                }
            }
            return
        }
        guard let prefix = SwellQuickLookSample(value) else {
            fail("Wait for this file to finish downloading before using Quick Look.")
            return
        }
        sample = prefix
        request = store.previewResultEvents.sink { [weak self] packet in
            DispatchQueue.main.async { self?.receive(packet) }
        }
        // Older bridges return a JSON envelope, current bridges send binary
        // successes and JSON for missing ranges and errors.
        replies = store.$state.map(\.previewResult).removeDuplicates().sink { [weak self] result in
            guard !result.isEmpty else { return }
            DispatchQueue.main.async { self?.receive(result) }
        }
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.fail("The drive did not return a preview in time. Try again later.")
        }
        read()
    }

    private func read() {
        guard let store, SwellStoreLifetime.active(store), let target, let sample,
              target.current(in: store.state, hint: &rowHint) else { cancel(); return }
        guard sample.nextLength > 0 else { finishSample(); return }
        Self.serial += 1
        token = Self.serial
        let probe = Probe(id: target.id, file: target.index, token: token,
                          offset: sample.bytes.count, length: sample.nextLength)
        guard let data = try? JSONEncoder().encode(probe) else { cancel(); return }
        send(store, String(decoding: data, as: UTF8.self))
    }

    private func receive(_ packet: Data) {
        guard sample != nil, packet.count >= 8,
              packet.withUnsafeBytes({ $0.loadUnaligned(as: UInt64.self).littleEndian }) == UInt64(token) else { return }
        append(Data(packet.dropFirst(8)))
    }

    private func receive(_ json: String) {
        guard sample != nil, let reply = try? JSONDecoder().decode(Response.self, from: Data(json.utf8)),
              reply.token == token else { return }
        if reply.waiting == true { finishSample() }
        else if let text = reply.data, text.utf8.count <= 87_384, let data = Data(base64Encoded: text) {
            append(data)
        } else {
            fail(reply.error ?? "The transfer could not read this file.")
        }
    }

    private func append(_ bytes: Data) {
        do { try sample?.append(bytes) }
        catch { fail(error.localizedDescription); return }
        read()
    }

    private func finishSample() {
        guard let sample, let target else { return }
        endRead()
        pending = Task { [weak self] in
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try sample.write(to: FileManager.default.temporaryDirectory)
                }.value
                guard !Task.isCancelled, let self else {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    return
                }
                temporary = url.deletingLastPathComponent()
                present(url, file: target)
            } catch {
                if !Task.isCancelled { self?.fail(error.localizedDescription) }
            }
        }
    }

    private func present(_ url: URL, file: SwellQuickLookFile) {
        guard let store, SwellStoreLifetime.active(store), file == target,
              file.current(in: store.state, hint: &rowHint) else { cancel(); return }
        busy = false
        self.url = url
    }

    private func fail(_ message: String) {
        cancel()
        issue = SwellActionError(message)
    }

    private func endRead() {
        pending?.cancel()
        pending = nil
        request = nil
        replies = nil
        sample = nil
    }

    func cancel() {
        if url != nil { url = nil }
        else { retire() }
    }

    private func retire() {
        endRead()
        target = nil
        rowHint = -1
        lifecycle = nil
        shutdown = nil
        if busy { busy = false }
        if let temporary {
            try? FileManager.default.removeItem(at: temporary)
            self.temporary = nil
        }
    }
}
