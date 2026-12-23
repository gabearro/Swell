import SwiftUI

/// The controls edit the same draft as the other tabs. Only the Settings
/// sheet's Save action commits it and decides whether to reconnect.
struct ProtocolSettings: View {
    @ObservedObject var store: GUIStore

    private enum Group: String, CaseIterable {
        case peers = "Peers and transport"
        case discovery = "Distributed hash table"
        case trackers = "Trackers"
        case mirrors = "Web seeds"
        case sharing = "Sharing"
        case requests = "Requests and verification"
    }

    var body: some View {
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                HStack {
                    Text("BitTorrent defaults").font(.headline)
                    Spacer()
                    Menu("Jump to section") {
                        ForEach(Group.allCases, id: \.self) { group in
                            Button(group.rawValue) { reader.scrollTo(group, anchor: .top) }
                        }
                    }
                    .controlSize(.small).fixedSize()
                    .accessibilityLabel("Jump to a BitTorrent section")
                }
                .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 8)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        note("Saving protocol changes reconnects active transfers. Individual torrent settings can override defaults. Private torrents and network routes may restrict these features.")
                        peers
                        discovery
                        trackers
                        mirrors
                        sharing
                        requests
                    }
                    .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 18)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func section<Content: View>(_ group: Group, footer: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(group.rawValue.uppercased())
                .font(.system(size: 10, weight: .bold)).tracking(0.8).foregroundStyle(.secondary)
                .accessibilityLabel(group.rawValue).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0, content: content)
                .padding(.horizontal, 13)
                .background(.quaternary.opacity(0.38), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.18), lineWidth: 0.5))
            if let footer { note(footer) }
        }
        .id(group)
    }

    private func option(_ title: String, bep: Int? = nil, _ detail: String,
                        _ value: Binding<Bool>, enabled: Bool = true) -> some View {
        // With a parent switch off, show the feature as inactive without
        // erasing the choice that will take effect when the parent returns.
        Toggle(isOn: enabled ? value : .constant(false)) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(title).font(.system(size: 12, weight: .medium))
                    if let bep {
                        Text("BEP \(bep)").font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary).fixedSize()
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                note(detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 10)
        }
        .toggleStyle(.switch).controlSize(.small).disabled(!enabled)
        .padding(.vertical, 9)
        .accessibilityLabel(title + (bep.map { ", BEP \($0)" } ?? ""))
        .accessibilityHint(detail)
    }

    private var peers: some View {
        section(.peers) {
            option("Peer exchange (PEX)", bep: 11,
                   "Share peer addresses with connected peers.", $store.state.pexEnabled)
            Divider()
            option("Local service discovery (LSD)", bep: 14,
                   "Find nearby peers sharing the same public torrent. Proxies and network bindings disable multicast discovery.",
                   $store.state.lsdEnabled)
            Divider()
            option("Magnet peer hints", bep: 9,
                   "Try peer addresses listed in a magnet link’s x.pe fields.", $store.state.magnetPeersEnabled)
            Divider()
            option("uTP", bep: 29,
                   "Use UDP for peer connections alongside TCP.", $store.state.utpEnabled)
            Divider()
            option("Hole punching", bep: 55,
                   store.state.utpEnabled ? store.state.holepunchNotice : "Enable uTP to connect through peer introductions.",
                   $store.state.holepunchEnabled, enabled: store.state.utpEnabled)
        }
    }

    private var discovery: some View {
        section(.discovery, footer: "For read-only DHT (BEP 43), open Network → Connections → Peers. Read-only mode ignores incoming requests.") {
            option("DHT", bep: 5,
                   "Find peers for public torrents without a tracker.", $store.state.dhtEnabled)
            Divider()
            option("DHT scrape", bep: 33,
                   "Estimate how many peers and seeds are in a swarm.", $store.state.dhtScrapeEnabled,
                   enabled: store.state.dhtEnabled)
            Divider()
            option("DHT data items", bep: 44,
                   "Support storage and retrieval of small data items on the DHT.", $store.state.dhtItemsEnabled,
                   enabled: store.state.dhtEnabled)
            Divider()
            option("Reply to sample requests", bep: 51,
                   "Answer requests for a sample of info hashes. Local indexing is a separate choice in Search.",
                   $store.state.dhtSampleRepliesEnabled, enabled: store.state.dhtEnabled)
        }
    }

    private var trackers: some View {
        section(.trackers) {
            option("Tracker scrape", bep: 48,
                   "Ask trackers for swarm statistics between announces.", $store.state.trackerScrapeEnabled)
            Divider()
            option("External IP hints", bep: 24,
                   "Use the external IP address reported by a tracker.", $store.state.trackerIpHintsEnabled)
            Divider()
            option("UDP tracker URL data", bep: 41,
                   "Send the tracker’s path and query with UDP announces. Turning this off skips trackers that need those details.",
                   $store.state.trackerUrlDataEnabled)
            Divider()
            option("Tracker exchange (TEX)", bep: 28,
                   "Exchange tracker addresses with peers on verified public torrents. Unavailable through a proxy.",
                   $store.state.trackerExchangeDefault)
        }
    }

    private var mirrors: some View {
        let enabled = store.state.webSeedEnabled
        let needsSource = enabled && !store.state.httpSeedsEnabled && !store.state.urlSeedsEnabled
        return section(.mirrors, footer: needsSource ? "Choose HTTP seeds or URL seeds to download from mirrors." : nil) {
            option("Web seeds", "Download pieces from web mirrors when available.", $store.state.webSeedEnabled)
            Divider()
            option("HTTP seeds", bep: 17,
                   "Request pieces from a web server’s torrent script.", $store.state.httpSeedsEnabled, enabled: enabled)
            Divider()
            option("URL seeds", bep: 19,
                   "Fetch file ranges directly from a web mirror.", $store.state.urlSeedsEnabled, enabled: enabled)
        }
    }

    private var sharing: some View {
        section(.sharing) {
            option("Initial seeding (super-seeding)", bep: 16,
                   "Offer one piece per peer until another peer has a copy. A lone downloader may stall.",
                   $store.state.superSeedingDefault)
            Divider()
            option("Share mode",
                   "Download one in-demand piece at a time to share it. The torrent may stay incomplete.",
                   $store.state.shareModeDefault)
            Divider()
            shareTarget
        }
    }

    private var shareTarget: some View {
        let number = Int(store.state.shareTargetDefault.trimmingCharacters(in: .whitespaces))
        let valid = (2...10000).contains(number ?? 0)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Target upload ratio").font(.system(size: 12, weight: .medium))
                if valid {
                    note("Share mode uses a whole number from 2 to 10,000.")
                } else {
                    Label("Enter a whole number from 2 to 10,000.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).font(.system(size: 11))
                }
            }
            Spacer(minLength: 0)
            TextField("3", text: $store.state.shareTargetDefault)
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                .monospacedDigit().frame(width: 74).accessibilityLabel("Share mode target upload ratio")
                .accessibilityHint("Enter a whole number from 2 to 10,000.")
        }
        .padding(.vertical, 9)
    }

    private var requests: some View {
        section(.requests) {
            option("Block racing",
                   "Ask another peer for a slow block. This can use extra bandwidth.", $store.state.blockRacingEnabled)
            Divider()
            option("Optimistic verification",
                   "Check pieces in the background when peers agree. Each piece still needs a full hash check and a successful disk write.",
                   $store.state.optimisticVerificationEnabled)
        }
    }
}
