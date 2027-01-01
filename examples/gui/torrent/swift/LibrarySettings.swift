import AppKit
import SwiftUI

/// The Activity window owns recording and all in-flight reads and writes.
/// Changing a defaults key alone would leave a running recorder behind.
struct RecordingSettings: View {
    let store: GUIStore
    let model: ActivityWindow
    @SwiftUI.State private var recording: Bool
    @SwiftUI.State private var problem: String?

    init(store: GUIStore, model: ActivityWindow = .shared) {
        self.store = store
        self.model = model
        _recording = SwiftUI.State(initialValue: model.recording)
        _problem = SwiftUI.State(initialValue: model.problem)
    }

    var body: some View {
        Section {
            LabeledContent("Record activity on this Mac") {
                HStack(spacing: 12) {
                    Button("Open Activity…") { ActivityWindow.show(store) }
                        .fixedSize().help("View measurements or clear saved history")
                    Toggle("Record activity on this Mac", isOn: Binding(
                        get: { recording }, set: { model.setRecording($0) }))
                        .toggleStyle(.switch).labelsHidden()
                }
            }
            if let message = problem {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Activity history")
        } footer: {
            Text("Keep up to 24 hours of transfer and system history. Clear past samples in Activity.")
        }
        // Loading chart samples or navigating Activity doesn't change this form.
        .onReceive(model.$recording) { if recording != $0 { recording = $0 } }
        .onReceive(model.$problem) { if problem != $0 { problem = $0 } }
    }
}

struct LibrarySettings: View {
    let store: GUIStore
    let open: (LibraryWindowDestination) -> Void
    @ObservedObject private var actions = SwellNativeActions.shared
    @AppStorage(SwellVideoPlayer.key) private var videoPlayer = SwellVideoPlayer.system

    var body: some View {
        Form {
            Section {
                Picker("Video player", selection: $videoPlayer) {
                    Text("System Default").tag(SwellVideoPlayer.system)
                    Text("Swell").tag(SwellVideoPlayer.swell)
                }
            } header: {
                Text("Playback")
            } footer: {
                Text("System Default uses the app you’ve chosen in Finder for each video format. While a video downloads, Swell streams verified pieces locally and can play it here if the app can’t open the stream.")
            }
            if let controls = actions.libraryControls(for: store) {
                LibraryDisplaySettings(store: store, controls: controls)
                    .id(ObjectIdentifier(controls))
            } else {
                Section("Library") {
                    LabeledContent("Layout and smart collections") {
                        Button("Show Library") { TorrentDesktop.shared.openMain() }
                    }
                }
            }
            Section {
                HStack(spacing: 10) {
                    Label("Library backup", systemImage: "lock.doc")
                    Spacer()
                    Button("Back Up…") { open(.backup) }.accessibilityLabel("Back Up Library")
                    Button("Restore…") { open(.restore) }.accessibilityLabel("Restore Library")
                }
            } header: {
                Text("Backup and restore")
            } footer: {
                Text("Save settings, torrent metadata and resume data in an encrypted backup. Keep downloaded files separately.")
            }
        }
    }
}

private struct LibraryDisplaySettings: View {
    let store: GUIStore
    @ObservedObject var controls: TorrentLibraryControls
    @SwiftUI.State private var editor: SmartCollection?
    @SwiftUI.State private var expanded = false

