import AppKit
import SwiftUI

// Share sizing and scroll behavior across the two live AppKit tables.
// Keep user-adjusted widths on the other columns when the split view resizes.
extension NSTableView {
    func configureList(_ label: String, height: CGFloat) {
        style = .fullWidth
        usesAlternatingRowBackgroundColors = true
        allowsColumnReordering = true
        allowsColumnResizing = true
        allowsTypeSelect = true
        allowsEmptySelection = true
        rowHeight = height
        intercellSpacing = NSSize(width: 8, height: 1)
        columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        setAccessibilityLabel(label)
    }

    func insideScrollingList() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = self
        return scroll
    }

    func expand(_ identifier: NSUserInterfaceItemIdentifier, toFit width: CGFloat) {
        guard let column = tableColumn(withIdentifier: identifier) else { return }
        let rest = tableColumns.filter { !$0.isHidden && $0 !== column }
            .reduce(CGFloat.zero) { $0 + $1.width + intercellSpacing.width }
        column.width = max(column.minWidth, width - rest - intercellSpacing.width)
        sizeToFit()
    }
}

/// The queue, selection, and drop targets are keyed by transfer ID. The
/// numbers in the table are offsets into one immutable snapshot only.
struct TransferTable: NSViewRepresentable {
    let library: LibraryCommandContext
    let torrents: [Torrent]
    let isDark: Bool

    var sidebar = false
    var obscured = false
    private var defersRows: Bool { obscured || (sidebar && !library.sidebarVisible) }

    private func item(at index: Int) -> Torrent? {
        guard library.rows.indices.contains(index) else { return nil }
        let row = library.rows[index]
        guard torrents.indices.contains(row.offset), torrents[row.offset].id == row.id else { return nil }
        return torrents[row.offset]
    }

    var height: CGFloat {
        if sidebar { return library.compactRows ? 40 : 64 }
        return library.compactRows ? 28 : 48
    }

    enum Column: String, CaseIterable {
        case name = "Name", progress = "Progress", status = "Status", size = "Size"
        case down = "Download", up = "Upload", eta = "ETA", peers = "Peers", ratio = "Ratio", tags = "Tags"

        var sort: LibraryOrder {
            switch self {
            case .name: .name
            case .progress: .progress
            case .status: .status
            case .size: .size
            case .down: .download
            case .up: .upload
            case .eta: .eta
            case .peers: .peers
            case .ratio: .ratio
            case .tags: .tags
            }
        }

        var width: CGFloat {
            switch self {
            case .name: 245
            case .progress: 146
            case .status: 134
            case .size: 86
            case .down, .up: 93
            case .eta: 72
            case .peers: 58
            case .ratio: 62
            case .tags: 125
            }
        }

        var minimum: CGFloat {
            switch self {
            case .name: 165
            case .progress: 98
            case .status: 86
            case .tags: 75
            default: width - 18
            }
        }

        func visible(at width: CGFloat) -> Bool {
            switch self {
            case .size: width >= 997
            case .eta: width >= 827
            case .up: width >= 711
            case .down: width >= 610
            case .peers: width >= 1100
            case .ratio: width >= 1190
            case .tags: width >= 1300
            default: true
            }
        }

