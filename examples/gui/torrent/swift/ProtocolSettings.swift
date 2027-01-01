import AppKit
import SwiftUI

// Match the bridge's effective choices for older or unrecognized saved values.
// Reading a picker must never change a draft or trigger a reconnect.
enum TorrentBandwidthUnit: String, CaseIterable {
    case kib = "KiB", mib = "MiB", gib = "GiB"

    init(stored: String) { self = Self(rawValue: stored) ?? .kib }
}

enum TorrentPeerEncryption: String, CaseIterable {
    case preferEncrypted = "prefer_encrypted", preferPlaintext = "prefer_plaintext"
    case requireEncrypted = "require_encrypted", forceRC4 = "force_rc4"

    init(stored: String) { self = Self(rawValue: stored.lowercased()) ?? .preferEncrypted }

    var title: String {
        switch self {
        case .preferEncrypted: "Prefer encrypted"
        case .preferPlaintext: "Prefer plaintext"
        case .requireEncrypted: "Require encrypted"
        case .forceRC4: "Force RC4"
        }
    }

    var detail: String {
        switch self {
        case .preferEncrypted: "Try encryption first and accept plaintext as a fallback."
        case .preferPlaintext: "Try plaintext first and accept encryption as a fallback."
        case .requireEncrypted: "Reject peers that refuse encryption."
        case .forceRC4: "Require RC4 stream encryption. This disables WebTorrent."
        }
    }
}

extension GUIState {
    var downloadUnitChoice: TorrentBandwidthUnit {
        get { .init(stored: downloadBandwidthUnit) }
        set { downloadBandwidthUnit = newValue.rawValue }
    }
    var uploadUnitChoice: TorrentBandwidthUnit {
        get { .init(stored: uploadBandwidthUnit) }
        set { uploadBandwidthUnit = newValue.rawValue }
    }
    var encryptionChoice: TorrentPeerEncryption {
        get { .init(stored: encryptionMode) }
        set { encryptionMode = newValue.rawValue }
    }
}

struct TorrentSettings: View {
    let store: GUIStore
    @StateObject private var draft: SettingsDraft
    @SwiftUI.State private var continuation: LibraryWindowDestination?

    init(store: GUIStore) {
        self.store = store
        _draft = StateObject(wrappedValue: SettingsDraft(observing: store))
    }

    private func open(_ destination: LibraryWindowDestination) {
        if draft.changed(store.state) { continuation = destination }
        else { TorrentSettingsWindow.finish(store, then: destination) }
    }

    private var pane: SettingsPane { SettingsPane(rawValue: store.state.settingsTab) ?? .general }

    @ViewBuilder private var content: some View {
        switch pane {
        case .general:
            Form {
                TorrentDesktopSettings(store: store)
                RecordingSettings(store: store)
                SwellUpdateSettings()
                RemoteSettingsSection(store: store)
            }
        case .library:
            LibrarySettings(store: store, open: open)
        case .search: DiscoverySettings(store: store, draft: draft, open: open)
        case .downloads: downloads
        case .bandwidth: bandwidth
        case .seeding: SeedingSettings(store: store, draft: draft)
        case .network: network
        case .nat: PortMappingSettings(store: store, draft: draft)
        case .bitTorrent: ProtocolSettings(store: store, draft: draft)
        }
    }

    private func hint(edits: Set<SettingsPane>) -> String {
        if !edits.isEmpty {
            if pane == .general || pane == .library {
                return "Changes here apply immediately. Save or cancel edits in other panes."
            }
            return edits.contains(pane)
                ? "Unsaved changes" : "Other panes have unsaved changes."
        }
        switch pane {
        case .general, .library: return "Changes apply immediately."
        case .search: return "Save to apply index and search defaults."
        case .seeding: return "Defaults apply to new transfers."
        default: return "Changes apply when you save."
        }
    }

