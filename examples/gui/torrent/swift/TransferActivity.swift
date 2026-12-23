import Foundation
import SwiftUI

// Use SwiftUI's property wrapper directly on the command-line macOS SDK.
private typealias ChartState = SwiftUI.State

struct TransferTrace: Decodable {
    struct Sample: Decodable {
        let time, down, up: Double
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

    struct Event: Decodable {
        let time: Double
        let kind, message: String
        let level: String?
    }

    let id: Int
    let diagnosis: String?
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

    func recent(seconds: Int) -> ArraySlice<Sample> {
        guard let last = samples.last else { return [] }
        return samples.drop { $0.time < last.time - Double(seconds) }
    }

    func history(kind: String) -> [Event] {
        kind == "all" ? events : events.filter { $0.kind == kind }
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
        let blue = transferLabelColor("downloading", dark)
        let green = transferLabelColor("working", dark)
        let amber = transferLabelColor("updating", dark)
        switch self {
        case .traffic:
            return [Signal(name: "Download", color: blue) { $0.down },
                    Signal(name: "Upload", color: green) { $0.up },
                    Signal(name: "Verified", color: amber) { $0.verified }]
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
        let values: [Double?]
    }
    let metric: ActivityMetric
    let lines: [Line]
    let times: [Double]
    let seconds: Double
    let maximum: Double

    init(_ trace: TransferTrace, metric: ActivityMetric, seconds: Int, dark: Bool) {
        self.metric = metric
        self.seconds = Double(max(1, seconds))
        let visible = trace.recent(seconds: seconds)
        times = visible.map(\.time)
        lines = metric.signals(dark: dark).compactMap { signal in
            let values = visible.map { sample -> Double? in
                guard let value = signal.value(sample), value.isFinite && value >= 0 else { return nil }
                return value
            }
            guard values.contains(where: { $0 != nil }) else { return nil }
            return Line(name: signal.name, color: signal.color, values: values)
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
                var dots = Path()
                var previous: Int?
                for (index, value) in line.values.enumerated() {
                    guard let value else { previous = nil; continue }
                    let point = CGPoint(x: plot.position(index) * size.width,
                                        y: (1 - value / scale) * size.height)
                    if let previous, plot.times[index] - plot.times[previous] <= 2.5 {
                        path.addLine(to: point)
                    } else {
                        path.move(to: point)
                        dots.addEllipse(in: CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3))
                    }
                    previous = index
                }
                context.stroke(path, with: .color(line.color),
                               style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                context.fill(dots, with: .color(line.color))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ActivityChart: View {
    let plot: ActivityPlot
    @ChartState private var cursor: CGFloat?

    @ViewBuilder var body: some View {
        if let latest = plot.times.indices.last, !plot.lines.isEmpty {
            let index = cursor.flatMap { plot.nearest(to: $0) } ?? latest
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Peak " + plot.metric.format(plot.maximum))
                    Spacer()
                    Text(shortTime(plot.times[index]))
                }
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)

                GeometryReader { geo in
                    ActivityGraph(plot: plot)
                        .equatable()
                        .overlay(alignment: .leading) {
                            if cursor != nil {
                                Rectangle().fill(Color.secondary).frame(width: 1)
                                    .offset(x: plot.position(index) * geo.size.width)
                            }
                        }
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                let x = min(1, max(0, point.x / max(1, geo.size.width)))
                                if cursor == nil || plot.nearest(to: cursor ?? 0) != plot.nearest(to: x) {
                                    cursor = x
                                }
                            case .ended: cursor = nil
                            }
                        }
                }
                .frame(height: 86)
                .padding(.horizontal, 2)
                HStack {
                    Text("−\(Int(plot.seconds)) s")
                    Spacer()
                    Text("Latest sample")
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        ForEach(plot.lines, id: \.name) { line in
                            VStack(alignment: .leading, spacing: 3) {
                                key(line)
                                Text(plot.metric.format(line.values[index])).monospacedDigit()
                            }
                        }
                    }.fixedSize()
                    VStack(spacing: 4) {
                        ForEach(plot.lines, id: \.name) { line in
                            HStack {
                                key(line)
                                Spacer()
                                Text(plot.metric.format(line.values[index])).monospacedDigit()
                            }
                        }
                    }
                }
                .font(.system(size: 11))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(plot.metric.rawValue)
            .accessibilityValue(([shortTime(plot.times[index])] + plot.lines.map {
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
            Circle().fill(line.color).frame(width: 7, height: 7)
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
                Text("Event history").font(.callout.weight(.medium))
                Spacer()
                Picker("Event category", selection: $kind) {
                    Text("All events").tag("all")
                    ForEach(["network", "nat", "tracker", "lsd", "holepunch"], id: \.self) { item in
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
        .font(.system(size: 11))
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
        LabeledContent(label) {
            Text(detail).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(detail)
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
        .font(.system(size: 11))
        .accessibilityElement(children: .contain)
    }
}

private struct ActivityDashboard: View {
    let trace: TransferTrace
    let checks: CheckOutcomes
    let dark: Bool
    @ChartState private var metric = ActivityMetric.traffic
    @ChartState private var seconds = 120
    @ChartState private var showDetails = false
    @ChartState private var showEvents = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Picker("Activity graph", selection: $metric) {
                    ForEach(ActivityMetric.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 150)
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

            ActivityChart(plot: ActivityPlot(trace, metric: metric, seconds: seconds, dark: dark))

            if let diagnosis = trace.diagnosis, !diagnosis.isEmpty {
                Label(diagnosis, systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(5)
                    .help(diagnosis)
                    .textSelection(.enabled)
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
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 8).fill(dark ? Color.white.opacity(0.04) : Color.black.opacity(0.03)))
    }
}

/// Isolate the bounded activity payload from unrelated sidebar and form updates.
/// A selection change must never display the previous torrent's measurements.
struct TransferActivity: View, Equatable {
    let id: Int
    let encoded: String
    let checks: CheckOutcomes
    let isDark: Bool

    init(torrent: Torrent, encoded: String, isDark: Bool) {
        id = torrent.id
        checks = CheckOutcomes(torrent)
        self.encoded = encoded
        self.isDark = isDark
    }

    var body: some View {
        if let trace = TransferTrace.decode(encoded, for: id) {
            VStack(alignment: .leading, spacing: 10) {
                Text("ACTIVITY")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(transferSecondaryColor(isDark))
                    .tracking(0.6)
                ActivityDashboard(trace: trace, checks: checks, dark: isDark).id(id)
            }
        }
    }
}
