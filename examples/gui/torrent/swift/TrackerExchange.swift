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
               let parts = URLComponents(string: url), let scheme = parts.scheme,
               ["http", "https", "udp"].contains(scheme), let host = parts.host {
                var origin = URLComponents()
                origin.scheme = scheme
                origin.host = host
                origin.port = parts.port
                if let clean = origin.string { fields.append(clean) }
            }
            if !reason.contains("://") && !reason.contains("?") && !reason.contains("@") {
                fields.append(reason)
            }
            return fields.filter { !$0.isEmpty }.joined(separator: " · ")
        }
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
}

struct TrackerSource: View {
    let source, contributor: String
    let announced, compact: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(source.isEmpty ? "—" : source)
                .fontWeight(.medium)
                .accessibilityLabel("Source, \(source.isEmpty ? "Unknown" : source)")
            if source == "Peer Exchange" {
                if !contributor.isEmpty {
                    Text(contributor).fontDesign(.monospaced)
                        .lineLimit(1).truncationMode(.middle)
                        .help("Suggested by \(contributor)")
                        .accessibilityLabel("Suggested by \(contributor)")
                }
                if announced {
                    Label("Announced", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(transferLabelColor("working", colorScheme == .dark))
                        .help("An announce to this tracker succeeded during this session.")
                }
            }
        }
        .font(.system(size: compact ? 10 : 11))
        .foregroundStyle(.secondary)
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
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(Date(timeIntervalSince1970: event.time).formatted(date: .omitted, time: .standard))
                        .monospacedDigit().foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.title).fontWeight(.medium)
                        if !event.detail.isEmpty {
                            Text(event.detail).foregroundStyle(.secondary)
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
    @LibraryState private var showHistory = false

    private var status: String {
        if isPrivate { return "Private torrent" }
        if !report.enabled { return "Off" }
        if !report.available { return "Unavailable" }
        return report.hasMessages ? "On" : "No messages yet"
    }

    private func metric(_ label: String, _ count: Int, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
            Text(count, format: .number)
                .font(.system(size: 15, weight: .semibold)).monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tracker URLs \(label.lowercased())")
        .accessibilityValue(String(count))
    }

    private var statistics: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("URLs").fontWeight(.medium).accessibilityHidden(true)
                metric("Sent", report.urlsSent, .primary)
                metric("Received", report.urlsReceived, .primary)
                metric("Accepted", report.urlsAccepted, transferLabelColor("working", isDark))
                metric("Rejected", report.urlsRejected,
                       report.urlsRejected > 0 ? transferLabelColor("updating", isDark) : .primary)
            }
            .padding(.vertical, 3)
            let peers = Text("Peers  \(report.advertisedPeers) advertised · \(report.negotiatedPeers) negotiated")
            let messages = Text("Messages  \(report.messagesSent) sent · \(report.messagesReceived) received")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { peers; messages }.fixedSize()
                VStack(alignment: .leading, spacing: 4) { peers; messages }
            }
            Text("\(report.successfulUrls) of \(report.activeUrls) peer-suggested trackers announced successfully · \(report.shareableUrls) shareable URLs")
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
        .foregroundStyle(transferSecondaryColor(isDark))
    }

    var body: some View {
        let showDetails = !isPrivate && (report.enabled || report.hasMessages || !report.recent.isEmpty)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Tracker Exchange", systemImage: "arrow.left.arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .help("TEX lets peers share eligible tracker URLs. A peer can advertise support before any messages are exchanged.")
                Text(status).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if showDetails {
                    Button(showHistory ? "Hide history" : "History", systemImage: "clock.arrow.circlepath") {
                        showHistory.toggle()
                    }
                    .controlSize(.small)
                    .help("Recent tracker suggestions, rejections and announce results")
                    .accessibilityValue(showHistory ? "Expanded" : "Collapsed")
                }
            }
            if showDetails {
                statistics
                if showHistory { ExchangeHistory(report: report) }
            }
        }
        .font(.system(size: 11))
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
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
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Text("TRACKERS (\(trackers.count))")
                Spacer(minLength: 0)
                if !compact { Text("SOURCE").frame(width: 116, alignment: .leading) }
                Text("STATUS").frame(width: 80, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .tracking(0.6)
            .padding(.horizontal, 14)
            LazyVStack(spacing: 0) {
                // Paths and credentials are omitted. Several rows can share an origin.
                ForEach(trackers.indices, id: \.self) { index in
                    let tracker = trackers[index]
                    let hint = report?.suggestion(at: index, source: tracker.source)
                    Component_TrackerRow(store: store, tracker: tracker, isDark: isDark, compact: compact,
                                         contributor: TrackerExchangeReport.endpoint(hint?.peer ?? ""),
                                         announced: hint?.verified == true)
                    if index != trackers.indices.last { Divider().padding(.horizontal, 14) }
                }
            }
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    var body: some View {
        let report = TrackerExchangeReport.decode(reportJSON, torrent: torrent)
        GeometryReader { proxy in
            let compact = proxy.size.width < 540
            ScrollView {
                VStack(spacing: 16) {
                    if let report {
                        ExchangeSummary(report: report, isPrivate: isPrivate, isDark: isDark)
                    }
                    if trackers.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 24, weight: .light)).accessibilityHidden(true)
                            Text(noTrackers ? "No Trackers" : "Tracker Information")
                                .font(.headline)
                            Text(emptyNotice).font(.callout).multilineTextAlignment(.center)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 28)
                        .frame(maxWidth: .infinity)
                    } else {
                        rows(report, compact: compact)
                    }
                }
                .padding(compact ? 12 : 18)
            }
            .id(torrent)
        }
    }
}
