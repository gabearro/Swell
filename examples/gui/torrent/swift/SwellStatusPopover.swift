import AppKit
import Combine
import SwiftUI

/// The two ribbons from AppIcon.png at menu bar scale. Keep the cutout
/// between the waves open at 1x and let AppKit tint both as a single mark.
@MainActor enum SwellMenuIcon {
    static let image: NSImage = {
        let icon = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { _ in
            let wave = NSBezierPath()
            wave.move(to: NSPoint(x: 0.6, y: 10.8))
            wave.curve(to: NSPoint(x: 12.8, y: 2.8), controlPoint1: NSPoint(x: 4.7, y: 10.6),
                       controlPoint2: NSPoint(x: 6.6, y: 2.8))
            wave.curve(to: NSPoint(x: 17.5, y: 9.2), controlPoint1: NSPoint(x: 16.9, y: 2.8),
                       controlPoint2: NSPoint(x: 19.9, y: 6.7))
            wave.curve(to: NSPoint(x: 10.7, y: 8), controlPoint1: NSPoint(x: 17.4, y: 6.9),
                       controlPoint2: NSPoint(x: 13.6, y: 6.3))
            wave.curve(to: NSPoint(x: 0.6, y: 10.8), controlPoint1: NSPoint(x: 8.1, y: 10.6),
                       controlPoint2: NSPoint(x: 5.5, y: 12.5))
            wave.close()

            wave.move(to: NSPoint(x: 2.7, y: 12.4))
            wave.curve(to: NSPoint(x: 14, y: 9.6), controlPoint1: NSPoint(x: 5.8, y: 15.1),
                       controlPoint2: NSPoint(x: 9.1, y: 9.6))
            wave.curve(to: NSPoint(x: 19.4, y: 11.4), controlPoint1: NSPoint(x: 15.8, y: 9.6),
                       controlPoint2: NSPoint(x: 17.9, y: 10.3))
            wave.curve(to: NSPoint(x: 7.2, y: 15.2), controlPoint1: NSPoint(x: 14.3, y: 8.8),
                       controlPoint2: NSPoint(x: 12.1, y: 15.2))
            wave.curve(to: NSPoint(x: 2.7, y: 12.4), controlPoint1: NSPoint(x: 5.2, y: 15.2),
                       controlPoint2: NSPoint(x: 3.4, y: 13.8))
            wave.close()
            NSColor.black.setFill()
            wave.fill()
            return true
        }
        icon.isTemplate = true
        icon.accessibilityDescription = "Swell"
        return icon
    }()
}

enum SwellMenuFilter: String, CaseIterable {
    case all = "All", downloading = "Downloading", seeding = "Seeding", paused = "Paused"
}

struct SwellMenuSummary {
    let down, up: String
    private(set) var canPause = false, canResume = false
    private var all = [Int](), downloads = [Int](), seeds = [Int](), paused = [Int]()
    var downloading: Int { downloads.count }
    var seeding: Int { seeds.count }

    var subtitle: String {
        var counts = [String]()
        if downloading > 0 { counts.append("\(downloading) downloading") }
        if seeding > 0 { counts.append("\(seeding) seeding") }
        if counts.count < 2 && !paused.isEmpty { counts.append("\(paused.count) paused") }
        if !counts.isEmpty { return counts.joined(separator: " · ") }
        return all.count == 1 ? "1 transfer" : "\(all.count) transfers"
    }

    func offsets(for filter: SwellMenuFilter) -> [Int] {
        switch filter {
        case .all: all
        case .downloading: downloads
        case .seeding: seeds
        case .paused: paused
        }
    }

