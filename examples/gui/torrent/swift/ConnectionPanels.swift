import SwiftUI

private enum ConnectionPage: String {
    case peer = "Add Peer", options = "Transfer Connections", history = "Connection History"
    case trackers = "Edit Trackers"
}

private struct ConnectionSheet: Identifiable {
    let page: ConnectionPage
    let torrent: Torrent
    var id: String { "\(torrent.id)-\(page.rawValue)" }
}

/// Keep sheet identity separate from the rapidly changing rows below.
struct ConnectionBar: View, Equatable {
    let store: GUIStore
    let torrent: Torrent?
    let trackers: Bool

    @StateObject private var channel = ConnectionSession()
    @LibraryState private var sheet: ConnectionSheet?
    @LibraryState private var announced = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.trackers == rhs.trackers &&
        lhs.torrent?.id == rhs.torrent?.id && lhs.torrent?.name == rhs.torrent?.name &&
        lhs.torrent?.state == rhs.torrent?.state && lhs.torrent?.openingSource == rhs.torrent?.openingSource &&
        lhs.torrent?.protocolPrivate == rhs.torrent?.protocolPrivate &&
        lhs.torrent?.pieceCount == rhs.torrent?.pieceCount &&
        lhs.torrent?.trackerCount == rhs.torrent?.trackerCount &&
        lhs.torrent?.protocolDhtEnabled == rhs.torrent?.protocolDhtEnabled
    }

    var body: some View {
        if let torrent {
            let active = ["downloading", "seeding", "selected", "idle"].contains(torrent.state)
                && !torrent.openingSource
            HStack(spacing: 10) {
                if trackers {
                    Button("Edit Trackers…", systemImage: "square.and.pencil") {
                        sheet = ConnectionSheet(page: .trackers, torrent: torrent)
                    }
                    .disabled(torrent.protocolPrivate || torrent.pieceCount == 0 || torrent.openingSource)
                    .help(torrent.protocolPrivate ? "Private torrents use only their own trackers." :
                          "Edit the tracker tiers after metadata is verified")
                    Button("Reannounce", systemImage: "arrow.clockwise") {
                        announced = false
                        channel.request(store, "reannounce", id: torrent.id) { _ in announced = true }
                    }
                    .disabled(!active || channel.busy || announced || torrent.trackerCount == 0)
                    .help("Request an announce. The tracker’s minimum interval still applies.")
                    if announced {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            .accessibilityLabel("Announce requested")
                            .task {
                                do { try await Task.sleep(for: .seconds(3)); announced = false }
                                catch {}
                            }
                    }
                } else {
                    Button("Add Peer…", systemImage: "plus") {
                        sheet = ConnectionSheet(page: .peer, torrent: torrent)
                    }
                    .disabled(!active || torrent.protocolPrivate)
                    .help(torrent.protocolPrivate ? "Private torrents use tracker peers only." :
                          "Queue a peer by IP address and port for this transfer")
                    Button("History", systemImage: "clock.arrow.circlepath") {
                        sheet = ConnectionSheet(page: .history, torrent: torrent)
                    }
                    .disabled(!active)
                    .help("Recent connections, introductions and errors in this session")
                }
                Spacer(minLength: 0)
                if torrent.protocolPrivate {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                        .accessibilityLabel("Private torrent")
                        .help("Private torrent")
                }
                Button("Options…", systemImage: "slider.horizontal.3") {
                    sheet = ConnectionSheet(page: .options, torrent: torrent)
                }
                .help("Connection limit, seeding modes, tracker exchange and blocked peers")
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .sheet(item: $sheet) { item in
                TransferConnectionEditor(store: store, item: item)
            }
            .onChange(of: torrent.id) {
                channel.cancel()
                channel.error = ""
                sheet = nil
                announced = false
            }
            .onDisappear { channel.cancel() }
            if !channel.error.isEmpty {
                HStack {
                    Text(channel.error).foregroundStyle(.secondary)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark.circle") { channel.error = "" }
                        .buttonStyle(.plain).labelStyle(.iconOnly)
                }
                .font(.callout).padding(.horizontal, 14).padding(.bottom, 8)
            }
            Divider()
        }
    }
}

