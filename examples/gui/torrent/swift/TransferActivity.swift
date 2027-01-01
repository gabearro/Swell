import Foundation
import SwiftUI

// The library publishes one array. Keep another transfer's rate update
// from rebuilding this scroll view, including the graph and protocol labels.
extension Component_SelectedOverview: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.isDark == rhs.isDark &&
            lhs.selected == rhs.selected && lhs.history == rhs.history && lhs.report == rhs.report
    }
}

struct TransferInformation: View {
    let store: GUIStore
    let torrent: Torrent
    let report: String
    fileprivate static let labelWidth: CGFloat = 110

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if torrent.hasTransferTotals {
                totals
                Divider()
            }
            if torrent.hasTransferTotals || torrent.hasMetadata || !report.isEmpty {
                SeedInsightsView(torrent: torrent, encoded: report)
                    .id(LibraryTransferIdentity(torrent))
                Divider()
            }
            OverviewLocation(store: store, torrent: torrent).equatable()
        }
        .padding(16)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))

        // The enclosing LazyVStack can defer these sections independently
        // while the transfer totals above are already on screen.
        TransferDetails(torrent: torrent)
        Divider()
        TransferProtocols(torrent: torrent)
    }

    private func total(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.medium)).monospacedDigit().lineLimit(1)
                .minimumScaleFactor(0.8).textSelection(.enabled)
        }
    }

    private var totals: some View {
        HStack(alignment: .top, spacing: 9) {
            total("Downloaded", formatBytes(torrent.downloaded))
            Spacer(minLength: 0)
            total("Uploaded", formatBytes(torrent.uploaded))
            if torrent.downloaded > 0 || torrent.progress >= 1 || torrent.wantedProgress >= 1 {
                Spacer(minLength: 0)
                total("Ratio", formatRatio(torrent.ratio))
            }
        }
    }
}

// Keep the Finder and location controls intact across rate and progress
// updates. A replacement transfer or a change to the action must refresh them.
struct OverviewLocation: View, Equatable {
    let store: GUIStore
    let torrent: Torrent

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.torrent, b = rhs.torrent
        return lhs.store === rhs.store && LibraryTransferIdentity(a).matches(b)
            && a.downloadDir == b.downloadDir && a.seedSource == b.seedSource
            && a.changingLocation == b.changingLocation && a.canRevise == b.canRevise
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !torrent.seedSource.isEmpty {
                Text(torrent.seedSource == "file" ? "Original file · Read-only" : "Original folder · Read-only")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(.cyan.gradient)
                    .font(.title3).accessibilityHidden(true)
                Text(torrent.downloadDir.isEmpty ? "Unavailable" : torrent.downloadDir)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(torrent.downloadDir)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button { store.send(.openInFinder(torrentId: torrent.id)) } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .disabled(torrent.downloadDir.isEmpty || torrent.changingLocation)
                TorrentLocationButton(store: store, torrent: torrent)
            }
            .controlSize(.small)
        }
    }
}

@MainActor private func overviewHeading(_ title: String) -> some View {
    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
}

@MainActor private func overviewField(_ label: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(label).foregroundStyle(.secondary).frame(width: TransferInformation.labelWidth, alignment: .leading)
        Text(value).monospacedDigit().textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
    .font(.callout)
}

private struct TransferDetails: View {
    let torrent: Torrent

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            overviewHeading("Details")
            if torrent.seedRatio > 0 || torrent.seedMinutes > 0 || torrent.seedHealthyCopies > 0 {
                overviewField("Seeding goal", torrent.seedingSummary)
            }
            if torrent.totalSize > 0 { overviewField("Total size", formatBytes(torrent.totalSize)) }
            if !torrent.torrentFormat.isEmpty { overviewField("Format", torrent.torrentFormat) }
            if torrent.state == "checking" && torrent.piecesToCheck > 0 {
                overviewField("Pieces checked", "\(torrent.checkedPieces) / \(torrent.piecesToCheck)")
            } else if torrent.pieceCount > 0 && torrent.state != "checking" {
                overviewField("Verified pieces", "\(torrent.verifiedPieces) / \(torrent.pieceCount)")
            }
            if torrent.trackerCount > 0 || torrent.hasProtocolDetails {
                overviewField("Trackers", torrent.trackerCount.formatted())
            }
            if torrent.hasProtocolDetails {
                overviewField("Tracker estimate", torrent.seedCount < 0 ? "—" :
                              "\(torrent.trackerSeedLabel) \(torrent.seedCount == 1 ? "seed" : "seeds")")
                    .help("Trackers estimate seed counts across the swarm. Seeding shows full copies advertised by connected peers.")
            }
            if !torrent.addedDate.isEmpty { overviewField("Added", String(torrent.addedDate.prefix(16))) }
            if !torrent.lastActivity.isEmpty { overviewField("Last activity", torrent.lastActivity) }
            if !torrent.completedDate.isEmpty { overviewField("Completed", torrent.completedDate) }
            if !torrent.infoHash.isEmpty { OverviewHash(hash: torrent.infoHash) }
        }
    }
}

