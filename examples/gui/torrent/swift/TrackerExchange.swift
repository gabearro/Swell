import Foundation
import Network
import SwiftUI

struct TrackerExchangeReport: Decodable {
    let torrentId: Int
    let enabled, available: Bool
    let advertisedPeers, negotiatedPeers, shareableUrls: Int
    let activeUrls, successfulUrls, messagesSent, messagesReceived: Int
    let urlsSent, urlsReceived, urlsAccepted, urlsRejected, invalidMessages: Int
    let lastActivity: Double
    let lastPeer: String
    let recent: [Event]
    let suggestions: [Suggestion]
    let observations: [Observation]?

    struct Observation: Decodable {
        let index: Int
        let address: String
    }

    struct Suggestion: Decodable {
        let index: Int
        let peer: String
        let verified: Bool
    }

    struct Event: Decodable {
        let time: Double
        let action, peer, url, reason: String
        let count: Int

        var title: String {
            switch action {
            case "announced": return "Announce succeeded"
            case "failed": return "Announce failed"
            case "rejected" where count == 0: return "Message rejected"
            case "accepted", "rejected", "sent", "received":
                return "\(count) URL\(count == 1 ? "" : "s") \(action)"
            default: return "Tracker exchange"
            }
        }

        // Rejections carry only an engine-defined explanation. Never display
        // rejected input, including in accessibility labels and tooltips.
        var detail: String {
            var fields = [TrackerExchangeReport.endpoint(peer)]
            if ["accepted", "announced", "failed"].contains(action),
               let origin = TrackerExchangeReport.origin(url) {
                fields.append(origin)
            }
            if !reason.contains("://") && !reason.contains("?") && !reason.contains("@") {
                fields.append(reason)
            }
            return fields.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    // Keep host and port only, even in help text and accessibility labels.
    // The tracker editor is the only control that needs the full URL.
    static func origin(_ text: String) -> String? {
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https", "udp", "ws", "wss"].contains(scheme), let host = parts.host, !host.isEmpty else { return nil }
        var result = URLComponents()
        result.scheme = scheme
        result.host = host
        result.port = parts.port
        return result.string
    }

    static func decode(_ text: String, torrent: Int) -> Self? {
        guard !text.isEmpty,
              let value = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              value.torrentId == torrent else { return nil }
        return value
    }

    static func endpoint(_ text: String) -> String {
        guard let separator = text.lastIndex(of: ":"),
              let port = UInt16(text[text.index(after: separator)...]), port > 0 else { return "" }
        let host = text[..<separator]
        if host.first == "[", host.last == "]" {
            let address = String(host.dropFirst().dropLast())
            return !address.contains("%") && IPv6Address(address) != nil ? text : ""
        }
        return IPv4Address(String(host)) != nil ? text : ""
    }

    var hasMessages: Bool { messagesSent > 0 || messagesReceived > 0 }
    var rejections: [Event] { recent.filter { $0.action == "rejected" } }

    func suggestion(at index: Int, source: String) -> Suggestion? {
        guard source == "Peer Exchange" else { return nil }
        return suggestions.first { $0.index == index }
    }

    func observation(at index: Int) -> String? {
        guard let address = observations?.first(where: { $0.index == index })?.address,
              !address.contains("%"), !address.contains("\0"),
              IPv4Address(address) != nil || IPv6Address(address) != nil else { return nil }
        return address
    }
}

private struct ExchangeHistory: View {
    let report: TrackerExchangeReport
    @LibraryState private var rejectedOnly = false