    private func footer(edits: Set<SettingsPane>) -> some View {
        let checking = store.state.checkingFolders
        let changed = !edits.isEmpty
        let message = draft.issue ?? store.state.settingsError
        return HStack(spacing: 12) {
            if checking {
                ProgressView().controlSize(.small)
                Text(store.state.settingsError).foregroundStyle(.secondary)
            } else if !message.isEmpty {
                Label {
                    Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            } else {
                Text(hint(edits: edits))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if changed || checking || (pane != .general && pane != .library) {
                Button("Cancel") { TorrentSettingsWindow.finish(store) }
                    .keyboardShortcut(.cancelAction)
                    .help("Discard pending edits in all marked panes")
                Button("Save") { TorrentSettingsWindow.finish(store, saving: draft) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .help("Save changes in all marked panes (⌘S or ⌘Return)")
                    .disabled(checking || !changed)
            } else {
                Button("Done") { TorrentSettingsWindow.finish(store) }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    var body: some View {
        let edits = draft.editedPanes(store.state)
        VStack(spacing: 0) {
            content
                .formStyle(.grouped)
                .disabled(store.state.checkingFolders)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer(edits: edits)
        }
        .onChange(of: edits, initial: true) { _, panes in
            TorrentSettingsWindow.track(draft, changes: panes, for: store)
        }
        .onChange(of: store.state.bandwidthState) { draft.updateBandwidth(store.state.effectiveBandwidth) }
        .onChange(of: store.state.settingsOptions) {
            draft.updateOptions(store.state.settingsOptions, queue: store.state.automaticQueue)
        }
        .onChange(of: store.state.automaticQueue) {
            draft.updateOptions(store.state.settingsOptions, queue: store.state.automaticQueue)
        }
        .onChange(of: draft.value) { if draft.issue != nil { draft.issue = nil } }
        .onChange(of: SettingsBase(store.state)) { if draft.issue != nil { draft.issue = nil } }
        .alert(item: $continuation) { target in
            Alert(title: Text("Save settings before continuing?"),
                  message: Text("Swell will close Settings and open \(target.rawValue)."),
                  primaryButton: .default(Text("Save and Continue")) {
                      TorrentSettingsWindow.finish(store, saving: draft, then: target)
                  },
                  secondaryButton: .cancel(Text("Keep Editing")))
        }
    }

    private var downloads: some View {
        Form {
            Section("Download folders") {
                HStack(spacing: 12) {
                    Text("Default").frame(width: 84, alignment: .leading)
                    TextField("Download folder", text: store.setting(\.downloadDir), prompt: Text("~/Downloads"))
                        .labelsHidden().textFieldStyle(.roundedBorder)
                    DownloadFolderPicker(store: store)
                }
                CompletionFolderSettings(store: store, draft: draft)
                LabeledContent("Space, file checks and safe ejection") {
                    Button("Manage Drives…") { open(.drives) }
                }
            }
            DownloadQueueSettings(limit: store.setting(\.maxConcurrent), automatic: $draft.value.queue)
            Section {
                Toggle("Pause after downloading the selected files", isOn: store.setting(\.pauseAfterDownload))
                    .toggleStyle(.switch)
            } header: {
                Text("When downloads finish")
            } footer: {
                Text(store.state.pauseAfterDownload
                     ? "Transfers pause as soon as the last required piece arrives. Resume to share again."
                     : "Completed transfers keep sharing. Set goals for new transfers in Seeding.")
            }
        }
    }

    private func rate(_ bytes: Int) -> String {
        bytes > 0 ? formatRate(Double(bytes)) : "Unlimited"
    }

    private var bandwidth: some View {
        let live = draft.bandwidth
        return Form {
            Section {
                // Swift 6.3 crashes generating the actor-isolated setter for a direct method reference.
                Picker("Profile", selection: Binding(get: { draft.value.profile }, set: { draft.selectProfile($0) })) {
                    Text("Settings and Schedule").tag("automatic")
                    ForEach(live.choices) { choice in
                        Text(choice.name).tag(choice.key)
                    }
                }
                if draft.value.profile == "custom" {
                    custom("Download", limit: $draft.value.download)
                    custom("Upload", limit: $draft.value.upload)
                } else if let choice = live.choice(draft.value.profile) {
                    LabeledContent("Download", value: rate(choice.download * 1024))
                    LabeledContent("Upload", value: rate(choice.upload * 1024))
                }
            } header: {
                Text("Bandwidth profile")
            } footer: {
                Text(draft.value.profile == "automatic" ?
                     "Schedules replace both speed limits during their active hours." :
                     "This profile overrides your usual limits. Choose Settings and Schedule to use them again.")
            }
            if draft.value.profile == "automatic" || draft.editedSpeeds(store.state) {
                Section {
                    speed("Download", limit: store.setting(\.maxDownloadRate), unit: store.setting(\.downloadUnitChoice))
                    speed("Upload", limit: store.setting(\.maxUploadRate), unit: store.setting(\.uploadUnitChoice))
                    LabeledContent("Limit percentage") {
                        HStack(spacing: 8) {
                            Button("50%") { store.send(.setBandwidth50) }
                            Button("80%") { store.send(.setBandwidth80) }
                            Button("100%") { store.send(.setBandwidth100) }
                            number("Speed limit percentage", value: store.setting(\.bandwidthPercent), prompt: "100")
                            Text("%").foregroundStyle(.secondary)
                        }
                    }
                    TransferScheduleSettings(store: store)
                } header: {
                    Text(draft.value.profile == "automatic" ? "Speed limits" : "Limits for Settings and Schedule")
                } footer: {
                    Text("Set a speed to 0 for unlimited transfers in that direction. The percentage applies to both limits.")
                }
            }
            Section {
                LabeledContent("Download", value: rate(live.downloadBps))
                LabeledContent("Upload", value: rate(live.uploadBps))
                if live.pauseUntil > 0 {
                    LabeledContent("Paused until", value: SwellProfiles.time(live.pauseUntil))
                }
                HStack {
                    Text(live.limitUntil > 0 ? "\(live.currentName) until \(SwellProfiles.time(live.limitUntil))" :
                         (live.current == "automatic" && !store.state.activeSchedule.isEmpty ?
                            store.state.activeSchedule : live.currentName))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    SwellProfiles.menu(store: store, temporaryOnly: true).fixedSize()
                        .disabled(live.choices.isEmpty)
                }
            } header: {
                Text("Current limits")
            } footer: {
                Text("Temporary controls take effect immediately. Choose 15 minutes, an hour or until tomorrow.")
            }
        }
    }

    private func custom(_ title: String, limit: Binding<String>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                number(title + " speed in KiB per second", value: limit, prompt: "0")
                Text("KiB/s").foregroundStyle(.secondary)
            }
        }
    }

    private func number(_ title: String, value: Binding<String>, prompt: String) -> some View {
        TextField(title, text: value, prompt: Text(prompt))
            .labelsHidden().textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 84)
    }

    private func speed(_ title: String, limit: Binding<String>, unit: Binding<TorrentBandwidthUnit>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                number(title + " speed limit", value: limit, prompt: "0")
                Picker(title + " speed unit", selection: unit) {
                    ForEach(TorrentBandwidthUnit.allCases, id: \.self) { unit in
                        Text(unit.rawValue + "/s").tag(unit)
                    }
                }
                .labelsHidden().frame(width: 90)
            }
        }
    }

    private var network: some View {
        Form {
            Section {
                LabeledContent("Listen port") {
                    number("Listen port", value: store.setting(\.listenPort), prompt: "6881")
                }
                LabeledContent("Maximum peers per torrent") {
                    number("Maximum peers per torrent", value: store.setting(\.maxPeers), prompt: "100")
                }
                Picker("Peer encryption (MSE)", selection: store.setting(\.encryptionChoice)) {
                    ForEach(TorrentPeerEncryption.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            } header: {
                Text("Peer connections")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.state.encryptionChoice.detail)
                    if store.state.webTorrentAvailable && store.state.encryptionChoice != .forceRC4 {
                        Text("WebRTC connections always use DTLS encryption, independently of MSE.")
                    }
                    Text("Saving a new listen port reconnects active transfers.")
                }
            }
            ConnectionSettingsSection(store: store)
        }
    }
}

/// Only Save commits the protocol draft and decides whether to reconnect.
struct ProtocolSettings: View {
    let store: GUIStore
    @ObservedObject var draft: SettingsDraft
    @Environment(\.settingsQuery) private var query

