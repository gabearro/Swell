import AppKit
import Combine
import SwiftUI

/// The first four tags are part of the existing GUIState contract.
enum SettingsPane: Int, CaseIterable {
    case general = 0, downloads = 4, bandwidth = 5, network = 1, nat = 2, bitTorrent = 3

    var title: String {
        switch self {
        case .general: "General"
        case .downloads: "Downloads"
        case .bandwidth: "Bandwidth"
        case .network: "Network"
        case .nat: "NAT"
        case .bitTorrent: "BitTorrent"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .downloads: "folder"
        case .bandwidth: "speedometer"
        case .network: "network"
        case .nat: "wifi.router"
        case .bitTorrent: "point.3.connected.trianglepath.dotted"
        }
    }

    var help: String {
        switch self {
        case .general: "Background transfers, notifications, feeds, updates and remote control"
        case .downloads: "Download folders and completion behavior"
        case .bandwidth: "Speed limits, download queue and schedules"
        case .network: "Listen port, peer limits, encryption, proxy and disk settings"
        case .nat: "Incoming connections and router port mappings"
        case .bitTorrent: "Peer discovery, WebTorrent, trackers, web seeds, sharing and verification"
        }
    }

    var id: NSToolbarItem.Identifier { .init("CpsTorrent.Settings.\(rawValue)") }

    var height: CGFloat {
        switch self {
        case .general: 574
        case .downloads: 410
        case .bandwidth: 452
        case .network: 530
        case .nat: 632
        case .bitTorrent: 574
        }
    }
}

/// Keep presentation separate from the library view's observation of live
/// transfers. A bridge-initiated Settings action also uses this window.
struct TorrentSettingsHosting: ViewModifier {
    let store: GUIStore

    func body(content: Content) -> some View {
        content.onReceive(store.$state.map(\.showSettings).removeDuplicates()) { visible in
            guard visible, !TorrentSettingsWindow.isPresented else { return }
            // @Published delivers before the new draft is installed.
            DispatchQueue.main.async { TorrentSettingsWindow.presentIfNeeded(store) }
        }
    }
}

@MainActor
final class TorrentSettingsWindow: NSObject, NSToolbarDelegate, NSWindowDelegate {
    private static let paneKey = "CpsTorrent.lastSettingsPane"
    private static var current: TorrentSettingsWindow?
    fileprivate static var isPresented: Bool { current != nil }

    private let store: GUIStore
    let window: NSWindow
    private var visibility: AnyCancellable?

    static func open(_ store: GUIStore, pane requested: SettingsPane? = nil) {
        guard !store.state.showAddTorrent, !store.state.showRemoveConfirm,
              current != nil || !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { return }
        // ShowSettings reloads the committed values. Never send it over an
        // existing draft, even if a nested editor currently has focus.
        if !store.state.showSettings {
            if let requested {
                store.state.settingsTab = requested.rawValue
                UserDefaults.standard.set(requested.rawValue, forKey: paneKey)
            } else if let raw = UserDefaults.standard.object(forKey: paneKey) as? Int,
                      let pane = SettingsPane(rawValue: raw) {
                store.state.settingsTab = pane.rawValue
            }
            store.send(.showSettings)
        }
        if let current {
            if let requested { current.select(requested) }
            current.window.makeKeyAndOrderFront(nil)
        } else {
            presentIfNeeded(store)
        }
    }

    fileprivate static func presentIfNeeded(_ store: GUIStore) {
        guard store.state.showSettings, current == nil else { return }
        let controller = TorrentSettingsWindow(store: store)
        current = controller
        controller.window.makeKeyAndOrderFront(nil)
    }

    private struct Root: View {
        let store: GUIStore
        @Environment(\.colorScheme) var scheme
        var body: some View { Component_SettingsSheet(store: store, isDark: scheme == .dark) }
    }

    init(store: GUIStore) {
        self.store = store
        let pane = SettingsPane(rawValue: store.state.settingsTab) ?? .general
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 610, height: pane.height),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .preference
        let toolbar = NSToolbar(identifier: "CpsTorrent.Settings")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        if #available(macOS 15, *) { toolbar.allowsDisplayModeCustomization = false }
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        window.showsToolbarButton = false
        let host = NSHostingController(rootView: Root(store: store))
        host.sizingOptions = []
        window.contentViewController = host
        select(pane, initial: true)
        window.center()

