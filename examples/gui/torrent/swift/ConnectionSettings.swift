import AppKit
import SwiftUI

private typealias ConnectionState = SwiftUI.State

// Keep the editor independent of the outer Settings draft. Loading a profile
// must succeed before we can submit anything, including a direct route.
struct ConnectionReport: Decodable {
    struct Interface: Hashable, Decodable {
        let interface, address: String
        static let automatic = Interface(interface: "", address: "")

        var label: String {
            if self == .automatic { return "System default" }
            if interface.isEmpty { return address }
            return interface + "  ·  " + (address.isEmpty ? "Automatic address" : address)
        }

        func available(in choices: [Self]) -> Bool {
            self == .automatic || choices.contains {
                (interface.isEmpty || $0.interface == interface) && (address.isEmpty || $0.address == address)
            }
        }
    }

    struct Disk: Decodable {
        let cacheLimit, cacheBytes, cacheEntries, cacheHits, cacheMisses, cacheEvictions: Int
        let cacheTargetBytes, cacheProtectedBytes, cachePromotions: Int?
        let pendingLimit, pendingBytes, pendingWaiters, pendingWaits: Int?
        let verifyLimit, writeLimit, scanLimit, verifying, writing, scanning, verificationWaits, writeWaits: Int
    }

    struct DHT: Decodable {
        let nodes4, nodes6, pending, storedItems, storedSwarms, bootstrapAttempts, bootstrapFailures: Int
        let recentContacts, sampleReplies, sampleFailures: Int?
        let readOnly, ready: Bool
        let lastResponse: Double
    }

    let bindings: [Interface]
    let bindInterface, bindAddress, proxyHost, proxyUsername, blocklistPath, locationsPath: String
    let hasPassword, dhtReadOnly, persistPeers: Bool
    let proxyKind, proxyPort, uploadPolicy, diskCacheMiB, diskPendingMiB, verifyWorkers, writeWorkers: Int
    let uploadSlots: Int?
    let disk: Disk?
    let dht: DHT?
    let ranges: Int?
    let error: String?

    static func decode(_ data: [String: Any]) -> Self? {
        guard JSONSerialization.isValidJSONObject(data),
              let raw = try? JSONSerialization.data(withJSONObject: data),
              let report = try? JSONDecoder().decode(Self.self, from: raw),
              (0...2).contains(report.proxyKind), (0...2).contains(report.uploadPolicy),
              (0...64).contains(report.uploadSlots ?? 0),
              (0...512).contains(report.diskCacheMiB), (1...8).contains(report.verifyWorkers),
              (1...1024).contains(report.diskPendingMiB),
              (1...4).contains(report.writeWorkers) else { return nil }
        return report
    }

    var binding: Interface { Interface(interface: bindInterface, address: bindAddress) }

    func choices(including selected: Interface) -> [Interface] {
        // Preserve a saved address even after its interface disappears.
        var result: [Interface] = [.automatic]
        for name in Set(bindings.map(\.interface)).sorted() where !name.isEmpty {
            result.append(Interface(interface: name, address: ""))
            let addresses = Set(bindings.filter { $0.interface == name }.map(\.address))
            for ip in addresses.sorted() where !ip.isEmpty {
                result.append(Interface(interface: name, address: ip))
            }
        }
        if !result.contains(selected) { result.append(selected) }
        return result
    }

    var proxyLabel: String {
        switch proxyKind {
        case 1: "HTTP CONNECT"
        case 2: "SOCKS5"
        default: "Direct"
        }
    }
}

struct ConnectionDraft {
    struct Proxy: Equatable {
        var kind = 0
        var host = "", port = "", user = ""
        var cleanHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
        var cleanUser: String { user.trimmingCharacters(in: .whitespacesAndNewlines) }
        var portNumber: Int? { Int(port.trimmingCharacters(in: .whitespaces)) }

        func hasSessionPassword(_ report: ConnectionReport) -> Bool {
            kind != 0 && !cleanUser.isEmpty && report.hasPassword &&
                kind == report.proxyKind && portNumber == report.proxyPort &&
                cleanHost == report.proxyHost && cleanUser == report.proxyUsername
        }
    }

