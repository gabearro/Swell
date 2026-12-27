import Foundation
import SwiftUI

/// One local snapshot. Keep tracker estimates and observations separate,
/// including when a transfer has not yet received its first bitfield.
struct SeedReport: Decodable, Equatable {
    let id: Int
    let sampled, detailed, accepting, diskPressure, writerPressure: Bool
    let connected, incoming, connecting, maxPeers, knownPeers, observedCopies: Int
    let interested, waiting, granted, pending, paced, diskReads, slotLimit: Int
    let uploadLimit: Double
    let active, recent, scarce, contribution: Int

    static func decode(_ encoded: String) -> Self? {
        guard !encoded.isEmpty, encoded.utf8.count <= 2048,
              let report = try? JSONDecoder().decode(Self.self, from: Data(encoded.utf8)),
              report.sampled, report.uploadLimit.isFinite, report.uploadLimit >= 0,
              report.connected >= 0, report.connecting >= 0, report.maxPeers >= 0,
              report.diskReads >= 0, report.slotLimit >= 0,
              (0...100).contains(report.contribution),
              [report.incoming, report.knownPeers, report.interested, report.granted,
               report.pending, report.active, report.recent].allSatisfy({ (0...report.connected).contains($0) }),
              (0...report.knownPeers).contains(report.observedCopies),
              (0...report.recent).contains(report.scarce),
              (0...report.pending).contains(report.paced),
              (0...report.interested).contains(report.waiting) else { return nil }
        return report
    }

    static func live(_ torrent: Torrent, _ encoded: String) -> Self? {
        guard ["seeding", "downloading", "selected", "idle"].contains(torrent.state),
              torrent.pendingAction.isEmpty, !torrent.openingSource else { return nil }
        guard let report = decode(encoded), report.id == torrent.id else { return nil }
        return report
    }

    static func protecting(_ torrent: Torrent) -> Bool {
        torrent.seedProtected && torrent.protectLastSeed && torrent.state == "seeding"
            && torrent.pendingAction.isEmpty && !torrent.openingSource
    }

    var copies: String { knownPeers == 0 ? "Unknown" : observedCopies.formatted() }

    func utilization(_ bytesPerSecond: Double) -> Double? {
        guard uploadLimit > 0, bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return nil }
        return min(1, bytesPerSecond / uploadLimit)
    }

    var summary: String {
        if connected == 0 { return connecting > 0 ? "Connecting…" : "No peers" }
        if active > 0 || waiting > 0 { return "\(active) active · \(waiting) waiting" }
        if pending > 0 { return "\(pending) pending" }
        return interested > 0 ? "\(interested) interested" : "No requests"
    }

    var advice: String {
        if connected == 0 {
            if maxPeers == 0 {
                return "No connection slots are available. Pause another transfer or review the peer limit."
            }
            if connecting > 0 { return "Waiting for connections. Check the Peers tab if attempts keep failing." }
            if !accepting {
                return "Incoming connections are unavailable. Review the proxy and incoming connection settings, or check Trackers for outgoing contacts."
            }
            return "No connected peers. Check Trackers for errors and review incoming connections in Settings."
        }
        if paced > 0 {
            return "Uploads are waiting for bandwidth. Check this transfer’s upload limit and the active bandwidth profile."
        }
        if writerPressure {
            return "The upload queue is nearly full. Check the Peers tab for slow receivers before increasing the number of transfers."
        }
        if diskPressure {
            return "Uploads are waiting for a disk read. Pause other work on this drive if the delay persists."
        }
        if waiting > 0 && granted >= slotLimit {
            return "All upload slots are in use. Swell rotates a slot so waiting peers get a turn."
        }
        if pending > 0 && active == 0 {
            return "Requested blocks are queued. Check disk activity and peer speeds if uploads stay idle."
        }
        if active > 0 { return "Peers received data in the latest sample." }
        if interested == 0 {
            return "No connected peer is asking for data. Keep this transfer available for new downloaders."
        }
        if waiting == interested { return "Interested peers are waiting for an upload slot." }
        return "Peers have shown interest. They decide which blocks to request and when."
    }
}

struct SeedDetails: View {
    let torrent: Torrent
    let report: SeedReport?