private struct TransferProtocols: View {
    let torrent: Torrent

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            overviewHeading("Protocols")
            if torrent.hasProtocolDetails {
                if !torrent.hasTransferTotals { overviewField("Connected peers", torrent.peerCount.formatted()) }
                overviewField("Enabled", torrent.enabledProtocolsLabel)
                overviewField("Transport", torrent.transportLabel)
                if torrent.protocolWebTorrentEnabled || torrent.protocolWebTorrentPeers > 0 {
                    overviewField("Encryption", "MSE · \(torrent.encryptionLabel) / WebRTC · DTLS")
                } else {
                    overviewField("Encryption", torrent.encryptionLabel)
                }
                if !torrent.protocolPrivate {
                    overviewField("Local discovery", torrent.lsdStatusLabel).help(torrent.lsdHelp)
                    if torrent.protocolLsdEnabled && !torrent.protocolLsdLastError.isEmpty {
                        overviewField("Discovery error", torrent.protocolLsdLastError)
                            .help(torrent.protocolLsdLastError)
                    }
                }
                if torrent.protocolWebSeedEnabled {
                    overviewField("Web seeds", "\(formatBytes(torrent.webSources.bytes)) · \(torrent.webSources.failures) failures")
                }
                if torrent.protocolHolepunchEnabled {
                    overviewField("Hole punching", torrent.holepunchActiveLabel)
                        .help("Current peer connections established by a relay introduction. H in the Peers tab means a peer supports hole punching.")
                    overviewField("This run", torrent.holepunchStatusLabel)
                    if torrent.introductions.dhtProbes > 0 {
                        overviewField("DHT relays", torrent.dhtRelayLabel).help(torrent.dhtRelayHelp)
                    }
                    if !torrent.introductions.lastError.isEmpty {
                        overviewField("Last relay error", torrent.holepunchErrorLabel)
                            .help("The last unsuccessful introduction. A different relay may still be able to reach that peer.")
                    }
                }
            } else {
                Text(torrent.protocolNotice).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if torrent.protocolPrivate {
                overviewField("Private torrent", "DHT, PEX, LSD, WebTorrent and hole punching disabled")
            }
        }
    }
}

/// Standard word wrapping can insert a hyphen into a 40- or 64-digit hash.
/// Break an overlong value explicitly and copy the original in either layout.
private struct OverviewHash: View {
    let hash: String
    @ChartState private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            HStack(spacing: 6) {
                Text("Info hash").foregroundStyle(.secondary)
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    copied = pasteboard.setString(hash, forType: .string)
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .accessibilityLabel(copied ? "Info hash copied" : "Copy info hash")
                }
                .buttonStyle(.borderless)
                .help(copied ? "Copied" : "Copy info hash")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copied = false }
                }
            }
            .frame(width: TransferInformation.labelWidth, alignment: .leading)
            ViewThatFits(in: .horizontal) {
                Text(hash).fixedSize().textSelection(.enabled)
                let half = hash.count / 2
                Text(hash.prefix(half) + "\n" + hash.dropFirst(half))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(.caption, design: .monospaced))
            .fixedSize(horizontal: false, vertical: true)
            .help(hash)
        }
        .font(.callout)
    }
}

// Use SwiftUI's property wrapper directly on the command-line macOS SDK.
private typealias ChartState = SwiftUI.State

struct TransferTrace: Decodable, Sendable {
    struct Sample: Decodable, Sendable {
        let time, down, up: Double
        let clockTime: Double?
        let peers, interested, choked, requests, requestTarget, pending: Double?
        let read, disk, verified, hash, diskWaitMs: Double?
        let queueBytes, queueDepth, queueLimit: Double?
        let sampledBytes, samplesSent, sampleSpacing, duplicateBytes: Double?
        let received, verifiedBytes, resumeHits, resumeMisses: Double?