    var binding = ConnectionReport.Interface.automatic
    var proxy = Proxy()
    var blocklistPath = "", locationsPath = ""
    var dhtReadOnly = false, persistPeers = false
    var uploadPolicy = 0, verifyWorkers = 2, writeWorkers = 2
    var automaticUploadSlots = true, fixedUploadSlots = 4
    // The engine uses zero for automatic. Keep the last fixed count in the
    // draft so previewing Automatic doesn't discard the user's choice.
    var uploadSlots: Int {
        get { automaticUploadSlots ? 0 : fixedUploadSlots }
        set {
            automaticUploadSlots = newValue == 0
            if newValue > 0 { fixedUploadSlots = newValue }
        }
    }
    var cacheMiB = "32", pendingMiB = "64"

    init(_ report: ConnectionReport? = nil) {
        guard let report else { return }
        binding = report.binding
        proxy = Proxy(kind: report.proxyKind, host: report.proxyHost,
                      port: report.proxyPort > 0 ? String(report.proxyPort) : "", user: report.proxyUsername)
        blocklistPath = report.blocklistPath
        locationsPath = report.locationsPath
        dhtReadOnly = report.dhtReadOnly
        persistPeers = report.persistPeers
        uploadPolicy = report.uploadPolicy
        uploadSlots = report.uploadSlots ?? 0
        cacheMiB = String(report.diskCacheMiB)
        pendingMiB = String(report.diskPendingMiB)
        verifyWorkers = report.verifyWorkers
        writeWorkers = report.writeWorkers
    }

    mutating func refresh(from previous: ConnectionReport?, to report: ConnectionReport, passwordEntered: Bool) {
        guard let previous else {
            self = Self(report)
            return
        }
        // Saving replaces the whole profile. Follow changes to untouched fields
        // while preserving edits, including partially entered text.
        let old = Self(previous), new = Self(report)
        if binding == old.binding { binding = new.binding }
        // Never retarget a password typed for another proxy.
        if !passwordEntered && proxy == old.proxy { proxy = new.proxy }
        if blocklistPath == old.blocklistPath { blocklistPath = new.blocklistPath }
        if locationsPath == old.locationsPath { locationsPath = new.locationsPath }
        if dhtReadOnly == old.dhtReadOnly { dhtReadOnly = new.dhtReadOnly }
        if persistPeers == old.persistPeers { persistPeers = new.persistPeers }
        if uploadPolicy == old.uploadPolicy { uploadPolicy = new.uploadPolicy }
        if uploadSlots == old.uploadSlots { uploadSlots = new.uploadSlots }
        if cacheMiB == old.cacheMiB { cacheMiB = new.cacheMiB }
        if pendingMiB == old.pendingMiB { pendingMiB = new.pendingMiB }
        if verifyWorkers == old.verifyWorkers { verifyWorkers = new.verifyWorkers }
        if writeWorkers == old.writeWorkers { writeWorkers = new.writeWorkers }
    }

    mutating func restoreDiskDefaults() {
        let defaults = Self()
        cacheMiB = defaults.cacheMiB
        pendingMiB = defaults.pendingMiB
        verifyWorkers = defaults.verifyWorkers
        writeWorkers = defaults.writeWorkers
    }

    var cacheValue: Int? { Int(cacheMiB.trimmingCharacters(in: .whitespaces)) }
    var pendingValue: Int? { Int(pendingMiB.trimmingCharacters(in: .whitespaces)) }