        // Observe through the lifetime of this window. Closing the library
        // while background transfers run must not strand a Settings draft.
        visibility = store.$state.map(\.showSettings).removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] visible in
                guard let self, !visible, !self.store.state.showSettings else { return }
                self.window.close()
            }
    }

    private func select(_ pane: SettingsPane, initial: Bool = false) {
        if !initial {
            guard pane.rawValue != store.state.settingsTab, window.attachedSheet == nil,
                  window.makeFirstResponder(nil) else { return }
            store.state.settingsTab = pane.rawValue
            UserDefaults.standard.set(pane.rawValue, forKey: Self.paneKey)
        }
        window.title = pane.title
        window.toolbar?.selectedItemIdentifier = pane.id

        // Keep the title bar in place as panes change. Forms scroll on
        // smaller displays instead of pushing Save and Cancel off screen.
        let rect = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 610, height: pane.height))
        let screen = window.screen ?? NSScreen.main
        let available = screen?.visibleFrame ?? rect
        var target = window.frame
        target.size = NSSize(width: rect.width, height: min(rect.height, available.height))
        target.origin.y = max(available.minY, window.frame.maxY - target.height)
        if target != window.frame {
            window.setFrame(target, display: true,
                            animate: !initial && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }

    private var identifiers: [NSToolbarItem.Identifier] { SettingsPane.allCases.map(\.id) }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Array(identifiers.flatMap { [$0, .space] }.dropLast())
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        identifiers + [.space]
    }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = SettingsPane.allCases.first(where: { $0.id == id }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.isBordered = false
        item.label = pane.title
        item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
        item.toolTip = pane.help
        item.target = self
        item.action = #selector(choosePane(_:))
        return item
    }

    @objc private func choosePane(_ sender: NSToolbarItem) {
        guard let pane = SettingsPane.allCases.first(where: { $0.id == sender.itemIdentifier }) else { return }
        select(pane)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { sender.attachedSheet == nil }

    func windowWillClose(_ notification: Notification) {
        visibility = nil
        guard Self.current === self else { return }
        Self.current = nil
        if store.state.showSettings { store.send(.hideSettings) }
    }
}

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
    @ObservedObject var store: GUIStore

    var body: some View {
        let checking = store.state.settingsError == "Checking download folders…"
        VStack(spacing: 0) {
            Group {
                switch SettingsPane(rawValue: store.state.settingsTab) ?? .general {
                case .general:
                    Form {
                        TorrentDesktopSettings(store: store)
                        SwellUpdateSettings()
                        RemoteSettingsSection(store: store)
                    }
                case .downloads: downloads
                case .bandwidth: bandwidth
                case .network: network
                case .nat: PortMappingSettings(store: store)
                case .bitTorrent: ProtocolSettings(store: store)
                }
            }
            .formStyle(.grouped)
            .disabled(checking)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 12) {
                if checking {
                    ProgressView().controlSize(.small)
                    Text(store.state.settingsError).foregroundStyle(.secondary)
                } else if !store.state.settingsError.isEmpty {
                    Label {
                        Text(store.state.settingsError).font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 0)
                Button("Cancel") { store.send(.hideSettings) }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { store.send(.saveSettings) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(checking)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
    }

    private var downloads: some View {
        Form {
            Section("Download folders") {
                HStack(spacing: 12) {
                    Text("Default").frame(width: 84, alignment: .leading)
                    TextField("Download folder", text: $store.state.downloadDir, prompt: Text("~/Downloads"))
                        .labelsHidden().textFieldStyle(.roundedBorder)
                    DownloadFolderPicker(store: store)
                }
                CompletionFolderSettings(store: store)
            }
            Section {
                Toggle("Pause after downloading the selected files", isOn: $store.state.pauseAfterDownload)
            } header: {
                Text("When downloads finish")
            } footer: {
                Text("Transfers pause when the last required piece arrives. Resume to share again.")
            }
        }
    }

    private var bandwidth: some View {
        Form {
            Section {
                speed("Download", limit: $store.state.maxDownloadRate, unit: $store.state.downloadUnitChoice)
                speed("Upload", limit: $store.state.maxUploadRate, unit: $store.state.uploadUnitChoice)
                LabeledContent("Limit percentage") {
                    HStack(spacing: 8) {
                        Button("50%") { store.send(.setBandwidth50) }
                        Button("80%") { store.send(.setBandwidth80) }
                        Button("100%") { store.send(.setBandwidth100) }
                        number("Speed limit percentage", value: $store.state.bandwidthPercent, prompt: "100")
                        Text("%").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Speed limits")
            } footer: {
                Text("Set either speed to 0 for unlimited transfers in that direction. The percentage applies to both limits.")
            }
            Section("Download queue and schedule") {
                TransferScheduleSettings(store: store)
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
                    number("Listen port", value: $store.state.listenPort, prompt: "6881")
                }
                LabeledContent("Maximum peers per torrent") {
                    number("Maximum peers per torrent", value: $store.state.maxPeers, prompt: "100")
                }
                Picker("Peer encryption (MSE)", selection: $store.state.encryptionChoice) {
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
                   "Share peer addresses with connected peers.", $store.state.pexEnabled)
            option("Local service discovery (LSD)", bep: 14,
                   "Find nearby peers sharing the same public torrent. Proxies and network bindings disable multicast discovery.",
                   $store.state.lsdEnabled)
            option("Magnet peer hints", bep: 9,
                   "Try peer addresses listed in a magnet link’s x.pe fields.", $store.state.magnetPeersEnabled)
            option("uTP", bep: 29,
                   "Use UDP for peer connections alongside TCP.", $store.state.utpEnabled)
            option("Hole punching", bep: 55,
                   store.state.utpEnabled ? store.state.holepunchNotice : "Enable uTP to connect through peer introductions.",
                   $store.state.holepunchEnabled, enabled: store.state.utpEnabled)
            option("WebTorrent",
                   store.state.webTorrentAvailable
                    ? "Public v1 and hybrid torrents with WS or WSS trackers can use WebRTC. Peers, trackers and Google’s STUN service can see your public IP. A proxy, network binding, IP blocklist or Force RC4 disables WebTorrent."
                    : "This build does not support WebRTC connections.",
                   $store.state.webTorrentEnabled, enabled: store.state.webTorrentAvailable)
        }
    }

    private var discovery: some View {
        section(.discovery, footer: "For read-only DHT (BEP 43), open Network → Peers. Read-only mode ignores incoming requests.") {
            option("DHT", bep: 5,
                   "Find peers for public torrents without a tracker.", $store.state.dhtEnabled)
            option("DHT scrape", bep: 33,
                   "Estimate how many peers and seeds are in a swarm.", $store.state.dhtScrapeEnabled,
                   enabled: store.state.dhtEnabled)
            option("DHT data items", bep: 44,
                   "Support storage and retrieval of small data items on the DHT.", $store.state.dhtItemsEnabled,
                   enabled: store.state.dhtEnabled)
            option("Reply to sample requests", bep: 51,
                   "Answer requests for a sample of info hashes. Local indexing is a separate choice in Search.",
                   $store.state.dhtSampleRepliesEnabled, enabled: store.state.dhtEnabled)
        }
    }

    private var trackers: some View {
        section(.trackers) {
            option("Tracker scrape", bep: 48,
                   "Ask trackers for swarm statistics between announces.", $store.state.trackerScrapeEnabled)
            option("External IP hints", bep: 24,
                   "Hover over a tracker row to see the address it reported for your connection. This is for display only.",
                   $store.state.trackerIpHintsEnabled)
            option("UDP tracker URL data", bep: 41,
                   "Send the tracker’s path and query with UDP announces. Turning this off skips trackers that need those details.",
                   $store.state.trackerUrlDataEnabled)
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
            option("HTTP seeds", bep: 17,
                   "Request pieces from a web server’s torrent script.", $store.state.httpSeedsEnabled, enabled: enabled)
            option("URL seeds", bep: 19,
                   "Fetch file ranges directly from a web mirror.", $store.state.urlSeedsEnabled, enabled: enabled)
        }
    }

    private var sharing: some View {
        section(.sharing) {
            option("Initial seeding (super-seeding)", bep: 16,
                   "Offer one piece per peer until another peer has a copy. A lone downloader may stall.",
                   $store.state.superSeedingDefault)
            option("Share mode",
                   "Download one in-demand piece at a time to share it. The torrent may stay incomplete.",
                   $store.state.shareModeDefault)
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
            TextField("3", text: $store.state.shareTargetDefault)
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                .monospacedDigit().frame(width: 74).accessibilityLabel("Share mode target upload ratio")
                .accessibilityHint("Enter a whole number from 2 to 10,000.")
        }
    }

    private var requests: some View {
        section(.requests) {
            option("Block racing",
                   "Ask another peer for a slow block. This can use extra bandwidth.", $store.state.blockRacingEnabled)
            option("Optimistic verification",
                   store.state.blockRacingEnabled
                    ? "Check pieces in the background when peers agree. Each piece still needs a full hash check and a successful disk write."
                    : "Turn on Block racing to compare blocks from different peers.",
                   $store.state.optimisticVerificationEnabled, enabled: store.state.blockRacingEnabled)
        }
    }
}