        var duplicateShare: Double? {
            guard let received, received > 0, let duplicateBytes,
                  duplicateBytes >= 0, duplicateBytes <= received else { return nil }
            return duplicateBytes / received
        }
    }

    struct Event: Decodable, Sendable {
        let time: Double
        let kind, message: String
        let level: String?
    }

    let id: Int
    let diagnosis: String?
    var remedy: String? = nil
    let resumeReason: String?
    var samples: [Sample]
    var events: [Event]

    static func decode(_ text: String, for id: Int) -> TransferTrace? {
        guard !text.isEmpty,
              var trace = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              trace.id == id else { return nil }
        // Keep real timestamps. The graph must leave gaps across a pause.
        trace.samples = trace.samples.suffix(121).filter { $0.time > 0 }.sorted { $0.time < $1.time }
        trace.events = trace.events.filter { $0.time > 0 && !$0.message.isEmpty }
            .sorted { $0.time > $1.time }
        return trace
    }

    static func resolve<State>(_ state: State?, _ text: String, for id: Int) -> TransferTrace? {
        if text.first == "@" {
            guard let snapshot = (state as? SwellTraceReading)?.swellTrace,
                  snapshot.token == text, snapshot.trace.id == id else { return nil }
            return snapshot.trace
        }
        return decode(text, for: id)
    }

    func recent(seconds: Int) -> ArraySlice<Sample> {
        guard let last = samples.last else { return [] }
        return samples.drop { $0.time < last.time - Double(seconds) }
    }

    func history(kind: String) -> [Event] {
        kind == "all" ? events : events.filter { $0.kind == kind }
    }
}

// Kept on the value-type GUIState, so any number of intermediate SwiftUI
// redraws may be skipped. An older copy of the state remains immutable.
// Generic bridge clients without this capability still receive full JSON.
protocol SwellTraceReading {
    var swellTrace: SwellTraceSnapshot? { get }
}

struct SwellTraceSnapshot: Sendable {
    let revision: Int
    let token: String
    let trace: TransferTrace

    private struct Frame: Decodable {
        let revision, base, id: Int
        let diagnosis: String
        let remedy, resumeReason: String?
        let samples: [TransferTrace.Sample]
        let events: [TransferTrace.Event]?
    }

    init?(payload: Data, previous: Self?) {
        guard let frame = try? JSONDecoder().decode(Frame.self, from: payload),
              frame.id >= 0, frame.base >= 0, frame.revision > frame.base,
              frame.revision > (previous?.revision ?? 0),
              frame.samples.count <= 120, (frame.events?.count ?? 0) <= 128 else { return nil }
        var points: [TransferTrace.Sample]
        let events: [TransferTrace.Event]
        if frame.base > 0 {
            guard let previous, previous.revision == frame.base,
                  previous.trace.id == frame.id else { return nil }
            points = previous.trace.samples
        } else {
            guard frame.events != nil else { return nil }
            points = []
        }
        if !frame.samples.isEmpty {
            var last = points.last?.time ?? 0
            var ordered = true
            for point in frame.samples {
                guard point.time > 0 else { return nil }
                if point.time < last { ordered = false }
                last = point.time
            }
            if points.isEmpty {
                points = frame.samples
            } else {
                var combined = [TransferTrace.Sample]()
                combined.reserveCapacity(min(120, points.count + frame.samples.count))
                combined.append(contentsOf: points.suffix(120 - frame.samples.count))
                combined.append(contentsOf: frame.samples)
                points = combined
            }
            if !ordered { points.sort { $0.time < $1.time } }
        }
        if let updated = frame.events {
            events = updated.filter { $0.time > 0 && !$0.message.isEmpty }.sorted { $0.time > $1.time }
        } else {
            guard let previous else { return nil }
            events = previous.trace.events
        }
        revision = frame.revision
        token = "@\(revision)"
        trace = TransferTrace(id: frame.id, diagnosis: frame.diagnosis, remedy: frame.remedy,
                              resumeReason: frame.resumeReason, samples: points, events: events)
    }
}

enum ActivityMetric: String, CaseIterable {
    case traffic = "Transfer rates"
    case storage = "Disk & hashing"
    case requests = "Requests"
    case peers = "Connected peers"
    case queue = "Write queue"
    case latency = "Disk wait"
    case pending = "Pending checks"

    struct Signal {
        let name: String
        let color: Color
        let value: (TransferTrace.Sample) -> Double?
    }