    init(_ state: GUIState, reusing membership: Self? = nil) {
        down = formatRate(state.statusDownRate)
        up = formatRate(state.statusUpRate)
        if let membership {
            canPause = membership.canPause
            canResume = membership.canResume
            all = membership.all
            downloads = membership.downloads
            seeds = membership.seeds
            paused = membership.paused
            return
        }

        // Rank once on presentation. Only sort transfers with traffic, and
        // retain offsets, never a second copy of the library or piece maps.
        let rows = state.torrents
        var uploads = [Int](), waiting = [Int](), idleSeeds = [Int](), other = [Int]()
        for index in rows.indices {
            if !canPause && rows[index].canPause { canPause = true }
            switch rows[index].state {
            case "downloading":
                if rows[index].downloadRate > 0 { downloads.append(index) }
                else if rows[index].uploadRate > 0 { uploads.append(index) }
                else { waiting.append(index) }
            case "seeding":
                if rows[index].uploadRate > 0 { uploads.append(index) }
                else { idleSeeds.append(index) }
            case "selected", "idle":
                // Verified pieces can still serve the swarm for a partial
                // selection. Show the traffic without counting a full seed.
                if rows[index].uploadRate > 0 { uploads.append(index) }
                else { other.append(index) }
            case "paused":
                if !rows[index].transitionPending { canResume = true }
                paused.append(index)
            default: other.append(index)
            }
        }
        downloads.sort { rows[$0].downloadRate > rows[$1].downloadRate }
        uploads.sort { rows[$0].uploadRate > rows[$1].uploadRate }
        all.reserveCapacity(rows.count)
        all += downloads
        all += uploads
        all += waiting
        all += other
        all += idleSeeds
        all += paused
        for index in uploads {
            if rows[index].state == "seeding" { seeds.append(index) }
            if rows[index].state == "downloading" { downloads.append(index) }
        }
        downloads += waiting
        seeds += idleSeeds
    }

    var description: String {
        "\(downloading) downloading at \(down), \(seeding) seeding, uploading at \(up)."
    }

    enum Command { case toggle, copyMagnet, reveal }

    static func command(_ item: Torrent, in rows: [Torrent], for action: Command = .toggle) -> GUIAction? {
        guard let current = rows.first(where: { $0.id == item.id }),
              LibraryTransferIdentity(item).matches(current),
              !item.transitionPending, !current.transitionPending else { return nil }
        switch action {
        case .toggle:
            guard current.state == item.state else { return nil }
            if current.canResumeFromMenu { return .library([current.id], "resume") }
            if current.canPause { return .library([current.id], "pause") }
            return nil
        case .copyMagnet:
            return .copyMagnetLink(torrentId: current.id)
        case .reveal:
            guard item.canRevise, current.canRevise, !current.downloadDir.isEmpty,
                  current.downloadDir == item.downloadDir else { return nil }
            return .openInFinder(torrentId: current.id)
        }
    }
}

/// Owned only while the menu is visible. Coalesce successive row patches
/// in a single main-actor turn, reading the final store after @Published's
/// willSet. Rate, schedule and peer changes do not walk the library.
@MainActor final class SwellMenuModel: ObservableObject {
    /// Present only visible entries. A rate or limit update must not
    /// materialize thousands of identity pairs for SwiftUI.
    struct Items: RandomAccessCollection {
        struct Entry: Identifiable {
            let offset: Int
            let id: LibraryTransferIdentity
        }

        let torrents: [Torrent]
        let offsets: [Int]
        var startIndex: Int { 0 }
        var endIndex: Int { offsets.count }
        subscript(position: Int) -> Entry {
            let offset = offsets[position]
            return Entry(offset: offset, id: LibraryTransferIdentity(torrents[offset]))
        }
    }

    struct Snapshot {
        let torrents: [Torrent]
        let summary: SwellMenuSummary

        private func canReuseOrder(for rows: [Torrent]) -> Bool {
            guard torrents.count == rows.count else { return false }
            func unchanged(_ i: Int) -> Bool {
                rows[i].state == torrents[i].state &&
                    rows[i].transitionPending == torrents[i].transitionPending &&
                    LibraryTransferIdentity(torrents[i]).matches(rows[i])
            }
            if let changes = LibraryRowTransition.changedOffsets(from: torrents, to: rows) {
                return changes.allSatisfy(unchanged)
            }
            // Multiple patches can coalesce. Keep rows under the pointer
            // still when just their speeds changed during that interval.
            return rows.indices.allSatisfy(unchanged)
        }