    enum Group: String, CaseIterable {
        case peers = "Peers and transport"
        case discovery = "Distributed hash table"
        case trackers = "Trackers"
        case mirrors = "Web seeds"
        case sharing = "Sharing"
        case requests = "Requests and verification"

        var keywords: String {
            let words: String = switch self {
            case .peers: "peer exchange pex local service discovery lsd magnet hints x.pe utp hole punching holepunch WebTorrent WebRTC bep 11 14 9 29 55"
            case .discovery: "dht scrape data items sample requests read only bep 5 33 43 44 51"
            case .trackers: "tracker scrape external IP hints udp URL data tracker exchange tex bep 48 24 41 28"
            case .mirrors: "http seeds url seeds mirrors bep 17 19"
            case .sharing: "initial seeding super seeding share mode target bep 16"
            case .requests: "block racing optimistic verification"
            }
            return rawValue + " " + words
        }

        static func match(_ query: String) -> Group? {
            let terms = SettingsPane.searchTerms(query)
            guard !terms.isEmpty else { return nil }
            return allCases.first { group in
                let keywords = group.keywords
                return terms.allSatisfy { term in
                    if Int(term) != nil { return keywords.split(separator: " ").contains(Substring(term)) }
                    return keywords.localizedStandardContains(term)
                }
            }
        }
    }