    private func row(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(detail).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func total(_ label: String, _ bytes: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).foregroundStyle(.secondary).font(.caption)
            Text(formatBytes(bytes)).monospacedDigit().textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func demand(_ sample: SeedReport) -> some View {
        Text(sample.advice).fixedSize(horizontal: false, vertical: true)
        row("Interested peers", sample.interested.formatted())
        row("Active receivers", sample.active.formatted())
            .help("Peers we sent a complete block to in the latest sample.")
        row("Waiting (choked)", sample.waiting.formatted())
            .help("Interested peers we are choking. They can still request allowed-fast pieces.")
        row("Upload slots", "\(sample.granted) of \(sample.slotLimit) granted")
            .help("A grant lets a peer request blocks. Some slots may be offered before the peer sends a request.")
        if sample.detailed {
            row("Peers with requests", sample.pending.formatted())
            row("Upload reads", "\(sample.diskReads) pending" + (sample.diskPressure ? " · delayed" : ""))
            if sample.paced > 0 { row("Waiting for bandwidth", sample.paced.formatted()) }
        } else {
            note("This engine excludes reconnected peers from copy counts. Per-block diagnostics are unavailable.")
        }
        row("Upload rate", formatRate(torrent.uploadRate))
        row("Effective speed limit", sample.uploadLimit > 0 ? formatRate(sample.uploadLimit) : "Unlimited")
            .help("The lower of the shared and per-transfer upload limits. Other transfers may share this bandwidth.")
        if let share = sample.utilization(torrent.uploadRate) {
            ProgressView(value: share, total: 1) {
                Text("Upload limit used").font(.caption)
            } currentValueLabel: {
                Text(formatPercent(share)).font(.caption).monospacedDigit()
            }
            .accessibilityValue(formatPercent(share))
        }
        row("Connections", "\(sample.connected) of \(sample.maxPeers) · \(sample.incoming) incoming")
        if !sample.accepting { note("Incoming connections are disabled or unavailable.") }
    }

    @ViewBuilder private func contribution(_ sample: SeedReport) -> some View {
        row("Other full copies", sample.copies)
        note("\(sample.knownPeers) of \(sample.connected) connections reported availability. Each peer ID advertising every piece counts once. The wider swarm may differ.")
        if sample.detailed && sample.recent == 0 && sample.interested == 0
            && sample.pending == 0 && sample.active == 0 {
            row("Contribution estimate", "No recent demand")
        } else if sample.detailed {
            row("Contribution estimate", "\(sample.contribution) / 100")
            row("Peers served in 10 s", sample.recent.formatted())
            row("Peers sent scarce blocks", sample.scarce.formatted())
            note("Serving interested peers earns up to 60 points. Up to 40 more reflect how often their latest block came from a piece advertised by at most one connected peer.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                total("Today", torrent.uploadedToday)
                Spacer(minLength: 0)
                total("This week", torrent.uploadedWeek)
                Spacer(minLength: 0)
                total("Lifetime", torrent.uploaded)
            }
            .help("Uploaded data for this transfer. The local day starts at midnight and the week starts on Monday.")
            if let report {
                Divider()
                demand(report)
                Divider()
                contribution(report)
            } else {
                note("Live demand and copy counts appear while the transfer is running.")
            }
            if torrent.seedHealthyCopies > 0 {
                row("Healthy swarm goal", "\(torrent.seedHealthyCopies) other full \(torrent.seedHealthyCopies == 1 ? "copy" : "copies")")
            }
            if SeedReport.protecting(torrent) {
                Label("Last-seed protection is keeping this transfer available.", systemImage: "shield")
                    .fixedSize(horizontal: false, vertical: true)
            } else if torrent.protectLastSeed {
                row("Last-seed protection", "On")
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }
}

struct SeedInsightsView: View {
    let torrent: Torrent
    let encoded: String
    @SwiftUI.State private var expanded = false

    var body: some View {
        let report = SeedReport.live(torrent, encoded)
        DisclosureGroup(isExpanded: $expanded) {
            SeedDetails(torrent: torrent, report: report).padding(.top, 8)
        } label: {
            HStack {
                Text("Seeding").fontWeight(.medium)
                Spacer(minLength: 4)
                if SeedReport.protecting(torrent) {
                    Label("Protected", systemImage: "shield")
                } else if let report {
                    Text(report.summary).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .font(.callout)
        }
    }
}