        init(_ state: GUIState, replacing previous: Snapshot? = nil) {
            torrents = state.torrents
            if let previous, previous.canReuseOrder(for: torrents) {
                summary = SwellMenuSummary(state, reusing: previous.summary)
            } else {
                summary = SwellMenuSummary(state)
            }
        }
    }

    @Published private(set) var snapshot: Snapshot
    private weak var store: GUIStore?
    private var updates, closing: AnyCancellable?
    private var pending: Task<Void, Never>?

    init(_ store: GUIStore) {
        snapshot = Snapshot(store.state)
        guard SwellStoreLifetime.active(store) else { return }
        self.store = store
        updates = store.$state.map(\.torrents).removeDuplicates(by: LibraryIndex.sharesStorage)
            .dropFirst().sink { [weak self] _ in self?.refresh() }
        closing = NotificationCenter.default.publisher(for: .swellStoreClosing).sink { [weak self, weak store] note in
            guard let store, note.object as? GUIStore === store else { return }
            self?.stop()
        }
    }

    private func refresh() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            pending = nil
            guard let store, SwellStoreLifetime.active(store),
                  !LibraryIndex.sharesStorage(snapshot.torrents, store.state.torrents) else { return }
            snapshot = Snapshot(store.state, replacing: snapshot)
        }
    }

    func stop() {
        updates = nil
        closing = nil
        pending?.cancel()
        pending = nil
        store = nil
    }
}

/// One minute of aggregate rates only, from the existing desktop feed.
/// This never starts Activity recording, polls the bridge or writes to disk.
@MainActor @Observable final class SwellMenuRates {
    struct Sample: Equatable {
        let second: Int
        let down, up: Double
    }

    static let capacity = 60
    private(set) var samples: [Sample] = []

    func record(down: Double, up: Double, now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
        guard down.isFinite, up.isFinite, down >= 0, up >= 0,
              let second = Int(exactly: now.rounded(.down)), second >= 0 else { return }
        let sample = Sample(second: second, down: down, up: up)
        if let last = samples.last, last.second == sample.second {
            if last != sample { samples[samples.count - 1] = sample }
            return
        }
        if let last = samples.last, sample.second < last.second || sample.second - last.second >= Self.capacity {
            samples.removeAll(keepingCapacity: true)
        } else if let first = samples.first, first.second <= sample.second - Self.capacity {
            let expired = samples.prefix { $0.second <= sample.second - Self.capacity }.count
            samples.removeFirst(expired)
        }
        samples.append(sample)
    }

    func clear() {
        if !samples.isEmpty { samples.removeAll() }
    }
}

private struct SwellMenuSpeeds: View {
    let store: GUIStore
    let rates: SwellMenuRates