    func issue(_ report: ConnectionReport, password: String) -> String? {
        if !binding.available(in: report.bindings) {
            return "Route · Reconnect the interface and refresh, or choose another address."
        }
        if proxy.kind != 0 {
            if proxy.cleanHost.isEmpty || proxy.cleanHost.contains("://") || proxy.cleanHost.contains("@") {
                return "Route · Enter a proxy host without a scheme or credentials."
            }
            if !(1...65535).contains(proxy.portNumber ?? 0) {
                return "Route · Enter a proxy port from 1 to 65535."
            }
            if proxy.cleanUser.isEmpty && !password.isEmpty {
                return "Route · Enter a username or clear the password."
            }
            if !proxy.cleanUser.isEmpty && password.isEmpty && !proxy.hasSessionPassword(report) {
                return "Route · Enter the proxy password for this session."
            }
        }
        if !automaticUploadSlots && !(1...64).contains(fixedUploadSlots) {
            return "Peers · Choose 1 to 64 upload slots per torrent."
        }
        if !(0...512).contains(cacheValue ?? -1) {
            return "Disk · Enter a read cache size from 0 to 512 MiB."
        }
        if !(1...1024).contains(pendingValue ?? -1) {
            return "Disk · Enter a pending piece budget from 1 to 1,024 MiB."
        }
        return nil
    }

    func payload(_ report: ConnectionReport, password: String) -> [String: Any]? {
        guard issue(report, password: password) == nil, let size = cacheValue,
              let pending = pendingValue else { return nil }
        var data: [String: Any] = [
            "bindInterface": binding.interface, "bindAddress": binding.address,
            "proxyKind": proxy.kind, "blocklistPath": blocklistPath, "locationsPath": locationsPath,
            "dhtReadOnly": dhtReadOnly, "persistPeers": persistPeers, "uploadPolicy": uploadPolicy,
            "uploadSlots": uploadSlots,
            "diskCacheMiB": size, "diskPendingMiB": pending,
            "verifyWorkers": verifyWorkers, "writeWorkers": writeWorkers
        ]
        if proxy.kind != 0 {
            data["proxyHost"] = proxy.cleanHost
            data["proxyPort"] = proxy.portNumber
            data["proxyUsername"] = proxy.cleanUser
            if !password.isEmpty { data["proxyPassword"] = password }
        }
        return data
    }
}

struct ConnectionSettingsSection: View {
    let store: GUIStore
    @ConnectionState private var editing: ConnectionEditor.Pane?

    var body: some View {
        Section {
            ForEach(ConnectionEditor.Pane.allCases) { pane in
                LabeledContent(pane.detail) {
                    Button(pane.rawValue + "…") { editing = pane }
                        .help(pane.detail)
                }
            }
        } header: {
            Text("Advanced")
        } footer: {
            Text("Save these options separately to reconnect running transfers.")
        }
        .sheet(item: $editing) { pane in
            ConnectionEditor(store: store, pane: pane).neutralInitialFocus()
        }
    }
}

private struct ConnectionEditor: View {
    enum Pane: String, CaseIterable, Identifiable {
        case route = "Route", peers = "Peers", disk = "Disk", status = "Status"
        var id: String { rawValue }
        var detail: String {
            switch self {
            case .route: "Network interface and proxy"
            case .peers: "Upload slots, DHT and peer lists"
            case .disk: "Disk cache and workers"
            case .status: "Current route, DHT and disk activity"
            }
        }
    }

    let store: GUIStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var channel = ConnectionSession()
    @StateObject private var panels = TorrentPanels()
    @ConnectionState private var report: ConnectionReport?
    @ConnectionState private var draft = ConnectionDraft()
    @ConnectionState private var password = ""
    @ConnectionState var pane = Pane.route
    @ConnectionState private var updated = Date()
    @ConnectionState private var applying = false

    private func refresh() {
        guard !channel.busy else { return }
        applying = false
        channel.request(store, "get-profile") { reply in
            guard let next = ConnectionReport.decode(reply) else {
                channel.error = "Unable to read the connection settings. Refresh to try again."
                return
            }
            draft.refresh(from: report, to: next, passwordEntered: !password.isEmpty)
            report = next
            updated = Date()
        }
    }

