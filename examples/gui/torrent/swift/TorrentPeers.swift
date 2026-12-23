import SwiftUI

/// Keep the connection identity and capability indicators independent of
/// changing byte counters. Only the visible rows perform rate formatting.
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

    // Keep the action on a stable connection snapshot. A per-row closure
    // capturing the list would change with every peer's rate sample.
    private struct Indicators: View {
        let store: GUIStore
        let isDark: Bool
        let flags: String
        let target: PeerTarget
        let inspector: Binding<PeerTarget?>

        var body: some View {
            HStack(spacing: 8) {
                Component_PeerIndicators(store: store, flags: flags, isDark: isDark)
                Button("Connection details", systemImage: "info.circle") { inspector.wrappedValue = target }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(transferSecondaryColor(isDark))
                    .help("Client and connection details")
            }
        }
    }

    private struct Row: View {
        let store: GUIStore
        let isDark: Bool
        let peer: PeerInfo
        let compact: Bool
        let torrent: Int
        let inspector: Binding<PeerTarget?>

        private var identity: some View {
            Component_PeerIdentity(store: store, remoteAddress: peer.address, remoteTransport: peer.transport,
                                   remoteClient: peer.client, remoteSource: peer.sourceLabel, isDark: isDark)
        }

        private var rates: some View {
            Component_PeerRates(store: store, remoteDownloadRate: peer.downloadRate,
                                remoteUploadRate: peer.uploadRate, remoteProgress: peer.progress, isDark: isDark)
                .lineLimit(1)
        }

        private var indicators: some View {
            Indicators(store: store, isDark: isDark, flags: peer.flags,
                       target: PeerTarget(peer, torrent: torrent), inspector: inspector)
        }

        var body: some View {
            VStack(spacing: 0) {
                Group {
                    if compact {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) { identity; Spacer(minLength: 0); indicators }
                            rates
                        }
                    } else {
                        HStack(spacing: 6) { identity; Spacer(minLength: 0); rates; indicators }
                    }
                }
                .padding(.vertical, 8)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(peer.accessibilityTitle)
                .accessibilityValue(peer.accessibilityStatus)
                .accessibilityAction(named: "Connection details") {
                    inspector.wrappedValue = PeerTarget(peer, torrent: torrent)
                }
                .help(peer.flagsTooltip)
                Divider()
            }
            .padding(.horizontal, 14)
        }
    }

    private var populated: some View {
        var ipv4 = 0, ipv6 = 0, active = 0
        for peer in peers {
            if peer.holepunched { active += 1 }
            if peer.inbound {
                if peer.usesIPv6 { ipv6 += 1 } else { ipv4 += 1 }
            }
        }
        return VStack(spacing: 0) {
            GeometryReader { proxy in
                let compact = proxy.size.width < 682
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(peers, id: \.address) { peer in
                            Row(store: store, isDark: isDark, peer: peer, compact: compact,
                                torrent: torrent, inspector: $inspector)
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Text("\(peers.count) peer\(peers.count == 1 ? "" : "s") connected")
                    .foregroundStyle(transferSecondaryColor(isDark))
                    .fixedSize()
                Text("Incoming · IPv4 \(ipv4)  IPv6 \(ipv6)")
                    .monospacedDigit()
                    .fixedSize()
                    .accessibilityLabel("Incoming connections, IPv4 \(ipv4), IPv6 \(ipv6)")
                    .help("Current connections accepted locally for this torrent, including hole punches accepted here.")
                if active > 0 {
                    Text("Holepunch · \(active)")
                        .fontWeight(.medium)
                        .foregroundStyle(transferLabelColor("checking", isDark))
                        .fixedSize()
                        .help("Peers currently connected through a relay introduction.")
                }
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    Component_PeerLegend(store: store, isDark: isDark).fixedSize()
                    Image(systemName: "info.circle")
                        .help("PEX and TEX indicate advertised peer and tracker exchange support. H means hole punching is supported. Holepunch marks a direct uTP connection. Relayed appears on its TCP introducer only while exchanging file data.")
                }
            }
            .font(.system(size: 10))
            .padding(.vertical, 6)
            .padding(.horizontal, 14)
            .background(isDark ? Color.white.opacity(0.03) : Color.black.opacity(0.02))
        }
    }

    var body: some View {
        // Keep the presentation anchor alive when the last peer drops.
        // The user can still inspect the last sample and copy its address.
        VStack(spacing: 0) {
            if peers.isEmpty { Component_EmptyPeers(store: store, isDark: isDark, notice: emptyNotice) }
            else { populated }
        }
        .sheet(item: $inspector) { PeerInspector(store: store, peer: $0) }
        .onChange(of: torrent) { inspector = nil }
    }
}