private struct TransferConnectionEditor: View {
    let store: GUIStore
    let item: ConnectionSheet
    @Environment(\.dismiss) private var dismiss
    @StateObject private var channel = ConnectionSession()
    @LibraryState private var options = ConnectionOptions([:])
    @LibraryState private var loaded = false
    @LibraryState private var address = ""
    @LibraryState private var editor = ""
    @LibraryState private var restoring = false
    @LibraryState private var confirmEmpty = false
    @LibraryState private var activity = PeerActivity([:])
    @FocusState private var typing: Bool
    private var torrent: Torrent { item.torrent }
    private var endpoint: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var originalText: String { TrackerTiers.text(options.original) }
    private var restoringOriginal: Bool { restoring && editor == originalText }
    private var canSave: Bool {
        switch item.page {
        case .peer: return !endpoint.isEmpty
        case .trackers:
            return options.editable && (restoringOriginal && options.overrideTrackers ||
                editor != TrackerTiers.text(options.tiers))
        case .options: return options.settings != nil
        case .history: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.page.rawValue).font(.title2.bold())
                    Text(torrent.name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                if channel.busy {
                    ProgressView().controlSize(.small)
                } else if item.page == .history || !loaded {
                    Button("Refresh", systemImage: "arrow.clockwise", action: load)
                        .labelStyle(.iconOnly).help("Refresh")
                }
            }
            if item.page == .peer {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("IP address and port", text: $address, prompt: Text("192.0.2.1:6881"))
                        .textFieldStyle(.roundedBorder).focused($typing)
                    Text("Use an IPv4 address or enclose IPv6 in brackets, for example [2001:db8::1]:6881. The peer must accept incoming connections.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if loaded {
                switch item.page {
                case .options: settings
                case .history:
                    PeerHistoryView(activity: activity, dhtEnabled: torrent.protocolDhtEnabled)
                        .frame(height: 340)
                case .trackers: trackerEditor
                case .peer: EmptyView()
                }
            } else {
                Color.clear.frame(height: 280)
            }
            if !channel.error.isEmpty {
                Label(channel.error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if item.page == .trackers && loaded {
                    Button("Restore Original") {
                        restoring = true
                        editor = originalText
                    }
                    .disabled(!options.editable || channel.busy ||
                        restoringOriginal || !options.overrideTrackers && editor == originalText)
                }
                Spacer()
                if item.page == .history {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(item.page == .peer ? "Add Peer" : "Save", action: save)
                        .keyboardShortcut(.defaultAction).disabled(!loaded || !canSave || channel.busy)
                }
            }
        }
        .padding(20)
        .frame(width: item.page == .peer ? 430 : 560)
        .onAppear(perform: load)
        .onDisappear { channel.cancel() }
        .alert("Remove all trackers?", isPresented: $confirmEmpty) {
            Button("Remove All", role: .destructive) { setTrackers() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(restoringOriginal ? "The original list is empty. This transfer will stop announcing to its custom trackers." :
                 "This transfer will stop announcing to its trackers. You can restore the original list later.")
        }
    }

    @ViewBuilder private var settings: some View {
        Form {
            Section {
                HStack {
                    Text("Maximum connections")
                    Spacer()
                    TextField("Default", text: $options.limit)
                        .labelsHidden().multilineTextAlignment(.trailing).frame(width: 104)
                        .accessibilityLabel("Maximum connections")
                }
                Text("Leave blank or enter 0 for the global limit. Active torrents share the available connections.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            Section {
                Toggle("Use BitTorrent settings", isOn: $options.useDefaults)
                if options.useDefaults {
                    Text(options.defaultsSummary)
                        .foregroundStyle(.secondary).font(.callout)
                    if options.privateTorrent {
                        Text("Private torrents cannot exchange trackers.")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                } else {
                    Toggle("Initial seeding", isOn: $options.superSeeding)
                    Text("After verification, offer one piece per peer until another peer has a copy. A single downloader may stall.")
                        .foregroundStyle(.secondary).font(.callout)
                    Toggle("Share mode", isOn: $options.shareMode)
                    if options.shareMode {
                        HStack {
                            Text("Target upload ratio")
                            Spacer()
                            TextField("3", text: $options.target)
                                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 80)
                                .accessibilityLabel("Target upload ratio")
                        }
                        Text("Download one in-demand piece at a time to share it. The download may remain incomplete. Choose a ratio from 2 to 10,000.")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                    Toggle("Exchange trackers with peers", isOn: $options.trackerExchange)
                        .disabled(options.privateTorrent)
                    Text(options.privateTorrent ? "Private torrents cannot exchange trackers." :
                        "Only verified public transfers without a proxy can exchange trackers. Custom tracker lists exclude suggestions.")
                        .foregroundStyle(.secondary).font(.callout)
                }
                if options.running {
                    Text("Changing a mode reconnects this transfer.").font(.callout)
                }
            }
            Section("Banned IP addresses") {
                if options.bans.isEmpty {
                    Text("No addresses banned for this torrent.").foregroundStyle(.secondary)
                } else {
                    ForEach(options.bans, id: \.self) { ip in
                        HStack {
                            Text(ip).fontDesign(.monospaced).textSelection(.enabled)
                            Spacer()
                            Button("Unban") {
                                channel.request(store, "unban", id: torrent.id, data: ["address": ip]) { _ in
                                    options.bans.removeAll { $0 == ip }
                                }
                            }.controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped).frame(height: 360).disabled(channel.busy)
        if let issue = options.issue {
            Label(issue, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var trackerEditor: some View {
        Text("Enter one HTTP, HTTPS or UDP tracker per line. Separate tiers with a blank line.")
            .font(.callout).foregroundStyle(.secondary)
        TextEditor(text: $editor)
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled().frame(height: 244)
            .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            .disabled(!options.editable || channel.busy)
        if restoringOriginal && options.overrideTrackers {
            Text("Saving will restore the original list and remove the override.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func load() {
        if item.page == .peer { loaded = true; typing = true; return }
        channel.request(store, item.page == .history ? "history" : "options", id: torrent.id) { data in
            if item.page == .history { activity = PeerActivity(data) }
            else {
                options = ConnectionOptions(data)
                editor = TrackerTiers.text(options.tiers)
                if item.page == .trackers && !options.editable {
                    channel.error = "Only torrents with verified public metadata allow tracker edits."
                }
            }
            loaded = true
        }
    }

    private func setTrackers() {
        let data: [String: Any] = restoringOriginal ? ["restore": true] : ["tiers": TrackerTiers.parse(editor)]
        channel.request(store, "set-trackers", id: torrent.id, data: data) { _ in dismiss() }
    }

    private func save() {
        switch item.page {
        case .peer:
            channel.request(store, "add-peer", id: torrent.id, data: ["address": endpoint]) { _ in dismiss() }
        case .trackers:
            if TrackerTiers.parse(editor).isEmpty && !options.tiers.isEmpty { confirmEmpty = true }
            else { setTrackers() }
        case .options:
            guard let settings = options.settings else { return }
            channel.request(store, "set-options", id: torrent.id, data: settings) { _ in dismiss() }
        case .history: break
        }
    }
}