    private func save() {
        guard !channel.busy, let report, let data = draft.payload(report, password: password) else { return }
        applying = true
        password = ""
        channel.request(store, "apply-profile", data: data) { _ in dismiss() }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Connections").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if channel.busy {
                    Text(applying ? "Reconnecting…" : "Refreshing…").font(.callout).foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                } else {
                    if report != nil {
                        Text("Updated \(updated.formatted(date: .omitted, time: .standard))")
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Button(action: refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
                        .keyboardShortcut("r", modifiers: .command)
                        .help("Refresh interfaces and status while keeping edits")
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            Picker("Connection settings", selection: $pane) {
                ForEach(Pane.allCases) { Text($0.rawValue).help($0.detail).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).padding(.horizontal, 20).padding(.bottom, 14)
            .disabled(report == nil || (applying && channel.busy))
            Divider()
            if let report {
                Group {
                    switch pane {
                    case .route: routeForm(report)
                    case .peers: peersForm(report)
                    case .disk: diskForm
                    case .status: statusForm(report)
                    }
                }
                .formStyle(.grouped).disabled(channel.busy)
            } else {
                Spacer()
                if !channel.busy && !channel.error.isEmpty {
                    ContentUnavailableView("Couldn’t load connections", systemImage: "network.slash",
                                           description: Text("Refresh to try again. Your settings are unchanged."))
                }
                Spacer()
            }
            Divider()
            footer
        }
        .frame(width: 578, height: 586)
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .interactiveDismissDisabled(applying && channel.busy)
        .onAppear { if report == nil { refresh() } }
        .onChange(of: channel.busy) { _, busy in if !busy { applying = false } }
        .onChange(of: draft.proxy) { _, _ in password = "" }
        .onDisappear {
            password = ""
            channel.cancel()
        }
    }

    private var footer: some View {
        let issue = report.flatMap { draft.issue($0, password: password) }
        let current = report?.error.flatMap { $0.isEmpty ? nil : "Current profile · " + $0 }
        let message = channel.error.isEmpty ? (issue ?? current) : channel.error
        return VStack(alignment: .leading, spacing: 10) {
            if let message, !channel.busy {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message).textSelection(.enabled)
                        if let issue, !channel.error.isEmpty && issue != message { Text(issue) }
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Text("Save these options separately. Transfers will restart.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(applying && channel.busy)
                Button("Save & Reconnect", action: save)
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(report == nil || channel.busy || issue != nil)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    private func routeForm(_ report: ConnectionReport) -> some View {
        Form {
            Section {
                Picker("Network interface", selection: $draft.binding) {
                    ForEach(report.choices(including: draft.binding), id: \.self) { choice in
                        let available = choice.available(in: report.bindings)
                        Text(choice.label + (available ? "" : " (unavailable)")).tag(choice)
                            .disabled(!available)
                    }
                }
                .help(draft.binding.label)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if draft.binding != .automatic {
                        Text("Transfers require this interface or address. Binding turns off WebTorrent, local peer discovery and automatic port mapping.")
                    }
                    Text("RSS and search use the system route.")
                }
            }
            Section {
                Picker("Connection", selection: $draft.proxy.kind) {
                    Text("Direct").tag(0)
                    Text("HTTP CONNECT").tag(1)
                    Text("SOCKS5").tag(2)
                }
                .pickerStyle(.segmented)
                if draft.proxy.kind != 0 {
                    TextField("Host", text: $draft.proxy.host, prompt: Text("Hostname or IP address"))
                        .autocorrectionDisabled()
                    TextField("Port", text: $draft.proxy.port, prompt: Text("Required"))
                        .monospacedDigit()
                    TextField("Username", text: $draft.proxy.user, prompt: Text("Optional"))
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password,
                                prompt: Text(draft.proxy.hasSessionPassword(report) ? "Keep current password" : "For this session"))
                }
            } header: {
                Text("Proxy")
            } footer: {
                if draft.proxy.kind != 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The username is saved. The password stays in memory until you quit. Leave it blank to keep the current password for this server and username.")
                        Text("A proxy allows outgoing TCP only. It disables incoming connections, WebTorrent, UDP trackers, uTP, DHT, hole punching, local discovery, port mapping and peer history.")
                    }
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func statusValue(_ title: String, value: String) -> some View {
        LabeledContent(title, value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(value))
    }

    private func peersForm(_ report: ConnectionReport) -> some View {
        Form {
            Section {
                Picker("Upload policy", selection: $draft.uploadPolicy) {
                    Text("Reciprocal").tag(0)
                    Text("Round-robin").tag(1)
                    Text("Fastest").tag(2)
                }
                .help("Reciprocal rewards peers that send useful data. Round-robin shares turns. Fastest favors peers that receive data quickly.")
                Picker("Upload slots per torrent", selection: $draft.automaticUploadSlots) {
                    Text("Automatic").tag(true)
                    Text("Fixed").tag(false)
                }
                .help("Automatic adjusts the number of peers as upload speed and demand change. Choose Fixed and 4 for classic BitTorrent behavior.")
                if !draft.automaticUploadSlots {
                    Stepper(value: $draft.fixedUploadSlots, in: 1...64) {
                        LabeledContent("Maximum recipients", value: String(draft.fixedUploadSlots))
                    }
                }
                Toggle("Use DHT for lookups only", isOn: $draft.dhtReadOnly)
                Toggle("Remember public peers on this Mac", isOn: $draft.persistPeers)
            } footer: {
                Text(draft.proxy.kind == 0
                     ? "Read-only DHT skips announcements and ignores incoming queries. Peer history saves the addresses of verified contributors to public torrents."
                     : "The proxy keeps DHT and peer history off. These preferences apply to direct connections.")
            }
            .toggleStyle(.switch)
            Section {
                fileRow("Blocklist", path: $draft.blocklistPath)
                if let ranges = report.ranges, !report.blocklistPath.isEmpty,
                   report.blocklistPath == draft.blocklistPath, ranges > 0 {
                    statusValue("Active blocked ranges", value: ranges.formatted())
                }
                fileRow("Locations", path: $draft.locationsPath)
            } header: {
                Text("Local peer lists")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("List one IP, CIDR or range per line. A missing or invalid blocklist prevents the profile from starting.")
                    if !draft.blocklistPath.isEmpty {
                        Text("Using a blocklist turns off WebTorrent so WebRTC cannot bypass the list.")
                    }
                    Text("The locations CSV uses network, country and provider columns. Both files stay on this Mac and reload on reconnect.")
                }
            }
        }
    }

    private func fileRow(_ name: String, path: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(name)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if !path.wrappedValue.isEmpty {
                    Text((path.wrappedValue as NSString).lastPathComponent)
                        .lineLimit(1).truncationMode(.middle).help(path.wrappedValue)
                    Button {
                        path.wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(name.lowercased())")
                    .help("Stop using this file after reconnecting")
                }
                Button(path.wrappedValue.isEmpty ? "Choose…" : "Change…") {
                    let panel = NSOpenPanel()
                    panel.title = "Choose \(name)"
                    panel.canChooseDirectories = false
                    panel.canChooseFiles = true
                    panel.allowsMultipleSelection = false
                    panels.present(panel) { url in path.wrappedValue = url.path }
                }
                .accessibilityLabel("Choose \(name.lowercased()) file")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func budget(_ name: String, value: Binding<String>) -> some View {
        LabeledContent(name) {
            HStack(spacing: 6) {
                TextField(name + " in MiB", text: value)
                    .labelsHidden().frame(width: 84).multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder).monospacedDigit()
                Text("MiB").foregroundStyle(.secondary)
            }
        }
    }

    private var diskForm: some View {
        Form {
            Section {
                budget("Read cache", value: $draft.cacheMiB)
                budget("Pending pieces", value: $draft.pendingMiB)
            } header: {
                Text("Memory shared across transfers")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Set a 0–512 MiB limit across transfers. The cache grows for repeated reads and shrinks during long sequential uploads. Zero turns it off.")
                    Text("Use 1–1,024 MiB for complete pieces waiting for verification or writing. A larger piece can run on its own.")
                }
            }
            Section {
                Picker("Verification workers", selection: $draft.verifyWorkers) {
                    ForEach(1...8, id: \.self) { Text(String($0)).tag($0) }
                }
                Picker("Write workers", selection: $draft.writeWorkers) {
                    ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
                }
                Button("Restore Disk Defaults") { draft.restoreDiskDefaults() }
            } header: {
                Text("Concurrent work")
            } footer: {
                Text("Workers limit how many pieces can be checked or written at once. More workers can increase CPU and disk use.")
            }
        }
    }

    private func statusForm(_ report: ConnectionReport) -> some View {
        Form {
            Section("Current profile") {
                VStack(alignment: .leading, spacing: 8) {
                    statusValue("Route", value: report.binding.label)
                    statusValue("Connection", value: report.proxyLabel)
                    if report.proxyKind != 0 && !report.proxyUsername.isEmpty && !report.hasPassword {
                        note("Open Route to enter the proxy password for this session.")
                    }
                    if let ranges = report.ranges, !report.blocklistPath.isEmpty {
                        statusValue("Blocked ranges", value: ranges.formatted())
                    }
                }
            }
            Section("DHT") {
                VStack(alignment: .leading, spacing: 8) {
                    if report.proxyKind != 0 {
                        note("DHT is off while the proxy is active.")
                    } else if let dht = report.dht {
                        statusValue("Service", value: dht.ready ? (dht.readOnly ? "Ready · Read-only" : "Ready") : "Not ready")
                        statusValue("Routing table", value: "\(dht.nodes4) IPv4  ·  \(dht.nodes6) IPv6")
                        if let contacts = dht.recentContacts {
                            statusValue("Responded in the last 15 min", value: contacts.formatted())
                                .help("Distinct endpoints that answered. The routing table retains a smaller set for future lookups.")
                        }
                        if let replies = dht.sampleReplies, let failures = dht.sampleFailures {
                            statusValue("Hash sampling", value: "\(replies.formatted()) replies  ·  \(failures.formatted()) failed")
                                .help("Counts BEP 51 replies, including empty ones. Some nodes support ordinary lookups only.")
                        }
                        statusValue("Requests in progress", value: dht.pending.formatted())
                        statusValue("Bootstrap", value: "\(dht.bootstrapAttempts) attempts  ·  \(dht.bootstrapFailures) failed")
                        if dht.lastResponse > 0 {
                            statusValue("Last response", value: Date(timeIntervalSince1970: dht.lastResponse)
                                .formatted(date: .abbreviated, time: .standard))
                        } else {
                            note("No responses yet. Check the selected route and UDP connectivity if this continues.")
                        }
                    } else {
                        note("No active DHT service. Enable DHT in BitTorrent and start a public transfer to use it.")
                    }
                }
            }
            Section("Disk activity") {
                VStack(alignment: .leading, spacing: 8) {
                    if let disk = report.disk {
                        let cache = disk.cacheLimit == 0 ? "Off" :
                            "\(formatBytes(Double(disk.cacheBytes))) of \(formatBytes(Double(disk.cacheLimit)))"
                        statusValue("Read cache", value: cache)
                        if disk.cacheLimit > 0 {
                            if let target = disk.cacheTargetBytes, let reused = disk.cacheProtectedBytes {
                                statusValue("Adaptive target", value: "\(formatBytes(Double(target)))  ·  \(formatBytes(Double(reused))) protected")
                            }
                            statusValue("Cache lookups", value: "\(disk.cacheHits) hits  ·  \(disk.cacheMisses) misses")
                            statusValue("Cached entries", value: "\(disk.cacheEntries) current  ·  \(disk.cacheEvictions) evicted")
                        }
                        if let used = disk.pendingBytes, let limit = disk.pendingLimit {
                            statusValue("Pending pieces", value: "\(formatBytes(Double(used))) of \(formatBytes(Double(limit)))")
                        }
                        if let waiting = disk.pendingWaiters, let waits = disk.pendingWaits {
                            statusValue("Buffer waits", value: "\(waiting) now  ·  \(waits) since reconnect")
                        }
                        statusValue("Active verification workers", value: "\(disk.verifying) of \(disk.verifyLimit)")
                        statusValue("Active write workers", value: "\(disk.writing) of \(disk.writeLimit)")
                        statusValue("Active scans", value: "\(disk.scanning) of \(disk.scanLimit)")
                        statusValue("Waits since reconnect", value: "\(disk.verificationWaits) verification  ·  \(disk.writeWaits) write")
                    } else {
                        note("No disk statistics yet. Refresh once a transfer has started.")
                    }
                }
            }
        }
        .monospacedDigit()
    }
}
