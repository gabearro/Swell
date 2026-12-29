import SwiftUI

// An endpoint can reconnect while its previous inspector is open. Selection
// and table actions must refer to the same generation as the displayed row.
extension PeerInfo: Identifiable {
    struct ID: Hashable {
        let address: String
        let connection: String
    }
    var id: ID { ID(address: address, connection: connectionID) }

    // Keep both the IPv6 prefix and the endpoint visible in narrow windows.
    // Retain every delimiter so the two lines reproduce the exact address.
    var compactAddress: [String] {
        guard usesIPv6, address.utf8.count > 23 else { return [address] }
        let half = address.count / 2
        let middle = address.index(address.startIndex, offsetBy: half)
        let boundary = address.indices.filter { address[$0] == ":" }.min {
            abs(address.distance(from: $0, to: middle)) < abs(address.distance(from: $1, to: middle))
        }
        let cut = boundary.map { address.index(after: $0) } ?? middle
        let split = max(address.distance(from: address.startIndex, to: cut),
                        address.distance(from: cut, to: address.endIndex)) <= 24 ? cut : middle
        return [String(address[..<split]), String(address[split...])]
    }
}

struct TorrentPeerList: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let peers: [PeerInfo]
    let torrent: Int
    let emptyNotice: String
    @LibraryState private var inspector: PeerTarget?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.torrent == rhs.torrent && lhs.isDark == rhs.isDark &&
            lhs.emptyNotice == rhs.emptyNotice &&
            LibraryIndex.sharesStorage(lhs.peers, rhs.peers)
    }

    var body: some View {
        // Keep the presentation anchor alive when the last peer drops.
        VStack(spacing: 0) {
            if peers.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "person.2").font(.title).accessibilityHidden(true)
                    Text("No Peers").font(.headline)
                    Text(emptyNotice).font(.callout).multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PeerTable(peers: peers, torrent: torrent, inspector: $inspector, defaults: .standard)
                Divider()
                PeerSummary(peers: peers)
            }
        }
        .sheet(item: $inspector) { PeerInspector(store: store, peer: $0).neutralInitialFocus() }
        .onChange(of: torrent) { inspector = nil }
    }
}

private struct PeerSummary: View {
    let peers: [PeerInfo]
    @LibraryState private var showLegend = false

    private var totals: some View {
        var ipv4 = 0, ipv6 = 0, active = 0
        for peer in peers {
            if peer.holepunched { active += 1 }
            if peer.inbound {
                if peer.usesIPv6 { ipv6 += 1 } else { ipv4 += 1 }
            }
        }
        return HStack(spacing: 12) {
            Text("\(peers.count) \(peers.count == 1 ? "peer" : "peers")")
                .fontWeight(.medium)
            Text("Accepted · IPv4 \(ipv4)  IPv6 \(ipv6)")
                .accessibilityLabel("Accepted locally, IPv4 \(ipv4), IPv6 \(ipv6)")
                .help("Connections accepted on this Mac, including uTP peers introduced by a relay.")
            if active > 0 {
                Text("Holepunch · \(active)")
                    .help("Peers currently connected through a relay introduction.")
            }
        }
        .font(.callout).monospacedDigit()
    }

    var body: some View {
        HStack {
            totals
            Spacer(minLength: 4)
            Button("Legend", systemImage: "questionmark.circle") { showLegend.toggle() }
                .buttonStyle(.borderless)
                .help("Peer activity, capabilities and connection sources")
                .popover(isPresented: $showLegend) { legend.neutralInitialFocus() }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    private var legend: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
            GridRow {
                HStack { Image(systemName: "arrow.down.circle.fill"); Image(systemName: "arrow.up.circle.fill") }
                Text("Receiving or sending data. Outlined circles mean choked.")
            }
            GridRow {
                HStack { Image(systemName: "arrow.down"); Image(systemName: "arrow.up") }
                Text("Unchoked with no requests, or an idle upload slot")
            }
            GridRow {
                Image(systemName: "clock")
                Text("Waiting for requested blocks")
            }
            GridRow {
                HStack { Image(systemName: "checkmark.seal.fill"); Image(systemName: "circle.dashed") }
                Text("Seed or incomplete peer")
            }
            GridRow {
                HStack { Image(systemName: "lock.fill"); Image(systemName: "lock.open") }
                Text("Encrypted or unencrypted")
            }
            GridRow { Text("O / H / T"); Text("Upload only, hole punching and uTP support") }
            GridRow { Text("PEX / TEX"); Text("Peer exchange and tracker exchange support") }
            Divider()
            GridRow { Text("Holepunch"); Text("A direct uTP connection established through an introduction.") }
            GridRow { Text("WebRTC"); Text("A WebTorrent connection encrypted with DTLS.") }
        }
        .font(.callout)
        .padding(16).frame(width: 350)
        .fixedSize(horizontal: false, vertical: true)
    }
}
