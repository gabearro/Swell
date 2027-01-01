import SwiftUI

/// Keep cell hosts, selection and the scroll position across rate updates.
/// A row's position can change on every tick when sorting by transfer speed.
struct PeerTable: NSViewRepresentable {
    let peers: [PeerInfo]
    let torrent: Int
    @Binding var inspector: PeerTarget?
    let defaults: UserDefaults?
    private static let sortKey = "library.peerSort"

    enum Layout {
        case compact, medium, standard, wide
        init(width: CGFloat) {
            self = width >= 1040 ? .wide : width >= 748 ? .standard : width >= 656 ? .medium : .compact
        }
        var height: CGFloat { self == .wide ? 34 : self == .compact ? 62 : 50 }
        var combinedRates: Bool { self == .compact || self == .medium }
    }

    enum Column: String, CaseIterable {
        case address = "Address", client = "Client", source = "Source", transport = "Protocol"
        case down = "Download", up = "Upload", progress = "Done", signals = "Capabilities"

        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }
        var numeric: Bool { self == .down || self == .up || self == .progress }

        func title(in mode: Layout) -> String {
            if self == .address && mode != .wide { return "Peer" }
            if self == .down && mode.combinedRates { return "Transfer" }
            if self == .signals && mode == .compact { return "Connection" }
            return rawValue
        }

        func width(in mode: Layout) -> CGFloat? {
            switch self {
            case .address: 154
            case .client: mode == .wide ? 122 : nil
            case .source: mode == .compact ? nil : 112
            case .transport: mode == .wide ? 74 : nil
            case .down: mode.combinedRates ? 98 : 92
            case .up: mode.combinedRates ? nil : 92
            case .progress: mode == .compact ? nil : 62
            case .signals: mode == .wide ? 230 : mode == .compact ? 136 : 152
            }
        }

        func less(_ a: PeerInfo, _ b: PeerInfo, in layout: Layout) -> Bool {
            switch self {
            case .address: a.address.localizedStandardCompare(b.address) == .orderedAscending
            case .client: a.client.localizedStandardCompare(b.client) == .orderedAscending
            case .source: a.sourceLabel < b.sourceLabel
            case .transport: a.transport < b.transport
            case .down where layout.combinedRates:
                a.downloadRate + a.uploadRate < b.downloadRate + b.uploadRate
            case .down: a.downloadRate < b.downloadRate
            case .up: a.uploadRate < b.uploadRate
            case .progress: a.progress < b.progress
            // The bridge emits a consistent sequence of capability flags
            // followed by the current upload and download indicators.
            case .signals: a.flags < b.flags
            }
        }