    var body: some View {
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    Text("Saving changes to these defaults reconnects active transfers.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Menu("Jump to Section") {
                        ForEach(Group.allCases, id: \.self) { group in
                            Button(group.rawValue) { reader.scrollTo(group, anchor: .top) }
                        }
                    }
                    .fixedSize().accessibilityLabel("Jump to a BitTorrent section")
                }
                .padding(.horizontal, 20).padding(.top, 14)
                Form {
                    peers
                    discovery
                    trackers
                    mirrors
                    sharing
                    requests
                }
                .onChange(of: Group.match(query), initial: true) { _, target in
                    if let target { reader.scrollTo(target, anchor: .top) }
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func section<Content: View>(_ group: Group, footer: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        Section(content: content) {
            Text(group.rawValue).id(group)
        } footer: {
            if let footer { Text(footer) }
        }
    }

    private func option(_ title: String, bep: Int? = nil, _ detail: String,
                        _ value: Binding<Bool>, enabled: Bool = true) -> some View {
        // Show what Save will persist even while the prerequisite is off.
        let explanation = !enabled && value.wrappedValue ? detail + " This choice is currently inactive." : detail
        return Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                    if let bep {
                        Text("BEP \(bep)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                note(explanation)
            }
        }
        .toggleStyle(.switch).disabled(!enabled)
        .accessibilityLabel(title + (bep.map { ", BEP \($0)" } ?? ""))
        .accessibilityHint(explanation)
    }

    private var peers: some View {
        section(.peers, footer: "Private torrents and network routes may restrict some features.") {
            option("Peer exchange (PEX)", bep: 11,
                   "Share peer addresses with connected peers.", store.setting(\.pexEnabled))
            option("Local service discovery (LSD)", bep: 14,
                   "Find nearby peers sharing the same public torrent. Proxies and network bindings disable multicast discovery.",
                   store.setting(\.lsdEnabled))
            option("Magnet peer hints", bep: 9,
                   "Try peer addresses listed in a magnet link’s x.pe fields.", store.setting(\.magnetPeersEnabled))
            option("uTP", bep: 29,
                   "Use UDP for peer connections alongside TCP.", store.setting(\.utpEnabled))
            option("Hole punching", bep: 55,
                   store.state.utpEnabled ? store.state.holepunchNotice : "Enable uTP to connect through peer introductions.",
                   store.setting(\.holepunchEnabled), enabled: store.state.utpEnabled)
            option("WebTorrent",
                   store.state.webTorrentAvailable
                    ? "Public v1 and hybrid torrents with WS or WSS trackers can use WebRTC. Peers, trackers and Google’s STUN service can see your public IP. A proxy, network binding, IP blocklist or Force RC4 disables WebTorrent."
                    : "This build does not support WebRTC connections.",
                   store.setting(\.webTorrentEnabled), enabled: store.state.webTorrentAvailable)
        }
    }

    private var discovery: some View {
        section(.discovery, footer: "For read-only DHT (BEP 43), open Network → Peers. Read-only mode ignores incoming requests.") {
            option("DHT", bep: 5,
                   "Find peers for public torrents without a tracker.", store.setting(\.dhtEnabled))
            option("DHT scrape", bep: 33,
                   "Estimate how many peers and seeds are in a swarm.", store.setting(\.dhtScrapeEnabled),
                   enabled: store.state.dhtEnabled)
            option("DHT data items", bep: 44,
                   "Support storage and retrieval of small data items on the DHT.", store.setting(\.dhtItemsEnabled),
                   enabled: store.state.dhtEnabled)
            option("Reply to sample requests", bep: 51,
                   "Answer requests for a sample of info hashes. Local indexing is a separate choice in Search.",
                   store.setting(\.dhtSampleRepliesEnabled), enabled: store.state.dhtEnabled)
        }
    }

    private var trackers: some View {
        section(.trackers) {
            option("Tracker scrape", bep: 48,
                   "Ask trackers for swarm statistics between announces.", store.setting(\.trackerScrapeEnabled))
            option("External IP hints", bep: 24,
                   "Hover over a tracker row to see the address it reported for your connection. This is for display only.",
                   store.setting(\.trackerIpHintsEnabled))
            option("UDP tracker URL data", bep: 41,
                   "Send the tracker’s path and query with UDP announces. Turning this off skips trackers that need those details.",
                   store.setting(\.trackerUrlDataEnabled))
            option("Tracker exchange (TEX)", bep: 28,
                   "Exchange tracker addresses with peers on verified public torrents. Unavailable through a proxy.",
                   store.setting(\.trackerExchangeDefault))
        }
    }

    private var mirrors: some View {
        let enabled = store.state.webSeedEnabled
        let needsSource = enabled && !store.state.httpSeedsEnabled && !store.state.urlSeedsEnabled
        return section(.mirrors, footer: needsSource ? "Choose HTTP seeds or URL seeds to download from mirrors." : nil) {
            option("Web seeds", "Download pieces from web mirrors when available.", store.setting(\.webSeedEnabled))
            option("HTTP seeds", bep: 17,
                   "Request pieces from a web server’s torrent script.", store.setting(\.httpSeedsEnabled), enabled: enabled)
            option("URL seeds", bep: 19,
                   "Fetch file ranges directly from a web mirror.", store.setting(\.urlSeedsEnabled), enabled: enabled)
        }
    }

    private var sharing: some View {
        section(.sharing) {
            option("Initial seeding (super-seeding)", bep: 16,
                   "Offer one piece per peer until another peer has a copy. A lone downloader may stall.",
                   store.setting(\.superSeedingDefault))
            option("Share mode",
                   "Download one in-demand piece at a time to share it. The torrent may stay incomplete.",
                   store.setting(\.shareModeDefault))
            shareTarget
        }
    }

    private var shareTarget: some View {
        let number = Int(store.state.shareTargetDefault.trimmingCharacters(in: .whitespaces))
        let valid = (2...10000).contains(number ?? 0)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Target upload ratio")
                if valid {
                    note("Share mode uses a whole number from 2 to 10,000.")
                } else {
                    Label("Enter a whole number from 2 to 10,000.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).font(.callout)
                }
            }
            Spacer(minLength: 0)
            TextField("Share mode target upload ratio", text: store.setting(\.shareTargetDefault), prompt: Text("3"))
                .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                .monospacedDigit().frame(width: 84)
                .accessibilityHint("Enter a whole number from 2 to 10,000.")
        }
    }

    private var requests: some View {
        section(.requests) {
            option("Block racing",
                   "Ask another peer for a slow block. This can use extra bandwidth.", store.setting(\.blockRacingEnabled))
            option("Optimistic verification",
                   store.state.blockRacingEnabled
                    ? "Check pieces in the background when peers agree. Each piece still needs a full hash check and a successful disk write."
                    : "Turn on Block racing to compare blocks from different peers.",
                   store.setting(\.optimisticVerificationEnabled), enabled: store.state.blockRacingEnabled)
        }
    }
}