        // The same transfer still occupies this position and has the same
        // group labels. Rates can also appear under the name in narrow lists.
        func needsUpdate(from old: Torrent, to item: Torrent, inlineRates: Bool) -> Bool {
            switch self {
            case .name:
                old.name != item.name || old.infoHash != item.infoHash || old.seedSource != item.seedSource ||
                    old.queuePriority != item.queuePriority || old.protocolPrivate != item.protocolPrivate ||
                    old.totalSize != item.totalSize || old.peerCount != item.peerCount ||
                    old.awaitingMetadata != item.awaitingMetadata ||
                    (inlineRates && (old.downloadRate != item.downloadRate || old.uploadRate != item.uploadRate))
            case .progress: true // The host checks its rendered strip and label.
            case .status:
                old.state != item.state || old.pendingAction != item.pendingAction ||
                    old.openingSource != item.openingSource || old.errorText != item.errorText ||
                    old.activityLabel != item.activityLabel
            case .size: old.totalSize != item.totalSize
            case .down: old.downloadRate != item.downloadRate
            case .up: old.uploadRate != item.uploadRate
            case .eta: old.eta != item.eta
            case .peers: old.peerCount != item.peerCount
            case .ratio: old.ratio != item.ratio
            case .tags: false
            }
        }
        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }
    }

    struct Progress: View, Equatable {
        private(set) var bar: TorrentProgressBar
        let label: String
        let fraction: Double?
        let indeterminate: Bool
        let description: String

        init(_ record: Torrent, dark: Bool, sidebar: Bool = false) {
            bar = TorrentProgressBar(torrent: record, isDark: dark, height: 5)
            label = !sidebar && record.sidebarShowsSelection ? formatPercent(record.sidebarProgress) : record.sidebarLabel
            fraction = record.state == "checking" || record.measuringLocation ? record.displayProgress : nil
            indeterminate = record.changingLocation && !record.measuringLocation
            description = record.sidebarShowsSelection ? "Selected files" : record.progressDescription
        }

        // A decoded strip uses the fallback byte fractions only to decide
        // whether to round its ends. Retain the displayed bar while blocks
        // arrive without changing any visible piece. Each cell validates a
        // matching strip once so malformed data still updates the fallback.
        mutating func reuseStrip(from old: Progress, valid: inout Bool?) {
            let prior = old.bar
            guard prior != bar else { return }
            guard !bar.pieceStrip.isEmpty, prior.pieceStrip == bar.pieceStrip,
                  prior.pieceCount == bar.pieceCount else {
                valid = nil
                return
            }
            guard prior.recentChecks == bar.recentChecks, prior.selection == bar.selection,
                  prior.isDark == bar.isDark, prior.metadata == bar.metadata, prior.height == bar.height,
                  (prior.pctVerified >= 1) == (bar.pctVerified >= 1) else { return }
            if valid == nil {
                valid = !PieceStrip.columns(bar.pieceStrip, pieceCount: bar.pieceCount,
                                            pixelWidth: PieceStrip.bucketCount).isEmpty
            }
            if valid == true { bar = prior }
        }

        var body: some View {
            HStack(spacing: 7) {
                if indeterminate {
                    ProgressView().progressViewStyle(.linear).controlSize(.small)
                } else if let fraction {
                    ProgressView(value: fraction, total: 1).controlSize(.small)
                } else {
                    bar.equatable()
                }
                if !label.isEmpty {
                    Text(label)
                        .font(.callout.monospacedDigit())
                        .frame(minWidth: 42, alignment: .trailing)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(description)
            .accessibilityValue(label)
        }
    }

    // Rate and peer counts often change without affecting the row's layout.
    // The cell owns its label. Keep the hosting view, artwork and progress
    // strip intact when only the live line changes.
    @MainActor final class SidebarStatus: Equatable {
        weak var field: StatusField?
        var text = "" {
            didSet { if text != oldValue { field?.text = text } }
        }
        nonisolated static func == (lhs: SidebarStatus, rhs: SidebarStatus) -> Bool { lhs === rhs }
    }

    final class StatusField: NSView {
        private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        private static let style: NSParagraphStyle = {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            return style
        }()
        var text = "" { didSet { if text != oldValue { needsDisplay = true } } }
        var color = NSColor.secondaryLabelColor { didSet { if color != oldValue { needsDisplay = true } } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            (text as NSString).draw(in: bounds, withAttributes: [.font: Self.font, .foregroundColor: color,
                                                               .paragraphStyle: Self.style])
        }
    }

    private struct LiveSidebarStatus: NSViewRepresentable {
        let value: SidebarStatus
        let color: Color
        func makeNSView(context: Context) -> StatusField { StatusField() }
        func updateNSView(_ field: StatusField, context: Context) {
            value.field = field
            field.text = value.text
            field.color = NSColor(color)
        }
    }

    // Each reused cell owns one strip. Its other labels only redraw when
    // displayed values change, even if the transfer snapshot is replaced.
    struct SidebarRow: View, Equatable {
        let title, tags, priority, phase, activity: String
        let live: SidebarStatus
        var status: String { live.text }
        var secondary: Color { transferSecondaryColor(progress.bar.isDark) }
        let artwork: TransferArtwork
        var progress: Progress
        var percent: String { progress.label }
        let compact: Bool
        var selected = false

        init(_ record: Torrent, tags: String, dark: Bool, compact: Bool, live: SidebarStatus) {
            self.live = live
            title = record.name.isEmpty ? record.infoHash : record.name
            self.tags = tags
            self.compact = compact
            priority = record.queuePriority
            activity = record.activityLabel
            phase = record.state
            artwork = TransferArtwork(record)
            progress = Progress(record, dark: dark, sidebar: true)
        }

        func status(for record: Torrent) -> String {
            if record.transitionPending { return activity }
            else if record.state == "downloading" && !record.showsMetadataStage && !record.openingFiles && !record.changingLocation {
                let rate = record.downloadRate > 0 ? formatRate(record.downloadRate) : activity
                return rate + (record.eta.isEmpty ? "" : " · " + record.eta)
            } else if record.state == "seeding" && !record.changingLocation {
                let rate = record.uploadRate > 0 ? formatRate(record.uploadRate) : activity
                let peers = record.peerCount == 1 ? "1 peer" : "\(record.peerCount) peers"
                return record.peerCount > 0 ? rate + " · " + peers : rate
            } else { return activity }
        }

        var description: String {
            [title, tags, activity, status.hasPrefix(activity) ? String(status.dropFirst(activity.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " ·")) : status, percent]
                .filter { !$0.isEmpty }.joined(separator: ", ")
        }

        private var state: some View {
            Image(systemName: stateIcon(phase))
                .foregroundStyle(selected ? .white : transferLabelColor(phase, progress.bar.isDark))
                .frame(width: 13)
        }

        var body: some View {
            HStack(spacing: 9) {
                if !compact {
                    Image(nsImage: artwork.image).resizable().scaledToFit().frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: compact ? 3 : 5) {
                    HStack(spacing: 6) {
                        if compact { state }
                        Text(title).font(.system(size: 13, weight: .semibold))
                            .truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                        if priority == "first" || priority == "background" {
                            Image(systemName: priority == "first" ? "chevron.up.2" : "chevron.down.2")
                                .font(.caption2.weight(.medium))
                        }
                        if !tags.isEmpty {
                            HStack(spacing: -2) {
                                ForEach(tags.components(separatedBy: ", ").prefix(3), id: \.self) { tag in
                                    Circle().fill(LibraryGroup.tagColor(tag)).frame(width: 9, height: 9)
                                        .overlay { Circle().strokeBorder(.white.opacity(selected ? 0.9 : 0.3)) }
                                }
                            }.help(tags)
                        }
                        if compact { Text(percent).font(.caption.monospacedDigit()).fixedSize() }
                    }
                    if progress.indeterminate {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    } else if let value = progress.fraction {
                        ProgressView(value: value).controlSize(.small)
                    } else { progress.bar.equatable() }
                    if !compact {
                        HStack(spacing: 4) {
                            state
                            LiveSidebarStatus(value: live, color: selected ? .white : secondary)
                                .frame(maxWidth: .infinity).frame(height: 14)
                            Text(percent).fontWeight(.medium).fixedSize()
                        }
                        .font(.system(size: 11, weight: .regular).monospacedDigit())
                        .foregroundStyle(selected ? Color.white : secondary)
                    }
                }
            }
            .foregroundStyle(selected ? Color.white : .primary)
            .lineLimit(1).padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    final class SidebarCell: NSTableCellView {
        private var host: NSHostingView<SidebarRow>?
        private let live = SidebarStatus()
        private var validStrip: Bool?
        override var backgroundStyle: NSView.BackgroundStyle {
            didSet {
                guard let host, host.rootView.selected != (backgroundStyle == .emphasized) else { return }
                host.rootView.selected = backgroundStyle == .emphasized
            }
        }

        func update(_ record: Torrent, tags: String, dark: Bool, compact: Bool) {
            var next = SidebarRow(record, tags: tags, dark: dark, compact: compact, live: live)
            next.selected = backgroundStyle == .emphasized
            let status = next.status(for: record)
            let changed = status != live.text
            if changed { live.text = status }
            if let host {
                let previous = host.rootView
                next.progress.reuseStrip(from: previous.progress, valid: &validStrip)
                if previous != next { host.rootView = next }
                else if !changed { return }
            } else {
                let content = NSHostingView(rootView: next)
                content.sizingOptions = []
                content.frame = bounds
                content.autoresizingMask = [.width, .height]
                content.setAccessibilityElement(false)
                addSubview(content)
                host = content
                setAccessibilityElement(true)
                setAccessibilityRole(.staticText)
            }
            let description = next.description
            toolTip = description
            setAccessibilityLabel(description)
        }
    }


    final class ProgressCell: NSTableCellView {
        private var host: NSHostingView<Progress>?
        private var validStrip: Bool?

        func update(_ progress: Progress) {
            if let host {
                let previous = host.rootView
                var next = progress
                next.reuseStrip(from: previous, valid: &validStrip)
                if previous != next { host.rootView = next }
            } else {
                let view = NSHostingView(rootView: progress)
                view.sizingOptions = []
                view.frame = bounds
                view.autoresizingMask = [.width, .height]
                addSubview(view)
                host = view
            }
        }
    }

    final class ValueCell: NSTableCellView {
        private var symbol: String?
        private var tint: NSColor = .secondaryLabelColor
        private var secondary = false
        private var artwork: TransferArtwork?
        private(set) var subtitle: NSTextField?
        private var compact: Bool?
        private var imageSize: [NSLayoutConstraint] = []
        private var textOffset: NSLayoutConstraint?

        init(column: Column) {
            super.init(frame: .zero)
            let label = NSTextField(labelWithString: "")
            label.font = column == .name ? .systemFont(ofSize: 13, weight: .medium) :
                .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            label.lineBreakMode = column == .name ? .byTruncatingMiddle : .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.alignment = [.name, .status, .tags].contains(column) ? .left : .right
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(label)
            textField = label
            var start = leadingAnchor
            if column == .name || column == .status {
                let icon = NSImageView()
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.translatesAutoresizingMaskIntoConstraints = false
                icon.setAccessibilityElement(false)
                addSubview(icon)
                imageView = icon
                imageSize = [icon.widthAnchor.constraint(equalToConstant: 16),
                             icon.heightAnchor.constraint(equalToConstant: 16)]
                NSLayoutConstraint.activate(imageSize + [
                    icon.leadingAnchor.constraint(equalTo: leadingAnchor),
                    icon.centerYAnchor.constraint(equalTo: centerYAnchor)
                ])
                start = icon.trailingAnchor
            }

            let center = label.centerYAnchor.constraint(equalTo: centerYAnchor)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: start, constant: column == .name ? 9 : imageView == nil ? 0 : 4),
                label.trailingAnchor.constraint(equalTo: trailingAnchor), center
            ])
            if column == .name {
                textOffset = center
                let caption = NSTextField(labelWithString: "")
                caption.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                caption.maximumNumberOfLines = 1
                caption.lineBreakMode = .byTruncatingTail
                caption.translatesAutoresizingMaskIntoConstraints = false
                caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                addSubview(caption)
                subtitle = caption
                NSLayoutConstraint.activate([
                    caption.leadingAnchor.constraint(equalTo: label.leadingAnchor),
                    caption.trailingAnchor.constraint(equalTo: label.trailingAnchor),
                    caption.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 9)
                ])
            }
            applyColors()
        }

        required init?(coder: NSCoder) { nil }

        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { if oldValue != backgroundStyle { applyColors() } }
        }

        private func applyColors() {
            let selected = backgroundStyle == .emphasized
            textField?.textColor = selected ? .alternateSelectedControlTextColor :
                (secondary ? .secondaryLabelColor : .labelColor)
            subtitle?.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
            if subtitle == nil {
                imageView?.contentTintColor = selected ? .alternateSelectedControlTextColor : tint
            }
        }

        func name(_ item: Torrent, tags: String, compact: Bool, inlineRates: Bool) {
            if self.compact != compact {
                self.compact = compact
                imageSize.forEach { $0.constant = compact ? 17 : 32 }
                textOffset?.constant = compact ? 0 : -8
                subtitle?.isHidden = compact
            }
            let icon = TransferArtwork(item)
            if artwork != icon {
                artwork = icon
                imageView?.image = icon.image
            }
            let priority = TransferPriority(rawValue: item.queuePriority) ?? .normal
            var details: [String] = []
            if priority != .normal { details.append(priority.title) }
            if item.protocolPrivate { details.append("Private") }
            if item.totalSize > 0 { details.append(formatBytes(item.totalSize)) }
            if item.peerCount > 0 {
                details.append(item.peerCount == 1 ? "1 peer" : "\(item.peerCount) peers")
            }
            if item.awaitingMetadata { details.insert("Magnet link", at: 0) }
            if details.isEmpty { details.append("Size unknown") }
            let caption = details.joined(separator: "  ·  ")
            var line = caption
            if inlineRates && !compact {
                var rates: [String] = []
                if item.downloadRate > 0 { rates.append("↓ " + formatRate(item.downloadRate)) }
                if item.uploadRate > 0 { rates.append("↑ " + formatRate(item.uploadRate)) }
                if !rates.isEmpty { line = rates.joined(separator: "   ") }
            }
            if subtitle?.stringValue != line { subtitle?.stringValue = line }
            let label = item.name.isEmpty ? (item.infoHash.isEmpty ? "Untitled torrent" : item.infoHash) : item.name
            assign(label, help: label + "\n" + caption + (tags.isEmpty ? "" : "\n" + tags))
        }

        func assign(_ value: String, help: String? = nil, secondary: Bool = false,
                    symbol: String? = nil, tint: NSColor = .secondaryLabelColor) {
            if textField?.stringValue != value { textField?.stringValue = value }
            if self.symbol != symbol {
                self.symbol = symbol
                imageView?.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            }
            let hint = help ?? value
            if toolTip != hint { toolTip = hint }
            if self.secondary != secondary || self.tint != tint {
                self.secondary = secondary
                self.tint = tint
                applyColors()
            }
        }
    }

    final class Table: NSTableView {
        weak var owner: Coordinator?
        private var visibleWidth: CGFloat = -1
        private var wasCompact = false
        private var adjusting = false

        override func menu(for event: NSEvent) -> NSMenu? {
            let index = row(at: convert(event.locationInWindow, from: nil))
            guard index >= 0 else { return nil }
            let targets = selectedRowIndexes.contains(index) ? selectedRowIndexes : IndexSet(integer: index)
            return owner?.contextMenu(targets)
        }

        override func layout() {
            super.layout()
            let compact = rowHeight < 40
            guard !adjusting, let available = enclosingScrollView?.contentSize.width,
                  available > 0, abs(available - visibleWidth) > 0.5 || compact != wasCompact else { return }
            adjusting = true
            defer { adjusting = false }
            visibleWidth = available
            wasCompact = compact
            if tableColumns.count == 1 {
                expand(Column.name.identifier, toFit: available)
                return
            }
            let inlineRates = !compact && available < 711
            for column in tableColumns {
                guard let kind = Column(rawValue: column.identifier.rawValue) else { continue }
                let hidden = !kind.visible(at: available) || (kind == .down && inlineRates)
                if column.isHidden != hidden { column.isHidden = hidden }
            }
            expand(Column.name.identifier, toFit: available)
            owner?.setInlineRates(inlineRates, table: self)
        }
    }

    /// AppKit supplies an insertion offset into the list where the drag
    /// began. Reject a changed order or a recycled ID before interpreting it.
    struct QueueDrag {
        let rows: [LibraryTransferIdentity]
        let moving: IndexSet

        @MainActor init?(_ indexes: IndexSet, in table: TransferTable) {
            let library = table.library
            guard library.canPresent, library.canReorder, !indexes.isEmpty,
                  indexes.allSatisfy({ table.item(at: $0)?.canRevise == true }) else { return nil }
            rows = library.rows.indices.compactMap { table.item(at: $0).map(LibraryTransferIdentity.init) }
            guard rows.count == library.rows.count else { return nil }
            moving = indexes
        }

        @MainActor func action(to index: Int, in context: LibraryCommandContext) -> GUIAction? {
            guard context.canPresent else { return nil }
            let live = context.current
            guard live.canReorder, live.rows.count == rows.count else { return nil }
            let torrents = live.store.state.torrents
            for i in rows.indices {
                let item = torrents[live.rows[i].offset]
                guard rows[i].matches(item), !moving.contains(i) || item.canRevise else { return nil }
            }
            return queueMove(live.rows, from: moving, to: index)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var snapshot: TransferTable
        private var updating = false
        private var sidebarNeedsRefresh = false
        private var needsReloadOnReveal = false
        private let menuOwner = LibraryActionsMenu.PullDown(frame: .zero, pullsDown: true)
        private var drag: QueueDrag?
        private var inlineRates = false

        // Reconfigure only existing name cells when crossing the threshold.
        // Never rebuild the table while dragging a divider or tracking a menu.
        func setInlineRates(_ value: Bool, table: NSTableView) {
            guard inlineRates != value else { return }
            inlineRates = value
            guard !sidebarNeedsRefresh, !snapshot.defersRows else { return }
            let index = table.column(withIdentifier: Column.name.identifier)
            guard index >= 0 else { return }
            table.enumerateAvailableRowViews { view, row in
                if let cell = view.view(atColumn: index) as? ValueCell, let item = snapshot.item(at: row) {
                    configure(cell, field: .name, record: item, row: row)
                }
            }
        }
        private static let drag = NSPasteboard.PasteboardType("dev.cps.cpstorrent.queue")

        init(_ snapshot: TransferTable) { self.snapshot = snapshot }

        func create() -> NSScrollView {
            let table = Table(frame: .zero)
            table.owner = self
            table.configureList("Torrents", height: snapshot.height)
            table.style = .inset
            table.usesAlternatingRowBackgroundColors = !snapshot.sidebar && snapshot.library.compactRows
            if snapshot.sidebar {
                table.headerView = nil
                table.backgroundColor = .clear
                table.allowsColumnReordering = false
                table.allowsColumnResizing = false
            }
            table.allowsMultipleSelection = true
            table.target = self
            table.doubleAction = #selector(showDetails(_:))
            for field in Column.allCases where !snapshot.sidebar || field == .name {
                let column = NSTableColumn(identifier: field.identifier)
                column.title = field.rawValue
                column.headerToolTip = field.sort.rawValue
                column.minWidth = field.minimum
                column.width = field.width
                column.resizingMask = field == .name ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
                if ![.name, .tags, .status].contains(field) { column.headerCell.alignment = .right }
                column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: field.sort.ascending)
                table.addTableColumn(column)
            }
            table.delegate = self
            table.dataSource = self
            table.registerForDraggedTypes([Self.drag])
            table.setDraggingSourceOperationMask(.move, forLocal: true)
            table.setDraggingSourceOperationMask([], forLocal: false)
            let scroll = table.insideScrollingList()
            if snapshot.sidebar {
                scroll.drawsBackground = false
                scroll.hasHorizontalScroller = false
            }
            if !snapshot.defersRows { table.reloadData() }
            update(snapshot, table: table, initial: true)
            return scroll
        }

        func update(_ next: TransferTable, table: NSTableView, initial: Bool = false) {
            let old = snapshot
            snapshot = next
            let before = old.library, after = next.library
            if next.sidebar && before.sidebarVisible && !after.sidebarVisible,
               let window = table.window, window.firstResponder === table {
                window.makeFirstResponder(nil)
            }
            if next.defersRows {
                // A collapsed sidebar and a covered window both keep the
                // NSScrollView alive. Refresh once when it becomes visible.
                sidebarNeedsRefresh = true
                return
            }
            let refresh = sidebarNeedsRefresh
            sidebarNeedsRefresh = false
            let reordered = !LibraryIndex.sharesStorage(before.rows, after.rows)
            let dataChanged = !LibraryIndex.sharesStorage(old.torrents, next.torrents) || old.isDark != next.isDark
            updating = true
            defer { updating = false }
            let densityChanged = before.compactRows != after.compactRows || table.rowHeight != next.height
            if densityChanged {
                table.usesAlternatingRowBackgroundColors = !next.sidebar && after.compactRows
                table.rowHeight = next.height
                table.needsLayout = true
            }
            let controls = after.controls
            let sort = Column.allCases.first { $0.sort == controls.order }
            let descriptors = sort.map { [NSSortDescriptor(key: $0.rawValue, ascending: $0.sort.ascending != controls.reversed)] } ?? []
            if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
            if needsReloadOnReveal {
                needsReloadOnReveal = false
                table.reloadData()
            } else if refresh || before.rows.count != after.rows.count {
                table.noteNumberOfRowsChanged()
            }
            if refresh || dataChanged || reordered || densityChanged {
                let changed = LibraryRowTransition.changedOffsets(from: old.torrents, to: next.torrents)
                let fields = table.tableColumns.enumerated().compactMap { i, column -> (Int, Column)? in
                    guard !column.isHidden, let field = Column(rawValue: column.identifier.rawValue) else { return nil }
                    return (i, field)
                }
                // AppKit may keep views just outside visibleRect. Update those
                // too, keeping the progress hosts and any open menu intact.
                table.enumerateAvailableRowViews { view, row in
                    guard after.rows.indices.contains(row) else { return }
                    var previous: Torrent?
                    if !refresh && !densityChanged && old.isDark == next.isDark && before.rows.indices.contains(row) {
                        // A speed sort can move a few rows without changing
                        // the rest. Compare the same visible position using
                        // each snapshot's own offsets and group labels.
                        let prior = before.rows[row], current = after.rows[row]
                        if prior.id == current.id && prior.groups == current.groups {
                            if let changed, changed.count <= 64, prior.offset == current.offset,
                               !changed.contains(current.offset) { return }
                            previous = old.item(at: row)
                        }
                    }
                    guard let item = next.item(at: row), previous != item else { return }
                    for (i, field) in fields {
                        if !next.sidebar, let previous,
                           !field.needsUpdate(from: previous, to: item, inlineRates: inlineRates) { continue }
                        guard let cell = view.view(atColumn: i) as? NSView else { continue }
                        configure(cell, field: field, record: item, row: row)
                    }
                }
            }
            if refresh || initial || reordered || densityChanged || before.ids != after.ids {
                let selection: IndexSet
                if after.ids.count == after.rows.count {
                    selection = IndexSet(integersIn: after.rows.indices)
                } else if after.ids.count <= 16 {
                    selection = IndexSet(after.ids.compactMap { controls.index.visiblePosition($0, in: after.rows) })
                } else {
                    selection = IndexSet(after.rows.indices.filter { after.ids.contains(after.rows[$0].id) })
                }
                if table.selectedRowIndexes != selection { table.selectRowIndexes(selection, byExtendingSelection: false) }
                if (refresh || initial || densityChanged || before.ids != after.ids || reordered && !dataChanged),
                   let primary = after.primary, let row = controls.index.visiblePosition(primary.id, in: after.rows) {
                    let bounds = table.rect(ofRow: row)
                    let visible = table.visibleRect
                    if bounds.minY < visible.minY || bounds.maxY > visible.maxY { table.scrollRowToVisible(row) }
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            snapshot.defersRows ? 0 : snapshot.library.rows.count
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            // AppKit can ask for cells during a hidden resize. Rebuild any
            // missing cells once on reveal, retaining mounted cells otherwise.
            if snapshot.defersRows {
                needsReloadOnReveal = true
                return nil
            }
            guard let column, let kind = Column(rawValue: column.identifier.rawValue),
                  let item = snapshot.item(at: row) else { return nil }
            let cell: NSView
            if let reused = tableView.makeView(withIdentifier: column.identifier, owner: self) { cell = reused }
            else if snapshot.sidebar { cell = SidebarCell() }
            else if kind == .progress { cell = ProgressCell() }
            else { cell = ValueCell(column: kind) }
            cell.identifier = column.identifier
            configure(cell, field: kind, record: item, row: row)
            return cell
        }

        private func configure(_ view: NSView, field: Column, record: Torrent, row: Int) {
            let entry = snapshot.library.rows[row]
            if let cell = view as? SidebarCell {
                cell.update(record, tags: entry.groups, dark: snapshot.isDark,
                            compact: snapshot.library.compactRows)
                return
            }
            if let progress = view as? ProgressCell {
                progress.update(Progress(record, dark: snapshot.isDark))
                return
            }
            guard let cell = view as? ValueCell else { return }
            switch field {
            case .name:
                cell.name(record, tags: entry.groups, compact: snapshot.library.compactRows, inlineRates: inlineRates)
            case .progress: break
            case .status:
                let title = record.transitionPending ? record.activityLabel :
                    record.state == "selected" ? "Selected files done" : record.changingLocation ? "Moving" :
                    record.openingSource ? "Opening…" : record.showsMetadataStage ? "Metadata" : record.activityLabel
                let color: NSColor = switch record.state {
                case "downloading": .controlAccentColor
                case "seeding", "selected": .systemGreen
                case "error": .systemRed
                case "waiting": .systemOrange
                default: .secondaryLabelColor
                }
                cell.assign(title, help: record.errorText.isEmpty ? record.activityLabel : record.errorText,
                            symbol: stateIcon(record.state), tint: color)
            case .size: cell.assign(record.totalSize > 0 ? formatBytes(record.totalSize) : "—")
            case .eta: cell.assign(record.eta.isEmpty ? "—" : record.eta, secondary: record.eta.isEmpty)
            case .down, .up:
                let value = field == .down ? record.downloadRate : record.uploadRate
                cell.assign(value > 0 ? formatRate(value) : "—", secondary: value <= 0)
            case .peers: cell.assign(String(record.peerCount))
            case .ratio: cell.assign(formatRatio(record.ratio))
            case .tags: cell.assign(entry.groups, secondary: true)
            }
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            snapshot.item(at: row)?.name
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, !sidebarNeedsRefresh, let table = notification.object as? NSTableView else { return }
            let context = snapshot.library
            let indexes = table.selectedRowIndexes
            if indexes.isEmpty && context.canPresent && context.primary?.id == context.store.state.selectedTorrentId {
                context.controls.select([], rows: context.rows, store: context.store)
            } else if let entries = liveEntries(indexes) {
                context.controls.select(Set(entries.map(\.id)), rows: context.rows, store: context.store)
            } else {
                // AppKit changed its highlight before calling the delegate.
                // A declined event must leave both owners on the same row.
                let live = context.current
                let matches = IndexSet(context.rows.indices.filter { live.ids.contains(context.rows[$0].id) })
                updating = true
                table.selectRowIndexes(matches, byExtendingSelection: false)
                updating = false
            }
        }

        private func liveEntries(_ indexes: IndexSet) -> [Torrent]? {
            let context = snapshot.library
            guard !sidebarNeedsRefresh, context.canPresent, !indexes.isEmpty,
                  indexes.allSatisfy(context.rows.indices.contains) else { return nil }
            let items = indexes.compactMap { snapshot.item(at: $0) }
            guard items.count == indexes.count else { return nil }
            let state = context.store.state
            let visible = context.controls.visibleRows(state.torrents)
            if !LibraryIndex.sharesStorage(visible, context.rows) {
                let ids = Set(visible.lazy.map(\.id))
                guard items.allSatisfy({ ids.contains($0.id) }) else { return nil }
            }
            if items.count == 1 && LibraryIndex.sharesStorage(state.torrents, snapshot.torrents) { return items }
            return LibraryTargets(items).resolve(in: state.torrents)
        }

        @objc private func showDetails(_ sender: NSTableView) {
            guard !snapshot.sidebar, sender.clickedRow >= 0,
                  liveEntries(IndexSet(integer: sender.clickedRow)) != nil else { return }
            snapshot.library.controls.presentation = .detail
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, snapshot.library.canPresent, let first = tableView.sortDescriptors.first,
                  let field = first.key.flatMap(Column.init(rawValue:)) else { return }
            snapshot.library.controls.sort(by: field.sort, reversed: field.sort.ascending != first.ascending)
        }

        func contextMenu(_ indexes: IndexSet) -> NSMenu? {
            let context = snapshot.library
            guard let items = liveEntries(indexes) else { return nil }
            let menu = NSMenu()
            menuOwner.populate(menu, with: LibraryCommands(store: context.store, entries: items,
                controls: context.controls, location: context.location).items)
            return menu
        }

        // Accept moves only from this table. Never interpret a Finder drop or
        // a pasteboard from another process as a change to the user's queue.
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            let context = snapshot.library
            guard context.canReorder, context.canPresent,
                  snapshot.item(at: row)?.canRevise == true else { return nil }
            let item = NSPasteboardItem()
            item.setString(String(context.rows[row].id), forType: Self.drag)
            return item
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
            drag = QueueDrag(rowIndexes, in: snapshot)
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       endedAt screenPoint: NSPoint, operation: NSDragOperation) { drag = nil }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard info.draggingSource as? NSTableView === tableView, drag != nil,
                  snapshot.library.canPresent, snapshot.library.current.canReorder else { return [] }
            tableView.setDropRow(row, dropOperation: .above)
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            let context = snapshot.library
            guard info.draggingSource as? NSTableView === tableView,
                  let action = drag?.action(to: row, in: context) else { return false }
            drag = nil
            context.store.send(action)
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.create() }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let table = scroll.documentView as? NSTableView { context.coordinator.update(self, table: table) }
    }
}