        // A live sort can put a different connection in the same row. Keep
        // equal values, but always retarget the inspector on a reconnect.
        func needsUpdate(from old: PeerInfo, to peer: PeerInfo, in mode: Layout) -> Bool {
            switch self {
            case .address: old.address != peer.address || (mode != .wide && old.client != peer.client)
            case .client: old.client != peer.client
            case .source:
                old.source != peer.source || old.transport != peer.transport ||
                    (peer.source == "Incoming" && old.usesIPv6 != peer.usesIPv6)
            case .transport: old.transport != peer.transport
            case .down where mode.combinedRates:
                old.downloadRate != peer.downloadRate || old.uploadRate != peer.uploadRate ||
                    (mode == .compact && old.progress != peer.progress)
            case .down: old.downloadRate != peer.downloadRate
            case .up: old.uploadRate != peer.uploadRate
            case .progress: old.progress != peer.progress
            case .signals:
                old.id != peer.id || old.flags != peer.flags || old.flagsTooltip != peer.flagsTooltip ||
                    old.source != peer.source || old.client != peer.client || old.transport != peer.transport
            }
        }
    }

    final class Table: NSTableView {
        weak var owner: Coordinator?
        private(set) var mode: Layout = .standard
        private var previousWidth: CGFloat = -1
        private var adjusting = false

        func refreshSortHints() {
            // A narrow table folds several columns into one. Keep the saved
            // key and describe its direction on the header that now owns it.
            let rateHint = mode.combinedRates ? "Sort by combined download and upload speed" : nil
            for field in [Column.address, .source, .signals, .down] {
                tableColumn(withIdentifier: field.identifier)?.headerToolTip = field == .down ? rateHint : nil
            }
            guard let sort = sortDescriptors.first, let key = sort.key,
                  let hidden = Column(rawValue: key), hidden.width(in: mode) == nil else { return }
            let visible: Column
            switch hidden {
            case .client: visible = .address
            case .up, .progress: visible = .down
            case .source, .transport: visible = mode == .compact ? .signals : .source
            default: return
            }
            let direction = sort.ascending ? "ascending" : "descending"
            let action = visible == .down ? "combined download and upload speed" : visible.rawValue
            tableColumn(withIdentifier: visible.identifier)?.headerToolTip =
                "Sorted by \(key), \(direction). Click to sort by \(action)."
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            owner?.menu(row: row(at: convert(event.locationInWindow, from: nil)))
        }

        override func keyDown(with event: NSEvent) {
            if (event.keyCode == 36 || event.keyCode == 76), selectedRow >= 0 {
                owner?.inspect(selectedRow)
                return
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
            let next = Layout(width: width)
            if next != mode {
                let sortTransfer = mode.combinedRates != next.combinedRates &&
                    sortDescriptors.first?.key == Column.down.rawValue
                mode = next
                rowHeight = mode.height
                gridStyleMask = mode == .compact ? .solidHorizontalGridLineMask : []
                for field in Column.allCases {
                    guard let c = tableColumn(withIdentifier: field.identifier) else { continue }
                    c.title = field.title(in: mode)
                    c.isHidden = field.width(in: mode) == nil
                    if let target = field.width(in: mode) { c.width = target }
                }
                refreshSortHints()
                if sortTransfer, let owner { owner.update(owner.snapshot, table: self, resort: true) }
                owner?.refresh(self, previous: [])
            }
            expand(Column.address.identifier, toFit: width)
        }
    }

    /// Reuse a single static-text element per cell, including wrapped IPv6
    /// endpoints. Drawing the lines together avoids a text view per line.
    final class TextCell: NSTableCellView {
        struct Line {
            let text: String
            let font: NSFont
            let muted: Bool
        }
        private(set) var lines: [Line] = []
        private var lineHeight: CGFloat = 16
        private static func style(alignment: NSTextAlignment = .left,
                                  lineBreak: NSLineBreakMode = .byTruncatingTail) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = lineBreak
            style.alignment = alignment
            return style
        }
        private static let right = style(alignment: .right)
        private static let middle = style(lineBreak: .byTruncatingMiddle)
        private static let left = style()
        private var paragraph = TextCell.left

        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
        }

        required init?(coder: NSCoder) { nil }

        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { if backgroundStyle != oldValue { needsDisplay = true } }
        }

        override func draw(_ dirtyRect: NSRect) {
            let start = floor((bounds.height - lineHeight * CGFloat(lines.count)) / 2)
            for (i, line) in lines.enumerated() {
                let index = isFlipped ? i : lines.count - 1 - i
                let frame = NSRect(x: 2, y: start + CGFloat(index) * lineHeight,
                                   width: max(0, bounds.width - 4), height: lineHeight)
                let color: NSColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor :
                    line.muted ? .secondaryLabelColor : .labelColor
                (line.text as NSString).draw(in: frame, withAttributes: [
                    .font: line.font, .foregroundColor: color, .paragraphStyle: paragraph
                ])
            }
        }

        func show(_ values: [String], field: Column, emphasis: Bool = false,
                  muted: Bool = false, hint: String? = nil, accessibility: [String] = [],
                  addressLines: Range<Int> = 0..<0) {
            // Numeric cells keep their column identity. Their tooltip and
            // spoken text come from the same rounded values as their lines.
            if field.numeric && lines.count == values.count && lines.first?.muted == muted &&
                values.indices.allSatisfy({ values[$0] == lines[$0].text }) { return }
            lineHeight = addressLines.count > 1 ? 15 : 16
            paragraph = field.numeric ? Self.right : field == .address || field == .client ? Self.middle : Self.left
            lines.removeAll(keepingCapacity: true)
            for (i, text) in values.enumerated() {
                let font: NSFont
                if addressLines.contains(i) {
                    let size: CGFloat = addressLines.count > 1 ? 10.5 : addressLines.lowerBound == 0 ? 12 : 11
                    font = .monospacedSystemFont(ofSize: size, weight: .regular)
                } else if field.numeric {
                    font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                } else if field == .source {
                    font = .systemFont(ofSize: 12, weight: i == 0 && emphasis ? .semibold : .regular)
                } else {
                    font = .systemFont(ofSize: i == 0 ? 13 : 12, weight: field == .address && i == 0 ? .medium : .regular)
                }
                let first = i == 0 || (addressLines.lowerBound == 0 && addressLines.contains(i))
                lines.append(Line(text: text, font: font, muted: first ? muted : !field.numeric))
            }
            let tip = hint ?? values.joined(separator: "\n")
            if toolTip != tip { toolTip = tip }
            let spoken = field == .address ? tip : accessibility.isEmpty ? values.joined(separator: ", ") :
                accessibility.prefix(values.count).joined(separator: ", ")
            setAccessibilityValue(spoken)
            needsDisplay = true
        }
    }


    /// One AppKit cell for the entire group. A separate SwiftUI host per
    /// row used to participate in every environment and layout pass.
    final class SignalsCell: NSTableCellView, NSViewToolTipOwner {
        private static let badges: [(Character, String, String)] = [
            ("O", "O", "Upload only"), ("H", "H", "Hole punching supported"),
            ("T", "T", "uTP supported"), ("P", "PEX", "Peer exchange supported"),
            ("X", "TEX", "Tracker exchange advertised. See Trackers for actual messages and URLs.")
        ]
        private static let symbols: [String: NSImage] = {
            let names = ["arrow.down.circle.fill", "arrow.down.circle", "arrow.up.circle.fill",
                         "arrow.up.circle", "checkmark.seal.fill", "circle.dashed", "lock.fill",
                         "lock.open", "info.circle", "clock", "arrow.down", "arrow.up"]
            return Dictionary(uniqueKeysWithValues: names.compactMap { name in
                NSImage(systemSymbolName: name, accessibilityDescription: nil).map { (name, $0) }
            })
        }()
        // Draw the marks as a single layer. On a tall display the old stack
        // installed hundreds of image and label views when the tab opened.
        private static let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        private static let widths = badges.map {
            ceil(($0.1 as NSString).size(withAttributes: [.font: font]).width)
        }
        private struct Mark {
            var frame: NSRect = .zero
            let name: String
            let hint: String
            var image: NSImage?
        }
        private var marks = [Mark]()
        private let details = NSButton()
        private weak var owner: Coordinator?
        private var target: PeerTarget?
        private var mode: Layout = .standard
        private var areas = [NSView.ToolTipTag]()
        private var tipFrames = [NSRect]()
        private var detailsText = ""

        override init(frame: NSRect) {
            super.init(frame: frame)
            details.title = ""
            details.isBordered = false
            details.image = Self.symbols["info.circle"]
            details.imagePosition = .imageOnly
            details.toolTip = "Client and connection details"
            details.target = self
            details.action = #selector(inspect)
            addSubview(details)
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
        }

        required init?(coder: NSCoder) { nil }

        @objc private func inspect() {
            if let target { owner?.snapshot.inspector = target }
        }

        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { if backgroundStyle != oldValue { colors() } }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            colors()
        }

        private var primary: NSColor {
            backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .labelColor
        }

        private func colors(reusing previous: [Mark] = []) {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let selected = backgroundStyle == .emphasized
            let base = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            for i in marks.indices.prefix(4) {
                if previous.indices.contains(i), previous[i].name == marks[i].name {
                    marks[i].image = previous[i].image
                    continue
                }
                guard let image = Self.symbols[marks[i].name] else { continue }
                let tint: NSColor
                if selected || i == 2 { tint = primary }
                else if marks[i].name == "arrow.down.circle.fill" { tint = NSColor(transferLabelColor("downloading", dark)) }
                else if marks[i].name == "arrow.up.circle.fill" { tint = NSColor(transferLabelColor("seeding", dark)) }
                else { tint = .secondaryLabelColor }
                // A one-color palette alone fills both layers of the circle
                // (and of the seed seal), hiding the arrow or checkmark.
                let config = base.applying(.init(paletteColors: [tint])).applying(.preferringMonochrome())
                marks[i].image = image.withSymbolConfiguration(config)
            }
            details.contentTintColor = selected ? primary : .controlAccentColor
            needsDisplay = true
        }

        func set(_ peer: PeerInfo, owner: Coordinator, mode: Layout) {
            self.owner = owner
            self.mode = mode
            target = PeerTarget(peer, torrent: owner.snapshot.torrent)
            details.setAccessibilityLabel("Connection details for \(peer.address)")
            let compact = mode == .compact
            let origin = [peer.transport, peer.sourceLabel].filter { !$0.isEmpty }.joined(separator: " · ")
            let description = [compact ? origin : "", peer.accessibilityCapabilities]
                .filter { !$0.isEmpty }.joined(separator: ", ")
            setAccessibilityLabel(description)
            detailsText = peer.flagsTooltip.isEmpty ? description : peer.flagsTooltip
            let previous = marks
            marks.removeAll(keepingCapacity: true)
            let f = peer.flags
            func show(_ name: String, _ hint: String) { marks.append(Mark(name: name, hint: hint)) }
            if f.contains("D") { show("arrow.down.circle.fill", "Downloading") }
            else if f.contains("Q") { show("clock", "Waiting for requested blocks") }
            else if f.contains("W") { show("arrow.down", "Unchoked, no outstanding requests") }
            else { show(f.contains("d") ? "arrow.down.circle" : "", "Interested, choked") }
            if f.contains("U") { show("arrow.up.circle.fill", "Uploading") }
            else if f.contains("G") { show("arrow.up", "Upload slot granted, no recent payload") }
            else { show(f.contains("u") ? "arrow.up.circle" : "", "Waiting for an upload slot") }
            show(f.contains("S") ? "checkmark.seal.fill" : "circle.dashed",
                 f.contains("S") ? "Seed" : "Incomplete peer")
            show(peer.isEncrypted ? "lock.fill" : "lock.open", peer.encryptionDescription)
            for (i, badge) in Self.badges.enumerated() where f.contains(badge.0) {
                show(badge.1, badge.2)
                marks[marks.count - 1].frame.size.width = Self.widths[i]
            }
            if compact {
                let route = [peer.transport, peer.source].filter { !$0.isEmpty }.joined(separator: " · ")
                show(route, origin)
            }
            colors(reusing: previous)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let mid = bounds.midY.rounded(.down)
            let up: CGFloat = isFlipped ? -1 : 1
            let dy: CGFloat = mode == .standard || mode == .medium ? 8 * up : 0
            let x0: CGFloat = mode == .wide ? 0 : 5
            var x: CGFloat = mode == .wide ? 83 : x0
            for i in marks.indices {
                if i < 4 {
                    marks[i].frame = NSRect(x: x0 + CGFloat(i * 19), y: mid - 8 + dy, width: 16, height: 16)
                } else if mode == .compact && i == marks.count - 1 {
                    marks[i].frame = NSRect(x: x0, y: mid - 7 + 17 * up, width: bounds.width - 30, height: 15)
                } else {
                    let width = marks[i].frame.width
                    marks[i].frame = NSRect(x: x, y: mid - 7 - (mode == .compact ? 17 * up : dy),
                                            width: width, height: 15)
                    x += width + 6
                }
            }
            details.frame = NSRect(x: bounds.maxX - 23, y: mid - 11, width: 22, height: 22)
            // The owner resolves the current hint at hover time, so an
            // activity symbol swap needn't reinstall unchanged hit regions.
            let frames = marks.compactMap { $0.name.isEmpty ? nil : $0.frame }
            guard frames != tipFrames else { return }
            tipFrames = frames
            areas.forEach { removeToolTip($0) }
            areas = frames.map { addToolTip($0, owner: self, userData: nil) }
        }

        func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                  userData data: UnsafeMutableRawPointer?) -> String {
            marks.first { $0.frame.contains(point) && !$0.name.isEmpty }?.hint ?? detailsText
        }

        override func draw(_ dirtyRect: NSRect) {
            let style: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: primary]
            for (i, mark) in marks.enumerated() where mark.frame.intersects(dirtyRect) {
                if let icon = mark.image {
                    let size = icon.size
                    let rect = NSRect(x: (mark.frame.midX - size.width / 2).rounded(),
                                      y: (mark.frame.midY - size.height / 2).rounded(),
                                      width: size.width, height: size.height)
                    icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                              respectFlipped: true, hints: nil)
                } else if i >= 4 {
                    (mark.name as NSString).draw(in: mark.frame, withAttributes: style)
                }
            }
        }
    }


    @MainActor final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        fileprivate var snapshot: PeerTable
        private(set) var rows: [PeerInfo]
        private var textOrder = [Int]()
        init(_ value: PeerTable) {
            snapshot = value
            rows = value.peers
        }

        func make() -> NSScrollView {
            let table = Table()
            table.owner = self
            table.configureList("Connected peers", height: table.mode.height)
            table.style = .inset
            table.intercellSpacing = NSSize(width: 6, height: 1)
            table.gridColor = .separatorColor
            table.usesAlternatingRowBackgroundColors = false
            table.target = self
            table.doubleAction = #selector(doubleClick(_:))
            for field in Column.allCases {
                let column = NSTableColumn(identifier: field.identifier)
                column.title = field.title(in: table.mode)
                column.minWidth = field == .address ? 150 : field == .signals ? 136 : 44
                column.width = field.width(in: table.mode) ?? column.minWidth
                column.isHidden = field.width(in: table.mode) == nil
                column.resizingMask = field == .address ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
                column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: !field.numeric)
                if field.numeric { column.headerCell.alignment = .right }
                table.addTableColumn(column)
            }
            // A torrent with no peers temporarily removes this table. Restore
            // the header and the very first snapshot before AppKit draws it.
            if let saved = snapshot.defaults?.dictionary(forKey: PeerTable.sortKey),
               let key = saved["column"] as? String, Column(rawValue: key) != nil,
               let ascending = saved["ascending"] as? Bool {
                table.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
                sortRows(in: table)
            }
            table.refreshSortHints()
            table.delegate = self
            table.dataSource = self
            let scroll = table.insideScrollingList()
            table.reloadData()
            return scroll
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        private func sortRows(in table: Table, previous: [PeerInfo]? = nil) {
            guard let descriptor = table.sortDescriptors.first, let key = descriptor.key,
                  let field = Column(rawValue: key) else {
                textOrder = []
                return
            }
            let mode = table.mode, ascending = descriptor.ascending
            func less(_ lhs: PeerInfo, _ rhs: PeerInfo) -> Bool {
                ascending ? field.less(lhs, rhs, in: mode) : field.less(rhs, lhs, in: mode)
            }
            guard field == .address || field == .client else {
                textOrder = []
                rows.sort(by: less)
                return
            }
            // Avoid repeating localized string comparisons on rate ticks.
            // Preserve stable ties by checking keys in the bridge's input
            // order, then applying the offsets to the latest peer records.
            let peers = rows
            let reusable = previous.map { prior in
                prior.count == peers.count && textOrder.count == peers.count &&
                    peers.indices.allSatisfy { i in
                        field == .address ? prior[i].address == peers[i].address : prior[i].client == peers[i].client
                    }
            } ?? false
            if !reusable { textOrder = peers.indices.sorted { less(peers[$0], peers[$1]) } }
            rows = textOrder.map { peers[$0] }
        }

        func update(_ next: PeerTable, table: Table, resort: Bool = false) {
            let switched = snapshot.torrent != next.torrent
            let input = snapshot.peers
            let refreshRows = switched || resort || !LibraryIndex.sharesStorage(input, next.peers)
            // SwiftUI can replace the inspector binding while sharing the same rows.
            snapshot = next
            guard refreshRows else { return }
            let previous = rows
            let selected = !switched && rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
            rows = next.peers
            sortRows(in: table, previous: switched || resort ? nil : input)
            if previous.count != rows.count { table.noteNumberOfRowsChanged() }
            refresh(table, previous: switched ? [] : previous)
            let index = selected.flatMap { id in rows.firstIndex { $0.id == id } }
            if table.selectedRow != (index ?? -1) {
                table.selectRowIndexes(index.map(IndexSet.init(integer:)) ?? [], byExtendingSelection: false)
            }
            if switched && !rows.isEmpty { table.scrollRowToVisible(0) }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let table = tableView as? Table else { return }
            if let first = table.sortDescriptors.first, let key = first.key, Column(rawValue: key) != nil {
                snapshot.defaults?.set(["column": key, "ascending": first.ascending], forKey: PeerTable.sortKey)
            } else {
                snapshot.defaults?.removeObject(forKey: PeerTable.sortKey)
            }
            table.refreshSortHints()
            update(snapshot, table: table, resort: true)
        }

        func refresh(_ table: Table, previous: [PeerInfo]) {
            let mode = table.mode
            let fields = table.tableColumns.enumerated().compactMap { i, column -> (Int, Column)? in
                guard !column.isHidden, let field = Column(rawValue: column.identifier.rawValue) else { return nil }
                return (i, field)
            }
            table.enumerateAvailableRowViews { row, index in
                guard rows.indices.contains(index) else { return }
                let peer = rows[index]
                let before = previous.indices.contains(index) ? previous[index] : nil
                if before == peer { return }
                for (i, field) in fields {
                    if let before, !field.needsUpdate(from: before, to: peer, in: mode) { continue }
                    guard let view = row.view(atColumn: i) as? NSView else { continue }
                    configure(view, peer: peer, mode: mode, field: field)
                }
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let table = tableView as? Table, let column = tableColumn, rows.indices.contains(row),
                  let field = Column(rawValue: column.identifier.rawValue) else { return nil }
            let cell = table.makeView(withIdentifier: column.identifier, owner: self) ??
                (field == .signals ? SignalsCell() : TextCell())
            cell.identifier = column.identifier
            configure(cell, peer: rows[row], mode: table.mode, field: field)
            return cell
        }

        private func configure(_ view: NSView, peer: PeerInfo, mode: Layout, field: Column) {
            if let cell = view as? SignalsCell {
                cell.set(peer, owner: self, mode: mode)
                return
            }
            guard let cell = view as? TextCell else { return }
            var client: String { peer.client.isEmpty ? "Not reported" : peer.client }
            switch field {
            case .address:
                let address = peer.compactAddress
                let offset = mode == .compact ? 1 : 0
                let values = mode == .compact ? [client] + address : mode == .wide ? address : address + [client]
                let hint = mode == .wide ? peer.address : client + "\n" + peer.address
                cell.show(values, field: field, hint: hint,
                          accessibility: mode == .compact ? [client, peer.address] : [peer.address],
                          addressLines: offset..<(offset + address.count))
            case .client:
                cell.show([client], field: field)
            case .source:
                let source = peer.source.isEmpty ? "—" : peer.sourceLabel
                let hint = peer.holepunched ? "Direct uTP connection established through a peer introduction." : source
                cell.show(mode == .wide ? [source] : [source, peer.transport], field: field,
                          emphasis: peer.holepunched, hint: hint)
            case .transport:
                cell.show([peer.transport], field: field)
            case .down where mode.combinedRates:
                let down = formatRate(peer.downloadRate), up = formatRate(peer.uploadRate)
                let rates = ["↓ " + down, "↑ " + up]
                let spoken = ["Download " + down, "Upload " + up]
                if mode == .compact {
                    let done = formatPercent(peer.progress)
                    cell.show(rates + [done], field: field, accessibility: spoken + [done + " complete"])
                } else {
                    cell.show(rates, field: field, accessibility: spoken)
                }
            case .down, .up:
                let value = field == .down ? peer.downloadRate : peer.uploadRate
                cell.show([formatRate(value)], field: field, muted: value <= 0)
            case .progress:
                let done = formatPercent(peer.progress)
                cell.show([done], field: field, accessibility: [done + " complete"])
            case .signals: break
            }
        }

        func inspect(_ index: Int) {
            guard rows.indices.contains(index) else { return }
            snapshot.inspector = PeerTarget(rows[index], torrent: snapshot.torrent)
        }

        @objc private func doubleClick(_ table: Table) { inspect(table.clickedRow) }
        @objc private func details(_ sender: NSMenuItem) {
            guard let target = sender.representedObject as? PeerTarget, target.torrent == snapshot.torrent else { return }
            snapshot.inspector = target
        }
        @objc private func copyAddress(_ sender: NSMenuItem) { (sender.representedObject as? PeerTarget)?.copy() }

        func menu(row: Int) -> NSMenu? {
            guard rows.indices.contains(row) else { return nil }
            let peer = PeerTarget(rows[row], torrent: snapshot.torrent)
            let menu = NSMenu()
            for (title, symbol, action) in [("Connection Details…", "info.circle", #selector(details(_:))),
                                            ("Copy Address", "doc.on.doc", #selector(copyAddress(_:)))] {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                item.target = self
                item.representedObject = peer
            }
            return menu
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.make() }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let table = scroll.documentView as? Table { context.coordinator.update(self, table: table) }
    }
}