    // Both traces cover the same time interval. Gaps in the feed stay
    // empty, including after waking the Mac or turning the extra back on.
    private func graph(upload: Bool, color: Color) -> some View {
        let samples = rates.samples
        let span = CGFloat(SwellMenuRates.capacity - 1)
        return Canvas { context, size in
            guard let latest = samples.last else { return }
            let peak = max(1, samples.reduce(0.0) { max($0, upload ? $1.up : $1.down) })
            let floor = size.height - 2
            var line = Path(), area = Path()
            var previous: SwellMenuRates.Sample?
            var end = CGPoint.zero
            for sample in samples {
                let age = CGFloat(latest.second - sample.second)
                let value = (upload ? sample.up : sample.down) / peak
                let point = CGPoint(x: 2 + (1 - age / span) * (size.width - 4),
                                    y: floor - value * (floor - 3))
                if let previous, sample.second == previous.second + 1 {
                    line.addLine(to: point)
                } else {
                    if previous != nil {
                        area.addLine(to: CGPoint(x: end.x, y: floor))
                        area.closeSubpath()
                    }
                    area.move(to: CGPoint(x: point.x, y: floor))
                    line.move(to: point)
                }
                area.addLine(to: point)
                previous = sample
                end = point
            }
            area.addLine(to: CGPoint(x: end.x, y: floor))
            area.closeSubpath()
            context.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.32), color.opacity(0.02)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: floor)))
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            context.fill(Path(ellipseIn: CGRect(x: end.x - 2, y: end.y - 2, width: 4, height: 4)), with: .color(color))
        }
        .frame(height: 27)
        .accessibilityHidden(true)
    }

    private func meter(_ value: Double, upload: Bool) -> some View {
        let color = upload ? Color.green : .blue
        let parts = formatRate(value).split(separator: " ", maxSplits: 1)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(color).accessibilityHidden(true)
                Text(upload ? "Upload" : "Download").foregroundStyle(.secondary)
            }
            .font(.subheadline.weight(.medium))
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(parts.first ?? "—").font(.system(size: 24, weight: .semibold).monospacedDigit())
                if parts.count == 2 { Text(parts[1]).font(.callout.weight(.medium)).foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.75)
            graph(upload: upload, color: color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let _ = (store.fieldChanges.changed_statusDownRate, store.fieldChanges.changed_statusUpRate)
        let down = store.state.statusDownRate, up = store.state.statusUpRate
        Button {
            TorrentDesktop.shared.showActivity(store)
        } label: {
            HStack(spacing: 14) {
                meter(down, upload: false)
                Divider()
                meter(up, upload: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Rates over the last minute. Open Activity for details.")
        .accessibilityLabel("Open Activity")
        .accessibilityValue("Download \(formatRate(down)), upload \(formatRate(up))")
    }
}

private struct SwellMenuLimits: View {
    let store: GUIStore
    @SwiftUI.State private var schedule: String

    init(store: GUIStore) {
        self.store = store
        _schedule = SwiftUI.State(initialValue: store.state.activeSchedule)
    }

    var body: some View {
        let _ = store.fieldChanges.changed_bandwidthState
        let limits = store.state.effectiveBandwidth
        let entries = SwellProfiles.menu(store: store).children
        Menu {
            ForEach(entries.indices, id: \.self) { entries[$0] }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "speedometer").accessibilityHidden(true)
                Text("Bandwidth").accessibilityValue(limits.currentName)
                Spacer(minLength: 4)
                Text(limits.currentName).foregroundStyle(.secondary)
                    .truncationMode(.middle).accessibilityHidden(true)
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.medium))
                    .accessibilityHidden(true)
            }
            .font(.callout).lineLimit(1)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .padding(.horizontal, 12).frame(height: 34)
        .onReceive(store.$state.map(\.activeSchedule).removeDuplicates()) { value in
            if schedule != value { schedule = value }
        }
        if limits.pauseUntil > 0 || limits.limitUntil > 0 || !schedule.isEmpty {
            let note = limits.pauseUntil > 0 ? "Paused until \(SwellProfiles.time(limits.pauseUntil))" :
                limits.limitUntil > 0 ? "Limited until \(SwellProfiles.time(limits.limitUntil))" : schedule
            Label(note, systemImage: limits.pauseUntil > 0 || limits.limitUntil > 0 ? "timer" : "calendar")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(note).padding(.horizontal, 12).padding(.bottom, 9)
        }
    }
}

private struct SwellMenuRow: View {
    static let height: CGFloat = 48
    let store: GUIStore
    let item: Torrent
    @SwiftUI.State private var hovering = false

    private var name: String {
        if !item.name.isEmpty { return item.name }
        return item.infoHash.isEmpty ? "Untitled torrent" : item.infoHash
    }
    private var action: String {
        item.canResumeFromMenu ? (item.state == "paused" ? "Resume" : "Retry") : "Pause"
    }
    private var canToggle: Bool { item.canResumeFromMenu || item.canPause }

    private func perform(_ action: SwellMenuSummary.Command) {
        guard TorrentDesktop.shared.owns(store),
              let command = SwellMenuSummary.command(item, in: store.state.torrents, for: action) else { return }
        store.send(command)
    }

    private func inspect() {
        SwellNativeActions.shared.inspect(item, in: store)
    }