    func signals(dark: Bool) -> [Signal] {
        let blue = dark ? Color(red: 0.30, green: 0.73, blue: 1) : Color(red: 0.02, green: 0.43, blue: 0.88)
        let green = dark ? Color(red: 0.25, green: 0.86, blue: 0.63) : Color(red: 0.01, green: 0.57, blue: 0.39)
        let amber = transferLabelColor("updating", dark)
        switch self {
        case .traffic:
            return [Signal(name: "Download", color: blue) { $0.down },
                    Signal(name: "Upload", color: green) { $0.up },
                    Signal(name: "Verified", color: dark ? .mint : .indigo) { $0.verified }]
        case .storage:
            return [Signal(name: "Write", color: blue) { $0.disk },
                    Signal(name: "Read", color: green) { $0.read },
                    Signal(name: "Hash", color: amber) { $0.hash }]
        case .requests:
            return [Signal(name: "In flight", color: blue) { $0.requests },
                    Signal(name: "Target", color: amber) { $0.requestTarget }]
        case .peers: return [Signal(name: "Peers", color: blue) { $0.peers }]
        case .queue: return [Signal(name: "Queued", color: blue) { $0.queueBytes }]
        case .latency: return [Signal(name: "Wait", color: amber) { $0.diskWaitMs }]
        case .pending: return [Signal(name: "Pending", color: amber) { $0.pending }]
        }
    }

    func format(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        switch self {
        case .traffic, .storage: return formatRate(value)
        case .queue: return formatBytes(value)
        case .latency: return String(format: "%.1f ms", value)
        default: return value.formatted(.number.precision(.fractionLength(0)))
        }
    }
}

struct ActivityPlot: Equatable {
    struct Line: Equatable {
        let name: String
        let color: Color
        let ordinal: Int
        let values: [Double?]

        func stroke(distinct: Bool) -> StrokeStyle {
            // Different patterns keep overlapping signals legible without color.
            let dash: [CGFloat]
            switch ordinal {
            case 1 where distinct: dash = [5, 3]
            case 2: dash = [1, 3]
            default: dash = []
            }
            return StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round, dash: dash)
        }
    }
    let metric: ActivityMetric
    let lines: [Line]
    let times: [Double]
    let clockTimes: [Double]
    let seconds: Double
    let maximum: Double

    init(_ trace: TransferTrace, metric: ActivityMetric, seconds: Int, dark: Bool) {
        self.metric = metric
        self.seconds = Double(max(1, seconds))
        let visible = trace.recent(seconds: seconds)
        times = visible.map(\.time)
        // Use the monotonic sample times for layout and wall time only for labels.
        clockTimes = visible.map { $0.clockTime ?? $0.time }
        lines = metric.signals(dark: dark).enumerated().compactMap { ordinal, signal in
            let values = visible.map { sample -> Double? in
                guard let value = signal.value(sample), value.isFinite && value >= 0 else { return nil }
                return value
            }
            guard values.contains(where: { $0 != nil }) else { return nil }
            return Line(name: signal.name, color: signal.color, ordinal: ordinal, values: values)
        }
        maximum = lines.reduce(0.0) { peak, line in max(peak, line.values.compactMap { $0 }.max() ?? 0) }
    }

    func position(_ index: Int) -> CGFloat {
        1 - ((times.last ?? 0) - times[index]) / seconds
    }

    func nearest(to position: CGFloat) -> Int? {
        guard let end = times.last else { return nil }
        let target = end - (1 - position) * seconds
        return times.indices.min { abs(times[$0] - target) < abs(times[$1] - target) }
    }
}

private func shortTime(_ timestamp: Double) -> String {
    Date(timeIntervalSince1970: timestamp).formatted(date: .omitted, time: .standard)
}

/// Keep drawing independent of the cursor and readout. Inspecting a sample
/// doesn't require drawing all lines again.
struct ActivityGraph: View, Equatable {
    let plot: ActivityPlot
    var distinct = false

