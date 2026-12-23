import SwiftUI

/// A snapshot from the last explicit check, independent of automatic mapping.
struct RouterMappings: View, Equatable {
    let payload: String

    private struct Snapshot: Decodable {
        let local, notice: String
        let entries: [Entry]
    }

    private struct Entry: Decodable {
        let client, description, remote, `protocol`: String
        let externalPort, internalPort, leaseSeconds: Int
        let enabled: Bool

        var lease: String {
            switch leaseSeconds {
            case ..<0: return "Lease unknown"
            case 0: return "Permanent"
            default: return "Lease " + Duration.seconds(leaseSeconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
            }
        }
    }

    private func row(_ item: Entry, local: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.protocol).fontWeight(.semibold)
                Text("\(String(item.externalPort)) → \(item.client):\(String(item.internalPort))")
                    .fontDesign(.monospaced)
                if item.client == local { Text("This Mac").foregroundStyle(Color.accentColor) }
                if !item.enabled { Text("Disabled").foregroundStyle(.secondary) }
            }
            if !item.description.isEmpty { Text(verbatim: item.description) }
            Text(item.remote.isEmpty ? item.lease : "\(item.lease) · From \(item.remote)")
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(payload.utf8)) {
                if !snapshot.entries.isEmpty {
                    Text("UPnP port mappings (\(snapshot.entries.count))").fontWeight(.semibold)
                    Text("External port → Local address and port").foregroundStyle(.secondary)
                    ForEach(snapshot.entries.indices, id: \.self) { i in
                        Divider()
                        row(snapshot.entries[i], local: snapshot.local)
                    }
                } else if snapshot.notice.isEmpty {
                    Text("The router reported no UPnP port mappings.")
                }
                if !snapshot.notice.isEmpty {
                    Text(snapshot.entries.isEmpty ? "UPnP mapping list unavailable" : "Partial UPnP mapping list")
                        .fontWeight(.semibold)
                    Text(verbatim: snapshot.notice).foregroundStyle(.secondary)
                }
                Text("Manual forwarding rules and mappings from other protocols may be missing. Check again to refresh.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Couldn’t read the router’s mapping list.")
            }
        }
        .font(.system(size: 11))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}