    @ViewBuilder private var commands: some View {
        Button("Show in Swell", systemImage: "macwindow", action: inspect)
        Button("Show in Finder", systemImage: "folder") {
            perform(.reveal)
        }.disabled(!item.canRevise || item.downloadDir.isEmpty)
        Button("Copy Magnet Link", systemImage: "link") {
            perform(.copyMagnet)
        }.disabled(item.transitionPending)
        Divider()
        Button(action, systemImage: item.canResumeFromMenu ? "play.fill" : "pause.fill") { perform(.toggle) }
            .disabled(!canToggle)
        SwellProfiles.selection([item], store: store)
    }

    private func rate(_ bytes: Double, upload: Bool) -> some View {
        let value = formatRate(bytes)
        return HStack(spacing: 3) {
            Image(systemName: upload ? "arrow.up" : "arrow.down")
                .fontWeight(.bold).foregroundStyle(upload ? Color.green : .blue)
            Text(value)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(upload ? "Upload \(value)" : "Download \(value)")
    }

    private var status: some View {
        let seeding = item.state == "seeding"
        let transferring = !item.transitionPending &&
            (seeding || item.state == "downloading" || item.state == "selected" || item.state == "idle")
        let downloading = transferring && item.state == "downloading" && item.downloadRate > 0
        let uploading = transferring && item.uploadRate > 0
        return HStack(spacing: 8) {
            if downloading { rate(item.downloadRate, upload: false) }
            if uploading { rate(item.uploadRate, upload: true) }
            if !downloading && !uploading {
                if item.state == "error" || item.state == "waiting" {
                    Label {
                        Text(item.activityLabel)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                } else {
                    Text(item.activityLabel).foregroundStyle(.secondary)
                }
            }
            if seeding && !item.transitionPending && item.peerCount > 0 {
                Text(item.peerCount == 1 ? "·  1 peer" : "·  \(item.peerCount) peers").foregroundStyle(.secondary)
            } else if downloading && !uploading && !item.eta.isEmpty && item.eta != "∞" {
                Text("·  \(item.eta) left").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if seeding && !item.transitionPending {
                if item.uploaded > 0 {
                    Text("\(formatBytes(item.uploaded)) sent").foregroundStyle(.secondary)
                }
            } else if !item.transitionPending {
                Text(item.sidebarLabel).foregroundStyle(.secondary).layoutPriority(1)
            }
        }
        .font(.caption.monospacedDigit()).lineLimit(1)
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: inspect) {
                HStack(spacing: 10) {
                    Image(nsImage: TransferArtwork(item).image).resizable().scaledToFit()
                        .frame(width: 28, height: 28).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: name).font(.body.weight(.medium))
                            .lineLimit(1).truncationMode(.middle)
                        status
                        if item.state != "seeding", item.state != "selected", !item.transitionPending,
                           (item.hasMetadata || item.awaitingMetadata || item.measuringLocation),
                           item.sidebarProgress.isFinite, item.sidebarProgress < 1 {
                            GeometryReader { area in
                                Capsule().fill(.quaternary)
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(item.state == "paused" ? Color.secondary : .blue)
                                            .frame(width: area.size.width * max(0, item.sidebarProgress))
                                    }
                            }.frame(height: 3).accessibilityHidden(true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Show this transfer in Swell")
            .help([name, item.activityLabel, item.temporaryLimitSummary].compactMap { $0 }.joined(separator: "\n"))
            Button { perform(.toggle) } label: {
                Image(systemName: item.canResumeFromMenu ?
                      (item.state == "paused" ? "play.circle" : "arrow.clockwise.circle") : "pause.circle")
                    .font(.system(size: 18))
                    .frame(width: 26, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(hovering ? .primary : .secondary)
            .disabled(!canToggle)
            .help("\(action) \(name)").accessibilityLabel("\(action) \(name)")
        }
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .background(.primary.opacity(hovering ? 0.065 : 0), in: RoundedRectangle(cornerRadius: 9))
        .onHover { hovering = $0 }
        .contextMenu { commands }
    }
}

struct SwellStatusPopover: View {
    let store: GUIStore
    @ObservedObject private var model: SwellMenuModel
    private let rates: SwellMenuRates
    @SwiftUI.State private var filter = SwellMenuFilter.all

    init(store: GUIStore, model: SwellMenuModel? = nil, rates: SwellMenuRates? = nil) {
        self.store = store
        self.model = model ?? SwellMenuModel(store)
        self.rates = rates ?? SwellMenuRates()
    }

    private func add() {
        SwellNativeActions.shared.openInLibrary(.add, store: store)
    }

    private var more: some View {
        Menu {
            Button("Search Torrents…", systemImage: "magnifyingglass") {
                SwellNativeActions.shared.openInLibrary(.search, store: store)
            }
            Button("Activity…", systemImage: "waveform.path.ecg") { TorrentDesktop.shared.showActivity(store) }
            Button("Settings…", systemImage: "gearshape") { TorrentDesktop.shared.showSettings(store) }
            Divider()
            Button("Quit Swell", systemImage: "power") {
                if TorrentDesktop.shared.owns(store) { NSApp.terminate(nil) }
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 17))
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help("More Actions").accessibilityLabel("More Actions")
    }

    private func header(_ summary: SwellMenuSummary, count: Int) -> some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Swell").font(.system(size: 15, weight: .semibold))
                if count > 0 {
                    Text(summary.subtitle)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(action: add) {
                Image(systemName: "plus").font(.system(size: 15, weight: .medium))
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Add Torrent or Magnet Link…").accessibilityLabel("Add Torrent or Magnet Link")
            more
        }
    }

    static func listHeight(_ count: Int) -> CGFloat {
        count == 0 ? 68 : CGFloat(min(count, 5)) * SwellMenuRow.height
    }

    private func transfers(_ snapshot: SwellMenuModel.Snapshot) -> some View {
        let rows = snapshot.torrents
        let entries = SwellMenuModel.Items(torrents: rows, offsets: snapshot.summary.offsets(for: filter))
        return VStack(spacing: 5) {
            Picker("Transfers", selection: $filter) {
                ForEach(SwellMenuFilter.allCases, id: \.self) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .labelsHidden().pickerStyle(.segmented)
            Group {
                if entries.isEmpty {
                    VStack(spacing: 4) {
                        Text(filter == .paused ? "No paused transfers" :
                             filter == .seeding ? "Nothing seeding" : "Nothing downloading")
                            .foregroundStyle(.secondary).font(.callout)
                        Button("Show All Transfers") { filter = .all }
                            .buttonStyle(.link).font(.callout)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(entries, id: \.id) { entry in
                                SwellMenuRow(store: store, item: rows[entry.offset])
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .id(filter)
                    .padding(.horizontal, -6)
                }
            }
            .frame(height: Self.listHeight(entries.count))
        }
    }

    private func footer(_ summary: SwellMenuSummary) -> some View {
        HStack(spacing: 8) {
            if summary.canPause {
                Button("Pause All") {
                    if TorrentDesktop.shared.owns(store), store.state.torrents.contains(where: \.canPause) {
                        store.send(.pauseAll)
                    }
                }
                .help("Pause all transfers in the library")
            }
            if summary.canResume {
                Button("Resume All") {
                    if TorrentDesktop.shared.owns(store),
                       store.state.torrents.contains(where: { $0.state == "paused" && !$0.transitionPending }) {
                        store.send(.resumeAll)
                    }
                }
                .help("Resume all paused transfers in the library")
            }
            Spacer(minLength: 4)
            Button("Show Swell") { TorrentDesktop.shared.openMain() }
        }
        .controlSize(.small)
    }

    var body: some View {
        let snapshot = model.snapshot
        VStack(alignment: .leading, spacing: 10) {
            header(snapshot.summary, count: snapshot.torrents.count)
            VStack(alignment: .leading, spacing: 0) {
                SwellMenuSpeeds(store: store, rates: rates)
                Divider().padding(.horizontal, 12)
                SwellMenuLimits(store: store)
            }
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
            if snapshot.torrents.isEmpty {
                VStack(spacing: 10) {
                    Text("No transfers").font(.headline)
                    Button("Add Torrent…", action: add)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 16)
            } else {
                transfers(snapshot)
            }
            Divider()
            footer(snapshot.summary)
        }
        .padding(.horizontal, 16).padding(.vertical, 12).frame(width: 380)
        .neutralInitialFocus()
    }
}