    // Draw bounded series in a single canvas. No animation clock or per-point views.
    var body: some View {
        Canvas { context, size in
            var grid = Path()
            for step in 0...4 {
                let y = CGFloat(step) * size.height / 4
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(.secondary.opacity(0.24)), lineWidth: 0.5)
            let scale = plot.maximum > 0 ? plot.maximum : 1
            for line in plot.lines {
                var path = Path()
                var area = Path()
                var dots = Path()
                var last: CGPoint?
                var previous: Int?
                // Close each contiguous run at the baseline. A pause must
                // leave clear space, including in the fill below the line.
                func closeRun() {
                    guard let end = last else { return }
                    area.addLine(to: CGPoint(x: end.x, y: size.height))
                    area.closeSubpath()
                    last = nil
                }
                for (index, value) in line.values.enumerated() {
                    guard let value else { previous = nil; closeRun(); continue }
                    let point = CGPoint(x: plot.position(index) * size.width,
                                        y: (1 - value / scale) * (size.height - 4) + 2)
                    if let previous, plot.times[index] - plot.times[previous] <= 2.5 {
                        path.addLine(to: point)
                        area.addLine(to: point)
                    } else {
                        closeRun()
                        path.move(to: point)
                        area.move(to: CGPoint(x: point.x, y: size.height))
                        area.addLine(to: point)
                        dots.addEllipse(in: CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3))
                    }
                    last = point
                    previous = index
                }
                if let end = last {
                    dots.addEllipse(in: CGRect(x: end.x - 2.5, y: end.y - 2.5, width: 5, height: 5))
                }
                closeRun()
                if line.ordinal < 2 {
                    let colors = [line.color.opacity(0.29), line.color.opacity(0.025)]
                    context.fill(area, with: .linearGradient(Gradient(colors: colors), startPoint: .zero,
                                                           endPoint: CGPoint(x: 0, y: size.height)))
                }
                context.stroke(path, with: .color(line.color), style: line.stroke(distinct: distinct))
                context.fill(dots, with: .color(line.color))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ActivityChart: View {
    let plot: ActivityPlot
    @ChartState private var cursor: CGFloat?
    @ChartState private var selectedTime: Double?
    @Environment(\.accessibilityDifferentiateWithoutColor) private var distinct
    @FocusState private var focused: Bool

    private func step(from index: Int, by offset: Int) {
        let next = max(0, min(index + offset, plot.times.count - 1))
        cursor = nil
        selectedTime = next == plot.times.count - 1 ? nil : plot.times[next]
    }

    private func clearSelection() {
        cursor = nil
        selectedTime = nil
    }

    @ViewBuilder var body: some View {
        if let latest = plot.times.indices.last, !plot.lines.isEmpty {
            // The pointer follows a location. A sample chosen with the keyboard
            // stays pinned to its timestamp as new readings enter the window.
            let selected = selectedTime.flatMap { plot.times.firstIndex(of: $0) }
                ?? cursor.flatMap { plot.nearest(to: $0) }
            let index = selected ?? latest
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Peak " + plot.metric.format(plot.maximum))
                    Spacer()
                    Text(shortTime(plot.clockTimes[index]))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

                GeometryReader { geo in
                    ActivityGraph(plot: plot, distinct: distinct)
                        .equatable()
                        .overlay(alignment: .leading) {
                            if selected != nil {
                                Rectangle().fill(Color.secondary).frame(width: 1)
                                    .offset(x: plot.position(index) * geo.size.width)
                            }
                        }
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                let x = min(1, max(0, point.x / max(1, geo.size.width)))
                                if cursor == nil || index != plot.nearest(to: x) {
                                    selectedTime = nil
                                    cursor = x
                                }
                            case .ended: cursor = nil
                            }
                        }
                }
                .frame(height: 116)
                .padding(.horizontal, 3)
                HStack {
                    Text("−\(Int(plot.seconds)) s")
                    Spacer()
                    Text("Latest sample")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) {
                        ForEach(plot.lines, id: \.name) { line in
                            VStack(alignment: .leading, spacing: 3) {
                                key(line)
                                Text(plot.metric.format(line.values[index])).font(.headline).monospacedDigit()
                            }
                        }
                    }.fixedSize()
                    VStack(spacing: 4) {
                        ForEach(plot.lines, id: \.name) { line in
                            HStack {
                                key(line)
                                Spacer()
                                Text(plot.metric.format(line.values[index])).font(.headline).monospacedDigit()
                            }
                        }
                    }
                }
                .font(.callout)
            }
            .accessibilityElement(children: .ignore)
            .focusable()
            .focused($focused)
            .onChange(of: focused) { _, active in if !active { clearSelection() } }
            .onKeyPress(.leftArrow) {
                step(from: index, by: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                step(from: index, by: 1)
                return .handled
            }
            .onKeyPress(.escape) {
                guard selected != nil else { return .ignored }
                clearSelection()
                return .handled
            }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .decrement: step(from: index, by: -1)
                case .increment: step(from: index, by: 1)
                @unknown default: break
                }
            }
            .accessibilityHint("Use the arrow keys to inspect samples. Press Escape for the latest sample.")
            .accessibilityLabel(plot.metric.rawValue)
            .accessibilityValue(([shortTime(plot.clockTimes[index])] + plot.lines.map {
                $0.name + " " + plot.metric.format($0.values[index])
            } + ["Peak " + plot.metric.format(plot.maximum)]).joined(separator: ", "))
        } else {
            Text("No samples for this metric yet.")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 86)
        }
    }

    private func key(_ line: ActivityPlot.Line) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 14, y: 1))
            }
            .stroke(line.color, style: line.stroke(distinct: distinct))
            .frame(width: 14, height: 2)
            Text(line.name).foregroundStyle(.secondary)
        }
    }
}