    var body: some View {
        Section("Appearance") {
            Picker("Layout", selection: Binding(get: { controls.tableLayout }, set: { table in
                guard SwellStoreLifetime.active(store) else { return }
                controls.tableLayout = table
                if !store.state.sidebarVisible { store.send(.toggleSidebar) }
            })) {
                Text("Torrent Sidebar").tag(false)
                Text("Transfer Table").tag(true)
            }
            Picker("Sort by", selection: $controls.order) {
                ForEach(LibraryOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("Reverse order", isOn: $controls.reversed)
            Toggle("Compact rows", isOn: $controls.compactRows)
        }
        .toggleStyle(.switch)

        Section {
            let items = controls.smartCollections
            ForEach(items.prefix(expanded ? items.count : 3)) { item in
                HStack {
                    Label {
                        Text(verbatim: item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                    } icon: {
                        Image(systemName: "folder.badge.gearshape").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Edit…") { editor = item }
                        .accessibilityLabel("Edit \(item.name)")
                }
            }
            HStack {
                Button("New Smart Collection…", systemImage: "plus") { editor = SmartCollection() }
                Spacer()
                if items.count > 3 {
                    Button(expanded ? "Show Less" : "Show All \(items.count)") { expanded.toggle() }
                        .buttonStyle(.link)
                }
            }
        } header: {
            Text("Smart collections")
        } footer: {
            Text("Use Filter and Sort in the library to show transfers that match a collection.")
        }
        .sheet(item: $editor) { item in
            SmartCollectionEditor(controls: controls, item: item, selectOnCreation: false)
        }
    }
}

struct DiscoverySettings: View {
    let store: GUIStore
    @ObservedObject var draft: SettingsDraft
    let open: (LibraryWindowDestination) -> Void
    @ObservedObject private var searches = DiscoverySearches.shared
    @ObservedObject private var desktop = TorrentDesktop.shared
    @SwiftUI.State private var expanded = false

    private var restriction: String? {
        if draft.options.proxyActive { return "DHT indexing is unavailable with a TCP proxy." }
        if !store.state.dhtEnabled { return "Enable DHT in BitTorrent to index public swarms." }
        if draft.value.indexing && !store.state.dhtScrapeEnabled {
            return "Enable DHT scrape in BitTorrent for availability checks."
        }
        return nil
    }

    var body: some View {
        Form {
            Section {
                Toggle("Index public torrents on this Mac", isOn: $draft.value.indexing)
                    .disabled(!draft.available || (!draft.value.indexing &&
                        (!store.state.dhtEnabled || draft.options.proxyActive)))
                DhtCheckBudget(rate: $draft.value.checks)
                    .disabled(!draft.available || (draft.value.checks == 0 &&
                        (!draft.value.indexing || restriction != nil)))
                if let restriction {
                    HStack {
                        Text(restriction).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(draft.options.proxyActive ? "Network…" : "BitTorrent…") {
                            TorrentSettingsWindow.open(store, pane: draft.options.proxyActive ? .network : .bitTorrent)
                        }.fixedSize()
                    }
                }
            } header: {
                Text("DHT index")
            } footer: {
                Text("Indexing contacts public peers to verify metadata. They can see your IP address. Availability checks share hashes with DHT nodes and pause during downloads. Turning indexing off keeps your local results.")
            }
            Section {
                Toggle("Include file names in DHT searches", isOn: $draft.search.includeFiles)
                Toggle("Group related results", isOn: $draft.search.grouped)
            } header: {
                Text("New searches")
            } footer: {
                Text("These display choices apply to the next search window.")
            }
            Section {
                ForEach(searches.saved.prefix(expanded ? searches.saved.count : 3)) { row in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: row.query).lineLimit(1).truncationMode(.middle).help(row.query)
                            Text(row.source.label).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if row.source.localAlerts {
                            Text("Notify").foregroundStyle(.secondary).fixedSize().accessibilityHidden(true)
                            Toggle("Notify about new matches for \(row.query)", isOn: Binding(get: { row.notify }, set: {
                                searches.setNotifications($0, for: row.id)
                            }))
                            .labelsHidden().fixedSize()
                        }
                    }
                }
                if searches.saved.contains(where: \.notify) && !desktop.notificationsEnabled {
                    LabeledContent("Swell notifications are off") {
                        Button("Enable Notifications…") { desktop.setNotificationsEnabled(true) }
                            .disabled(desktop.requesting)
                    }
                    if !desktop.problem.isEmpty { TorrentDiscoveryIssue(message: desktop.problem) }
                }
                HStack {
                    if searches.saved.count > 3 {
                        Button(expanded ? "Show Less" : "Show All \(searches.saved.count) Saved Searches") {
                            expanded.toggle()
                        }.buttonStyle(.link)
                    } else {
                        Text(searches.saved.isEmpty ? "No saved searches" : "Manage saved searches")
                    }
                    Spacer()
                    Button("Search Torrents…") { open(.search) }
                }
            } header: {
                Text("Saved searches")
            } footer: {
                Text("Alerts use new matches in the library or local index. Changes to alerts apply immediately.")
            }
        }
        .toggleStyle(.switch)
    }
}

struct SeedingSettings: View {
    let store: GUIStore
    @ObservedObject var draft: SettingsDraft
    @ObservedObject private var actions = SwellNativeActions.shared

    private func field(_ title: String, _ value: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: value, prompt: Text("0")).labelsHidden()
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                .monospacedDigit().frame(width: 92).accessibilityLabel(title)
        }
    }

    private var goal: String {
        guard let value = draft.value.seeding.validated else { return "Enter a valid ratio and whole minutes." }
        let timed = value.seedRatio > 0 || value.seedMinutes > 0
        if store.state.pauseAfterDownload {
            return "Pause after download is on. These goals apply when you resume seeding."
        }
        if !timed && value.seedHealthyCopies == 0 { return "New transfers keep seeding until you pause them." }
        if value.seedHealthyCopies == 0 { return "Swell pauses seeding when either enabled goal is reached." }
        return timed ? "A ratio or time goal and the healthy swarm goal must both be met." :
            "Swell pauses seeding once the healthy swarm goal is met."
    }

    var body: some View {
        Form {
            Section {
                field("Share ratio", $draft.value.seeding.ratio)
                field("Active seeding time (minutes)", $draft.value.seeding.minutes)
                Picker("Seed until healthy", selection: $draft.value.seeding.copies) {
                    Text("Off").tag(0)
                    ForEach(1...16, id: \.self) { n in
                        Text(n == 1 ? "1 other full copy" : "\(n) other full copies").tag(n)
                    }
                }
            } header: {
                Text("Goals for new transfers")
            } footer: {
                Text("Use 0 to turn off a goal. " + goal)
            }
            Section {
                Toggle("Protect the last seed", isOn: $draft.value.seeding.protect).toggleStyle(.switch)
                if draft.value.seeding.copies > 0 {
                    LabeledContent("Required observation time", value: "30 seconds")
                }
            } header: {
                Text("Swarm health")
            } footer: {
                Text("Keep seeding past a goal until another connected peer has a full copy. You can always pause manually.")
            }
            Section {
                if let controls = actions.libraryControls(for: store),
                   let selected = controls.index.torrent(store.state.selectedTorrentId, in: store.state.torrents) {
                    HStack {
                        Text(verbatim: selected.name).lineLimit(1).truncationMode(.middle).help(selected.name)
                        Spacer()
                        Button("Transfer Limits…") {
                            guard SwellStoreLifetime.active(store),
                                  let rows = LibraryTargets([selected]).resolve(in: store.state.torrents),
                                  rows.first?.canRevise == true else { return }
                            let panel = TransferLimitsPanel.editor(rows, store: store, controls: controls,
                                                                    parent: NSApp.keyWindow)
                            panel.panel.makeKeyAndOrderFront(nil)
                        }.disabled(!selected.canRevise).fixedSize()
                    }
                } else {
                    Text("Select a torrent in the library to edit its transfer limits.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Existing transfers")
            } footer: {
                Text("Existing transfers keep their own goals. See Overview → Seeding for demand, upload limits and observed copies.")
            }
        }
        .disabled(!draft.available)
    }
}