    var body: some View {
        let rejected = report.rejections
        let events = rejectedOnly ? rejected : report.recent
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Picker("Recent tracker exchanges", selection: $rejectedOnly) {
                Text("All (\(report.recent.count))").tag(false)
                Text("Rejected (\(rejected.count))").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            if events.isEmpty {
                Text(rejectedOnly ? "No recent rejections." : "No tracker exchange messages yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(events.indices, id: \.self) { index in
                let event = events[index]
                let detail = event.detail
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(Date(timeIntervalSince1970: event.time).formatted(date: .omitted, time: .standard))
                        .monospacedDigit().foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.title).fontWeight(.medium)
                        if !detail.isEmpty {
                            Text(detail).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct ExchangeSummary: View {
    let report: TrackerExchangeReport
    let isPrivate, isDark: Bool
    var compact = false
    @LibraryState private var showHistory = false
    @LibraryState private var expanded: Bool?

    private var status: String {
        if isPrivate { return "Private torrent" }
        if !report.enabled { return "Off" }
        if !report.available { return "Unavailable" }
        return report.hasMessages ? "On" : "No messages yet"
    }

    private var disclosure: Binding<Bool> {
        Binding(get: { showHistory || (expanded ?? !compact) }, set: { value in
            expanded = value
            if !value { showHistory = false }
        })
    }

    private var title: some View {
        HStack(spacing: 8) {
            Text("Tracker Exchange").font(.headline)
                .help("TEX lets peers share eligible tracker URLs. A peer can advertise support before any messages are exchanged.")
            Text(status).foregroundStyle(.secondary)
        }
    }

    private func metric(_ label: String, _ count: Int, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Text(label).foregroundStyle(.secondary)
            Text(count, format: .number).fontWeight(.semibold).foregroundStyle(color)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tracker URLs \(label.lowercased())")
        .accessibilityValue(Text(count, format: .number))
    }

    private var statistics: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 16) {
                Text("URLs").fontWeight(.medium).accessibilityHidden(true)
                metric("Sent", report.urlsSent, .primary)
                metric("Received", report.urlsReceived, .primary)
                metric("Accepted", report.urlsAccepted, transferLabelColor("working", isDark))
                metric("Rejected", report.urlsRejected,
                       report.urlsRejected > 0 ? transferLabelColor("updating", isDark) : .primary)
            }
            .font(.body)
            let peers = Text("Peers  \(report.advertisedPeers) advertised · \(report.negotiatedPeers) negotiated")
            let messages = Text("Messages  \(report.messagesSent) sent · \(report.messagesReceived) received")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { peers; messages }.fixedSize()
                VStack(alignment: .leading, spacing: 4) { peers; messages }
            }
            Text("Successful announces  \(report.successfulUrls) of \(report.activeUrls) suggested trackers · \(report.shareableUrls) shareable URLs")
            if report.invalidMessages > 0 {
                Text("Malformed messages  \(report.invalidMessages)")
            }
            if report.lastActivity > 0 {
                let date = Date(timeIntervalSince1970: report.lastActivity)
                let peer = TrackerExchangeReport.endpoint(report.lastPeer)
                let stamp = date.formatted(date: .omitted, time: .standard)
                Text("Last activity  \(stamp)\(peer.isEmpty ? "" : " · \(peer)")")
                    .help(date.formatted(date: .abbreviated, time: .standard))
            }
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !isPrivate && (report.enabled || report.hasMessages || !report.recent.isEmpty) {
                DisclosureGroup(isExpanded: disclosure) {
                    VStack(alignment: .leading, spacing: 8) {
                        statistics
                        if showHistory { ExchangeHistory(report: report) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                } label: {
                    HStack {
                        title
                        Spacer(minLength: 4)
                        if !disclosure.wrappedValue {
                            ViewThatFits(in: .horizontal) {
                                Text("\(report.urlsAccepted) accepted · \(report.urlsRejected) rejected")
                                    .foregroundStyle(.secondary).fixedSize()
                                EmptyView()
                            }
                        }
                        Button(showHistory ? "Hide History" : "History", systemImage: "clock.arrow.circlepath") {
                            expanded = true
                            showHistory.toggle()
                        }
                        .buttonStyle(.borderless)
                        .help("Recent tracker suggestions, rejections and announce results")
                        .accessibilityValue(showHistory ? "Expanded" : "Collapsed")
                    }
                }
            } else {
                title
            }
        }
        .font(.callout)
        .padding(.vertical, 9).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep source and status in the same position for every tracker. At small
/// widths, move the swarm counts below the host instead of clipping the URL.
private struct TrackerColumns: View {
    let tracker: TrackerInfo?
    let count: Int
    let compact: Bool
    let isDark: Bool
    var contributor = ""
    var announced = false

    private var hasSwarm: Bool {
        tracker?.status == "working" || tracker?.status == "updating"
    }

    private func number(_ value: Int?) -> String {
        guard hasSwarm, let value, value >= 0 else { return "—" }
        return value.formatted()
    }

    private func statistic(_ label: String, _ value: Int?, width: CGFloat) -> some View {
        Text(tracker == nil ? label : number(value))
            .frame(width: width, alignment: .trailing)
            .monospacedDigit()
            .accessibilityLabel(tracker == nil ? label : "\(label), \(number(value))")
    }

    private func identity(_ row: TrackerInfo) -> some View {
        let origin = TrackerExchangeReport.origin(row.url) ?? "Tracker address unavailable"
        return VStack(alignment: .leading, spacing: 3) {
            Text(origin).font(.body).lineLimit(1).truncationMode(.middle)
                .help(row.webTorrentHint.map { origin + "\n" + $0 } ?? origin)
                .accessibilityHint(row.webTorrentHint ?? "")
            if compact && hasSwarm {
                let swarm = "Seeds \(number(row.seeders)) · Downloaders \(number(row.leechers))"
                let completed = "Completed \(number(row.completed))"
                ViewThatFits(in: .horizontal) {
                    Text("\(swarm) · \(completed)").fixedSize()
                    VStack(alignment: .leading, spacing: 2) { Text(swarm); Text(completed) }
                }
                .foregroundStyle(.secondary).monospacedDigit()
            }
            if row.hasProblem {
                Text(row.errorText).foregroundStyle(transferLabelColor(row.status == "error" ? "error" : "updating", isDark))
                    .fixedSize(horizontal: false, vertical: true)
            } else if !compact && row.status != "disabled" && !row.nextAnnounce.isEmpty {
                Text("Next announce \(row.nextAnnounce)").foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private func source(_ row: TrackerInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.source.isEmpty ? "—" : row.source)
                .accessibilityLabel("Source, \(row.source.isEmpty ? "Unknown" : row.source)")
            if row.source == "Peer Exchange" {
                if !contributor.isEmpty {
                    Text(contributor).fontDesign(.monospaced).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help("Suggested by \(contributor)")
                        .accessibilityLabel("Suggested by \(contributor)")
                }
                if announced {
                    Label("Announced", systemImage: "checkmark.circle")
                        .foregroundStyle(transferLabelColor("working", isDark))
                        .help("An announce to this tracker succeeded during this session.")
                }
            }
        }
    }

    private func status(_ row: TrackerInfo) -> some View {
        let symbol = switch row.status {
        case "working": "checkmark.circle.fill"
        case "updating": "arrow.clockwise"
        case "error": "exclamationmark.triangle.fill"
        case "disabled": "minus.circle"
        default: "clock"
        }
        return Label(row.status.isEmpty ? "Unknown" : row.status.capitalized, systemImage: symbol)
            .foregroundStyle(transferLabelColor(row.status, isDark))
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Group {
                if let tracker { identity(tracker) }
                else { Text("Trackers (\(count))") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if let tracker { source(tracker) }
                else { Text("Source") }
            }
            .frame(width: compact ? 118 : 142, alignment: .leading)
            if !compact {
                statistic("Seeds", tracker?.seeders, width: 54)
                statistic("Downloaders", tracker?.leechers, width: 82)
                statistic("Completed", tracker?.completed, width: 76)
            }
            Group {
                if let tracker { status(tracker) }
                else { Text("Status") }
            }
            .frame(width: 86, alignment: .leading)
        }
        .font(tracker == nil ? .callout.weight(.medium) : .callout)
    }
}

private struct TrackerDetailRow: View {
    let tracker: TrackerInfo
    let suggestion: TrackerExchangeReport.Suggestion?
    let observation: String?
    let isDark, compact: Bool

    private var columns: some View {
        TrackerColumns(tracker: tracker, count: 0, compact: compact, isDark: isDark,
                       contributor: TrackerExchangeReport.endpoint(suggestion?.peer ?? ""),
                       announced: suggestion?.verified == true)
    }

    @ViewBuilder private var content: some View {
        let announce = tracker.announceTiming
        let scrape = tracker.scrapeTiming
        if announce.isEmpty && scrape.isEmpty {
            columns.padding(.leading, 12).padding(.trailing, 4)
        } else {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 3) {
                    if !announce.isEmpty { Text(announce) }
                    if !scrape.isEmpty { Text(scrape) }
                }
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            } label: {
                columns
            }
        }
    }

    var body: some View {
        Group {
            if let observation {
                content.help("This tracker last saw your connection from \(observation) (BEP 24).")
            } else { content }
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
    }
}

struct TorrentTrackerList: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let torrent: Int
    let trackers: [TrackerInfo]
    let reportJSON: String
    let isPrivate, noTrackers: Bool
    let emptyNotice: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.torrent == rhs.torrent && lhs.isDark == rhs.isDark &&
            lhs.isPrivate == rhs.isPrivate && lhs.noTrackers == rhs.noTrackers &&
            lhs.reportJSON == rhs.reportJSON && lhs.emptyNotice == rhs.emptyNotice &&
            LibraryIndex.sharesStorage(lhs.trackers, rhs.trackers)
    }

    private func rows(_ report: TrackerExchangeReport?, compact: Bool) -> some View {
        Section {
            // Different trackers can share a redacted origin. Keep the
            // bridge's original row indices for the TEX and BEP 24 hints.
            ForEach(trackers.indices, id: \.self) { index in
                let tracker = trackers[index]
                TrackerDetailRow(tracker: tracker,
                    suggestion: report?.suggestion(at: index, source: tracker.source),
                    observation: report?.observation(at: index), isDark: isDark, compact: compact)
                Divider()
            }
        } header: {
            VStack(spacing: 0) {
                Divider()
                TrackerColumns(tracker: nil, count: trackers.count, compact: compact, isDark: isDark)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 24).padding(.trailing, 16).padding(.vertical, 5)
                Divider()
            }
            .background(.background)
        }
    }

    var body: some View {
        let report = TrackerExchangeReport.decode(reportJSON, torrent: torrent)
        GeometryReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if let report {
                        ExchangeSummary(report: report, isPrivate: isPrivate, isDark: isDark,
                                        compact: proxy.size.height < 330)
                    }
                    if trackers.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.title).accessibilityHidden(true)
                            Text(noTrackers ? "No Trackers" : "Tracker Information")
                                .font(.headline)
                            Text(emptyNotice).font(.callout).multilineTextAlignment(.center)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                    } else {
                        rows(report, compact: proxy.size.width < 750)
                    }
                }
            }
            .id(torrent)
        }
    }
}