private struct ActivityHistory: View {
    let trace: TransferTrace
    let dark: Bool
    @ChartState private var kind = "all"
    @ChartState private var limit = 5

    private func name(_ kind: String) -> String {
        switch kind {
        case "nat": return "NAT"
        case "lsd": return "Local discovery"
        case "holepunch": return "Hole punching"
        default: return kind.capitalized
        }
    }

    private func icon(_ event: TransferTrace.Event) -> String {
        switch event.level {
        case "error", "warning": return "exclamationmark.triangle"
        default:
            switch event.kind {
            case "nat": return "wifi.router"
            case "tracker": return "antenna.radiowaves.left.and.right"
            case "holepunch": return "arrow.triangle.branch"
            default: return "network"
            }
        }
    }

    var body: some View {
        let events = trace.history(kind: kind)
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Event category")
                Spacer()
                Picker("Event category", selection: $kind) {
                    Text("All events").tag("all")
                    ForEach(["network", "nat", "tracker", "lsd", "holepunch", "sampling"], id: \.self) { item in
                        Text(name(item)).tag(item)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .onChange(of: kind) { _, _ in limit = 5 }
            }

            if events.isEmpty {
                Text("No events to show.").foregroundStyle(.secondary)
            } else {
                ForEach(0..<min(limit, events.count), id: \.self) { i in
                    let event = events[i]
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: icon(event))
                            .foregroundStyle(transferLabelColor(event.level == "error" ? "error" :
                                event.level == "warning" ? "updating" : "downloading", dark))
                            .frame(width: 16)
                            .accessibilityLabel(event.level ?? "info")
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(name(event.kind)).fontWeight(.medium)
                                Spacer()
                                Text(shortTime(event.time)).monospacedDigit().foregroundStyle(.secondary)
                            }
                            Text(event.message)
                                .textSelection(.enabled)
                                .lineLimit(4)
                                .help(event.message)
                        }
                    }
                    if i + 1 < min(limit, events.count) { Divider() }
                }
                if events.count > 5 {
                    Button(limit < events.count ? "Show more (\(events.count - limit) remaining)" : "Show fewer") {
                        limit = limit < events.count ? limit + 15 : 5
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .font(.callout)
    }
}

struct CheckOutcomes: Equatable {
    let accepted, confirmed, pending, rejected: Int

    init(_ torrent: Torrent) {
        accepted = torrent.optimisticAccepted
        confirmed = torrent.optimisticConfirmed
        pending = torrent.optimisticPending
        rejected = torrent.optimisticRejected
    }

    var confirmationShare: Double? {
        // Pending and canceled checks have no outcome yet.
        let resolved = Double(confirmed) + Double(rejected)
        return resolved > 0 ? Double(confirmed) / resolved : nil
    }
}

private struct ActivityDiagnostics: View {
    let sample: TransferTrace.Sample
    let resumeReason: String?
    let checks: CheckOutcomes

    private func count(_ value: Double?) -> String {
        guard let value, value >= 0 else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0)))
    }

    private func row(_ label: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(detail)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let interested = sample.interested {
                let choked = sample.choked.map { " · " + count($0) + " choking us" } ?? ""
                row("Peers with needed data", count(interested) + choked)
                    .help("Connected peers with pieces we want. Choking peers have not yet allowed us to request their blocks.")
            }
            if let requests = sample.requests {
                row("Requests in flight", count(requests) + (sample.requestTarget.map { " / " + count($0) } ?? ""))
                    .help("Current outstanding block requests and target, when available.")
            }
            if let depth = sample.queueDepth {
                row("Pieces in disk queue", count(depth))
                    .help("Pieces queued for verification or storage.")
            }
            if let bytes = sample.queueBytes {
                let limit = sample.queueLimit.flatMap { $0 > 0 ? " / " + formatBytes($0) : nil } ?? ""
                row("Disk queue", formatBytes(bytes) + limit)
            }
            if let ms = sample.diskWaitMs { row("Disk wait", ActivityMetric.latency.format(ms)) }
            if let bytes = sample.verifiedBytes { row("Verified on disk", formatBytes(bytes)) }
            if let bytes = sample.received { row("Payload received", formatBytes(bytes)) }
            if let bytes = sample.duplicateBytes {
                row("Duplicate payload", formatBytes(bytes) + (sample.duplicateShare.map { " · " + formatPercent($0) } ?? ""))
                    .help("Fraction of downloaded payload that duplicated previously received data.")
            }
            if sample.resumeHits != nil || sample.resumeMisses != nil {
                row("Resume scan", count(sample.resumeHits) + " hits · " + count(sample.resumeMisses) + " misses")
                    .help("A hit skips rehashing a piece whose file has not changed. It can include a known missing piece.")
                if let resumeReason, !resumeReason.isEmpty {
                    Text(resumeReason)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if checks.accepted > 0 || (sample.samplesSent ?? 0) > 0 || (sample.sampledBytes ?? 0) > 0 {
                Divider().padding(.vertical, 3)
                Text("Optimistic verification this run").fontWeight(.medium)
                row("Accepted", checks.accepted.formatted())
                row("Pending", checks.pending.formatted())
                row("Verified", checks.confirmed.formatted())
                row("Rejected", checks.rejected.formatted())
                if let share = checks.confirmationShare {
                    row("Confirmation rate", formatPercent(share))
                        .help("Verified checks divided by verified and rejected checks. Excludes pending and canceled work.")
                }
                if let sent = sample.samplesSent { row("Extra requests", count(sent)) }
                if let bytes = sample.sampledBytes { row("Sample traffic", formatBytes(bytes)) }
                if let spacing = sample.sampleSpacing, spacing > 0 {
                    row("Sampling interval", "1 per " + count(spacing) + " requests")
                        .help("One additional sample request per set of regular requests.")
                }
                Text("Peer agreement still requires a matching piece hash and a successful disk write.")
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }
}

/// Bind a health suggestion to the transfer and the user intent it described.
/// A timer replaced while a click is pending must remain in force.
struct TransferHealthTarget: Equatable {
    let owner: LibraryTransferIdentity
    let state: String
    let pauseUntil: Int
    let yielded: Bool

    init(_ torrent: Torrent) {
        owner = LibraryTransferIdentity(torrent)
        state = torrent.state
        pauseUntil = torrent.timers.pauseUntil
        yielded = torrent.queueYielded
    }

    func resolve(_ action: TransferRemedy, in current: GUIState) -> Torrent? {
        guard current.selectedTorrentId == owner.id, current.detailTab == TransferTab.overview.rawValue,
              !current.showAddTorrent, !current.showRemoveConfirm, !current.showSettings,
              let item = current.torrents.first(where: owner.matches),
              self == Self(item), item.canRevise,
              let live = TransferTrace.resolve(current, current.transferActivity, for: item.id),
              live.remedy == action.rawValue else { return nil }
        switch action {
        case .resume, .retry: guard item.canResumeFromMenu else { return nil }
        case .first: guard item.state == "queued", pauseUntil == 0 else { return nil }
        default: break
        }
        return item
    }
}

enum TransferRemedy: String, CaseIterable {
    case first, resume, retry, drives, settings, files, peers, trackers, pieces, limits

    var title: String {
        switch self {
        case .first: "Finish First"
        case .resume: "Resume"
        case .retry: "Retry"
        case .drives: "Download Drives…"
        case .settings: "Network Settings…"
        case .files: "Choose Files"
        case .peers: "Show Peers"
        case .trackers: "Show Trackers"
        case .pieces: "Show Pieces"
        case .limits: "Transfer Limits…"
        }
    }

    @MainActor func perform(_ target: TransferHealthTarget, store: GUIStore,
                            controls: TorrentLibraryControls, location: TorrentLocationFlow) {
        guard LibraryCommandContext.canPresent(store, controls, location),
              let item = target.resolve(self, in: store.state) else { return }
        switch self {
        case .resume, .retry: store.send(.library([item.id], "resume"))
        case .first: store.send(.library([item.id], "priority", TransferPriority.first.rawValue))
        case .files: TransferTab.files.select(in: store)
        case .peers: TransferTab.peers.select(in: store)
        case .trackers: TransferTab.trackers.select(in: store)
        case .pieces: TransferTab.pieces.select(in: store)
        case .drives: NotificationCenter.default.post(name: .torrentManageDrives, object: store)
        case .settings: TorrentSettingsWindow.open(store, pane: .network)
        case .limits:
            let editor = TransferLimitsPanel.editor([item], store: store, controls: controls,
                                                     parent: location.anchor?.window)
            editor.panel.makeKeyAndOrderFront(nil)
        }
    }
}

private struct TransferRemedyButton: View {
    let store: GUIStore
    let target: TransferHealthTarget
    let action: TransferRemedy
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow

    var body: some View {
        Button(action.title) {
            action.perform(target, store: store, controls: controls, location: location)
        }
        .buttonStyle(.link)
        .font(.callout)
        .fixedSize()
    }
}

// Keep the native menu and segmented control stable when the trace advances.
private struct ActivityControls: View {
    @SwiftUI.Binding var metric: ActivityMetric
    @SwiftUI.Binding var seconds: Int

    var body: some View {
        HStack(spacing: 8) {
            Picker("Activity graph", selection: $metric) {
                ForEach(ActivityMetric.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .buttonStyle(.borderless)
            .controlSize(.regular)
            .font(.headline)
            .fixedSize()
            Spacer(minLength: 0)
            Picker("Time window", selection: $seconds) {
                Text("30s").tag(30)
                Text("1m").tag(60)
                Text("2m").tag(120)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .controlSize(.small)
    }
}

private struct ActivityDashboard: View {
    let trace: TransferTrace
    let checks: CheckOutcomes
    let dark: Bool
    let target: TransferHealthTarget
    let store: GUIStore?
    @ChartState private var metric = ActivityMetric.traffic
    @ChartState private var seconds = 120
    @ChartState private var showDetails = false
    @ChartState private var showEvents = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ActivityControls(metric: $metric, seconds: $seconds)

            ActivityChart(plot: ActivityPlot(trace, metric: metric, seconds: seconds, dark: dark))

            if let diagnosis = trace.diagnosis, !diagnosis.isEmpty {
                let info = Label(diagnosis, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(diagnosis)
                    .textSelection(.enabled)
                if let store, let value = trace.remedy, let action = TransferRemedy(rawValue: value) {
                    let button = TransferRemedyButton(store: store, target: target, action: action)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            info.fixedSize()
                            Spacer(minLength: 0)
                            button
                        }
                        VStack(alignment: .leading, spacing: 5) { info; button }
                    }
                } else {
                    info
                }
            }
            if let sample = trace.samples.last {
                Divider()
                DisclosureGroup(isExpanded: $showDetails) {
                    ActivityDiagnostics(sample: sample, resumeReason: trace.resumeReason, checks: checks)
                        .padding(.top, 8)
                } label: {
                    Text("Transfer diagnostics").font(.callout.weight(.medium))
                }
            }

            Divider()
            DisclosureGroup(isExpanded: $showEvents) {
                ActivityHistory(trace: trace, dark: dark).padding(.top, 8)
            } label: {
                HStack {
                    Text("Network history").font(.callout.weight(.medium))
                    Spacer()
                    Text(trace.events.count.formatted())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Isolate the bounded activity payload from unrelated sidebar and form updates.
/// A selection change must never display the previous torrent's measurements.
struct TransferActivity: View, Equatable {
    let target: TransferHealthTarget
    let encoded: String
    let checks: CheckOutcomes
    let isDark: Bool
    let store: GUIStore?

    init(torrent: Torrent, encoded: String, isDark: Bool, store: GUIStore? = nil) {
        target = TransferHealthTarget(torrent)
        checks = CheckOutcomes(torrent)
        self.encoded = encoded
        self.isDark = isDark
        self.store = store
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.target == rhs.target &&
            lhs.encoded == rhs.encoded && lhs.checks == rhs.checks && lhs.isDark == rhs.isDark
    }

    var body: some View {
        if let trace = TransferTrace.resolve(store?.state, encoded, for: target.owner.id) {
            ActivityDashboard(trace: trace, checks: checks, dark: isDark, target: target, store: store)
                .id(target.owner)
                .padding(16)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
